import Testing
import Foundation
@testable import TestHeartbeat

// MARK: - Test Sinks

/// In-memory sink that records every event for verification.
/// Uses NSLock for thread safety — @unchecked Sendable is required here
/// because Mutex needs macOS 15+ and HeartbeatSink is a sync protocol (actor unusable).
final class RecordingSink: HeartbeatSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [HeartbeatEvent] = []

    var events: [HeartbeatEvent] {
        lock.withLock { _events }
    }

    func write(_ event: HeartbeatEvent) throws {
        lock.withLock { _events.append(event) }
    }
}

/// Sink that always throws to test error handling.
struct FailingSink: HeartbeatSink {
    struct WriteError: Error {}

    func write(_ event: HeartbeatEvent) throws {
        throw WriteError()
    }
}

// MARK: - HeartbeatEvent

@Suite("HeartbeatEvent")
struct HeartbeatEventTests {

    @Test("round-trips through JSON")
    func jsonRoundTrip() throws {
        let event = HeartbeatEvent(
            testID: "roundTrip",
            phase: "setup",
            monotonicNanoseconds: 123_456_789,
            processID: 42,
            metadata: ["key": "value"]
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(event)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(HeartbeatEvent.self, from: data)

        #expect(decoded.schemaVersion == 1)
        #expect(decoded.testID == "roundTrip")
        #expect(decoded.phase == "setup")
        #expect(decoded.monotonicNanoseconds == 123_456_789)
        #expect(decoded.processID == 42)
        #expect(decoded.threadID == nil)
        #expect(decoded.metadata == ["key": "value"])
    }
}

// MARK: - HeartbeatConfig

@Suite("HeartbeatConfig")
struct HeartbeatConfigTests {

    @Test("reads directory from environment")
    func environmentDirectory() {
        let config = HeartbeatConfig.fromEnvironment(
            environment: ["TEST_HEARTBEAT_DIR": "/custom/dir"]
        )
        #expect(config.directoryURL.path == "/custom/dir")
    }

    @Test("defaults to enabled")
    func defaultEnabled() {
        let config = HeartbeatConfig.fromEnvironment(environment: [:])
        #expect(config.isEnabled)
    }

    @Test("respects disabled flag")
    func disabledByEnvironment() {
        let config = HeartbeatConfig.fromEnvironment(
            environment: ["TEST_HEARTBEAT_ENABLED": "false"]
        )
        #expect(!config.isEnabled)
    }

    @Test("reads failure mode from environment")
    func failureModeFromEnvironment() {
        let config = HeartbeatConfig.fromEnvironment(
            environment: ["TEST_HEARTBEAT_FAILURE_MODE": "ignore"]
        )
        #expect(config.failureMode == .ignore)
    }

    @Test(
        "enabled flag accepts multiple truthy values",
        arguments: ["1", "true", "yes", "TRUE", "Yes"]
    )
    func enabledVariations(value: String) {
        let config = HeartbeatConfig.fromEnvironment(
            environment: ["TEST_HEARTBEAT_ENABLED": value]
        )
        #expect(config.isEnabled)
    }

    @Test(
        "enabled flag rejects non-truthy values",
        arguments: ["0", "false", "no", "whatever"]
    )
    func disabledVariations(value: String) {
        let config = HeartbeatConfig.fromEnvironment(
            environment: ["TEST_HEARTBEAT_ENABLED": value]
        )
        #expect(!config.isEnabled)
    }

    @Test("default directoryURL when omitted")
    func defaultDirectoryURL() {
        let config = HeartbeatConfig()
        #expect(config.directoryURL.path == "/tmp/test-heartbeat")
    }
}

// MARK: - HeartbeatPhase

@Suite("HeartbeatPhase")
struct HeartbeatPhaseTests {

    @Test("well-known constants match expected strings")
    func constants() {
        #expect(HeartbeatPhase.start == "start")
        #expect(HeartbeatPhase.progress == "progress")
        #expect(HeartbeatPhase.done == "done")
        #expect(HeartbeatPhase.failed == "failed")
        #expect(HeartbeatPhase.cancelled == "cancelled")
    }
}

// MARK: - Heartbeat

@Suite("Heartbeat")
struct HeartbeatTests {

