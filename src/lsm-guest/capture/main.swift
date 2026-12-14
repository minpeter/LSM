import AppKit
import ApplicationServices
import Carbon
import Darwin
import Foundation
import Metal
import OSLog
import ScreenCaptureKit

@MainActor
final class CaptureService {
    private struct Active {
        let stream: SCStream
        var dimensions: CGSize
        var pointPixelScale: CGFloat
        var fps: Int32
        let token: UUID
        let output: WindowOutput
    }

    private struct FailureState {
        var count: Int
        var retryAfter: Date
    }

    private struct StreamBox: @unchecked Sendable {
        let stream: SCStream
        let output: WindowOutput
    }

    private struct ConfigBox: @unchecked Sendable {
        let config: SCStreamConfiguration
    }

    private struct FilterBox: @unchecked Sendable {
        let filter: SCContentFilter
    }

    private static func configuration(size: CGSize, pointPixelScale: CGFloat, fps: Int32) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let scale = min(max(pointPixelScale, 1), 4096 / max(size.width, size.height))
        config.width = max(1, Int((size.width * scale).rounded()))
        config.height = max(1, Int((size.height * scale).rounded()))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        // Three buffers prevent replayd from dropping trailing Chromium repaint frames.
        config.queueDepth = 3
        config.includeChildWindows = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.shouldBeOpaque = false
        config.showsCursor = false
        return config
    }

    // Seed an initial frame via SCScreenshotManager so static menus, nested submenus,
    // toolbar popovers, and newly resized windows render immediately instead of sitting
    // at frames:0 waiting for ScreenCaptureKit to observe a post-start repaint.
    private static func seedFrame(id: CGWindowID, token: UUID, filter: FilterBox,
                                  config: ConfigBox, mailbox: VideoMailbox) async {
        do {
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter.filter, configuration: config.config)
            if let pixels = WindowOutput.pixelBuffer(from: image) {
                mailbox.push(Capture(buffer: pixels), id: id, token: token)
            }
        } catch {}
    }

    private func scheduleSeed(id: CGWindowID, token: UUID, delayMs: Int, maxStreamFrames: Int) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, let box = self.mailbox, !box.stopped,
                  let activeValue = self.active[id], activeValue.token == token,
                  activeValue.output.streamFrames <= maxStreamFrames,
                  let node = self.scene.nodes[id] else { return }
            let filter = FilterBox(filter: SCContentFilter(desktopIndependentWindow: node.source))
            let scale = CGFloat(filter.filter.pointPixelScale)
            let config = ConfigBox(config: Self.configuration(
                size: node.bounds.size, pointPixelScale: scale, fps: activeValue.fps))
            await Self.seedFrame(id: id, token: token, filter: filter, config: config, mailbox: box)
        }
    }

    private let scene = WindowScene()
    private let waker = SceneWaker()
    private let log = Logger(subsystem: "org.lsm.capture", category: "capture")
    private let samples = DispatchQueue(label: "org.lsm.capture.samples", qos: .userInitiated)
    private var active: [CGWindowID: Active] = [:]
    private var failed: [CGWindowID: FailureState] = [:]
    private var mailbox: VideoMailbox?
    private var clipCount = 0
    // Protocol 2 (Linux asks with "VIDEO 2"): regions instead of whole frames, 60 frames a
    // second, and the keyboard focus. Protocol 1 is what LSM before it understands.
    private var version = 1
    private let isSoftwareGPU: Bool = {
        guard let name = MTLCreateSystemDefaultDevice()?.name.lowercased() else { return true }
        return name.contains("llvmpipe") || name.contains("swiftshader") || name.contains("lavapipe")
    }()
    private func targetFps(for id: CGWindowID, currentFps: Int32? = nil) -> Int32 {
        if let raw = ProcessInfo.processInfo.environment["LSM_CAPTURE_FPS"], let v = Int32(raw), (1...120).contains(v) {
            return v
        }
        guard version >= 2 else { return 20 }
        // ScreenCaptureKit already suspends static streams natively (frameStatus=.idle);
        // never call updateConfiguration() on an idle timer or replayd/ControlCenter will thrash.
        let node = scene.nodes[id]
        if scene.keyFocus == 0 {
            if node?.kind == .menu { return isSoftwareGPU ? 30 : 60 }
            if let currentFps { return currentFps }
            return isSoftwareGPU ? 6 : 15
        }
        let focused = (id == scene.keyFocus ||
                       scene.isDescendant(id, of: scene.keyFocus) ||
                       scene.isDescendant(scene.keyFocus, of: id) ||
                       node?.kind == .menu)
        if isSoftwareGPU { return focused ? 30 : 6 }
        return focused ? 60 : 15
    }

    private func pollClipboard(_ box: VideoMailbox) {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != clipCount else { return }
        clipCount = pasteboard.changeCount
        if let s = pasteboard.string(forType: .string), s.utf8.count < 1_000_000 {
            box.copy("C " + Data(s.utf8).base64EncodedString())
        }
    }

    private func recordFailure(for id: CGWindowID) -> Int {
        let count = (failed[id]?.count ?? 0) + 1
        let delays: [TimeInterval] = [2, 4, 8, 16, 30]
        let delay = delays[min(count - 1, delays.count - 1)]
        failed[id] = FailureState(count: count, retryAfter: Date(timeIntervalSinceNow: delay))
        return count
    }

    nonisolated func accept(_ peer: Connection) {
        let greeting = peer.line()
        peer.receiveTimeout(0)
        switch greeting {
        case "VIDEO 1":
            Task { await capture(peer, version: 1) }
        case "VIDEO 2":
            Task { await capture(peer, version: 2) }
        case "INPUT 1":
            Task {
                // SSH and socket reads must not block AppKit or the capture callbacks.
                await relay(peer)
            }
        default: break
        }
    }

    @concurrent private func relay(_ peer: Connection) async {
        guard peer.send("H 1") else { return }
        while let line = peer.line() {
            let response = await input(line)
            if !peer.send(response) { return }
        }
    }

    private func input(_ line: String) -> String {
        guard let mailbox, !mailbox.stopped else { return "NO" }
        let parts = line.split(separator: " ")
        if parts.first == "wake" { return "OK" }
        guard parts.count >= 2, let id = CGWindowID(parts[1]) else { return "NO" }
        // A click or a focus change can open a menu or a window: look at the scene right after.
        if parts[0] != "key" { waker.kick() }
        switch parts[0] {
        case "focus": return scene.focus(id) ? "OK" : "NO"
        case "key": return scene.keyboard(id) ? "OK" : "NO"
        case "close": return scene.close(id) ? "OK" : "NO"
        case "dismiss": return scene.dismiss(id) ? "OK" : "NO"
        case "resize":
            guard parts.count == 4, let width = Int(parts[2]), let height = Int(parts[3]),
                  (1...32768).contains(width), (1...32768).contains(height) else { return "NO" }
            return scene.resize(id, to: CGSize(width: width, height: height)) ? "OK" : "NO"
        case "point":
            guard parts.count == 4, let x = Int(parts[2]), let y = Int(parts[3]),
                  let p = scene.point(id, x: x, y: y) else { return "NO" }
            return "OK \(Int(p.x)) \(Int(p.y))"
        default: return "NO"
        }
    }

    private func capture(_ peer: Connection, version: Int) async {
        if let oldBox = mailbox, oldBox.stopped || oldBox.isStaleOrClosed {
            oldBox.finish()
            waker.kick()
            let deadline = Date(timeIntervalSinceNow: 2.0)
            while mailbox != nil && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        guard mailbox == nil else { _ = peer.send("E another capture session is connected"); return }
        self.version = version
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            _ = peer.send("E grant LSMCapture Screen Recording and Accessibility in macOS, then quit and reopen LSMCapture")
            return
        }
        guard scene.canIdentifyWindows else {
            _ = peer.send("E this macOS version cannot match Accessibility windows to capture IDs")
            return
        }
        let box = VideoMailbox(partial: version >= 2) { [weak self] in
            Task { @MainActor in self?.waker.kick() }
        }
        mailbox = box
        DispatchQueue.global(qos: .userInitiated).async { box.write(to: peer) }
        var previous = ""
        clipCount = NSPasteboard.general.changeCount
        let clipTask = Task { @MainActor [weak self] in
            while !Task.isCancelled && !box.stopped {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled && !box.stopped, let self else { break }
                self.pollClipboard(box)
            }
        }
        defer { clipTask.cancel() }
        var errors = 0
        var burst = Date.distantPast
        var lastPacket = ""
        var lastObserverRefresh = Date.distantPast
        waker.start()
        while !box.stopped {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                errors = 0
                scene.update(content.windows)
                if Date().timeIntervalSince(lastObserverRefresh) >= 5.0 {
                    lastObserverRefresh = Date()
                    let visiblePids = Set(scene.nodes.values.map(\.pid))
                    waker.refreshObservers(extraPids: visiblePids)
                }
                let display = CGDisplayBounds(CGMainDisplayID())
                var packet = "S \(Int(display.width)) \(Int(display.height))\nW " +
                    scene.order.compactMap { scene.nodes[$0]?.description }.joined(separator: ";")
                if version >= 2 { packet += "\nP \(scene.keyFocus)" }
                await reconcile(box, scenePacket: packet, previous: &previous)
                pollClipboard(box)
            } catch {
                errors += 1
                log.error("Window enumeration: \(error.localizedDescription, privacy: .public)")
                if errors >= 3 {
                    box.report("Window enumeration failed: \(error.localizedDescription)")
                    break
                }
            }
            // After a change, look again soon: a window can be reported before WindowServer lists
            // it on screen. Otherwise sleep until something changes.
            if previous != lastPacket { burst = Date(timeIntervalSinceNow: 1.5) }
            lastPacket = previous
            let menuOpen = active.keys.contains { scene.nodes[$0]?.kind == .menu }
            let waitMs = burst > Date() ? 80 : (menuOpen ? 160 : 1500)
            if await waker.wait(waitMs) { burst = Date(timeIntervalSinceNow: 1.5) }
        }
        clipTask.cancel()
        waker.stop()
        box.finish()
        let tearingDown = active.values.map { StreamBox(stream: $0.stream, output: $0.output) }
        active.removeAll()
        failed.removeAll()
        for item in tearingDown {
            try? item.stream.removeStreamOutput(item.output, type: .screen)
        }
        // Release mailbox immediately so a reconnecting client connects in <10ms instead of
        // waiting 5-20s behind replayd stopCapture() teardown.
        mailbox = nil
        if !tearingDown.isEmpty {
            Task.detached {
                await withTaskGroup(of: Void.self) { group in
                    for item in tearingDown {
                        group.addTask { try? await item.stream.stopCapture() }
                    }
                }
            }
        }
    }

    private func reconcile(_ box: VideoMailbox, scenePacket: String, previous: inout String) async {
        var starting: [(CGWindowID, UUID, StreamBox, FilterBox, ConfigBox)] = []
        var stopping: [StreamBox] = []
        var resizing: [(CGWindowID, UUID, StreamBox, ConfigBox, Bool)] = []
        for (id, value) in active {
            guard let node = scene.nodes[id] else {
                active.removeValue(forKey: id)
                stopping.append(StreamBox(stream: value.stream, output: value.output))
                continue
            }
            let size = node.bounds.size
            let currentScale = CGFloat(SCContentFilter(desktopIndependentWindow: node.source).pointPixelScale)
            // A window being resized keeps its stream: restarting it for every new size would
            // deliver no frames at all while an edge is dragged.
            let wantFps = targetFps(for: id, currentFps: value.fps)
            let sizeChanged = size != value.dimensions || currentScale != value.pointPixelScale
            if sizeChanged || wantFps != value.fps {
                active[id]?.dimensions = size
                active[id]?.fps = wantFps
                active[id]?.pointPixelScale = currentScale
                let config = Self.configuration(size: size, pointPixelScale: currentScale, fps: wantFps)
                resizing.append((id, value.token, StreamBox(stream: value.stream, output: value.output), ConfigBox(config: config), sizeChanged))
            }
        }
        failed = failed.filter { scene.nodes[$0.key] != nil }
        let now = Date()
        for id in scene.order {
            guard active[id] == nil, let node = scene.nodes[id] else { continue }
            if let fail = failed[id] {
                if node.kind != .document && fail.count >= 3 { continue }
                if fail.retryAfter > now { continue }
            }
            let filter = SCContentFilter(desktopIndependentWindow: node.source)
            let size = node.bounds.size
            let pointPixelScale = CGFloat(filter.pointPixelScale)
            let wantFps = targetFps(for: id)
            let config = Self.configuration(size: size, pointPixelScale: pointPixelScale, fps: wantFps)
            let token = UUID()
            let output = WindowOutput(id: id, token: token, mailbox: box) { [weak self] id, token, error in
                Task { @MainActor in self?.streamFailed(id, token: token, error: error) }
            }
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            do {
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: samples)
                let value = Active(stream: stream, dimensions: size, pointPixelScale: pointPixelScale,
                                   fps: wantFps, token: token, output: output)
                active[id] = value
                starting.append((id, token, StreamBox(stream: stream, output: output),
                                 FilterBox(filter: filter), ConfigBox(config: config)))
            } catch {
                let count = recordFailure(for: id)
                if scene.onScreen(id) && (node.kind == .document || count <= 3) {
                    box.report("Window \(id) capture failed: \(error.localizedDescription)")
                    log.error("Window \(id): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        if scenePacket != previous || !starting.isEmpty || !stopping.isEmpty {
            previous = scenePacket
            box.update(scenePacket, allowed: active.mapValues(\.token))
        }
        // Tear down closed streams asynchronously so stopping an old window/menu never delays
        // starting a newly opened submenu, popover, or dialog.
        if !stopping.isEmpty {
            for item in stopping {
                try? item.stream.removeStreamOutput(item.output, type: .screen)
            }
            let toStop = stopping
            Task.detached {
                await withTaskGroup(of: Void.self) { group in
                    for item in toStop {
                        group.addTask { try? await item.stream.stopCapture() }
                    }
                }
            }
        }

        if !resizing.isEmpty {
            let resizeFailures = await withTaskGroup(of: (CGWindowID, UUID, StreamBox)?.self) { group in
                for (id, token, item, cfg, _) in resizing {
                    group.addTask {
                        do {
                            try await item.stream.updateConfiguration(cfg.config)
                            return nil
                        } catch {
                            try? item.stream.removeStreamOutput(item.output, type: .screen)
                            try? await item.stream.stopCapture()
                            return (id, token, item)
                        }
                    }
                }
                var failedItems: [(CGWindowID, UUID, StreamBox)] = []
                for await result in group {
                    if let result { failedItems.append(result) }
                }
                return failedItems
            }
            for (id, token, _) in resizeFailures {
                guard active[id]?.token == token else { continue }
                active.removeValue(forKey: id)
                waker.kick()
            }

        }
        if !starting.isEmpty {
            let startResults = await withTaskGroup(of: (CGWindowID, UUID, (any Error)?).self) { group in
                for (id, token, item, _, _) in starting {
                    group.addTask {
                        do {
                            try await item.stream.startCapture()
                            return (id, token, nil)
                        } catch {
                            return (id, token, error)
                        }
                    }
                }
                var results: [(CGWindowID, UUID, (any Error)?)] = []
                for await result in group { results.append(result) }
                return results
            }
            for (id, token, error) in startResults {
                if let error {
                    streamFailed(id, token: token, error: error)
                } else if active[id]?.token == token {
                    failed.removeValue(forKey: id)
                    // If SCStream has not delivered a frame within 200ms (e.g. a static menu,
                    // nested submenu, or toolbar popover that finished painting before startCapture),
                    // seed one frame via SCScreenshotManager without contending with startCapture().
                    scheduleSeed(id: id, token: token, delayMs: 200, maxStreamFrames: 0)
                    // For newly opened document windows (e.g. Settings shell before WebUI paints),
                    // also do one 650ms fallback snapshot only if SCStream stalled at <=1 frame.
                    if scene.nodes[id]?.kind == .document {
                        scheduleSeed(id: id, token: token, delayMs: 650, maxStreamFrames: 1)
                    }
                }
            }
        }
    }

    private func streamFailed(_ id: CGWindowID, token: UUID, error: any Error) {
        guard let activeValue = active[id], activeValue.token == token else { return }
        active.removeValue(forKey: id)
        try? activeValue.stream.removeStreamOutput(activeValue.output, type: .screen)
        // ScreenCaptureKit may stop or fail to start when the app closes a window.
        // Suppress logging/reporting whenever the window is no longer on screen.
        guard scene.onScreen(id) else {
            waker.kick()
            return
        }
        let count = recordFailure(for: id)
        let isDoc = scene.nodes[id]?.kind == .document
        if isDoc || count <= 3 {
            let reason = error.localizedDescription
            mailbox?.report("Window \(id) capture stopped: \(reason)")
            log.error("Window \(id): \(reason, privacy: .public)")
        }
        waker.kick()
    }
}

// Synchronize live Carbon TIS input sources & Caps Lock Roman switch state from user defaults
// so Korean 2-Set (and Caps Lock 한/영 toggle) works immediately in the running macOS session
// even after `defaults write com.apple.HIToolbox ...` without requiring a logout/login.
@MainActor
private func syncLiveInputSources() {
    let hitoolbox = UserDefaults(suiteName: "com.apple.HIToolbox")
    let enabledList = hitoolbox?.array(forKey: "AppleEnabledInputSources") as? [[String: Any]] ?? []
    let wantsKorean2Set = enabledList.contains { entry in
        (entry["Input Mode"] as? String) == "com.apple.inputmethod.Korean.2SetKorean"
    }
    let romanGlobal = UserDefaults.standard.object(forKey: "TISRomanSwitchState") as? Int
    let romanHitoolbox = hitoolbox?.object(forKey: "TISRomanSwitchState") as? Int
    let wantsRomanSwitch = (romanGlobal == 1) || (romanHitoolbox == 1)
    guard wantsKorean2Set || wantsRomanSwitch else { return }

    func findSource(_ id: String) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        return list.first
    }
    func sourceID(_ src: TISInputSource) -> String? {
        guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    if wantsKorean2Set {
        for id in ["com.apple.keylayout.US", "com.apple.inputmethod.Korean", "com.apple.inputmethod.Korean.2SetKorean"] {
            if let src = findSource(id) {
                _ = TISEnableInputSource(src)
            }
        }
        // Ensure Korean 2-Set is in AppleInputSourceHistory so Caps Lock Roman switch knows which
        // non-Roman input source to toggle to, while preserving the user's current selection.
        let history = hitoolbox?.array(forKey: "AppleInputSourceHistory") as? [[String: Any]] ?? []
        let historyHasKorean = history.contains { entry in
            (entry["Input Mode"] as? String) == "com.apple.inputmethod.Korean.2SetKorean"
        }
        if !historyHasKorean, let kr = findSource("com.apple.inputmethod.Korean.2SetKorean") {
            let prev = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
            let prevID = sourceID(prev)
            _ = TISSelectInputSource(kr)
            if let prevID, prevID != "com.apple.inputmethod.Korean.2SetKorean", let back = findSource(prevID) {
                _ = TISSelectInputSource(back)
            }
        }
    }
    if wantsRomanSwitch {
        typealias SetRomanFn = @convention(c) (UInt8) -> OSStatus
        if let ptr = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "TISSetRomanSwitchState") {
            let setRoman = unsafeBitCast(ptr, to: SetRomanFn.self)
            _ = setRoman(1)
        }
    }
}

