import Testing
@testable import PhotoCore

/// Background analyses must not start by themselves inside the test runner: Vision then waits
/// forever for threads the parallel tests hold, and the run hangs.
@Test func backgroundAnalysesKnowTheyAreUnderTests() {
    #expect(JobRunner.underTests)
}
