@testable import BetterMeetingApp
import XCTest

final class QueueModelCheckTests: XCTestCase {
    private struct Job: ScheduledJob, Hashable {
        let id: Int
        let isBatchItem: Bool
    }

    private struct World: Hashable {
        var schedule = JobSchedule<Job>()
        var capturing = false
        var quitWhenFinished = false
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

        mutating func startIfIdle() {
            guard idle, let job = schedule.takeNext() else { return }
            started.append(job.id)
        }

        mutating func completeTermination(_ success: Bool) {
            guard quitWhenFinished else { return }
            quitWhenFinished = false
            if success { quit = true }
        }

        mutating func finishCurrent(processed done: Bool) {
            guard let job = schedule.current else { return }
            let cancelled = schedule.cancelRequested
            let ending = schedule.finish(processed: done)
            outcomes[job.id] = ending.outcome
            if done { processed.insert(job.id) }
            if let report = ending.batch { reports.append(report) }
            if quitRequested, !done || (job.isBatchItem && cancelled) { workLostSinceQuit = true }
            if ending.keepsAppOpen { completeTermination(false) }
            if let next = schedule.takeNext() {
                started.append(next.id)
            } else if !capturing {
                completeTermination(true)
            }
        }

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
            if quitsLeft > 0, !quitWhenFinished {
                add { world in
                    world.quitsLeft -= 1
                    if world.idle && !world.capturing {
                        world.quit = true
                        return
                    }
                    world.quitRequested = true
                    world.quitWhenFinished = true
                    if world.capturing { world.stopCapture() }
                }
            }
            return next
        }

        func violations() -> [String] {
            var found: [String] = []
            if idle, !schedule.pending.isEmpty { found.append("A job waits while no job runs") }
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
            let batch = enqueued.filter(\.isBatchItem)
            let runningBatch = schedule.current?.isBatchItem == true
            let finishedBatch = !batch.isEmpty && !runningBatch
            if reports.count != (finishedBatch ? 1 : 0) { found.append("Missing, early or duplicate batch report") }
            if schedule.batchTotal != (runningBatch ? batch.count : 0) { found.append("Incorrect batch total") }
            let startedItems = batch.count { started.contains($0.id) }
            if schedule.batchIndex != (runningBatch ? startedItems : 0) { found.append("Incorrect batch index") }
            for report in reports {
                if report.cancelled != batch.contains(where: { cancelledWhileRunning.contains($0.id) }) {
                    found.append("Incorrect batch cancellation status")
                }
                if report.total != batch.count { found.append("The batch report counts \(report.total) of \(batch.count) items") }
                if report.completed != batch.count(where: { processed.contains($0.id) }) {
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
