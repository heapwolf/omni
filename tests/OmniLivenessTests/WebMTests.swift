import Foundation
import XCTest
@testable import OmniLiveness

/// The live WebM Android's camera streams, read back by a reader of the test's own.
final class WebMTests: XCTestCase {
    /// An element: its ID as written, its size (nil for unknown), and where its body is.
    struct Element {
        let id: UInt32
        let size: Int?
        let body: Range<Int>
    }

    static func vint(_ bytes: [UInt8], _ at: Int, keepMarker: Bool) -> (value: UInt64, length: Int, unknown: Bool) {
        let first = bytes[at]
        var length = 1
        while length <= 8, first & (0x80 >> (length - 1)) == 0 { length += 1 }
        var value = UInt64(keepMarker ? first : first & (0xFF >> length))
        for i in 1..<length { value = value << 8 | UInt64(bytes[at + i]) }
        let unknown = !keepMarker && value == (UInt64(1) << (7 * length)) - 1
        return (value, length, unknown)
    }

    /// The elements one after another in `range`; an unknown size runs to its end.
    static func elements(_ bytes: [UInt8], _ range: Range<Int>) -> [Element] {
        var out: [Element] = []
        var at = range.lowerBound
        while at < range.upperBound {
            let id = vint(bytes, at, keepMarker: true)
            let size = vint(bytes, at + id.length, keepMarker: false)
            let start = at + id.length + size.length
            let end = size.unknown ? range.upperBound : start + Int(size.value)
            out.append(Element(id: UInt32(id.value), size: size.unknown ? nil : Int(size.value), body: start..<end))
            at = end
        }
        return out
    }

    static func uint(_ bytes: [UInt8], _ e: Element) -> UInt64 { bytes[e.body].reduce(0) { $0 << 8 | UInt64($1) } }

    static func child(_ bytes: [UInt8], _ e: Element, _ id: UInt32) -> Element? {
        elements(bytes, e.body).first { $0.id == id }
    }

    func testTheHeaderIsALiveSegmentOfOneVP8Track() throws {
        let webm = LiveWebM(width: 480, height: 640)
        let bytes = [UInt8](webm.header)
        let top = Self.elements(bytes, 0..<bytes.count)
        XCTAssertEqual(top.map(\.id), [0x1A45_DFA3, 0x1853_8067])
        let ebml = top[0]
        XCTAssertEqual(String(decoding: bytes[try XCTUnwrap(Self.child(bytes, ebml, 0x4282)).body], as: UTF8.self), "webm")
        let segment = top[1]
        XCTAssertNil(segment.size, "a live segment's size is unknown")
        let inside = Self.elements(bytes, segment.body)
        XCTAssertEqual(inside.map(\.id), [0x1549_A966, 0x1654_AE6B], "Info and Tracks, then the clusters")
        XCTAssertEqual(Self.uint(bytes, try XCTUnwrap(Self.child(bytes, inside[0], 0x2A_D7B1))), 1_000_000, "milliseconds")
        let track = try XCTUnwrap(Self.child(bytes, inside[1], 0xAE))
        XCTAssertEqual(String(decoding: bytes[try XCTUnwrap(Self.child(bytes, track, 0x86)).body], as: UTF8.self), "V_VP8")
        XCTAssertEqual(Self.uint(bytes, try XCTUnwrap(Self.child(bytes, track, 0x83))), 1, "video")
        let video = try XCTUnwrap(Self.child(bytes, track, 0xE0))
        XCTAssertEqual(Self.uint(bytes, try XCTUnwrap(Self.child(bytes, video, 0xB0))), 480)
        XCTAssertEqual(Self.uint(bytes, try XCTUnwrap(Self.child(bytes, video, 0xBA))), 640)
    }

