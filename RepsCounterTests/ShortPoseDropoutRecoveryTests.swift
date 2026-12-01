#if DEBUG
import XCTest
@testable import RepsCounter

final class ShortPoseDropoutRecoveryTests: XCTestCase {
    private struct Sequence {
        var session = PoseReplaySession(schemaVersion: 1, events: [], annotations: [])
        var interval = 0.1
        var time = 0.0
        var mirrored = false
        var translation = 0.0

        mutating func append(_ angle: Double, weak: PoseReplayJoint? = nil, opposite: Double? = nil,
                             rotation: Double = 0, dt: Double? = nil) {
            time += dt ?? interval
            let pose = SquatPoseFixture.pose(leftAngle: angle, rightAngle: opposite)
            let mirroredJoints: [PoseReplayJoint: PoseReplayJoint] = [
                .leftHip: .rightHip, .leftKnee: .rightKnee, .leftAnkle: .rightAnkle,
                .rightHip: .leftHip, .rightKnee: .leftKnee, .rightAnkle: .leftAnkle
            ]
            let points = PoseReplayPose(from: pose).points.map { point in
                return PoseReplayPoint(joint: mirrored ? mirroredJoints[point.joint] ?? point.joint : point.joint,
                                       horizontalPosition: (mirrored ? 1 - point.horizontalPosition : point.horizontalPosition) + translation,
                                       verticalPosition: point.verticalPosition, confidence: point.joint == weak ? 0.4 : 1)
            }
            session.events.append(.init(seconds: time, kind: .pose, pose: .init(aspectRatio: 1, rotationAngle: rotation, points: points)))
        }

        mutating func start(deepFrames: Int = 1) {
            for a in [175, 175, 175, 157, 140, 124, 110] { append(Double(a)) }
            for _ in 0..<deepFrames { append(85) }
        }

        mutating func rise() {
            for a in [88, 105, 121, 137, 151, 165, 175, 175, 175, 175, 175] { append(Double(a)) }
            for _ in 0..<8 { append(175) }
        }

        func run() throws -> (counts: [Double], decisions: [ShortPoseDropoutRecovery.Decision]) {
            var decisions: [ShortPoseDropoutRecovery.Decision] = []
            let counts = try PoseReplayRunner.replayWithShortPoseDropout(session) { _, decision in decisions.append(decision) }
            return (counts, decisions)
        }
    }

    func testLossBeforeDepthPreservesOnlyRealConfirmations() throws {
        var s = Sequence()
        s.start()
        s.append(85, weak: .leftAnkle)
        XCTAssertEqual(try s.run().decisions, [.holdingBeforeDepth])
        s.append(85)
        XCTAssertEqual(try s.run().decisions, [.holdingBeforeDepth, .resumed])
        s.append(85)
        XCTAssertEqual(try s.run().decisions.last, .confirmedDepth)
        s.rise()
        XCTAssertEqual(try s.run().counts.count, 1)
        XCTAssertEqual(try PoseReplayRunner.replayWithStandingCompletion(s.session), [])
    }

    func testAfterDepthAtTenFifteenAndThirtyHertzAndMirrored() throws {
        for hz in [10.0, 15, 30] {
            for mirror in [false, true] {
                var s = Sequence(interval: 1 / hz, mirrored: mirror)
                s.start(deepFrames: 7)
                s.append(85, weak: .leftKnee)
                s.append(85)
                s.rise()
                let result = try s.run()
                XCTAssertEqual(result.decisions, [.holdingAfterDepth, .resumed, .validatingStanding, .counted])
                XCTAssertEqual(result.counts.count, 1)
            }
        }
    }

    func testIrregularDeliveryAndDeadlineFromLastValidFrame() throws {
        for (gap, count) in [(0.224, 1), (0.236, 0)] {
            var s = Sequence()
            s.start(deepFrames: 7)
            s.append(85, weak: .leftAnkle, dt: 0.064)
            s.append(85, weak: .leftAnkle, dt: 0.079)
            s.append(85, dt: gap - 0.143)
            s.rise()
            XCTAssertEqual(try s.run().counts.count, count)
        }
    }

    func testLongBilateralLossExpiresWithoutFreshEvidence() throws {
        var s = Sequence()
        s.start(deepFrames: 7)
        for _ in 0..<12 { s.append(85, weak: .leftAnkle) }
        s.append(85)
        s.rise()
        XCTAssertEqual(try s.run().counts, [])
    }