    @Test("start emits a start event")
    func startEvent() throws {
        let sink = RecordingSink()
        _ = try Heartbeat.start(testID: "test1", sink: sink)

        #expect(sink.events.count == 1)
        #expect(sink.events.first?.phase == HeartbeatPhase.start)
        #expect(sink.events.first?.testID == "test1")
    }

    @Test("beat records phase and metadata")
    func beatRecordsPhase() throws {
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "test2", metadata: ["env": "ci"], sink: sink)
        try hb.beat("setup", metadata: ["step": "1"])

        let event = try #require(sink.events.first)
        #expect(event.phase == "setup")
        #expect(event.metadata["env"] == "ci")
        #expect(event.metadata["step"] == "1")
    }

    @Test("metadata merge prefers per-beat values")
    func metadataMerge() throws {
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "test3", metadata: ["key": "base"], sink: sink)
        try hb.beat("phase", metadata: ["key": "override"])

        let event = try #require(sink.events.first)
        #expect(event.metadata["key"] == "override")
    }

    @Test("throwError mode propagates sink errors")
    func throwErrorMode() {
        let config = HeartbeatConfig(failureMode: .throwError)
        let hb = Heartbeat(testID: "fail", config: config, sink: FailingSink())
        #expect(throws: FailingSink.WriteError.self) {
            try hb.beat("boom")
        }
    }

    @Test("ignore mode suppresses sink errors")
    func ignoreMode() throws {
        let config = HeartbeatConfig(failureMode: .ignore)
        let hb = Heartbeat(testID: "safe", config: config, sink: FailingSink())
        try hb.beat("ok")
    }

    @Test("beat populates real PID and monotonic nanoseconds")
    func beatPopulatesSystemValues() throws {
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "sysvals", sink: sink)
        try hb.beat("check")

        let event = try #require(sink.events.first)
        #expect(event.processID == ProcessInfo.processInfo.processIdentifier)
        #expect(event.monotonicNanoseconds > 0)
    }

    @Test("successive beats have non-decreasing monotonic time")
    func monotonicOrder() throws {
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "order", sink: sink)
        try hb.beat("first")
        try hb.beat("second")

        let events = sink.events
        #expect(events.count == 2)
        #expect(events[1].monotonicNanoseconds >= events[0].monotonicNanoseconds)
    }

    // MARK: - Lifecycle

    @Test("finish emits done phase")
    func finishEmitsDone() throws {
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "lifecycle", sink: sink)
        try hb.finish()

        let event = try #require(sink.events.first)
        #expect(event.phase == HeartbeatPhase.done)
    }

    @Test("fail emits failed phase with metadata")
    func failEmitsFailed() throws {
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "lifecycle", sink: sink)
        try hb.fail(metadata: ["error": "timeout"])

        let event = try #require(sink.events.first)
        #expect(event.phase == HeartbeatPhase.failed)
        #expect(event.metadata["error"] == "timeout")
    }

    @Test("cancel emits cancelled phase")
    func cancelEmitsCancelled() throws {
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "lifecycle", sink: sink)
        try hb.cancel()

        let event = try #require(sink.events.first)
        #expect(event.phase == HeartbeatPhase.cancelled)
    }

    // MARK: - includeThreadID

    @Test("threadID is nil when includeThreadID is false")
    func threadIDDisabled() throws {
        let sink = RecordingSink()
        let config = HeartbeatConfig(includeThreadID: false)
        let hb = Heartbeat(testID: "tid", config: config, sink: sink)
        try hb.beat("check")

        let event = try #require(sink.events.first)
        #expect(event.threadID == nil)
    }

    @Test("threadID is populated when includeThreadID is true")
    func threadIDEnabled() throws {
        let sink = RecordingSink()
        let config = HeartbeatConfig(includeThreadID: true)
        let hb = Heartbeat(testID: "tid", config: config, sink: sink)
        try hb.beat("check")

        let event = try #require(sink.events.first)
        #expect(event.threadID != nil)
        #expect(event.threadID! > 0)
    }

    @Test("threadID is stable for synchronous beats on the same thread")
    func threadIDIsStableOnSameThread() throws {
        let sink = RecordingSink()
        let config = HeartbeatConfig(includeThreadID: true)
        let hb = Heartbeat(testID: "stable-tid", config: config, sink: sink)

        try hb.beat("first")
        try hb.beat("second")

        #expect(sink.events.count == 2)
        let firstThreadID = try #require(sink.events.first?.threadID)
        let secondThreadID = try #require(sink.events.last?.threadID)
        #expect(firstThreadID == secondThreadID)
    }

    // MARK: - Config consolidation

    @Test("failureMode from config is respected without explicit parameter")
    func failureModeFromConfig() throws {
        let config = HeartbeatConfig(failureMode: .ignore)
        let hb = Heartbeat(testID: "cfg", config: config, sink: FailingSink())
        // Should not throw because config says ignore
        try hb.beat("ok")
    }

    @Test("environment variable controls failureMode end-to-end")
    func environmentFailureMode() throws {
        let config = HeartbeatConfig.fromEnvironment(
            environment: ["TEST_HEARTBEAT_FAILURE_MODE": "ignore"]
        )
        let hb = Heartbeat(testID: "env", config: config, sink: FailingSink())
        try hb.beat("ok")
    }

    // MARK: - withPhase

    @Test("withPhase emits start and done on success")
    func withPhaseSuccess() async throws {
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "scoped", sink: sink)

        let result = try await hb.withPhase("setup") {
            42
        }

        #expect(result == 42)
        #expect(sink.events.count == 2)
        #expect(sink.events[0].phase == "setup")
        #expect(sink.events[1].phase == "setup:done")
    }

    @Test("withPhase emits start and failed on error")
    func withPhaseFailure() async throws {
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "scoped", sink: sink)

        struct TestError: Error {}

        do {
            try await hb.withPhase("setup") {
                throw TestError()
            }
        } catch is TestError {
            // Expected
        }

        #expect(sink.events.count == 2)
        #expect(sink.events[0].phase == "setup")
        #expect(sink.events[1].phase == "setup:failed")
    }
}

