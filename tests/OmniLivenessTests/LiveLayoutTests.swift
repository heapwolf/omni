import XCTest
@testable import OmniLiveness

/// The liveness screen's layout, shared by iOS and Android (Android's Java mirrors it).
final class LiveLayoutTests: XCTestCase {
    private let aspect = 480.0 / 640.0

    /// A tall phone (iPhone 15), a small one (iPhone SE), and a short wide one.
    private let screens: [(width: Double, height: Double, top: Double, bottom: Double)] = [
        (393, 852, 59, 34), (375, 667, 20, 0), (360, 640, 24, 0), (430, 932, 59, 34),
    ]

    func testThePromptSitsAboveThePictureAndBelowTheCloseButton() {
        for s in screens {
            let l = LiveLayout(width: s.width, height: s.height, top: s.top, bottom: s.bottom, aspect: aspect)
            XCTAssertLessThanOrEqual(l.prompt.top + l.prompt.height, l.picture.top, "the prompt is off the picture, \(s)")
            XCTAssertGreaterThanOrEqual(l.prompt.top, l.close.top + l.close.height, "the prompt is below the close button, \(s)")
            XCTAssertGreaterThanOrEqual(l.close.top, s.top, "the close button is inside the safe area, \(s)")
        }
    }

    func testThePictureKeepsTheRecordingsShapeAndFitsTheScreen() {
        for s in screens {
            let l = LiveLayout(width: s.width, height: s.height, top: s.top, bottom: s.bottom, aspect: aspect)
            XCTAssertEqual(l.picture.width / l.picture.height, aspect, accuracy: 0.0001)
            XCTAssertGreaterThanOrEqual(l.picture.left, 0)
            XCTAssertLessThanOrEqual(l.picture.left + l.picture.width, s.width + 0.0001)
            XCTAssertLessThanOrEqual(l.picture.top + l.picture.height, s.height - s.bottom, "\(s)")
            XCTAssertEqual(l.picture.left + l.picture.width / 2, s.width / 2, accuracy: 0.0001, "centred, \(s)")
            // Big enough to see a face in: most of a phone's width.
            XCTAssertGreaterThan(l.picture.width, s.width * 0.8, "\(s)")
        }
    }

    /// The oval is in the recording's pixels: on the screen it is inside the picture, in proportion.
    func testTheOvalScalesWithThePicture() {
        let l = LiveLayout(width: 393, height: 852, top: 59, bottom: 34, aspect: aspect)
        let whole = l.onScreen(LiveRect(left: 0, top: 0, width: 480, height: 640), recordingWidth: 480)
        XCTAssertEqual(whole.left, l.picture.left, accuracy: 0.0001)
        XCTAssertEqual(whole.top, l.picture.top, accuracy: 0.0001)
        XCTAssertEqual(whole.width, l.picture.width, accuracy: 0.0001)
        XCTAssertEqual(whole.height, l.picture.height, accuracy: 0.0001)
        let oval = l.onScreen(LiveRect(left: 60, top: 80, width: 360, height: 582), recordingWidth: 480)
        XCTAssertEqual(oval.width / oval.height, 360.0 / 582.0, accuracy: 0.0001)
    }

    func testTheDefaultStyleIsTheOldLook() {
        let s = LiveCameraOptions().style
        XCTAssertEqual(s.background, 0xFFFFFF)
        XCTAssertNil(s.fontFamily)
    }
}
