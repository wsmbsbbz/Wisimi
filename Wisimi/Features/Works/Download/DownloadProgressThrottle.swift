import Foundation
import os

nonisolated struct DownloadProgressThrottle: Sendable {
    private let lastUpdate = OSAllocatedUnfairLock(initialState: [UUID: TimeInterval]())

    func accept(_ id: UUID, completed: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lastUpdate.withLock { updates in
            if !completed, let last = updates[id], now - last < 0.25 { return false }
            updates[id] = now
            return true
        }
    }

    func reset(_ id: UUID) {
        lastUpdate.withLock { $0[id] = nil }
    }
}
