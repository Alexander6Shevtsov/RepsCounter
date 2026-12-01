#if DEBUG
import Foundation

final class ShortPoseDropoutRecovery {
    enum Decision: String {
        case holdingBeforeDepth, holdingAfterDepth, resumed, confirmedDepth, validatingStanding, cancelled, counted
    }

    private struct Geometry {
        let aspect: Double
        let rotation: Double
        let hip: CGPoint?
        let knee: CGPoint?
        let ankle: CGPoint?
        let farHip: CGPoint?
        let farAnkle: CGPoint?

        init(_ pose: PoseReplayPose, side: BodyLeg) {
            aspect = pose.aspectRatio
            rotation = pose.rotationAngle
            func point(_ joint: PoseReplayJoint) -> CGPoint? {
                guard let p = pose.points.first(where: { $0.joint == joint }), (0.5...1).contains(p.confidence) else { return nil }
                return CGPoint(x: p.horizontalPosition * pose.aspectRatio, y: p.verticalPosition)
            }
            let left = side == .left
            hip = point(left ? .leftHip : .rightHip)
            knee = point(left ? .leftKnee : .rightKnee)
            ankle = point(left ? .leftAnkle : .rightAnkle)
            farHip = point(left ? .rightHip : .leftHip)
            farAnkle = point(left ? .rightAnkle : .leftAnkle)
        }

        var length: Double? {
            guard let hip, let knee, let ankle else { return nil }
            let length = hypot(hip.x - knee.x, hip.y - knee.y) + hypot(knee.x - ankle.x, knee.y - ankle.y)
            return length > 0 && length.isFinite ? length : nil
        }

        func contradictsDepth(maximumRatio: Double?) -> Bool {
            guard let hip, let knee, let maximumRatio else { return false }
            let thigh = hypot(hip.x - knee.x, hip.y - knee.y)
            return thigh == 0 || (hip.y - knee.y) / thigh > maximumRatio
        }

        func continuous(with next: Geometry, tolerance: Double, acrossLoss: Bool) -> Bool {
            guard aspect == next.aspect, rotation == next.rotation else { return false }
            let pairs = [(hip, next.hip), (knee, next.knee), (ankle, next.ankle)]
            var shared = 0
            for (prior, current) in pairs {
                guard let prior, let current else { continue }
                shared += 1
                if hypot(current.x - prior.x, current.y - prior.y) > tolerance { return false }
            }
            guard shared >= 2 else { return false }
            if let hip, let farHip, let nextHip = next.hip, let nextFarHip = next.farHip,
               (hip.x - farHip.x) * (nextHip.x - nextFarHip.x) < 0 { return false }
            if acrossLoss, let farAnkle, let other = next.farAnkle,
               hypot(farAnkle.x - other.x, farAnkle.y - other.y) > tolerance { return false }
            return true
        }
    }

    private struct Sample {
        let time: TimeInterval
        let side: BodyLeg
        let ema: Double
        let geometry: Geometry
        let counter: SquatCounter
    }

    private struct Candidate {
        let sample: Sample
        let tolerance: Double
        let analyzer: PoseAnalyzer
        var counter: SquatCounter
        var previous: Geometry
        var resumed = false
        var startedReturn = false
        static let referenceCadenceHz = 10.0
        var standingSince: TimeInterval?
        var uprightFrames = 0

        init?(_ sample: Sample) {
            guard let length = sample.geometry.length else { return nil }
            self.sample = sample
            tolerance = length * PoseReplayOcclusionRecovery.supportTolerance
            analyzer = PoseAnalyzer(replayLeg: sample.side, smoothedAngle: sample.ema)
            counter = sample.counter
            previous = sample.geometry
        }

