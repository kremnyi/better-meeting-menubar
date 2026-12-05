@testable import BetterMeetingApp
import XCTest

/// Explores every order of queue events up to a bound on the real `JobSchedule`, driven the way `ProcessingQueue`
/// and `AppModel.completeTermination` drive it, and checks the queue's promises in every reachable state.
/// `scripts/check-past-bugs.sh` reapplies past queue bugs and expects this test to fail on each.
final class QueueModelCheckTests: XCTestCase {
    private struct Job: ScheduledJob, Hashable {
        let id: Int
        let isBatchItem: Bool
    }

    private struct World: Hashable {
        var schedule = JobSchedule<Job>()
        var capturing = false
        /// `AppModel.quitWhenFinished`.
        var quitPending = false
        var quit = false

        var enqueued: [Job] = []
        var started: [Int] = []
        var processed: Set<Int> = []
        var outcomes: [Int: JobSchedule<Job>.Outcome] = [:]
        var cancelledWhileRunning: Set<Int> = []
        var reports: [JobSchedule<Job>.BatchReport] = []
        var quitRequested = false
        var workLostSinceQuit = false

        var recordingsLeft = 2
        var batchesLeft = 1
        var capturesLeft = 1
        var cancelsLeft = 2
        var quitsLeft = 1
        var nextID = 0

        var idle: Bool { schedule.current == nil }
        var dropped: [Job] {
            let seen = Set(started)
            let waiting = Set(schedule.pending.map(\.id))
            return enqueued.filter { !seen.contains($0.id) && !waiting.contains($0.id) }
        }

        mutating func newJob(batch: Bool) -> Job {
            defer { nextID += 1 }
            return Job(id: nextID, isBatchItem: batch)
        }

        /// `ProcessingQueue.startIfIdle`.
        mutating func startIfIdle() {
            guard idle, let job = schedule.takeNext() else { return }
            started.append(job.id)
        }

        mutating func completeTermination(_ success: Bool) {
            guard quitPending else { return }
            quitPending = false
            if success { quit = true }
        }

        /// The end of one turn of `ProcessingQueue.runQueue`.
        mutating func finishCurrent(processed done: Bool) {
            guard let job = schedule.current else { return }
            let cancelled = schedule.cancelRequested
            let ending = schedule.finish(processed: done)
            outcomes[job.id] = ending.outcome
            if done { processed.insert(job.id) }
            if let report = ending.batch { reports.append(report) }
            // The alert promises that a failure, a cancelled batch, or unsaved work keeps the app open.
            if quitRequested, !done || (job.isBatchItem && cancelled) { workLostSinceQuit = true }
            if ending.keepsAppOpen { completeTermination(false) }
            if let next = schedule.takeNext() {
                started.append(next.id)
            } else if !capturing {
                completeTermination(true)
            }
        }

        /// `RecordingSession` hands each stopped capture to the queue.
        mutating func stopCapture() {
            capturing = false
            let job = newJob(batch: false)
            enqueued.append(job)
            schedule.enqueue(job)
            startIfIdle()
        }

        func successors() -> [World] {
            var next: [World] = []
            func add(_ change: (inout World) -> Void) {
                var world = self
                change(&world)
                next.append(world)
            }
            if quit { return [] }
            if recordingsLeft > 0 {
                add { world in
                    world.recordingsLeft -= 1
                    let job = world.newJob(batch: false)
                    world.enqueued.append(job)
                    world.schedule.enqueue(job)
                    world.startIfIdle()
                }
            }
            // `AppModel.transcribeAllRecordings` needs an idle app with no capture.
            if batchesLeft > 0, idle, !capturing {
                for size in 1...3 {
                    add { world in
                        world.batchesLeft -= 1
                        let jobs = (0..<size).map { _ in world.newJob(batch: true) }
                        world.enqueued += jobs
                        world.schedule.startBatch(jobs)
                        world.startIfIdle()
                    }
                }
            }
            if capturesLeft > 0, !capturing {
                add { world in
                    world.capturesLeft -= 1
                    world.capturing = true
                }
            }
            if capturing { add { $0.stopCapture() } }
            if cancelsLeft > 0, let job = schedule.current, !schedule.cancelRequested {
                add { world in
                    world.cancelsLeft -= 1
                    world.schedule.requestCancel()
                    world.cancelledWhileRunning.insert(job.id)
                }
            }
            if !idle {
                add { $0.finishCurrent(processed: true) }
                add { $0.finishCurrent(processed: false) }
            }
            // `AppModel.terminationReply` with Finish and quit or Wait and quit.
            if quitsLeft > 0, !quitPending {
                add { world in
                    world.quitsLeft -= 1
                    if world.idle && !world.capturing {
                        world.quit = true
                        return
                    }
                    world.quitRequested = true
                    world.quitPending = true
                    if world.capturing { world.stopCapture() }
                }
            }
            return next
        }

        func violations() -> [String] {
            var found: [String] = []
            if idle, !schedule.pending.isEmpty { found.append("A job waits while no job runs") }
            if idle, schedule.cancelRequested { found.append("A cancel is left over with no job running") }
            for (id, outcome) in outcomes where outcome == .cancelled && !cancelledWhileRunning.contains(id) {
                found.append("Job \(id) ended cancelled, but the user cancelled a different job")
            }
            for job in dropped {
                guard job.isBatchItem else {
                    found.append("Recording \(job.id) was dropped from the queue")
                    continue
                }
                let stopped = enqueued.contains { earlier in
                    earlier.isBatchItem && earlier.id < job.id && outcomes[earlier.id].map { $0 != .succeeded } == true
                }
                if !stopped { found.append("Batch item \(job.id) was dropped though no earlier item failed or was cancelled") }
            }
            let order = enqueued.filter { job in !dropped.contains(job) }.map(\.id)
            if Array(order.prefix(started.count)) != started { found.append("Jobs started out of order: \(started)") }
            for report in reports {
                let items = enqueued.filter(\.isBatchItem)
                if report.total != items.count { found.append("The batch report counts \(report.total) of \(items.count) items") }
                if report.completed != items.count(where: { processed.contains($0.id) }) {
                    found.append("The batch report counts \(report.completed) finished items")
                }
            }
            let drained = idle && schedule.pending.isEmpty && !capturing
            if quit, quitRequested, !drained { found.append("The app quit with work still running or queued") }
            if quit, workLostSinceQuit { found.append("The app quit after a job failed or was cancelled") }
            if quitRequested, drained, !workLostSinceQuit, !quit {
                found.append("Wait and quit did not quit after every job finished")
            }
            return found
        }
    }

    func testEveryReachableQueueStateKeepsItsPromises() {
        var seen: Set<World> = [World()]
        var frontier = [World()]
        var failures: [String] = []
        while let world = frontier.popLast() {
            if let violation = world.violations().first {
                failures.append("\(violation). Started \(world.started), outcomes \(world.outcomes.sorted { $0.key < $1.key })")
                if failures.count >= 5 { break }
                continue
            }
            for next in world.successors() where seen.insert(next).inserted {
                frontier.append(next)
            }
        }
        XCTAssertEqual(failures, [])
        if failures.isEmpty { XCTAssertGreaterThan(seen.count, 10_000, "The bounds explore too few states to mean anything") }
    }
}
