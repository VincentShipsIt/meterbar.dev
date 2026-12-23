import Foundation
import MeterBarShared
import XCTest
@testable import MeterBar

/// Fixtures shared by the `CursorLocalService` test classes.
class CursorLocalServiceTestCase: XCTestCase {
    func decodeSummary(_ json: String) throws -> CursorUsageSummaryResponse {
        try JSONDecoder().decode(CursorUsageSummaryResponse.self, from: Data(json.utf8))
    }
}
