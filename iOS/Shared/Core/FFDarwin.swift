import Foundation
import Synchronization

/// Darwin notifications (CFNotificationCenterGetDarwinNotifyCenter): cross-process, no payload.
///
///     FFDarwin.post(FFConstants.Note.resultReady)
///     let obs = FFDarwin.observe(FFConstants.Note.resultReady) { /* main actor */ }
///     obs.cancel()   // or let it deinit
public enum FFDarwin {
    public static func post(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
    }

    /// Observes `name`; `handler` runs on the main actor. Keep the returned token alive.
    public static func observe(_ name: String, handler: @escaping @MainActor @Sendable () -> Void) -> FFDarwinObservation {
        let token = FFDarwinObservation(name: name)
        let needsRegister = registry.withLock { state -> Bool in
            let isNew = state[name] == nil
            state[name, default: [:]][token.id] = handler
            return isNew
        }
        if needsRegister {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), nil, darwinCallback, name as CFString, nil,
                .deliverImmediately)
        }
        return token
    }

    fileprivate static let registry = Mutex<[String: [UUID: @MainActor @Sendable () -> Void]]>([:])

    fileprivate static func remove(_ token: FFDarwinObservation) {
        // Take the handler out under the lock and let it deallocate after unlocking: releasing it can free a
        // closure that owns another FFDarwinObservation, whose deinit calls remove() again (re-entering the lock
        // crashed the app: "Trying to recursively lock an os_unfair_lock").
        let removed = registry.withLock { state -> (@MainActor @Sendable () -> Void)? in
            let handler = state[token.name]?.removeValue(forKey: token.id)
            return handler
        }
        withExtendedLifetime(removed) {}
        // The CF observer stays registered for the process lifetime; with no handlers it is a no-op.
    }

    fileprivate static func dispatch(_ name: String) {
        let handlers = registry.withLock { state in Array((state[name] ?? [:]).values) }
        guard !handlers.isEmpty else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                for handler in handlers { handler() }
            }
        }
    }
}

private func darwinCallback(
    _ center: CFNotificationCenter?, _ observer: UnsafeMutableRawPointer?, _ name: CFNotificationName?,
    _ object: UnsafeRawPointer?, _ userInfo: CFDictionary?
) {
    guard let name = name?.rawValue as String? else { return }
    FFDarwin.dispatch(name)
}

/// Token for an FFDarwin observation. Cancels on deinit.
public final class FFDarwinObservation: Sendable {
    public let name: String
    public let id = UUID()

    init(name: String) { self.name = name }

    public func cancel() { FFDarwin.remove(self) }

    deinit { FFDarwin.remove(self) }
}