_ = NSApplication.shared
syncLiveInputSources()
if CommandLine.arguments.contains("--request") {
    if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
    let prompt = ["AXTrustedCheckOptionPrompt": true]
    _ = AXIsProcessTrustedWithOptions(prompt as CFDictionary)
}

let service = CaptureService()
let directory = NSHomeDirectory() + "/Library/Caches/LSM/capture"
do {
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let lockFd = open(directory + "/lock", O_CREAT | O_RDWR, 0o600)
    if lockFd >= 0 && flock(lockFd, LOCK_EX | LOCK_NB) != 0 {
        Logger(subsystem: "org.lsm.capture", category: "startup").info("Another LSMCapture instance is already running; exiting.")
        close(lockFd)
        exit(0)
    }
    let server = try listenSocket(directory + "/socket")
    DispatchQueue.global().async {
        while true {
            let fd = accept(server, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                break
            }
            let peer = Connection(fd)
            DispatchQueue.global().async {
                peer.receiveTimeout(5)
                service.accept(peer)
            }
        }
    }
    if let vsock = listenVsock() {
        if let token = writeToken(directory + "/token") {
            DispatchQueue.global().async {
                defer { close(vsock) }
                while true {
                    let fd = accept(vsock, nil, nil)
                    if fd < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    let peer = Connection(fd)
                    DispatchQueue.global().async {
                        peer.receiveTimeout(5)
                        guard peer.line() == "AUTH " + token else { return }
                        service.accept(peer)
                    }
                }
            }
        } else {
            close(vsock)
        }
    }
    NSApplication.shared.run()
} catch {
    Logger(subsystem: "org.lsm.capture", category: "startup").error("\(error.localizedDescription, privacy: .public)")
    exit(1)
}
