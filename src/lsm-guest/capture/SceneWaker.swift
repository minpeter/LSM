import AppKit
import ApplicationServices
import Foundation

// Wakes the scene loop when windows change, instead of having it look every few hundred
// milliseconds: Accessibility reports windows each app creates, moves, resizes, closes and
// focuses, and NSWorkspace reports apps that launch, quit, hide and come to the front. The loop
// still looks on its own now and then, for what no notification covers (tooltips, for one).
@MainActor
final class SceneWaker {
    private struct ObserverEntry {
        let observer: AXObserver
        var added: Set<String>
        var complete: Bool
    }

    private var pending = false
    private var waiter: (id: Int, continuation: CheckedContinuation<Bool, Never>)?
    private var sleepTask: Task<Void, Never>?
    private var next = 0
    private var observers: [pid_t: ObserverEntry] = [:]
    private var tokens: [NSObjectProtocol] = []

    private static let notifications = [
        kAXWindowCreatedNotification, kAXUIElementDestroyedNotification, kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification,
        kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification, kAXSheetCreatedNotification,
        kAXMenuOpenedNotification, kAXMenuClosedNotification, kAXApplicationActivatedNotification,
        kAXApplicationHiddenNotification, kAXApplicationShownNotification, kAXTitleChangedNotification,
    ]

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshObservers()
                    self?.kick()
                }
            })
        }
        refreshObservers()
    }

    func stop() {
        sleepTask?.cancel()
        sleepTask = nil
        for token in tokens { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        tokens.removeAll()
        for entry in observers.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(entry.observer), .defaultMode)
        }
        observers.removeAll()
    }

    // One observer per regular app (plus any non-regular agent with visible windows).
    // Retries apps that previously timed out (.cannotComplete) during launch or registration.
    func refreshObservers(extraPids: Set<pid_t> = []) {
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.isFinishedLaunching
        }
        var pids = Set(apps.map(\.processIdentifier))
        pids.formUnion(extraPids)
        pids.remove(getpid())
        for (pid, entry) in observers where !pids.contains(pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(entry.observer), .defaultMode)
            observers[pid] = nil
        }
        let me = Unmanaged.passUnretained(self).toOpaque()
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let waker = Unmanaged<SceneWaker>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { waker.kick() }
        }
        for pid in pids {
            if let existing = observers[pid], existing.complete { continue }
            let observer: AXObserver
            var added: Set<String>
            let isNew: Bool
            if let existing = observers[pid] {
                observer = existing.observer
                added = existing.added
                isNew = false
            } else {
                var created: AXObserver?
                guard AXObserverCreate(pid, callback, &created) == .success, let obs = created else { continue }
                observer = obs
                added = []
                isNew = true
            }
            let app = AXUIElementCreateApplication(pid)
            var sawTimeout = false
            var registeredAny = !isNew
            for name in Self.notifications where !added.contains(name) {
                let result = AXObserverAddNotification(observer, app, name as CFString, me)
                if result == .cannotComplete {
                    sawTimeout = true
                    break
                }
                if result == .success || result == .notificationAlreadyRegistered {
                    registeredAny = true
                }
                // Treat unsupported notifications as handled so we don't retry them forever.
                added.insert(name)
            }
            if isNew {
                guard registeredAny else { continue }
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            }
            observers[pid] = ObserverEntry(observer: observer, added: added, complete: !sawTimeout)
        }
    }

    func kick() {
        sleepTask?.cancel()
        sleepTask = nil
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(returning: true)
        } else {
            pending = true
        }
    }

    // Returns true at the next kick, false after `milliseconds` without one.
    func wait(_ milliseconds: Int) async -> Bool {
        if pending {
            pending = false
            return true
        }
        next += 1
        let id = next
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            waiter = (id, continuation)
            sleepTask?.cancel()
            sleepTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(milliseconds))
                guard !Task.isCancelled, let self, let waiter = self.waiter, waiter.id == id else { return }
                self.waiter = nil
                self.sleepTask = nil
                waiter.continuation.resume(returning: false)
            }
        }
    }
}
