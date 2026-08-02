import XCTest
@testable import MetamorphiaPerception

/// Base class for every suite in this bundle. `PerceptionRuntime.host`
/// crashes by design when nothing has bootstrapped it, and XCTest runs
/// suites in nondeterministic order — so any suite that transitively
/// touches a perception singleton must not depend on another suite having
/// bootstrapped first. XCTest calls `+setUp` once per class before any of
/// its tests, making inheritance from this base sufficient on every path.
class PerceptionTestCase: XCTestCase {
    override class func setUp() {
        super.setUp()
        PerceptionRuntime.bootstrapForTests()
    }
}
