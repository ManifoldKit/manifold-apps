import XCTest

/// This queue has no persistence dependency; disk-backed UI cases cover the
/// app's real discovery, store and selection-restoration wiring separately.
final class SessionStateQueueTests: XCTestCase {
    @MainActor
    func testSuspendedSaveFinishesBeforeQueuedSwitches() async {
        for _ in 0..<16 {
            let queue = SessionStateQueue()
            let started = QueueTestGate()
            let release = QueueTestGate()
            let probe = QueueTestProbe()
            let save = queue.enqueue {
                probe.events.append("save started")
                started.open()
                await release.wait()
                probe.events.append("save finished")
            }
            await started.wait()
            let firstSwitch = queue.enqueue { probe.events.append("first switch") }
            let secondSwitch = queue.enqueue { probe.events.append("second switch") }
            // Let ready MainActor tasks run while the save is suspended. The
            // assertion checks event ordering, never an elapsed-time ceiling.
            for _ in 0..<8 { await Task.yield() }
            release.open()
            await save.value
            await firstSwitch.value
            await secondSwitch.value
            XCTAssertEqual(probe.events, ["save started", "save finished", "first switch", "second switch"])
        }
    }
}

@MainActor
private final class QueueTestProbe {
    var events: [String] = []
}

@MainActor
private final class QueueTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
