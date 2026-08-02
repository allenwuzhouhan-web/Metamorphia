import XCTest
@testable import MetamorphiaToolProtocol

/// The scope line exists because a calendar tool answered "anything else in
/// August?" from its default seven-day window and the model relayed that as
/// "that's all I have in August". These assertions pin the properties that
/// make that failure impossible to repeat: the coverage is stated, the
/// position is fixed, and a partial answer says so in words the model cannot
/// read as completeness.
final class ToolResultScopeTests: XCTestCase {

    func testScopeLineComesFirstAndNamesWhatWasSearched() {
        let report = ToolResultScope(
            searched: "2026-08-02 → 2026-08-08 (7 days), all calendars",
            found: 2,
            shown: 2
        ).report(["• Aug 2 · iGEM Experiment", "• Aug 3 · Renewed start"])

        let first = report.components(separatedBy: "\n")[0]
        XCTAssertTrue(first.hasPrefix("SCOPE — "), "the scope line must open the result: \(first)")
        XCTAssertTrue(first.contains("2026-08-02 → 2026-08-08 (7 days), all calendars"))
        XCTAssertTrue(report.contains("• Aug 2 · iGEM Experiment"))
    }

    func testACompleteResultStillWarnsAgainstOverclaiming() {
        let line = ToolResultScope(searched: "7 days", found: 2, shown: 2).line()
        XCTAssertTrue(line.contains("all shown"))
        // The exact failure mode: everything the window held was returned, and
        // the model concluded that meant everything that exists.
        XCTAssertTrue(line.contains("anything outside it was not examined"))
        XCTAssertFalse(line.contains("INCOMPLETE"))
    }

    func testATruncatedResultIsLabelledIncompleteWithTheShortfall() {
        let line = ToolResultScope(
            searched: "Spotlight under /Users/x for \"invoice\"",
            found: 214,
            shown: 15
        ).line()
        XCTAssertTrue(line.contains("214 match(es), 15 shown"))
        XCTAssertTrue(line.contains("INCOMPLETE"))
        XCTAssertTrue(line.contains("199 more match(es) exist"))
        XCTAssertTrue(line.contains("Do not say or imply this is everything"))
    }

    func testAnEmptyResultStillDeclaresItsScope() {
        let report = ToolResultScope(
            searched: "2026-08-02 → 2026-08-08 (7 days), all calendars",
            found: 0,
            shown: 0,
            excluded: "any date outside that range"
        ).report([], empty: "No events in this range.")

        XCTAssertTrue(report.hasPrefix("SCOPE — "))
        XCTAssertTrue(report.contains("0 matches"))
        XCTAssertTrue(report.contains("not searched: any date outside that range"))
        XCTAssertTrue(report.hasSuffix("No events in this range."))
    }

    func testExclusionsAreNamedWhenGiven() {
        let line = ToolResultScope(
            searched: "every reminder list for incomplete reminders",
            found: 5, shown: 5,
            excluded: "completed reminders"
        ).line()
        XCTAssertTrue(line.contains("not searched: completed reminders"))
    }
}