        mutating func advance(_ event: PoseReplayEvent, pose: PoseReplayPose, analysis: PoseAnalysis,
                              baseline: SquatCounter) -> Decision? {
            let geometry = Geometry(pose, side: sample.side)
            let age = event.seconds - sample.time
            guard previous.continuous(with: geometry, tolerance: tolerance, acrossLoss: !resumed),
                  age <= PoseReplayOcclusionRecovery.maxCycle else { return .cancelled }
            if !resumed {
                guard age <= PoseReplayGraceAnalyzer.maximumTransientLoss else { return .cancelled }
                if analysis.selectedLeg == nil {
                    let measurement = sample.side == .left ? analysis.leftMeasurement : analysis.rightMeasurement
                    guard measurement.issue == .lowConfidence || measurement.issue == .missingJoint,
                          !geometry.contradictsDepth(maximumRatio: counter.maximumHipKneeHeightRatio)
                    else { return .cancelled }
                    return sample.counter.phase == .lowered ? .holdingAfterDepth : .holdingBeforeDepth
                }
                guard let angle = analysis.measuredAngle, angle <= counter.loweredThreshold,
                      let ratio = analysis.hipKneeHeightRatio, let maximum = counter.maximumHipKneeHeightRatio,
                      ratio <= maximum else { return .cancelled }
            }
            guard analysis.selectedLeg == sample.side, let raw = analysis.measuredAngle else { return .cancelled }
            let opposite = sample.side == .left ? analysis.rightMeasurement : analysis.leftMeasurement
            if opposite.isReliable, let other = opposite.angle,
               (raw <= counter.loweredThreshold && other >= counter.standingThreshold ||
                raw >= counter.standingThreshold && other <= counter.loweredThreshold) { return .cancelled }
            if startedReturn && raw < counter.standingThreshold { return .cancelled }
            let fresh = analyzer.analyze(pose.restore())
            let counted = counter.process(measuredAngle: fresh.measuredAngle, smoothedAngle: fresh.smoothedAngle,
                                          hipKneeHeightRatio: fresh.hipKneeHeightRatio)
            let first = !resumed
            resumed = true
            previous = geometry
            if counted && baseline.decision == .standingConfirmed { standingSince = event.seconds }
            if let standingSince {
                return confirmStanding(since: standingSince, at: event.seconds, fresh: fresh, opposite: opposite,
                                       baseline: baseline, first: counted)
            }
            if counted || baseline.phase == .standing { return .cancelled }
            if counter.phase == .lowered && raw >= counter.standingThreshold { startedReturn = true }
            if first { return .resumed }
            return counter.decision == .loweredConfirmed ? .confirmedDepth : nil
        }

        private mutating func confirmStanding(since start: TimeInterval, at time: TimeInterval, fresh: PoseAnalysis,
                                              opposite: LegMeasurement, baseline: SquatCounter, first: Bool) -> Decision? {
            guard baseline.phase == .standing, let raw = fresh.measuredAngle, raw >= counter.standingThreshold,
                  let ema = fresh.smoothedAngle, ema >= counter.standingThreshold,
                  !opposite.isReliable || (opposite.angle ?? 0) >= counter.standingThreshold else { return .cancelled }
            uprightFrames += 1
            let standingInterval = Double(counter.requiredStableFrames - 1) / Self.referenceCadenceHz
            if uprightFrames >= counter.requiredStableFrames && time - start >= standingInterval { return .counted }
            return first ? .validatingStanding : nil
        }
    }

    private let onDecision: ((PoseReplayEvent, Decision) -> Void)?
    private var previous: Sample?
    private var candidate: Candidate?
    private var lastTime: TimeInterval?
    private var lastID: UInt64?
    private var startedReturn = false

    init(onDecision: ((PoseReplayEvent, Decision) -> Void)? = nil) {
        self.onDecision = onDecision
    }

    func reset() {
        previous = nil
        candidate = nil
        lastTime = nil
        lastID = nil
        startedReturn = false
    }

    func observe(_ event: PoseReplayEvent, analysis: PoseAnalysis, counter: SquatCounter, controlCounted: Bool) -> Bool {
        defer {
            lastTime = event.seconds
            lastID = event.pipelineFrameID
        }
        let validTime = lastTime.map { event.seconds > $0 && event.seconds - $0 <= PoseReplayGraceAnalyzer.maximumTransientLoss } ?? true
        let validID = lastID.flatMap { prior in event.pipelineFrameID.map { $0 > prior } } ?? true
        guard let pose = event.pose, validTime, validID, !controlCounted else {
            if candidate != nil { onDecision?(event, .cancelled) }
            reset()
            return false
        }

        if analysis.selectedLeg == nil, candidate == nil, let previous { candidate = Candidate(previous) }
        previous = nil
        if var active = candidate {
            let decision = active.advance(event, pose: pose, analysis: analysis, baseline: counter)
            candidate = decision == .cancelled || decision == .counted ? nil : active
            if let decision { onDecision?(event, decision) }
            return decision == .counted
        }

        if counter.phase != .lowered || counter.decision == .loweredConfirmed { startedReturn = false }
        if counter.phase == .lowered, counter.pendingReplayFrames > 0 { startedReturn = true }
        guard !startedReturn, counter.phase == .lowered || (counter.phase == .standing && counter.pendingReplayFrames > 0),
              let side = analysis.selectedLeg, let ema = analysis.smoothedAngle, let raw = analysis.measuredAngle,
              raw <= counter.loweredThreshold, let ratio = analysis.hipKneeHeightRatio,
              let maximum = counter.maximumHipKneeHeightRatio, ratio <= maximum else { return false }
        previous = Sample(time: event.seconds, side: side, ema: ema, geometry: Geometry(pose, side: side), counter: counter)
        return false
    }
}
#endif
