import Foundation
#if canImport(CoreMedia)
import CoreMedia
#endif
#if canImport(os)
import os
#endif

/// Opt-in for a single process launch (including optimized Instruments runs).
/// The telemetry clock never supplies a timestamp to the workout or its replay.
final class PipelineTelemetry: @unchecked Sendable {
    static let active: PipelineTelemetry? = {
        guard ProcessInfo.processInfo.environment["REPS_PIPELINE_TRACE"] == "1" else { return nil }
        let recorder = PipelineTelemetry()
        #if os(iOS)
        recorder.observeThermalState()
        #endif
        return recorder
    }()

    #if os(iOS)
    private var thermalObserver: NSObjectProtocol?

    private func observeThermalState() {
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.recordThermalState() }
        recordThermalState()
    }

    private func recordThermalState() {
        let reason: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: reason = "nominal"
        case .fair: reason = "fair"
        case .serious: reason = "serious"
        case .critical: reason = "critical"
        @unknown default: reason = "unknown"
        }
        record(.thermalState, reason: reason)
    }

    deinit {
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
    }
    #endif

    enum Stage: String, Codable, Sendable {
        case recordingStart, recordingStop, replayRecorded
        case fullPoseInput, timeBasedReset, timeBasedDecision
        case cameraQuality, counterSampleSkipped, visionRequestStart, visionRequestEnd
        case cameraInput, avDropped, inactive, throttled, missingBuffer
        case visionStart, visionEnd, visionError, noPose, visionPose
        case streamEnqueue, streamReplaced, streamTerminated, serviceReceive
        case stale, wrongGeneration, wrongGeometry, outOfOrder, notRunning, futureFrame
        case deliveredPose, deliveredEmpty, processedPose, processedEmpty, skipped
        case analyzerStart, analyzerEnd, fsmStart, decision, reset, lifecycle, thermalState
        case stateUIStart, stateUIEnd, overlayStart, overlayEnd, replayInput
    }

    struct PTS: Codable, Sendable {
        let value: Int64
        let timescale: Int32
        let epoch: Int64
        let flags: UInt32
    }

    struct Identity: Codable, Sendable {
        let id: UInt64
        let generation: UInt64
        let camera: String
        let pts: PTS?
        let delegateHostSeconds: Double?
        let replaySeconds: Double?
        let captureHostSeconds: Double?
    }

    struct Leg: Codable, Equatable, Sendable {
        let hip, knee, ankle: Float?
        let rawAngle: Double?
        let issue: String?

        init(_ value: LegMeasurement) {
            hip = value.hipConfidence.flatMap { $0.isFinite ? $0 : nil }
            knee = value.kneeConfidence.flatMap { $0.isFinite ? $0 : nil }
            ankle = value.ankleConfidence.flatMap { $0.isFinite ? $0 : nil }
            rawAngle = value.angle
            issue = value.issue.map { String(describing: $0) }
        }
    }

    struct Decision: Codable, Equatable, Sendable {
        let left, right: Leg
        let previousLeg, selectedLeg: String?
        let phaseBeforeAnalysis, before, after, reason: String
        let streak: Int
        let ema, hipKneeRatio: Double?
        let movementReset, counted: Bool

        init(previousLeg: BodyLeg?, phaseBeforeAnalysis: SquatPhase, before: SquatPhase, analysis: PoseAnalysis,
             counter: SquatCounter, counted: Bool) {
            left = Leg(analysis.leftMeasurement)
            right = Leg(analysis.rightMeasurement)
            self.previousLeg = previousLeg?.rawValue
            selectedLeg = analysis.selectedLeg?.rawValue
            self.phaseBeforeAnalysis = phaseBeforeAnalysis.rawValue
            self.before = before.rawValue
            after = counter.phase.rawValue
            reason = String(describing: counter.decision)
            streak = counter.consecutiveFrames
            ema = analysis.smoothedAngle
            hipKneeRatio = analysis.hipKneeHeightRatio
            movementReset = analysis.requiresMovementReset
            self.counted = counted
        }
    }

    struct Event: Codable, Sendable {
        var recordingID: UUID? = nil
        let sequence: UInt64
        let hostSeconds: Double
        let stage: Stage
        let frame: Identity?
        let elapsedMS, ageFromPTS_MS: Double?
        let reason: String?
        let decision: Decision?
        let replayControlSeconds: Double?
        var cameraQuality: CameraQuality? = nil
        var visionPose: VisionPose? = nil

        var metricName: String {
            frame?.replaySeconds != nil || replayControlSeconds != nil ? "replay." + stage.rawValue : stage.rawValue
        }
    }

    struct Distribution: Codable {
        let samples: Int
        let p50, p95, p99: Double

        init?(_ values: [Double]) {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            func percentile(_ p: Double) -> Double { sorted[Int(ceil(Double(sorted.count) * p)) - 1] }
            samples = sorted.count
            p50 = percentile(0.50)
            p95 = percentile(0.95)
            p99 = percentile(0.99)
        }
    }

    struct Snapshot: Codable {
        let traceVersion: Int
        let traceID: UUID
        let capacity: Int
        let overwritten: UInt64
        let totals: [String: UInt64]
        let elapsedMS, ageFromPTS_MS: [String: Distribution]
        let hz: [String: Double]
        let events: [Event]
        var recording: DiagnosticRecordingMetadata? = nil
        var archiveStatus: DiagnosticArchiveStatus? = nil
    }

    struct Span {
        let start: Double
        #if canImport(os)
        let name: StaticString
        let interval: OSSignpostIntervalState?
        #endif
    }

    struct Frame: Sendable {
        let recorder: PipelineTelemetry
        let identity: Identity
        let inputTime: Double

        func begin(_ name: StaticString, _ stage: Stage, since: Double? = nil) -> Span {
            let start = mark(stage, since: since)
            #if canImport(os)
            let poster = recorder.signposter
            let interval = poster.isEnabled
                ? poster.beginInterval(name, id: poster.makeSignpostID(), "frame=\(identity.id)") : nil
            return Span(start: start, name: name, interval: interval)
            #else
            return Span(start: start)
            #endif
        }

        func end(_ span: Span?, _ stage: Stage, decision: @autoclosure () -> Decision? = nil) {
            guard let span else { return }
            #if canImport(os)
            if let interval = span.interval { recorder.signposter.endInterval(span.name, interval) }
            #endif
            recorder.record(stage, frame: identity, since: span.start, decision: decision())
        }

        @discardableResult
        func mark(_ stage: Stage, since: Double? = nil, reason: String? = nil) -> Double {
            recorder.record(stage, frame: identity, since: since, reason: reason)
        }
    }

    let traceID = UUID()
    private let clock: @Sendable () -> Double
    private let lock = NSLock()
    private let capacity: Int
    private var ring: [Event] = []
    private var sequence: UInt64 = 0
    private var lastFrameID: UInt64 = 0
    private var totals: [String: UInt64] = [:]
    #if DEBUG
    private var recordingArchive: DiagnosticRecordingArchive?
    private var latestRecordingArchive: DiagnosticRecordingArchive?
    #endif
    #if canImport(os)
    private let signposter = OSSignposter(subsystem: "RepsCounter", category: "PosePipeline")
    #endif

    init(capacity: Int = 8192, clock: @escaping @Sendable () -> Double = { PipelineTelemetry.hostNow() }) {
        precondition(capacity > 0)
        self.capacity = capacity
        self.clock = clock
        ring.reserveCapacity(capacity)
    }

    static func hostNow() -> Double {
        #if canImport(CoreMedia)
        return CMClockGetTime(CMClockGetHostTimeClock()).seconds
        #else
        return Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        #endif
    }

    func frame(generation: UInt64, camera: String, pts: PTS?, captureHostSeconds: Double?,
               stage: Stage = .cameraInput, reason: String? = nil,
               delegateHostSeconds: Double? = nil, replaySeconds: Double? = nil) -> Frame {
        lock.lock()
        lastFrameID += 1
        let identity = Identity(id: lastFrameID, generation: generation, camera: camera,
                                pts: pts, delegateHostSeconds: delegateHostSeconds, replaySeconds: replaySeconds, captureHostSeconds: captureHostSeconds)
        let time = append(stage, frame: identity, since: delegateHostSeconds, reason: reason, replayControlSeconds: nil, decision: { nil })
        lock.unlock()
        return Frame(recorder: self, identity: identity, inputTime: time)
    }

    @discardableResult
    func record(_ stage: Stage, frame: Identity? = nil, since: Double? = nil, cameraQuality: CameraQuality? = nil, visionPose: VisionPose? = nil,
                reason: String? = nil, replayControlSeconds: Double? = nil, decision: @autoclosure () -> Decision? = nil) -> Double {
        lock.lock()
        defer { lock.unlock() }
        return append(stage, frame: frame, since: since, reason: reason, replayControlSeconds: replayControlSeconds, cameraQuality: cameraQuality, visionPose: visionPose, decision: decision)
    }

    // Capture sequence and clock under the same lock on both queues.
    private func append(_ stage: Stage, frame: Identity?, since: Double?, reason: String?, replayControlSeconds: Double?, cameraQuality: CameraQuality? = nil, visionPose: VisionPose? = nil, decision: () -> Decision?) -> Double {
        let now = clock()
        func duration(_ start: Double?) -> Double? {
            guard let start, start.isFinite, start <= now else { return nil }
            return (now - start) * 1000
        }
        var event = Event(sequence: sequence, hostSeconds: now, stage: stage, frame: frame,
                      elapsedMS: duration(since), ageFromPTS_MS: duration(frame?.captureHostSeconds),
                      reason: reason, decision: decision(), replayControlSeconds: replayControlSeconds)
        event.cameraQuality = cameraQuality
        event.visionPose = visionPose
        #if DEBUG
        if let archive = recordingArchive {
            event.recordingID = archive.metadata.recordingID
            archive.append(event)
        }
        #endif
        if ring.count < capacity {
            ring.append(event)
        } else {
            ring[Int(sequence % UInt64(capacity))] = event
        }
        sequence += 1
        totals[event.metricName, default: 0] += 1
        #if canImport(os)
        if signposter.isEnabled {
            signposter.emitEvent("PosePipeline", "frame=\(frame?.id ?? 0) stage=\(stage.rawValue, privacy: .public)")
        }
        #endif
        return now
    }

    func export() async throws -> URL {
        #if DEBUG
        let (active, archive) = archiveForExport()
        if active { throw NSError(domain: "DiagnosticRecording", code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Остановите REC перед экспортом полного журнала."]) }
        if let archive {
            let saved = try await archive.finished()
            guard saved.status.complete else { throw NSError(domain: "DiagnosticRecording", code: 3,
                userInfo: [NSLocalizedDescriptionKey: saved.status.error ?? "Неполная диагностическая запись"]) }
            return saved.pipelineURL
        }
        #endif
        return try await Task.detached(priority: .utility) {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("RepsCounter-Pipeline-\(UUID().uuidString).json")
            let data = try JSONEncoder().encode(self.snapshot())
            try data.write(to: url, options: .atomic)
            return url
        }.value
    }

    /// Only the manual exporter and tests take snapshots. Sorting never runs on capture.
    func snapshot() -> Snapshot {
        lock.lock()
        let end = sequence
        let retained = ring.count
        let counts = totals
        lock.unlock()

        // Copy in bounded batches so exporting a large trace does not hold up a camera callback.
        var events: [Event] = []
        events.reserveCapacity(retained)
        var cursor = end - UInt64(retained)
        while cursor < end {
            let limit = min(end, cursor + 64)
            lock.lock()
            while cursor < limit {
                let event = ring[Int(cursor % UInt64(capacity))]
                if event.sequence == cursor { events.append(event) }
                cursor += 1
            }
            lock.unlock()
        }
        let overwritten = end - UInt64(events.count)
        let groups = Dictionary(grouping: events, by: \.metricName)
        let elapsed = groups.compactMapValues { Distribution($0.compactMap(\.elapsedMS)) }
        let ages = groups.compactMapValues { Distribution($0.compactMap(\.ageFromPTS_MS)) }
        let rates = groups.compactMapValues { rows -> Double? in
            guard let first = rows.first, let last = rows.last, last.hostSeconds > first.hostSeconds else { return nil }
            return Double(rows.count - 1) / (last.hostSeconds - first.hostSeconds)
        }
        return Snapshot(traceVersion: 3, traceID: traceID, capacity: capacity, overwritten: overwritten,
                        totals: counts, elapsedMS: elapsed, ageFromPTS_MS: ages, hz: rates, events: events)
    }
}


extension PipelineTelemetry {
    struct CameraQuality: Codable, Sendable {
        let width, height: Int
        let requestedResolution: Int
        let targetVisionHz: Int
        let rotationAngle: Double
        let mirrored: Bool
        let orientation: String
        let confidences: [String: Float]
        let buildSHA, sourceState: String
        var patchSHA: String? = nil
        var previewMirrored: Bool? = nil
        var regionOfInterest: String? = nil
    }
}

#if DEBUG
struct CameraQualityConfiguration: Equatable, Sendable {
    enum Resolution: Int, CaseIterable { case hd720 = 720, hd1080 = 1080 }
    enum VisionRate: Int, CaseIterable { case hz10 = 10, hz15 = 15, hz30 = 30 }
    var resolution = Resolution.hd720
    var visionRate = VisionRate.hz10
    static let baseline = Self()
    var analysisInterval: Double {
        visionRate == .hz10 ? 0.08 : (visionRate == .hz15 ? 0.066 : 0.033)
    }
    var analysisDuration: Duration {
        .milliseconds(visionRate == .hz10 ? 80 : (visionRate == .hz15 ? 66 : 33))
    }
    static let counterInterval = Duration.milliseconds(80)
    static func acceptsCounter(elapsed: Duration) -> Bool { elapsed >= counterInterval }
    var limitsCounterCadence: Bool { visionRate != .hz10 }
    func accepts(elapsed: Double) -> Bool { elapsed.isFinite && elapsed >= analysisInterval }
    func supported(by resolutions: Set<Int>) -> Bool { resolutions.contains(resolution.rawValue) }
}
#endif

#if DEBUG
final class CameraQualitySelection: @unchecked Sendable {
    private static let shared = CameraQualitySelection()
    private let lock = NSLock()
    private var value = CameraQualityConfiguration.baseline
    static var current: CameraQualityConfiguration {
        get {
            shared.lock.lock()
            defer { shared.lock.unlock() }
            return shared.value
        }
        set {
            shared.lock.lock()
            shared.value = newValue
            shared.lock.unlock()
        }
    }
    static let buildAudit: String? = {
        guard let url = Bundle.main.url(forResource: "CameraQualityBuildAudit", withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }()
    static let build: (sha: String, state: String, patch: String) = {
        guard let url = Bundle.main.url(forResource: "CameraQualityBuild", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return ("unknown", "unknown", "unknown") }
        let lines = text.split(separator: "\n").map(String.init)
        return (lines.first ?? "unknown", lines.dropFirst().first ?? "unknown", lines.dropFirst(2).first ?? "unknown")
    }()
}

#endif

extension PipelineTelemetry {
    struct VisionPose: Codable, Sendable {
        struct Point: Codable, Sendable {
            let joint: String
            let x, y: Double
            let confidence: Float
        }
        let aspectRatio, rotationAngle: Double
        let points: [Point]
        init(_ pose: BodyPose) {
            aspectRatio = Double(pose.aspectRatio)
            rotationAngle = Double(pose.rotationAngle)
            points = pose.joints.compactMap { key, point in
                guard point.location.x.isFinite, point.location.y.isFinite, point.confidence.isFinite else { return nil }
                return Point(joint: String(describing: key), x: Double(point.location.x),
                             y: Double(point.location.y), confidence: point.confidence)
            }.sorted { $0.joint < $1.joint }
        }
    }
}

#if DEBUG
extension PipelineTelemetry.Snapshot {
    func fullPoseSession() throws -> PoseReplaySession {
        if let status = archiveStatus {
            guard status.complete, status.writtenPipelineEvents == events.count,
                  let recording, recording.traceID == traceID,
                  events.first?.stage == .recordingStart, events.last?.stage == .recordingStop,
                  events.allSatisfy({ $0.recordingID == recording.recordingID }),
                  zip(events, events.dropFirst()).allSatisfy({ $1.sequence == $0.sequence + 1 })
            else { throw PoseReplayError.invalidTimeline }
        }
        let input = events.filter { $0.stage == .fullPoseInput || $0.stage == .timeBasedReset }
        guard let first = input.first(where: { $0.stage == .fullPoseInput }) else { throw PoseReplayError.invalidGeometry }
        guard input.count <= 1200 else { throw PoseReplayError.tooManyEvents }
        func measuredTime(_ entry: PipelineTelemetry.Event) -> Double {
            if let pts = entry.frame?.pts, pts.timescale > 0 {
                return Double(pts.value) / Double(pts.timescale)
            }
            return entry.frame?.captureHostSeconds ?? entry.hostSeconds
        }
        let origin = measuredTime(first)
        var previous = 0.0
        var rows: [PoseReplayEvent] = []
        for entry in input {
            let seconds = entry.stage == .timeBasedReset ? previous
                : measuredTime(entry) - origin
            guard seconds >= previous else { throw PoseReplayError.invalidTimeline }
            previous = seconds
            let pose = entry.visionPose.map { value in
                PoseReplayPose(aspectRatio: value.aspectRatio, rotationAngle: value.rotationAngle,
                    points: value.points.compactMap { point in
                        guard let joint = PoseReplayJoint(rawValue: point.joint) else { return nil }
                        return PoseReplayPoint(joint: joint, horizontalPosition: point.x,
                            verticalPosition: point.y, confidence: Double(point.confidence))
                    })
            }
            rows.append(PoseReplayEvent(seconds: seconds, kind: entry.stage == .timeBasedReset ? .reset : .pose, pose: pose))
        }
        return PoseReplaySession(schemaVersion: 1, events: rows, annotations: [])
    }
}
#endif

struct DiagnosticRecordingMetadata: Codable, Sendable {
    let recordingID, traceID: UUID
    let recClockStartSeconds, hostStartSeconds: Double
    let recClock: String
    let buildSHA, sourceState, patchSHA: String
    var recClockHostBeforeSeconds: Double? = nil
    var recClockHostAfterSeconds: Double? = nil
    var provenanceVersion: Int? = nil
    var buildAudit: String? = nil
}

struct DiagnosticArchiveStatus: Codable, Sendable {
    let complete: Bool
    let writtenPipelineEvents, writtenReplayEvents: Int
    let rejectedEvents: Int
    let error: String?
    let stoppedHostSeconds: Double
}

#if DEBUG
extension PipelineTelemetry {
    var lastRecordingArchive: DiagnosticRecordingArchive? {
        lock.lock()
        defer { lock.unlock() }
        return latestRecordingArchive
    }

    private func archiveForExport() -> (Bool, DiagnosticRecordingArchive?) {
        lock.lock()
        defer { lock.unlock() }
        return (recordingArchive != nil, latestRecordingArchive)
    }

    func beginRecording(at recClock: Double, initialState: PoseReplayInitialState?, hostBracket: (Double, Double)? = nil) -> DiagnosticRecordingMetadata? {
        lock.lock()
        defer { lock.unlock() }
        guard recordingArchive == nil, latestRecordingArchive?.isClosed ?? true else { return nil }
        let build = CameraQualitySelection.build
        let metadata = DiagnosticRecordingMetadata(recordingID: UUID(), traceID: traceID,
            recClockStartSeconds: recClock, hostStartSeconds: Self.hostNow(),
            recClock: "WorkoutTimeSource.currentTime; delivery-time, not camera capture",
            buildSHA: build.sha, sourceState: build.state,
            patchSHA: build.patch.split(separator: " ").first.map(String.init) ?? "unknown",
            recClockHostBeforeSeconds: hostBracket?.0, recClockHostAfterSeconds: hostBracket?.1,
            provenanceVersion: 2, buildAudit: CameraQualitySelection.buildAudit)
        let archive = DiagnosticRecordingArchive(metadata: metadata, initialState: initialState)
        recordingArchive = archive
        latestRecordingArchive = archive
        _ = append(.recordingStart, frame: nil, since: nil, reason: nil,
                   replayControlSeconds: 0, decision: { nil })
        return metadata
    }

    func recordReplay(_ event: PoseReplayEvent, frame: Frame?) {
        lock.lock()
        defer { lock.unlock() }
        guard let archive = recordingArchive else { return }
        if let frame, frame.recorder !== self {
            archive.invalidate("frame belongs to a different pipeline trace")
            return
        }
        _ = append(.replayRecorded, frame: frame?.identity, since: nil, reason: nil,
                   replayControlSeconds: event.seconds, decision: { nil })
        archive.appendReplay(event)
    }

    func endRecording() {
        lock.lock()
        defer { lock.unlock() }
        guard let archive = recordingArchive else { return }
        _ = append(.recordingStop, frame: nil, since: nil, reason: nil,
                   replayControlSeconds: nil, decision: { nil })
        recordingArchive = nil
        archive.close(at: Self.hostNow())
    }
}

final class DiagnosticRecordingArchive: @unchecked Sendable {
    struct Result: Sendable {
        let pipelineURL, replayURL: URL
        let status: DiagnosticArchiveStatus
    }
    private struct ReplayItem: @unchecked Sendable { let event: PoseReplayEvent }
    private struct InitialStateItem: @unchecked Sendable { let value: PoseReplayInitialState? }

    private struct ArchiveFile {
        let handle: FileHandle
        var endOfEvents: UInt64
        var needsRepair = false

        init(url: URL, header: String) throws {
            let data = Data(header.utf8)
            try data.write(to: url, options: .withoutOverwriting)
            handle = try FileHandle(forWritingTo: url)
            endOfEvents = try handle.seekToEnd()
        }

        mutating func append(_ data: Data, using write: (FileHandle, Data) throws -> Void) throws {
            if needsRepair { try restoreEventBoundary() }
            needsRepair = true
            try write(handle, data)
            endOfEvents += UInt64(data.count)
            needsRepair = false
        }

        mutating func seal(_ data: Data, using write: (FileHandle, Data) throws -> Void) throws {
            if needsRepair { try restoreEventBoundary() }
            needsRepair = true
            try write(handle, data)
            try handle.synchronize()
        }

        private mutating func restoreEventBoundary() throws {
            try handle.truncate(atOffset: endOfEvents)
            try handle.seek(toOffset: endOfEvents)
            needsRepair = false
        }
    }

    let metadata: DiagnosticRecordingMetadata
    let pipelineURL, replayURL: URL
    private let queue: DispatchQueue
    private let pendingLimit: Int
    private let stateLock = NSLock()
    private let maximumBytes: Int
    private let writeData: @Sendable (FileHandle, Data) throws -> Void
    private var pending = 0
    private var failure: String?
    private var rejected = 0
    private var closing = false
    private var closeCompleted = false
    private var result: Result?
    private var finalizationError: String?
    private var pipeline, replay: ArchiveFile?
    private var pipelineCount = 0
    private var replayCount = 0
    private var bytes = 0
    private var totals: [String: Int] = [:]

    init(metadata: DiagnosticRecordingMetadata, initialState: PoseReplayInitialState?,
         pendingLimit: Int = 256, maximumBytes: Int = Int.max,
         directory: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory,
         queue: DispatchQueue = DispatchQueue(label: "repscounter.diagnostic.archive", qos: .utility),
         writeData: @escaping @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) {
        precondition(pendingLimit > 0 && maximumBytes > 0)
        self.metadata = metadata
        self.queue = queue
        self.pendingLimit = pendingLimit
        self.maximumBytes = maximumBytes
        self.writeData = writeData
        pipelineURL = directory.appendingPathComponent("RepsCounter-Pipeline-\(metadata.recordingID).json")
        replayURL = directory.appendingPathComponent("RepsCounter-PoseReplay-\(metadata.recordingID).json")
        let initial = InitialStateItem(value: initialState)
        queue.async { [self] in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                let stateData = try initial.value.map { try encoder.encode($0) }
                let meta = String(decoding: try encoder.encode(metadata), as: UTF8.self)
                let header = "{\"traceVersion\":4,\"traceID\":\"\(metadata.traceID)\",\"recording\":\(meta),\"capacity\":0,\"overwritten\":0,\"events\":["
                pipeline = try ArchiveFile(url: pipelineURL, header: header)
                let state = stateData.map { String(decoding: $0, as: UTF8.self) } ?? "null"
                let replayHeader = "{\"schemaVersion\":\(initial.value == nil ? 1 : 2),\"pipelineTraceID\":\"\(metadata.traceID)\",\"recording\":\(meta),\"annotations\":[],\"initialState\":\(state),\"events\":["
                replay = try ArchiveFile(url: replayURL, header: replayHeader)
            } catch { saveOpenFailure("open: \(error)") }
        }
    }

    deinit {
        let pipelineHandle = pipeline?.handle
        let replayHandle = replay?.handle
        if pipelineHandle != nil || replayHandle != nil {
            queue.async {
                try? pipelineHandle?.close()
                try? replayHandle?.close()
            }
        }
    }

    func invalidate(_ message: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if !closing, failure == nil { failure = message }
    }

    private func saveOpenFailure(_ message: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if failure == nil { failure = message }
    }

    @discardableResult
    private func enqueue(_ operation: @escaping @Sendable () throws -> Void) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !closing else { return false }
        guard failure == nil else {
            rejected += 1
            return false
        }
        guard pending < pendingLimit else {
            rejected += 1
            failure = "pending queue capacity exceeded"
            return false
        }
        pending += 1
        queue.async { [self] in
            var writeFailure: String?
            do { try operation() } catch { writeFailure = "write: \(error)" }
            stateLock.lock()
            pending -= 1
            if failure == nil { failure = writeFailure }
            stateLock.unlock()
        }
        return true
    }

    private func eventData(_ data: Data, hasPrevious: Bool) throws -> Data {
        guard data.count <= maximumBytes - bytes else { throw CocoaError(.fileWriteOutOfSpace) }
        guard hasPrevious else { return data }
        var prefixed = Data(",".utf8)
        prefixed.append(data)
        return prefixed
    }

    func append(_ event: PipelineTelemetry.Event) {
        guard event.recordingID == nil || event.recordingID == metadata.recordingID else {
            invalidate("mismatched pipeline recording identity")
            return
        }
        var event = event
        event.recordingID = metadata.recordingID
        let stored = event
        enqueue { [self] in
            guard pipeline != nil else { throw CocoaError(.fileWriteUnknown) }
            let encoded = try JSONEncoder().encode(stored)
            let data = try eventData(encoded, hasPrevious: pipelineCount > 0)
            try pipeline?.append(data, using: writeData)
            bytes += encoded.count + 1
            pipelineCount += 1
            totals[stored.metricName, default: 0] += 1
        }
    }

    @discardableResult
    func appendReplay(_ event: PoseReplayEvent) -> Bool {
        guard event.recordingID == nil || event.recordingID == metadata.recordingID else {
            invalidate("mismatched Replay recording identity")
            return false
        }
        var event = event
        event.recordingID = metadata.recordingID
        let item = ReplayItem(event: event)
        return enqueue { [self] in
            guard replay != nil else { throw CocoaError(.fileWriteUnknown) }
            let encoded = try JSONEncoder().encode(item.event)
            let data = try eventData(encoded, hasPrevious: replayCount > 0)
            try replay?.append(data, using: writeData)
            bytes += encoded.count + 1
            replayCount += 1
        }
    }

    var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closeCompleted
    }

    func close(at host: Double) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !closing else { return }
        closing = true
        queue.async { [self] in finalize(at: host) }
    }

    private func archiveStatus(at host: Double, rejected: Int, error: String?) -> DiagnosticArchiveStatus {
        DiagnosticArchiveStatus(complete: error == nil && rejected == 0,
            writtenPipelineEvents: pipelineCount, writtenReplayEvents: replayCount,
            rejectedEvents: rejected, error: error, stoppedHostSeconds: host)
    }

    private func sealFiles(with status: DiagnosticArchiveStatus) throws {
        let encoder = JSONEncoder()
        let tail = String(decoding: try encoder.encode(status), as: UTF8.self)
        let counts = String(decoding: try encoder.encode(totals), as: UTF8.self)
        let pipelineTail = Data("],\"totals\":\(counts),\"elapsedMS\":{},\"ageFromPTS_MS\":{},\"hz\":{},\"archiveStatus\":\(tail)}".utf8)
        let replayTail = Data("],\"diagnosticStatus\":\(tail)}".utf8)
        var errors: [String] = []
        do { try pipeline?.seal(pipelineTail, using: writeData) }
        catch { errors.append("Pipeline: \(error)") }
        do { try replay?.seal(replayTail, using: writeData) }
        catch { errors.append("PoseReplay: \(error)") }
        if !errors.isEmpty { throw archiveError(errors.joined(separator: "; ")) }
    }

    private func finalize(at host: Double) {
        stateLock.lock()
        let rejected = self.rejected
        let failure = self.failure
        stateLock.unlock()

        var status = archiveStatus(at: host, rejected: rejected, error: failure)
        var closeError: String?
        do {
            try sealFiles(with: status)
        } catch {
            status = archiveStatus(at: host, rejected: rejected, error: "finalize: \(error.localizedDescription)")
            do { try sealFiles(with: status) }
            catch { closeError = error.localizedDescription }
        }
        do { try pipeline?.handle.close() }
        catch { closeError = closeError ?? "Pipeline close: \(error)" }
        do { try replay?.handle.close() }
        catch { closeError = closeError ?? "PoseReplay close: \(error)" }
        pipeline = nil
        replay = nil

        stateLock.lock()
        finalizationError = closeError
        if closeError == nil {
            result = Result(pipelineURL: pipelineURL, replayURL: replayURL, status: status)
        }
        closeCompleted = true
        stateLock.unlock()
    }

    private func archiveError(_ message: String) -> NSError {
        NSError(domain: "DiagnosticRecording", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func finished() async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            stateLock.lock()
            guard closing else {
                let message = failure ?? "Recording has not been closed"
                stateLock.unlock()
                continuation.resume(throwing: archiveError(message))
                return
            }
            queue.async { [self] in
                stateLock.lock()
                let saved = result
                let error = finalizationError
                stateLock.unlock()
                if let saved { continuation.resume(returning: saved) }
                else { continuation.resume(throwing: archiveError(error ?? "Recording could not be finalized")) }
            }
            stateLock.unlock()
        }
    }
}
#endif
