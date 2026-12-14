import AppKit
import ApplicationServices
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
        let pointPixelScale: CGFloat
        var fps: Int32
        let token: UUID
        let output: WindowOutput
    }

    private static func configuration(size: CGSize, pointPixelScale: CGFloat, fps: Int32) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let scale = min(max(pointPixelScale, 1), 4096 / max(size.width, size.height))
        config.width = max(1, Int((size.width * scale).rounded()))
        config.height = max(1, Int((size.height * scale).rounded()))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        // One buffer can wait in the mailbox while the stream fills the next ones.
        config.queueDepth = 2
        config.includeChildWindows = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.shouldBeOpaque = false
        config.showsCursor = false
        return config
    }

    private let scene = WindowScene()
    private let waker = SceneWaker()
    private let log = Logger(subsystem: "org.lsm.capture", category: "capture")
    private let samples = DispatchQueue(label: "org.lsm.capture.samples", qos: .userInitiated)
    private var active: [CGWindowID: Active] = [:]
    private var failed: [CGWindowID: Date] = [:]
    private var mailbox: VideoMailbox?
    // Protocol 2 (Linux asks with "VIDEO 2"): regions instead of whole frames, 60 frames a
    // second, and the keyboard focus. Protocol 1 is what LSM before it understands.
    private var version = 1
    private let isSoftwareGPU: Bool = {
        guard let name = MTLCreateSystemDefaultDevice()?.name.lowercased() else { return false }
        return name.contains("llvmpipe") || name.contains("swiftshader") || name.contains("lavapipe")
    }()
    private func targetFps(for id: CGWindowID) -> Int32 {
        if let raw = ProcessInfo.processInfo.environment["LSM_CAPTURE_FPS"], let v = Int32(raw), (1...120).contains(v) {
            return v
        }
        guard version >= 2 else { return 20 }
        // ScreenCaptureKit already suspends static streams natively (frameStatus=.idle);
        // never call updateConfiguration() on an idle timer or replayd/ControlCenter will thrash.
        let focused = (scene.keyFocus == 0 || id == scene.keyFocus)
        if isSoftwareGPU { return focused ? 30 : 6 }
        return focused ? 60 : 15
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
        let box = VideoMailbox(partial: version >= 2)
        mailbox = box
        DispatchQueue.global(qos: .userInitiated).async { box.write(to: peer) }
        var previous = ""
        var clipCount = NSPasteboard.general.changeCount
        var errors = 0
        var burst = Date.distantPast
        var lastPacket = ""
        waker.start()
        while !box.stopped {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                errors = 0
                scene.update(content.windows)
                let display = CGDisplayBounds(CGMainDisplayID())
                var packet = "S \(Int(display.width)) \(Int(display.height))\nW " +
                    scene.order.compactMap { scene.nodes[$0]?.description }.joined(separator: ";")
                if version >= 2 { packet += "\nP \(scene.keyFocus)" }
                await reconcile(box, scenePacket: packet, previous: &previous)
                let pasteboard = NSPasteboard.general
                if pasteboard.changeCount != clipCount {
                    clipCount = pasteboard.changeCount
                    if let s = pasteboard.string(forType: .string), s.utf8.count < 1_000_000 {
                        box.copy("C " + Data(s.utf8).base64EncodedString())
                    }
                }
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
            let waitMs = burst > Date() ? 40 : (menuOpen ? 80 : 1500)
            if await waker.wait(waitMs) { burst = Date(timeIntervalSinceNow: 1.5) }
        }
        waker.stop()
        box.finish()
        for value in active.values { try? await value.stream.stopCapture() }
        active.removeAll()
        failed.removeAll()
        mailbox = nil
    }

    private func reconcile(_ box: VideoMailbox, scenePacket: String, previous: inout String) async {
        var starting: [CGWindowID: Active] = [:]
        var stopping: [Active] = []
        var resizing: [(CGWindowID, Active, SCStreamConfiguration)] = []
        for (id, value) in active {
            guard let size = scene.nodes[id]?.bounds.size else {
                active.removeValue(forKey: id)
                stopping.append(value)
                continue
            }
            // A window being resized keeps its stream: restarting it for every new size would
            // deliver no frames at all while an edge is dragged.
            let wantFps = targetFps(for: id)
            if size != value.dimensions || wantFps != value.fps {
                active[id]?.dimensions = size
                active[id]?.fps = wantFps
                resizing.append((id, value, Self.configuration(size: size, pointPixelScale: value.pointPixelScale, fps: wantFps)))
            }
        }
        failed = failed.filter { scene.nodes[$0.key] != nil }
        for id in scene.order {
            guard active[id] == nil, let node = scene.nodes[id],
                  failed[id, default: .distantPast] < Date() else { continue }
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
                starting[id] = value
            } catch {
                failed[id] = Date(timeIntervalSinceNow: 2)
                box.report("Window \(id) capture failed: \(error.localizedDescription)")
                log.error("Window \(id): \(error.localizedDescription, privacy: .public)")
            }
        }
        if scenePacket != previous || !starting.isEmpty || !stopping.isEmpty {
            previous = scenePacket
            box.update(scenePacket, allowed: active.mapValues(\.token))
        }
        for value in stopping { try? await value.stream.stopCapture() }
        for (id, value, config) in resizing {
            do { try await value.stream.updateConfiguration(config) }
            catch {
                // Start over with a fresh stream at the next pass.
                guard active[id]?.token == value.token else { continue }
                active.removeValue(forKey: id)
                try? await value.stream.stopCapture()
            }
        }
        for (id, value) in starting {
            do { try await value.stream.startCapture() }
            catch { streamFailed(id, token: value.token, error: error) }
        }
    }

    private func streamFailed(_ id: CGWindowID, token: UUID, error: any Error) {
        guard active[id]?.token == token else { return }
        active.removeValue(forKey: id)
        failed[id] = Date(timeIntervalSinceNow: 2)
        // ScreenCaptureKit may stop first when the app closes a window.
        if (error as? SCStreamError)?.code == .noCaptureSource, !scene.onScreen(id) { return }
        let reason = error.localizedDescription
        mailbox?.report("Window \(id) capture stopped: \(reason)")
        log.error("Window \(id): \(reason, privacy: .public)")
    }
}

_ = NSApplication.shared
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