// MARK: - ProgressReporter

@Suite("ProgressReporter")
struct ProgressReporterTests {

    @Test("init emits a start event")
    func initEmitsStart() throws {
        let sink = RecordingSink()
        _ = try ProgressReporter(testID: "prog1", sink: sink)

        #expect(sink.events.count == 1)
        #expect(sink.events.first?.phase == HeartbeatPhase.start)
    }

    @Test("phase emits unconditionally")
    func phaseEmits() throws {
        let sink = RecordingSink()
        var reporter = try ProgressReporter(testID: "prog2", sink: sink)

        try reporter.phase("setup")
        try reporter.phase("teardown")

        #expect(sink.events.count == 3) // start + setup + teardown
    }

    @Test("every throttles by interval")
    func everyThrottles() throws {
        let sink = RecordingSink()
        var reporter = try ProgressReporter(
            testID: "prog3",
            minimumInterval: .seconds(60),
            sink: sink
        )

        for i in 0..<10 {
            try reporter.every(phase: "iter-\(i)")
        }

        // Only the start event should exist — all iterations throttled
        #expect(sink.events.count == 1)
    }

    @Test("every emits when interval has elapsed")
    func everyEmitsAfterInterval() throws {
        let sink = RecordingSink()
        var reporter = try ProgressReporter(
            testID: "prog4",
            minimumInterval: .zero,
            sink: sink
        )

        try reporter.every(phase: "iter-0")
        try reporter.every(phase: "iter-1")

        // start + 2 iterations
        #expect(sink.events.count == 3)
        #expect(sink.events[1].phase == "iter-0")
        #expect(sink.events[2].phase == "iter-1")
    }

    @Test("every accepts explicit interval override")
    func everyExplicitInterval() throws {
        let sink = RecordingSink()
        var reporter = try ProgressReporter(
            testID: "prog5",
            minimumInterval: .seconds(60),
            sink: sink
        )

        try reporter.every(.zero, phase: "override")
        #expect(sink.events.count == 2) // start + override
    }

    @Test("finish delegates to heartbeat")
    func finishDelegates() throws {
        let sink = RecordingSink()
        let reporter = try ProgressReporter(testID: "prog6", sink: sink)
        try reporter.finish()

        #expect(sink.events.last?.phase == HeartbeatPhase.done)
    }

    @Test("fail delegates to heartbeat")
    func failDelegates() throws {
        let sink = RecordingSink()
        let reporter = try ProgressReporter(testID: "prog7", sink: sink)
        try reporter.fail()

        #expect(sink.events.last?.phase == HeartbeatPhase.failed)
    }