    func testMissingLandmarkRequiresTwoConsistentVisibleLandmarks() throws {
        for missing in [[PoseReplayJoint.leftAnkle], [.leftAnkle, .leftKnee]] {
            var s = Sequence()
            s.start(deepFrames: 7)
            s.append(85)
            let event = try XCTUnwrap(s.session.events.popLast())
            let pose = try XCTUnwrap(event.pose)
            let partial = PoseReplayPose(aspectRatio: 1, rotationAngle: 0, points: pose.points.filter { !missing.contains($0.joint) })
            s.session.events.append(.init(seconds: event.seconds, kind: .pose, pose: partial))
            s.append(85)
            s.rise()
            XCTAssertEqual(try s.run().counts.count, missing.count == 1 ? 1 : 0)
        }
    }

    func testFreshHipAndKneeCanContradictDepthDuringAnkleLoss() throws {
        var s = Sequence()
        s.start(deepFrames: 7)
        s.append(104)
        s.append(119, weak: .leftAnkle)
        s.append(100)
        s.rise()
        let result = try s.run()
        XCTAssertTrue(result.decisions.contains(.cancelled))
        XCTAssertEqual(result.counts, [])
    }

    func testExpiredCycleCannotUseLaterStandingSequence() throws {
        var s = Sequence()
        s.start(deepFrames: 7)
        s.append(85, weak: .leftAnkle)
        for _ in 0..<70 { s.append(85) }
        s.rise()
        XCTAssertEqual(try s.run().counts, [])
    }

    func testMissingPoseAndExplicitResetDiscardHeldCycle() throws {
        for kind in [PoseReplayEventKind.pose, .reset] {
            var s = Sequence()
            s.start(deepFrames: 7)
            s.append(85, weak: .leftAnkle)
            s.time += s.interval
            s.session.events.append(.init(seconds: s.time, kind: kind, pose: nil))
            s.append(85)
            s.rise()
            XCTAssertEqual(try s.run().counts, [])
        }
    }

    func testIncompleteDepthAndWalkingDoNotArmRecovery() throws {
        for walking in [false, true] {
            var s = Sequence()
            for a in [175, 175, 175, 150, 130, 115, 112, 120, 145, 162, 175, 175, 175] {
                if walking { s.translation += 0.01 }
                s.append(Double(a), weak: a == 112 ? .leftKnee : nil)
            }
            let result = try s.run()
            XCTAssertEqual(result.counts, [])
            XCTAssertEqual(result.decisions, [])
        }
    }

    func testRepeatedLowConfidenceSamplesCannotEstablishDepth() throws {
        var s = Sequence(interval: 1 / 30)
        s.start()
        for _ in 0..<4 { s.append(85, weak: .leftAnkle) }
        s.append(85)
        for a in [108, 125, 140, 154, 168, 175, 175, 175, 175, 175] { s.append(Double(a)) }
        XCTAssertEqual(try s.run().counts, [])
    }

    func testUnfinishedReturnAndRedescentAreNotSeparateRepetitions() throws {
        var s = Sequence()
        s.start(deepFrames: 6)
        s.append(85, weak: .leftAnkle)
        for a in [85, 104, 123, 140, 140, 123, 104, 86, 85] { s.append(Double(a)) }
        XCTAssertEqual(try s.run().counts, [])
        s.rise()
        XCTAssertEqual(try s.run().counts.count, 1)
    }

    func testDescentAfterUprightConfirmationBeganCancelsCandidate() throws {
        var s = Sequence()
        s.start(deepFrames: 6)
        s.append(85, weak: .leftAnkle)
        for a in [85, 102, 120, 137, 155, 165, 151, 133, 115, 98, 85] { s.append(Double(a)) }
        s.rise()
        XCTAssertEqual(try s.run().counts, [])
    }

