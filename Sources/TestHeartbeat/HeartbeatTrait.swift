import Foundation
import Testing

/// A Swift Testing trait that automatically emits heartbeat events
/// around test execution.
///
/// Attach to `@Test` or `@Suite` to get automatic `start`, `done`,
/// `failed`, or `cancelled` lifecycle events without manual calls.
/// While the test runs, `Heartbeat.current` refers to the same heartbeat,
/// so the test body can report progress under the trait's `testID`.
///
/// Each running test case gets its own `testID`:
/// - The base is the explicit `testID`, or `Test.id` (module, suite path,
///   function name, and source location) when none is given.
/// - Each case of a parameterized test appends `#` and a unique token,
///   because Swift Testing exposes no public per-case identifier.
///
/// `done` means the test body returned and recorded no failing issue.
/// `failed` means it threw (`error` metadata) or recorded a failing issue
/// such as a failed `#expect` (`issueCount` metadata).
///
/// ```swift
/// @Test("my test", .heartbeat)
/// func myTest() async throws { ... }
///
/// @Test("benchmark", .heartbeat(metadata: ["kind": "benchmark"]))
/// func benchmark() async throws { ... }
/// ```
public struct HeartbeatTrait: TestTrait, SuiteTrait, TestScoping {

    /// Explicit base `testID`. Use it only on a single test: every test that
    /// receives the same trait value shares the base and therefore one file.
    public let testID: String?
    public let metadata: [String: String]
    public let config: HeartbeatConfig

    private let sink: (any HeartbeatSink)?

    public var isRecursive: Bool { true }

    public init(
        testID: String? = nil,
        metadata: [String: String] = [:],
        config: HeartbeatConfig = .fromEnvironment()
    ) {
        self.init(testID: testID, metadata: metadata, config: config, sink: nil)
    }

    init(
        testID: String?,
        metadata: [String: String],
        config: HeartbeatConfig,
        sink: (any HeartbeatSink)?
    ) {
        self.testID = testID
        self.metadata = metadata
        self.config = config
        self.sink = sink
    }

    public func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        // Skip suite-level scope — only emit heartbeats for individual tests.
        guard !test.isSuite else {
            try await function()
            return
        }

        let id = Self.heartbeatID(
            explicitTestID: testID,
            testID: test.id,
            isParameterizedCase: testCase?.isParameterized ?? false
        )
        let hb = Heartbeat(testID: id, metadata: metadata, config: config, sink: sink)

        // Failing issues (for example a failed `#expect`) do not throw, so they
        // are observed through Swift Testing's issue handling and passed through unchanged.
        let failures = FailureIssueCounter()
        let issueObserver: IssueHandlingTrait = .compactMapIssues { issue in
            if issue.isFailure {
                failures.increment()
            }
            return issue
        }

        try hb.beat(HeartbeatPhase.start)
        do {
            try await Heartbeat.$current.withValue(hb) {
                try await issueObserver.provideScope(
                    for: test,
                    testCase: testCase,
                    performing: function
                )
            }
        } catch is CancellationError {
            do {
                try hb.cancel()
            } catch {
                // Suppress heartbeat failure to preserve the cancellation.
            }
            throw CancellationError()
        } catch {
            do {
                try hb.fail(metadata: ["error": String(describing: error)])
            } catch {
                // Suppress heartbeat failure to preserve the original test error.
            }
            throw error
        }

        let failureCount = failures.count
        if failureCount > 0 {
            try hb.fail(metadata: ["issueCount": String(failureCount)])
        } else {
            try hb.finish()
        }
    }

    /// Build the heartbeat `testID` for one running test case.
    static func heartbeatID(
        explicitTestID: String?,
        testID: Test.ID,
        isParameterizedCase: Bool,
        caseToken: () -> String = { UUID().uuidString }
    ) -> String {
        let base = explicitTestID ?? testID.description
        guard isParameterizedCase else { return base }
        return "\(base)#\(caseToken())"
    }
}

// MARK: - Trait Factory

extension TestTrait where Self == HeartbeatTrait {

    /// Attach automatic heartbeat lifecycle events to a test.
    public static var heartbeat: HeartbeatTrait {
        HeartbeatTrait()
    }

    /// Attach automatic heartbeat lifecycle events with custom configuration.
    public static func heartbeat(
        testID: String? = nil,
        metadata: [String: String] = [:],
        config: HeartbeatConfig = .fromEnvironment()
    ) -> HeartbeatTrait {
        HeartbeatTrait(testID: testID, metadata: metadata, config: config)
    }
}

extension SuiteTrait where Self == HeartbeatTrait {

    /// Attach automatic heartbeat lifecycle events to all tests in a suite.
    public static var heartbeat: HeartbeatTrait {
        HeartbeatTrait()
    }

    /// Attach automatic heartbeat lifecycle events with custom configuration.
    ///
    /// There is no `testID` parameter: each test in the suite derives its own
    /// `testID` from `Test.id`, so tests never share a heartbeat file.
    public static func heartbeat(
        metadata: [String: String] = [:],
        config: HeartbeatConfig = .fromEnvironment()
    ) -> HeartbeatTrait {
        HeartbeatTrait(metadata: metadata, config: config)
    }
}