    @Test("withPhase emits phase boundaries")
    func withPhase() async throws {
        let sink = RecordingSink()
        var reporter = try ProgressReporter(testID: "prog8", sink: sink)

        try await reporter.withPhase("work") {
            // simulated work
        }

        let phases = sink.events.map(\.phase)
        #expect(phases == [HeartbeatPhase.start, "work", "work:done"])
    }
}

// MARK: - FileHeartbeatSink

@Suite("FileHeartbeatSink")
struct FileHeartbeatSinkTests {

    @Test("writes valid JSON to disk")
    func writesJSON() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-heartbeat-\(UUID().uuidString)")

        let config = HeartbeatConfig(directoryURL: tmpDir)
        let sink = FileHeartbeatSink(config: config)

        let event = HeartbeatEvent(
            testID: "fileTest",
            phase: "check",
            monotonicNanoseconds: 999,
            processID: 1
        )
        try sink.write(event)

        let fileURL = tmpDir.appendingPathComponent("heartbeat-fileTest.json")
        let data = try Data(contentsOf: fileURL)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(HeartbeatEvent.self, from: data)

        #expect(decoded.testID == "fileTest")
        #expect(decoded.phase == "check")

        try FileManager.default.removeItem(at: tmpDir)
    }

    @Test("skips write when disabled")
    func skipsWhenDisabled() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-heartbeat-\(UUID().uuidString)")

        let config = HeartbeatConfig(directoryURL: tmpDir, isEnabled: false)
        let sink = FileHeartbeatSink(config: config)

        let event = HeartbeatEvent(
            testID: "noop",
            phase: "skip",
            monotonicNanoseconds: 0,
            processID: 1
        )
        try sink.write(event)

        #expect(!FileManager.default.fileExists(atPath: tmpDir.path))
    }

    @Test("sanitizes test ID in filename")
    func sanitizesFilename() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-heartbeat-\(UUID().uuidString)")

        let config = HeartbeatConfig(directoryURL: tmpDir)
        let sink = FileHeartbeatSink(config: config)

        let event = HeartbeatEvent(
            testID: "My/Test::Name<>",
            phase: "check",
            monotonicNanoseconds: 0,
            processID: 1
        )
        try sink.write(event)

        let files = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
        let filename = try #require(files.first)
        #expect(filename == "heartbeat-My_Test__Name__.json")

        try FileManager.default.removeItem(at: tmpDir)
    }

    @Test("second write overwrites with latest event")
    func atomicOverwrite() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-heartbeat-\(UUID().uuidString)")

        let config = HeartbeatConfig(directoryURL: tmpDir)
        let sink = FileHeartbeatSink(config: config)

        let first = HeartbeatEvent(
            testID: "overwrite",
            phase: "old",
            monotonicNanoseconds: 100,
            processID: 1
        )
        try sink.write(first)

        let second = HeartbeatEvent(
            testID: "overwrite",
            phase: "new",
            monotonicNanoseconds: 200,
            processID: 1
        )
        try sink.write(second)

        let files = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
        #expect(files.count == 1)

        let fileURL = tmpDir.appendingPathComponent("heartbeat-overwrite.json")
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(HeartbeatEvent.self, from: data)
        #expect(decoded.phase == "new")
        #expect(decoded.monotonicNanoseconds == 200)

        try FileManager.default.removeItem(at: tmpDir)
    }

    @Test("concurrent writes to different testIDs produce separate files")
    func concurrentWrites() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-heartbeat-\(UUID().uuidString)")

        let config = HeartbeatConfig(directoryURL: tmpDir)
        let sink = FileHeartbeatSink(config: config)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<10 {
                group.addTask {
                    let event = HeartbeatEvent(
                        testID: "concurrent-\(i)",
                        phase: "beat",
                        monotonicNanoseconds: UInt64(i),
                        processID: ProcessInfo.processInfo.processIdentifier
                    )
                    try sink.write(event)
                }
            }
            try await group.waitForAll()
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
        #expect(files.count == 10)

        try FileManager.default.removeItem(at: tmpDir)
    }
}

// MARK: - TestID

@Suite("TestID")
struct TestIDTests {

    @Test("returns explicit ID when provided")
    func explicitID() {
        let id = TestID.make("custom-id")
        #expect(id == "custom-id")
    }

    @Test("generated ID contains double-colon separators and is non-empty")
    func generatedIDStructure() {
        let id = TestID.make()
        #expect(!id.isEmpty)
        #expect(id.contains("::"))
    }
}

// MARK: - HeartbeatTrait

