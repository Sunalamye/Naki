import Foundation

/// A server offer can arrive while the previous play is still animating.
/// The client has no authoritative "animation complete" event. Reserve time
/// from receipt, then leave a visible decision window after inference.
nonisolated struct AutoPlayWaitPolicy: Equatable, Sendable {
    var animationAllowance: TimeInterval = 1.0
    var cancellationWindow: TimeInterval = 1.5

    func duration(for snapshot: LiqiOperationSnapshot, now: Date,
                  requested: TimeInterval, manual: Bool) -> TimeInterval {
        let elapsed = max(0, now.timeIntervalSince(snapshot.capturedAt))
        let total = (Double(snapshot.timeFixed) + Double(snapshot.timeAdd)) / 1000
        let budget = total == 0 ? ActionDelayModel.maximum
            : max(0, min(ActionDelayModel.maximum, total - elapsed - ActionDelayModel.deadlineMargin))
        let delay = requested.isFinite ? max(0, requested) : 0
        let interval = manual ? delay
            : max(0, animationAllowance - elapsed) + max(cancellationWindow, delay)
        return min(budget, interval)
    }
}

/// The engine owns the one sleep. SwiftUI only samples this monotonic deadline.
nonisolated struct AutoPlayCountdown: Equatable, Identifiable, Sendable {
    let id: UUID
    let sequence: UInt64
    let action: Recommendation.ActionType
    let tile: String
    let duration: TimeInterval
    let start: ContinuousClock.Instant

    var deadline: ContinuousClock.Instant { start.advanced(by: .seconds(duration)) }

    func remaining(at now: ContinuousClock.Instant) -> TimeInterval {
        let delta = now.duration(to: deadline).components
        return min(duration, max(0, Double(delta.seconds) + Double(delta.attoseconds) / 1e18))
    }

    func progress(at now: ContinuousClock.Instant) -> Double {
        duration > 0 ? remaining(at: now) / duration : 0
    }
}