    func testFramesGoIntoAClusterASecondEachTimedFromItsStart() throws {
        var webm = LiveWebM(width: 480, height: 640)
        var clusters: [Data] = []
        for frame in 0..<75 {
            let time = Int64(frame) * 33
            if let closed = webm.add(Data([UInt8(frame), 0xAB, 0xCD]), at: time, key: frame % 30 == 0) { clusters.append(closed) }
        }
        if let last = webm.finish() { clusters.append(last) }
        XCTAssertNil(webm.finish(), "finished once")

        // The header and the clusters, end to end, read as one stream.
        let stream = [UInt8](webm.header + clusters.reduce(Data(), +))
        let segment = Self.elements(stream, 0..<stream.count)[1]
        let read = Self.elements(stream, segment.body).filter { $0.id == 0x1F43_B675 }
        XCTAssertEqual(read.count, 3)
        var frames = 0
        var starts: [UInt64] = []
        for cluster in read {
            let parts = Self.elements(stream, cluster.body)
            XCTAssertEqual(parts.first?.id, 0xE7, "the cluster's time first")
            let start = Self.uint(stream, parts[0])
            starts.append(start)
            for block in parts.dropFirst() {
                XCTAssertEqual(block.id, 0xA3)
                let b = Array(stream[block.body])
                XCTAssertEqual(b[0], 0x81, "track 1")
                let relative = UInt64(UInt16(b[1]) << 8 | UInt16(b[2]))
                XCTAssertEqual(start + relative, UInt64(frames) * 33)
                XCTAssertEqual(b[3] & 0x80 != 0, frames % 30 == 0, "the keyframes flagged")
                XCTAssertEqual(Array(b[4...]), [UInt8(frames), 0xAB, 0xCD])
                frames += 1
            }
        }
        XCTAssertEqual(frames, 75, "every frame, in order")
        XCTAssertEqual(starts, [0, 1023, 2046], "a new cluster once a second has passed")
    }

    func testATimeGoingBackIsHeldAtTheLast() throws {
        var webm = LiveWebM(width: 480, height: 640)
        XCTAssertNil(webm.add(Data([1]), at: 500, key: true))
        XCTAssertNil(webm.add(Data([2]), at: 400, key: false))
        let cluster = [UInt8](try XCTUnwrap(webm.finish()))
        let parts = Self.elements(cluster, Self.elements(cluster, 0..<cluster.count)[0].body)
        XCTAssertEqual(Self.uint(cluster, parts[0]), 500)
        XCTAssertEqual(parts.dropFirst().map { cluster[$0.body.lowerBound + 2] }, [0, 0], "no block before the one before it")
    }

    func testSizesTakeTheFewestBytesAndNeverLookUnknown() {
        XCTAssertEqual([UInt8](EBML.size(0)), [0x80])
        XCTAssertEqual([UInt8](EBML.size(126)), [0xFE])
        XCTAssertEqual([UInt8](EBML.size(127)), [0x40, 0x7F], "0xFF alone would be unknown")
        XCTAssertEqual([UInt8](EBML.size(300)), [0x41, 0x2C])
        XCTAssertEqual([UInt8](EBML.size(20_000)), [0x20, 0x4E, 0x20])
        XCTAssertEqual([UInt8](EBML.id(0x1A45_DFA3)), [0x1A, 0x45, 0xDF, 0xA3])
        XCTAssertEqual([UInt8](EBML.id(0xA3)), [0xA3])
    }

    func testAFaceFromItsEyesIsAFrontalFaceOfTheirSize() {
        let face = LiveFace.fromEyes(midpoint: LivePoint(x: 240, y: 300), distance: 60)
        XCTAssertEqual(face.leftEye, LivePoint(x: 210, y: 300))
        XCTAssertEqual(face.rightEye, LivePoint(x: 270, y: 300))
        XCTAssertLessThan(face.leftEye.x, face.rightEye.x, "the eye further left first")
        XCTAssertEqual(face.nose.x, 240)
        XCTAssertTrue(face.leftEye.y < face.nose.y && face.nose.y < face.mouth.y && face.mouth.y < face.box.top + face.box.height,
                      "eyes, nose, mouth, chin, downwards")
        XCTAssertEqual(face.box.left + face.box.width / 2, 240, "centred on the eyes")
        XCTAssertEqual(face.leftmost, face.box.left)
        XCTAssertEqual(face.rightmost, face.box.left + face.box.width)
        let near = LiveFace.fromEyes(midpoint: LivePoint(x: 240, y: 300), distance: 120)
        XCTAssertEqual(near.box.width, 2 * face.box.width, "twice as near, twice the size")
    }
}
