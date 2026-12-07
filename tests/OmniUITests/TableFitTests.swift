import XCTest
@testable import OmniUI

/// The composed table's columns, fitted once for the header and every row.
final class TableFitTests: XCTestCase {
    private func column(_ width: Double? = nil, min: Double? = nil) -> TableColumnSpec {
        TableColumnSpec(id: UUID().uuidString, title: "", width: width, minWidth: min, sortKey: nil, isCompact: false)
    }

    func testFlexibleColumnsShareWhatSetWidthsLeave() {
        let widths = TableFit.widths([column(), column(100), column()], room: 500, canScroll: true)
        XCTAssertEqual(widths, [200, 100, 200])
    }

    func testTooWideGivesInProportionDownToTheLeast() {
        // 150 + 200 = 350 in 250: 100 to give, from 90 and 140 spare.
        let widths = TableFit.widths([column(150), column(200)], room: 250, canScroll: true)
        XCTAssertEqual(widths[0], 150 - 100 * 90 / 230, accuracy: 0.001)
        XCTAssertEqual(widths[1], 200 - 100 * 140 / 230, accuracy: 0.001)
        XCTAssertEqual(widths.reduce(0, +), 250, accuracy: 0.001)
    }

    func testAMinimumIsKept() {
        let widths = TableFit.widths([column(170, min: 170), column(300)], room: 300, canScroll: true)
        XCTAssertEqual(widths[0], 170)
        XCTAssertEqual(widths[1], 130, accuracy: 0.001)
    }

    func testPastTheLeastItScrollsOrShrinks() {
        let columns = [column(170, min: 170), column(), column(84)]
        XCTAssertEqual(TableFit.widths(columns, room: 200, canScroll: true), [170, 60, 60])
        let shrunk = TableFit.widths(columns, room: 200, canScroll: false)
        XCTAssertEqual(shrunk.reduce(0, +), 200, accuracy: 0.001)
    }

    func testASetWidthBelowTheDefaultLeastIsItsOwnLeast() {
        XCTAssertEqual(TableFit.widths([column(24), column()], room: 50, canScroll: true), [24, 60])
    }
}