/// Runs `body` inside `HeartbeatTrait.provideScope` for the current test,
/// recording every emitted event.
private func runTraitScope(
    testID: String? = nil,
    sink: RecordingSink,
    body: @escaping @Sendable () async throws -> Void
) async throws {
    let test = try #require(Test.current)
    let trait = HeartbeatTrait(
        testID: testID,
        metadata: ["kind": "trait-test"],
        config: HeartbeatConfig(failureMode: .throwError),
        sink: sink
    )
    try await trait.provideScope(for: test, testCase: Test.Case.current, performing: body)
}

@Suite("HeartbeatTrait")
struct HeartbeatTraitTests {

    struct BodyError: Error {}

    @Test("passing test emits start and done under Test.id")
    func passingTestEmitsStartAndDone() async throws {
        let sink = RecordingSink()
        try await runTraitScope(sink: sink) {}

        let test = try #require(Test.current)
        #expect(sink.events.map(\.phase) == [HeartbeatPhase.start, HeartbeatPhase.done])
        #expect(sink.events.allSatisfy { $0.testID == test.id.description })
        #expect(sink.events.allSatisfy { $0.metadata["kind"] == "trait-test" })
    }

    @Test("default testID includes the suite, so same-named tests in different suites differ")
    func defaultTestIDIncludesSuite() async throws {
        let sink = RecordingSink()
        try await runTraitScope(sink: sink) {}

        let testID = try #require(sink.events.first?.testID)
        #expect(testID.contains("HeartbeatTraitTests"))
        #expect(testID.contains("defaultTestIDIncludesSuite()"))
    }

    @Test("explicit testID is used as the base")
    func explicitTestID() async throws {
        let sink = RecordingSink()
        try await runTraitScope(testID: "custom-id", sink: sink) {}

        #expect(sink.events.map(\.testID) == ["custom-id", "custom-id"])
    }

    @Test("each parameterized case gets a distinct testID", arguments: [1, 2])
    func parameterizedCasesAreDistinct(value: Int) async throws {
        let first = RecordingSink()
        let second = RecordingSink()
        try await runTraitScope(sink: first) {}
        try await runTraitScope(sink: second) {}

        let test = try #require(Test.current)
        let firstID = try #require(first.events.first?.testID)
        let secondID = try #require(second.events.first?.testID)
        #expect(firstID != secondID)
        #expect(firstID.hasPrefix("\(test.id.description)#"))
        #expect(secondID.hasPrefix("\(test.id.description)#"))
    }

    @Test("heartbeatID appends the case token only for parameterized cases")
    func heartbeatIDRule() throws {
        let id = try #require(Test.current).id
        #expect(HeartbeatTrait.heartbeatID(explicitTestID: nil, testID: id, isParameterizedCase: false) == id.description)
        #expect(HeartbeatTrait.heartbeatID(explicitTestID: "x", testID: id, isParameterizedCase: false) == "x")
        #expect(HeartbeatTrait.heartbeatID(explicitTestID: "x", testID: id, isParameterizedCase: true, caseToken: { "T" }) == "x#T")
    }

    @Test("Heartbeat.current lets the body beat under the trait testID")
    func bodyBeatsThroughCurrent() async throws {
        #expect(Heartbeat.current == nil)
        let sink = RecordingSink()
        try await runTraitScope(sink: sink) {
            let current = try #require(Heartbeat.current)
            try current.beat("step-1")
            var progress = ProgressReporter(heartbeat: current, minimumInterval: .zero)
            try progress.every(phase: "step-2")
        }
        #expect(Heartbeat.current == nil)

        #expect(sink.events.map(\.phase) == [HeartbeatPhase.start, "step-1", "step-2", HeartbeatPhase.done])
        #expect(Set(sink.events.map(\.testID)).count == 1)
    }

    @Test("thrown error emits failed with error metadata and is rethrown")
    func thrownErrorEmitsFailed() async throws {
        let sink = RecordingSink()
        await #expect(throws: BodyError.self) {
            try await runTraitScope(sink: sink) { throw BodyError() }
        }

