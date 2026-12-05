protocol ScheduledJob {
    var isBatchItem: Bool { get }
}

struct JobSchedule<Job: ScheduledJob> {
    enum Outcome: Hashable { case succeeded, failed, cancelled }

    struct BatchReport: Hashable {
        let completed: Int
        let total: Int
        let cancelled: Bool
    }

    struct Ending: Hashable {
        let outcome: Outcome
        let batch: BatchReport?
        var keepsAppOpen: Bool { outcome != .succeeded }
    }

    fileprivate struct Running {
        let job: Job
        var cancelRequested = false
    }

    private(set) var pending: [Job] = []
    private var running: Running?
    var current: Job? { running?.job }
    var cancelRequested: Bool { running?.cancelRequested == true }
    private(set) var batchTotal = 0
    private var batchCompleted = 0

    var batchIndex: Int { batchTotal == 0 ? 0 : batchTotal - pending.count(where: \.isBatchItem) }

    mutating func enqueue(_ job: Job) {
        pending.append(job)
    }

    mutating func startBatch(_ jobs: [Job]) {
        precondition(batchTotal == 0 && jobs.allSatisfy(\.isBatchItem))
        batchTotal = jobs.count
        batchCompleted = 0
        pending.insert(contentsOf: jobs, at: 0)
    }

    mutating func takeNext() -> Job? {
        precondition(running == nil)
        running = pending.isEmpty ? nil : Running(job: pending.removeFirst())
        return current
    }

    mutating func requestCancel() {
        running?.cancelRequested = true
    }

    mutating func finish(processed: Bool) -> Ending {
        guard let job = current else { preconditionFailure("No job is running") }
        let cancelRequested = cancelRequested
        running = nil
        guard job.isBatchItem else {
            return Ending(outcome: processed ? .succeeded : cancelRequested ? .cancelled : .failed, batch: nil)
        }
        if processed { batchCompleted += 1 }
        let outcome: Outcome = cancelRequested ? .cancelled : processed ? .succeeded : .failed
        guard outcome != .succeeded || !pending.contains(where: \.isBatchItem) else {
            return Ending(outcome: outcome, batch: nil)
        }
        pending.removeAll(where: \.isBatchItem)
        let report = BatchReport(completed: batchCompleted, total: batchTotal, cancelled: outcome == .cancelled)
        batchTotal = 0
        batchCompleted = 0
        return Ending(outcome: outcome, batch: report)
    }
}

extension JobSchedule: Equatable where Job: Equatable {}
extension JobSchedule: Hashable where Job: Hashable {}
extension JobSchedule.Running: Equatable where Job: Equatable {}
extension JobSchedule.Running: Hashable where Job: Hashable {}
