#if DEBUG
import XCTest
@testable import RepsCounter

final class StandingCompletionRecoveryTests: XCTestCase {
    private struct Sequence {
        var session = PoseReplaySession(schemaVersion: 1, events: [], annotations: [])
        var time = 0.0
        let side: BodyLeg

        init(side: BodyLeg = .left) {
            self.side = side
            for angle in [175, 175, 175, 90, 90, 90, 90, 90, 90, 140, 161, 170] {
                append(Double(angle))
            }
        }

        mutating func append(_ angle: Double, knee: Float = 1, hip: Float = 1, ankleX: Double = 0.5,
                             opposite: Double? = nil, interval: Double = 0.1) {
            time += interval
            let sample = SquatPoseFixture.pose(leftAngle: angle, rightAngle: opposite)
            let replay = PoseReplayPose(from: sample)
            let points = replay.points.map { p in
                let joint = side == .left ? p.joint : mirrored(p.joint)
                let x = p.joint == .leftAnkle ? ankleX : p.horizontalPosition
                let confidence = p.joint == .leftKnee ? Double(knee) : (p.joint == .leftHip ? Double(hip) : p.confidence)
                return PoseReplayPoint(joint: joint, horizontalPosition: side == .left ? x : 1 - x,
                                       verticalPosition: p.verticalPosition, confidence: confidence)
            }
            session.events.append(.init(seconds: time, kind: .pose, pose: .init(aspectRatio: 1, rotationAngle: 0, points: points)))
        }

        func mirrored(_ joint: PoseReplayJoint) -> PoseReplayJoint {
            switch joint {
            case .leftHip: return .rightHip
            case .leftKnee: return .rightKnee
            case .leftAnkle: return .rightAnkle
            case .rightHip: return .leftHip
            case .rightKnee: return .leftKnee
            case .rightAnkle: return .leftAnkle
            }
        }

        mutating func finish() {
            for _ in 0..<8 { append(175) }
        }

        func counts() throws -> [Double] {
            try PoseReplayRunner.replayWithStandingCompletion(session)
        }
    }

    func testShortKneeLossRequiresThreeFreshStandingFramesOnEitherSide() throws {
        for side in [BodyLeg.left, .right] {
            var s = Sequence(side: side)
            s.append(174, knee: 0.49)
            s.append(175)
            s.append(175)
            XCTAssertEqual(try s.counts(), [])
            s.append(175)
            XCTAssertEqual(try s.counts(), [s.time])
            XCTAssertEqual(try PoseReplayRunner.replay(s.session).countedAtSeconds, [])
        }
    }

    func testLongLossOrLateReacquisitionExpires() throws {
        for missing in [1, 3] {
            var s = Sequence()
            for _ in 0..<missing { s.append(174, knee: 0.49) }
            s.append(175, interval: 0.18)
            s.finish()
            XCTAssertEqual(try s.counts(), [])
        }
    }

    func testIncompleteReturnAndRenewedDescentCancel() throws {
        for angle in [145.0, 85.0] {
            var s = Sequence()
            s.append(174, knee: 0.49)
            s.append(175)
            s.append(angle)
            s.finish()
            XCTAssertEqual(try s.counts(), [])
        }
    }

    func testStepAndMissingHipCancel() throws {
        for step in [false, true] {
            var s = Sequence()
            s.append(174, knee: 0.2, hip: step ? 1 : 0.4, ankleX: step ? 0.7 : 0.5)
            s.finish()
            XCTAssertEqual(try s.counts(), [])
        }
    }

    func testTurnDuringRevalidationCancels() throws {
        var s = Sequence()
        s.append(174, knee: 0.2)
        s.append(175)
        let last = try XCTUnwrap(s.session.events.popLast())
        let pose = try XCTUnwrap(last.pose)
        let turned = pose.points.map {
            PoseReplayPoint(joint: $0.joint, horizontalPosition: $0.horizontalPosition + ($0.joint == .leftHip ? 0.15 : 0),
                            verticalPosition: $0.verticalPosition, confidence: $0.confidence)
        }
        s.session.events.append(.init(seconds: last.seconds, kind: .pose, pose: .init(aspectRatio: 1, rotationAngle: 0, points: turned)))
        s.finish()
        XCTAssertEqual(try s.counts(), [])
    }

