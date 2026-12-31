import Foundation

internal protocol ApplicationLifecycleObserver: AnyObject {
    func applicationDidEnterForeground(_ transition: ForegroundTransition)
    func applicationDidEnterBackground(timestamp: Int64)
}

internal struct ForegroundTransition {
    let timestamp: Int64
    let fromBackground: Bool
    /// Inferred from activation because no foreground notification was observed.
    let viaActivation: Bool
}

/// Owns platform lifecycle notifications and delivers them without retaining consumers.
/// Observer delivery order is unspecified; consumers own any sequencing they require.
internal class ApplicationLifecycle: NSObject {
    private let lock = NSLock()
    private var isObserving = false
    private var isInForeground: Bool? // nil until activation or a foreground/background transition.
    private let observers = NSHashTable<AnyObject>(options: [.weakMemory, .objectPointerPersonality])

    @discardableResult
    func addObserver(_ observer: any ApplicationLifecycleObserver) -> Bool? {
        lock.withLock {
            observers.add(observer)
            return isInForeground
        }
    }

    /// Called once consumers are registered, before the remaining SDK plugins are set up.
    @discardableResult
    func start() -> Bool {
        let shouldStart = lock.withLock {
            defer { isObserving = true }
            return !isObserving
        }
        if shouldStart { startObserving() }
        return shouldStart
    }

    /// Registers platform notifications once.
    func startObserving() {}

    /// Reports the foreground if the app is active and that was not observed. Call on main, where the platform posts,
    /// so that it is in order with the notifications.
    func reportCurrentState() {}

    func enterForeground(fromBackground: Bool = false) {
        let transition = ForegroundTransition(timestamp: now, fromBackground: fromBackground, viaActivation: false)
        notify(inForeground: true) { $0.applicationDidEnterForeground(transition) }
    }

    /// An active app is in the foreground. Reports it only if that is not known yet.
    func becomeActive() {
        let transition = ForegroundTransition(timestamp: now, fromBackground: false, viaActivation: true)
        notify(inForeground: true, onlyIfChanged: true) { $0.applicationDidEnterForeground(transition) }
    }

    func enterBackground() {
        let timestamp = now
        notify(inForeground: false) { $0.applicationDidEnterBackground(timestamp: timestamp) }
    }

    private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private func notify(inForeground: Bool, onlyIfChanged: Bool = false, _ callback: (any ApplicationLifecycleObserver) -> Void) {
        let currentObservers: [any ApplicationLifecycleObserver] = lock.withLock {
            if onlyIfChanged, isInForeground == inForeground { return [] }
            isInForeground = inForeground
            return observers.allObjects.compactMap { $0 as? any ApplicationLifecycleObserver }
        }
        // Observers choose their execution queue; never invoke them while holding the lock.
        currentObservers.forEach(callback)
    }
}
