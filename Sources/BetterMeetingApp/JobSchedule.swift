protocol ScheduledJob {
    var isBatchItem: Bool { get }
}

/// Which queued job runs next, which job a cancel reaches, and whether a job's end keeps the app open.
/// `ProcessingQueue` runs each job in its own task; `QueueModelCheckTests` explores every order of events on this type.
struct JobSchedule<Job: ScheduledJob> {
    enum Outcome: Hashable { case succeeded, failed, cancelled }

    struct BatchReport: Hashable {
        let completed: Int
        let total: Int
        let cancelled: Bool
    }

    struct Ending: Hashable {
        let outcome: Outcome
        /// Set when this job ends its batch.
        let batch: BatchReport?
        /// A failed or cancelled job drops a pending Wait and quit, even when a later job succeeds.
        var keepsAppOpen: Bool { outcome != .succeeded }
    }

    private(set) var pending: [Job] = []
    private(set) var current: Job?
    /// True only while `current` is the job the user cancelled.
    private(set) var cancelRequested = false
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
        precondition(current == nil && !cancelRequested)
        current = pending.isEmpty ? nil : pending.removeFirst()
        return current
    }

    mutating func requestCancel() {
        if current != nil { cancelRequested = true }
    }

    /// `processed` is the job's own result: a recording whose export the user cancelled still saved its transcript.
    mutating func finish(processed: Bool) -> Ending {
        guard let job = current else { preconditionFailure("No job is running") }
        defer {
            current = nil
            cancelRequested = false
        }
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