    func testReversedHipOrderCancelsWithStationaryVisibleFoot() throws {
        var s = Sequence()
        s.append(174, knee: 0.3)
        let turn = s.time
        s.finish()
        s.session.events = try s.session.events.map { event in
            let pose = try XCTUnwrap(event.pose)
            let farHip = PoseReplayPoint(joint: .rightHip, horizontalPosition: event.seconds < turn ? 0.58 : 0.48,
                                         verticalPosition: 0.7, confidence: 1)
            let rotated = PoseReplayPose(aspectRatio: 1, rotationAngle: 0, points: pose.points + [farHip])
            return PoseReplayEvent(seconds: event.seconds, kind: .pose, pose: rotated)
        }
        XCTAssertEqual(try s.counts(), [])
    }

    func testFreshSeriesHasOwnDeadlineDuringContinuousDelivery() throws {
        var s = Sequence()
        s.append(174, knee: 0.3)
        s.append(175)
        s.append(175, interval: 0.13)
        s.append(175, interval: 0.13)
        s.finish()
        XCTAssertEqual(try s.counts(), [])
    }

    func testPartialDepthDoesNotArmRecovery() throws {
        var s = Sequence()
        s.session.events.removeAll()
        s.time = 0
        for angle in [175, 175, 175, 130, 130, 130, 130, 145, 161, 170] {
            s.append(Double(angle))
        }
        s.append(174, knee: 0.3)
        s.finish()
        XCTAssertEqual(try s.counts(), [])
    }

    func testContradictoryLegCancels() throws {
        var s = Sequence()
        s.append(174, knee: 0.4)
        s.append(175, opposite: 120)
        s.finish()
        XCTAssertEqual(try s.counts(), [])
    }

    func testResetCancelsHeldDepth() throws {
        var s = Sequence()
        s.append(174, knee: 0.4)
        s.session.events.append(.init(seconds: s.time, kind: .reset, pose: nil))
        s.finish()
        XCTAssertEqual(try s.counts(), [])
    }

    func testIrregularSamplesCausalityAndNoDuplicateAtNextCycle() throws {
        var s = Sequence()
        s.append(174, knee: 0.2, interval: 0.065)
        for interval in [0.112, 0.071, 0.113] { s.append(176, interval: interval) }
        let first = try s.counts()
        XCTAssertEqual(first, [s.time])
        s.finish()
        for _ in 0..<10 { s.append(85) }
        s.finish()
        let baseline = try PoseReplayRunner.replay(s.session).countedAtSeconds
        XCTAssertEqual(baseline.count, 1)
        XCTAssertEqual(try s.counts(), first + baseline)
    }

    func testDuplicateFrameWithDifferentDeliveryTimeCannotComplete() throws {
        var s = Sequence()
        s.append(174, knee: 0.3)
        s.append(175)
        let index = s.session.events.count - 1
        s.session.events[index].pipelineFrameID = 101
        s.append(175)
        s.session.events[index + 1].pipelineFrameID = 101
        s.finish()
        XCTAssertEqual(try s.counts(), [])
    }

    func testLossBeforeReturnCannotBorrowTheNextStandingSequence() throws {
        var s = Sequence()
        s.session.events.removeLast(3)
        s.time = try XCTUnwrap(s.session.events.last).seconds
        XCTAssertEqual(try PoseReplayRunner.replay(s.session).depthSamples.last?.phase, .lowered)
        s.append(90, knee: 0.2)
        s.finish()
        XCTAssertEqual(try s.counts(), [])
    }

    func testLostSupportDuringOcclusionCancelsEvenWhenKneeReturns() throws {
        var s = Sequence()
        s.append(174, knee: 0.3)
        s.time += 0.04
        s.session.events.append(.init(seconds: s.time, kind: .pose, pose: nil))
        s.finish()
        XCTAssertEqual(try s.counts(), [])
    }

    func testAnotherLossDuringFreshSequenceCancels() throws {
        var s = Sequence()
        s.append(174, knee: 0.2)
        s.append(175)
        s.append(174, knee: 0.2)
        s.finish()
        XCTAssertEqual(try s.counts(), [])
    }
}
#endif