        #expect(sink.events.map(\.phase) == [HeartbeatPhase.start, HeartbeatPhase.failed])
        #expect(sink.events.last?.metadata["error"] != nil)
    }

    @Test("recorded failing issue emits failed with issueCount")
    func recordedIssueEmitsFailed() async throws {
        let sink = RecordingSink()
        let test = try #require(Test.current)
        // The outer handler drops the intentional issues after the trait has observed them.
        let suppressIssues: IssueHandlingTrait = .filterIssues { _ in false }
        try await suppressIssues.provideScope(for: test, testCase: Test.Case.current) {
            try await runTraitScope(sink: sink) {
                Issue.record("intentional failure 1")
                Issue.record("intentional failure 2")
            }
        }

        #expect(sink.events.map(\.phase) == [HeartbeatPhase.start, HeartbeatPhase.failed])
        #expect(sink.events.last?.metadata["issueCount"] == "2")
    }

    @Test("warning issue does not turn done into failed")
    func warningIssueKeepsDone() async throws {
        let sink = RecordingSink()
        let test = try #require(Test.current)
        let suppressIssues: IssueHandlingTrait = .filterIssues { _ in false }
        try await suppressIssues.provideScope(for: test, testCase: Test.Case.current) {
            try await runTraitScope(sink: sink) {
                Issue.record("intentional warning", severity: .warning)
            }
        }

        #expect(sink.events.map(\.phase) == [HeartbeatPhase.start, HeartbeatPhase.done])
    }

    @Test("known issue does not turn done into failed")
    func knownIssueKeepsDone() async throws {
        let sink = RecordingSink()
        try await runTraitScope(sink: sink) {
            withKnownIssue {
                Issue.record("intentional known issue")
            }
        }

        #expect(sink.events.map(\.phase) == [HeartbeatPhase.start, HeartbeatPhase.done])
    }

    @Test("cancellation emits cancelled")
    func cancellationEmitsCancelled() async throws {
        let sink = RecordingSink()
        await #expect(throws: CancellationError.self) {
            try await runTraitScope(sink: sink) { throw CancellationError() }
        }

        #expect(sink.events.map(\.phase) == [HeartbeatPhase.start, HeartbeatPhase.cancelled])
    }

    @Test("trait factory creates with default config")
    func traitFactory() {
        let trait = HeartbeatTrait()
        #expect(trait.testID == nil)
        #expect(trait.metadata.isEmpty)
        #expect(trait.config.isEnabled)
    }

    @Test("trait factory creates with custom testID")
    func traitFactoryCustom() {
        let trait = HeartbeatTrait(testID: "custom", metadata: ["a": "b"])
        #expect(trait.testID == "custom")
        #expect(trait.metadata["a"] == "b")
    }
}

// MARK: - Isolation

@MainActor
final class MainActorCounter {
    var value = 0
}

@Suite("withPhase isolation")
struct WithPhaseIsolationTests {

    @MainActor
    @Test("Heartbeat.withPhase accepts a closure capturing main-actor state")
    func heartbeatWithPhaseOnMainActor() async throws {
        let counter = MainActorCounter()
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "main-actor", sink: sink)

        try await hb.withPhase("work") { counter.value += 1 }

        #expect(counter.value == 1)
        #expect(sink.events.map(\.phase) == ["work", "work:done"])
    }

    @MainActor
    @Test("ProgressReporter.withPhase accepts a closure capturing main-actor state")
    func progressReporterWithPhaseOnMainActor() async throws {
        let counter = MainActorCounter()
        let sink = RecordingSink()
        var progress = try ProgressReporter(testID: "main-actor", sink: sink)

        try await progress.withPhase("work") { counter.value += 1 }

        #expect(counter.value == 1)
        #expect(sink.events.map(\.phase) == [HeartbeatPhase.start, "work", "work:done"])
    }
}

// MARK: - HeartbeatClock

@Suite("HeartbeatClock")
struct HeartbeatClockTests {

    @Test("event monotonicNanoseconds comes from HeartbeatClock")
    func eventUsesHeartbeatClock() throws {
        let sink = RecordingSink()
        let hb = Heartbeat(testID: "clock", sink: sink)

        let before = try HeartbeatClock.now()
        try hb.beat("check")
        let after = try HeartbeatClock.now()

        let event = try #require(sink.events.first)
        #expect(before <= event.monotonicNanoseconds)
        #expect(event.monotonicNanoseconds <= after)
    }

#if canImport(Darwin)
    @Test("on Darwin the clock is CLOCK_UPTIME_RAW")
    func darwinClockIsUptimeRaw() throws {
        let before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let value = try HeartbeatClock.now()
        let after = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        #expect(before <= value)
        #expect(value <= after)
    }
#endif
}