    func testSupportJumpTurnAndChangedPersonCancelReassociation() throws {
        for change in 0..<3 {
            var s = Sequence()
            s.start(deepFrames: 6)
            s.append(85, weak: .leftAnkle)
            if change == 0 {
                s.append(85)
                let event = try XCTUnwrap(s.session.events.popLast())
                let pose = try XCTUnwrap(event.pose)
                let points = pose.points.map { point in
                    PoseReplayPoint(joint: point.joint, horizontalPosition: point.horizontalPosition + (point.joint == .leftAnkle ? 0.22 : 0),
                                    verticalPosition: point.verticalPosition, confidence: point.confidence)
                }
                s.session.events.append(.init(seconds: event.seconds, kind: .pose, pose: .init(aspectRatio: 1, rotationAngle: 0, points: points)))
            } else if change == 1 {
                s.append(85, rotation: 90)
            } else {
                s.translation = 0.22
                s.append(85)
            }
            s.rise()
            XCTAssertEqual(try s.run().counts, [])
        }
    }

    func testReliableOppositeStandingOrSideSwitchRejectsContinuation() throws {
        for changeSide in [false, true] {
            var s = Sequence()
            s.start(deepFrames: 6)
            s.append(85, weak: .leftAnkle)
            s.append(85, weak: changeSide ? .leftAnkle : nil, opposite: 175)
            s.rise()
            XCTAssertEqual(try s.run().counts, [])
        }
    }

    func testUprightConfirmationRequiresFreshMeasurementsForNominalStandingInterval() throws {
        for hz in [10.0, 15, 30] {
            var s = Sequence(interval: 1 / hz)
            s.start(deepFrames: 6)
            s.append(85, weak: .leftAnkle)
            s.append(85)
            s.rise()
            var start: Double?
            let counts = try PoseReplayRunner.replayWithShortPoseDropout(s.session) { event, decision in
                if decision == .validatingStanding { start = event.seconds }
            }
            let boundary = try XCTUnwrap(start)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(counts.first) - boundary, 0.2)
            s.session.events.removeAll { $0.seconds > boundary }
            s.time = boundary
            s.append(150)
            s.rise()
            XCTAssertEqual(try s.run().counts, [])
        }
    }

    func testTurnAcrossOcclusionWithUnchangedCameraRotation() throws {
        var s = Sequence()
        s.start(deepFrames: 7)
        s.append(85, weak: .leftAnkle)
        s.append(85)
        s.rise()
        let dropout = try XCTUnwrap(s.session.events.first { ($0.pose?.points.contains { $0.confidence < 0.5 }) == true })
        s.session.events = try s.session.events.map { event in
            let pose = try XCTUnwrap(event.pose)
            let hip = try XCTUnwrap(pose.points.first { $0.joint == .leftHip })
            let offset = event.seconds < dropout.seconds ? 0.08 : -0.08
            let farHip = PoseReplayPoint(joint: .rightHip, horizontalPosition: hip.horizontalPosition + offset,
                                         verticalPosition: hip.verticalPosition, confidence: 1)
            return PoseReplayEvent(seconds: event.seconds, kind: .pose, pose: .init(aspectRatio: 1, rotationAngle: 0,
                                                                                  points: pose.points + [farHip]))
        }
        XCTAssertEqual(try s.run().counts, [])
    }

    func testDuplicateTimeOrFrameCannotResumeCandidate() throws {
        for duplicateTime in [false, true] {
            var s = Sequence()
            s.start(deepFrames: 6)
            s.append(85, weak: .leftAnkle)
            s.session.events[s.session.events.count - 1].pipelineFrameID = 32
            s.append(85, dt: duplicateTime ? 0 : 0.1)
            s.session.events[s.session.events.count - 1].pipelineFrameID = duplicateTime ? 33 : 32
            s.rise()
            XCTAssertEqual(try s.run().counts, [])
        }
    }

    func testTwoCyclesPreserveControlTimeAndCausalPrefixWithoutDuplicates() throws {
        var s = Sequence()
        s.start(deepFrames: 6)
        s.append(85, weak: .leftAnkle)
        s.append(85)
        s.rise()
        let first = try s.run().counts
        XCTAssertEqual(first.count, 1)
        s.start(deepFrames: 6)
        s.rise()
        let control = try PoseReplayRunner.replayWithStandingCompletion(s.session)
        XCTAssertEqual(control.count, 1)
        XCTAssertEqual(try s.run().counts, first + control)
        for length in 0...s.session.events.count {
            var prefix = s
            prefix.session.events = Array(s.session.events.prefix(length))
            XCTAssertEqual(try prefix.run().counts, (first + control).filter { $0 <= (prefix.session.events.last?.seconds ?? 0) })
        }
    }
}
#endif
