// A live WebM stream of one VP8 track, as a browser's MediaRecorder writes one: the header once (EBML,
// a Segment of unknown size, Info, Tracks), then whole Clusters of about a chunk each. No Cues and no
// duration, which only a finished file can have: a reader takes it as it comes. Android's live camera
// hands its recording over in it (MediaMuxer can write WebM only to a file it finishes at the end).
// Plain Swift, so the bytes are tested off the phone.

import Foundation

struct LiveWebM {
    /// EBML, the Segment and its Info and Tracks: what goes before the first cluster.
    let header: Data
    private let clusterMilliseconds: Int64
    private var cluster: (start: Int64, blocks: Data)?
    private var last: Int64 = 0

    init(width: Int, height: Int, clusterMilliseconds: Int64 = 1000) {
        self.clusterMilliseconds = clusterMilliseconds
        let ebml = EBML.element(0x1A45_DFA3,
                                EBML.uint(0x4286, 1) + EBML.uint(0x42F7, 1) + EBML.uint(0x42F2, 4) + EBML.uint(0x42F3, 8)
                                    + EBML.string(0x4282, "webm") + EBML.uint(0x4287, 4) + EBML.uint(0x4285, 2))
        // Milliseconds: every time below is one.
        let info = EBML.element(0x1549_A966,
                                EBML.uint(0x2A_D7B1, 1_000_000) + EBML.string(0x4D80, "omni") + EBML.string(0x5741, "omni"))
        let video = EBML.element(0xE0, EBML.uint(0xB0, UInt64(width)) + EBML.uint(0xBA, UInt64(height)))
        let track = EBML.element(0xAE,
                                 EBML.uint(0xD7, 1) + EBML.uint(0x73C5, 1) + EBML.uint(0x83, 1) + EBML.string(0x86, "V_VP8")
                                     + video)
        header = ebml + EBML.id(0x1853_8067) + EBML.unknownSize + info + EBML.element(0x1654_AE6B, track)
    }

    /// One encoded frame, `milliseconds` into the recording. The cluster it closes, when it starts the next:
    /// a chunk's time on, or as far as a block's 16-bit time can reach.
    mutating func add(_ frame: Data, at milliseconds: Int64, key: Bool) -> Data? {
        let time = max(milliseconds, last)
        last = time
        var closed: Data?
        if let open = cluster, time - open.start >= clusterMilliseconds || time - open.start > Int64(Int16.max) {
            closed = Self.cluster(open)
            cluster = nil
        }
        var open = cluster ?? (time, Data())
        let relative = UInt16(bitPattern: Int16(time - open.start))
        // Track 1; the time from the cluster's; a keyframe's flag; the frame.
        open.blocks += EBML.element(0xA3, Data([0x81, UInt8(relative >> 8), UInt8(relative & 0xFF), key ? 0x80 : 0x00]) + frame)
        cluster = open
        return closed
    }

    /// The cluster still open, if any: the recording's last.
    mutating func finish() -> Data? {
        defer { cluster = nil }
        return cluster.map(Self.cluster)
    }

    private static func cluster(_ open: (start: Int64, blocks: Data)) -> Data {
        EBML.element(0x1F43_B675, EBML.uint(0xE7, UInt64(open.start)) + open.blocks)
    }
}

/// Matroska's bytes: an element is its ID, its body's size as a variable-length integer, and its body.
enum EBML {
    /// A size that says "until the stream ends": a live Segment's.
    static let unknownSize = Data([0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])

    /// An ID as written: its own length marker is part of it.
    static func id(_ id: UInt32) -> Data {
        var bytes: [UInt8] = []
        var rest = id
        repeat {
            bytes.insert(UInt8(rest & 0xFF), at: 0)
            rest >>= 8
        } while rest > 0
        return Data(bytes)
    }

    /// The fewest bytes that hold it, each length's all-ones value kept for "unknown".
    static func size(_ value: Int) -> Data {
        let n = UInt64(value)
        var length = 1
        while length < 8, n >= (UInt64(1) << (7 * length)) - 1 { length += 1 }
        let marked = n | (UInt64(1) << (7 * length))
        return Data((0..<length).reversed().map { UInt8((marked >> (8 * UInt64($0))) & 0xFF) })
    }

    static func element(_ id: UInt32, _ body: Data) -> Data { Self.id(id) + size(body.count) + body }

    static func uint(_ id: UInt32, _ value: UInt64) -> Data {
        var bytes: [UInt8] = []
        var rest = value
        repeat {
            bytes.insert(UInt8(rest & 0xFF), at: 0)
            rest >>= 8
        } while rest > 0
        return element(id, Data(bytes))
    }

    static func string(_ id: UInt32, _ value: String) -> Data { element(id, Data(value.utf8)) }
}
