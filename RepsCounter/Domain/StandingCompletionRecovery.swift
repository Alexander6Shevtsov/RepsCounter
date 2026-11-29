#if DEBUG
import Foundation

final class StandingCompletionRecovery {
    private struct Stance {
        let side: BodyLeg
        let hip: CGPoint
        let ankle: CGPoint
        let oppositeHip: CGPoint?
        let oppositeAnkle: CGPoint?
        let aspect: Double
        let rotation: Double

        static func point(_ pose: PoseReplayPose, _ joint: PoseReplayJoint) -> CGPoint? {
            guard let p = pose.points.first(where: { $0.joint == joint }),
                  (0.5...1).contains(p.confidence) else { return nil }
            return CGPoint(x: p.horizontalPosition * pose.aspectRatio, y: p.verticalPosition)
        }

        init?(_ pose: PoseReplayPose, side: BodyLeg) {
            let left = side == .left
            guard let hip = Self.point(pose, left ? .leftHip : .rightHip),
                  let ankle = Self.point(pose, left ? .leftAnkle : .rightAnkle),
                  hip.y > ankle.y else { return nil }
            self.side = side
            self.hip = hip
            self.ankle = ankle
            oppositeHip = Self.point(pose, left ? .rightHip : .leftHip)
            oppositeAnkle = Self.point(pose, left ? .rightAnkle : .leftAnkle)
            aspect = pose.aspectRatio
            rotation = pose.rotationAngle
        }

        func supportsReturn(to current: Stance) -> Bool {
            let height = hip.y - ankle.y
            let tolerance = PoseReplayOcclusionRecovery.supportTolerance * height
            guard aspect == current.aspect, rotation == current.rotation,
                  current.hip.y - current.ankle.y >= PoseReplayOcclusionRecovery.standingHeight * height,
                  abs(current.hip.x - hip.x) <= tolerance,
                  hypot(current.ankle.x - ankle.x, current.ankle.y - ankle.y) <= tolerance else { return false }
            if let a = oppositeAnkle, let b = current.oppositeAnkle,
               hypot(b.x - a.x, b.y - a.y) > tolerance { return false }
            if let a = oppositeHip, let b = current.oppositeHip {
                let span = hip.x - a.x
                let currentSpan = current.hip.x - b.x
                if span * currentSpan < 0 || abs(span - currentSpan) > tolerance { return false }
            }
            return true
        }
    }

    private struct ReturnSample {
        let time: TimeInterval
        let angle: Double
        let ema: Double
        let side: BodyLeg
        let support: Stance
        let rising: Bool
    }

    private struct Pending {
        let sample: ReturnSample
        let analyzer: PoseAnalyzer
        var counter: SquatCounter
        var regainedAt: TimeInterval?

        init(_ sample: ReturnSample, counter: SquatCounter) {
            self.sample = sample
            analyzer = PoseAnalyzer(replayLeg: sample.side, smoothedAngle: sample.ema)
            self.counter = counter
            self.counter.restoreMovement(phase: .lowered, pendingFrames: 0)
        }
    }

    private var stance: Stance?
    private var ascentFloor: CGFloat?
    private var previous: ReturnSample?
    private var pending: Pending?
    private var lastTime: TimeInterval?
    private var lastFrameID: UInt64?

    func reset() {
        stance = nil
        ascentFloor = nil
        previous = nil
        pending = nil
        lastTime = nil
        lastFrameID = nil
    }

    func observe(_ event: PoseReplayEvent, analysis: PoseAnalysis, counter: SquatCounter, previousPhase: SquatPhase) -> Bool {
        let time = event.seconds
        defer {
            lastTime = time
            lastFrameID = event.pipelineFrameID
        }
        if let id = event.pipelineFrameID, let lastFrameID, id <= lastFrameID {
            reset()
            return false
        }
        if let lastTime, time <= lastTime || time - lastTime > PoseReplayGraceAnalyzer.maximumTransientLoss {
            reset()
        }
        guard let pose = event.pose else {
            reset()
            return false
        }

        if pending == nil, previousPhase == .lowered, analysis.selectedLeg == nil,
           let previous, previous.rising, stance?.side == previous.side {
            pending = Pending(previous, counter: counter)
        }
        if var waiting = pending, let stance {
            previous = nil
            let side = waiting.sample.side
            let measurement = side == .left ? analysis.leftMeasurement : analysis.rightMeasurement
            let opposite = side == .left ? analysis.rightMeasurement : analysis.leftMeasurement
            guard measurement.issue != .invalidGeometry, let current = Stance(pose, side: side), let ascentFloor,
                  stance.supportsReturn(to: current), waiting.sample.support.supportsReturn(to: current),
                  current.hip.y - current.ankle.y > ascentFloor,
                  !opposite.isReliable || (opposite.angle ?? 0) >= counter.standingThreshold,
                  time - (waiting.regainedAt ?? waiting.sample.time) <= PoseReplayGraceAnalyzer.maximumTransientLoss
            else {
                reset()
                return false
            }

            guard let selected = analysis.selectedLeg else {
                if waiting.regainedAt != nil { reset() }
                return false
            }
            guard selected == side, let angle = analysis.measuredAngle, angle >= counter.standingThreshold else {
                reset()
                return false
            }
            if waiting.regainedAt == nil { waiting.regainedAt = time }
            let fresh = waiting.analyzer.analyze(pose.restore())
            let complete = waiting.counter.process(measuredAngle: fresh.measuredAngle,
                                                  smoothedAngle: fresh.smoothedAngle,
                                                  hipKneeHeightRatio: fresh.hipKneeHeightRatio)
            if complete {
                reset()
                self.stance = current
                return counter.phase == .standing
            }
            pending = waiting
            return false
        }

        guard let side = analysis.selectedLeg, let angle = analysis.measuredAngle,
              let ema = analysis.smoothedAngle, let current = Stance(pose, side: side) else {
            reset()
            return false
        }
        if analysis.requiresMovementReset || stance?.side != side { reset() }
        if counter.phase == .standing, angle >= counter.standingThreshold, ema >= counter.standingThreshold {
            stance = current
        }

        if counter.phase != .lowered {
            ascentFloor = nil
        } else if angle < counter.standingThreshold {
            ascentFloor = current.hip.y - current.ankle.y
        }
        let opposite = side == .left ? analysis.rightMeasurement : analysis.leftMeasurement
        let confirmingReturn = counter.decision == .confirmingReturn || counter.decision == .awaitingReturnSmoothing
        let advancing = previous.map { earlier in
            earlier.side == side && angle > earlier.angle && ema > earlier.ema && current.hip.y >= earlier.support.hip.y
        } ?? false
        let rising = confirmingReturn && advancing && stance?.supportsReturn(to: current) == true
            && (!opposite.isReliable || (opposite.angle ?? 0) >= counter.standingThreshold)

        previous = ReturnSample(time: time, angle: angle, ema: ema, side: side, support: current, rising: rising)
        return false
    }
}
#endif
