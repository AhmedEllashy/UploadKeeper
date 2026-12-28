import Foundation
import os
#if os(iOS)
import UIKit
#endif

/// Knows whether the app is open, and holds off suspension while uploads move to the background.
final class AppActivity: Sendable {
    private struct State {
        var isOpen = false
        var onBackground: (@Sendable () async -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var isOpen: Bool { state.withLock { $0.isOpen } }

    func onBackground(_ work: @escaping @Sendable () async -> Void) {
        state.withLock { $0.onBackground = work }
    }

    func observe() {
        #if os(iOS)
        let center = NotificationCenter.default
        // The queue normally lives as long as the app, so these are never removed.
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            _ = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.opened() }
        }
        _ = center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) {
            [weak self] _ in self?.closed()
        }
        #endif
    }

    func opened() { state.withLock { $0.isOpen = true } }

    func closed() {
        let work = state.withLock { state in
            state.isOpen = false
            return state.onBackground
        }
        guard let work else { return }
        #if os(iOS)
        // Unlike UIApplication's background tasks, this also works in app extensions.
        let finished = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Moving uploads to the background") { expired in
            if expired {
                finished.signal()
            } else {
                Task { await work(); finished.signal() }
                finished.wait()
            }
        }
        #else
        Task { await work() }
        #endif
    }
}
