// Liveness: the capture a face check needs to show a live person is in front of the phone, as
// attestation (OmniKeychain) shows a real device is. A front camera on a screen of its own: each
// frame's face, a recording handed over in chunks as it's made, and the guide liveness checks share,
// drawn as the app says (an oval for the face to fill, a prompt, colours flashed on the face).
//
// The capture only. The check is the app's: whose service judges it, what is sent there and when, and
// what passing means. Nothing here knows a vendor. Its faces are for fitting a face to a guide, not
// face tracking in general; it isn't a photo (OmniCamera), a video camera or a scanner.
//
// iOS: AVFoundation, Vision and AVAssetWriter (apple/). Android: Camera2, android.media.FaceDetector and
// MediaCodec's VP8, in WebM (android/, src/ui/android/OmniLiveness.java): its detector finds the eyes,
// and the rest of the face is put round them (EyesFace.swift). Elsewhere it isn't built: `isAvailable` is
// false and `open` gives nothing.

import Foundation

public struct LivePoint: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct LiveRect: Sendable, Equatable {
    public var left: Double
    public var top: Double
    public var width: Double
    public var height: Double
    public init(left: Double, top: Double, width: Double, height: Double) {
        self.left = left
        self.top = top
        self.width = width
        self.height = height
    }
}

/// A face in one frame, in the recording's pixels: top-left origin, mirrored as the front camera
/// records it.
public struct LiveFace: Sendable, Equatable {
    /// The detector's box around the face.
    public var box: LiveRect
    /// The eye further left in the frame, and the other.
    public var leftEye: LivePoint
    public var rightEye: LivePoint
    public var nose: LivePoint
    public var mouth: LivePoint
    /// The face's outline's leftmost and rightmost.
    public var leftmost: Double
    public var rightmost: Double

    public init(box: LiveRect, leftEye: LivePoint, rightEye: LivePoint, nose: LivePoint, mouth: LivePoint,
                leftmost: Double, rightmost: Double) {
        self.box = box
        self.leftEye = leftEye
        self.rightEye = rightEye
        self.nose = nose
        self.mouth = mouth
        self.leftmost = leftmost
        self.rightmost = rightmost
    }
}

public enum LiveFaces: Sendable, Equatable {
    case none
    case several
    case one(LiveFace)
}

/// What the app draws over the picture.
public struct LiveOverlay: Sendable, Equatable {
    public var prompt: String
    /// The oval the face is to fill, in the recording's pixels; outside it the screen is white.
    public var oval: LiveRect?
    /// How near the face is to filling it, 0 to 1: drawn round the oval.
    public var progress: Double
    /// A colour over the whole screen, lighting the face (red, green, blue, each 0–255).
    public var wash: [Int]?
    /// The colour before it, shown below `wash` as it wipes down.
    public var washBefore: [Int]?
    /// How far down the wipe has come, 0 to 1: 1 is all `wash`.
    public var wipe: Double

    public init(prompt: String, oval: LiveRect? = nil, progress: Double = 0, wash: [Int]? = nil, washBefore: [Int]? = nil,
                wipe: Double = 1) {
        self.prompt = prompt
        self.oval = oval
        self.progress = progress
        self.wash = wash
        self.washBefore = washBefore
        self.wipe = wipe
    }
}

public struct LiveCameraOptions: Sendable, Equatable {
    /// The recording's size, portrait: the camera's 4:3, upright.
    public var width: Int
    public var height: Int
    public var framesPerSecond: Int
    /// About how long each chunk of the recording is.
    public var chunkSeconds: Int
    public var bitRate: Int
    /// The close button's spoken name.
    public var closeLabel: String

    public init(width: Int = 480, height: Int = 640, framesPerSecond: Int = 30, chunkSeconds: Int = 1, bitRate: Int = 1_000_000,
                closeLabel: String = "Close") {
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
        self.chunkSeconds = chunkSeconds
        self.bitRate = bitRate
        self.closeLabel = closeLabel
    }
}

public enum LiveCameraFailure: Error, Sendable, Equatable {
    /// The person said no to the camera, now or before.
    case denied
    /// No front camera, or it wouldn't start.
    case unavailable
    /// The recording failed.
    case failed
}

public enum LiveCameraEvent: Sendable, Equatable {
    /// The camera is running: frames follow.
    case started
    case faces(LiveFaces)
    /// A chunk of the recording: the file's header (the same each time) and the chunk. The first goes
    /// after the header; the others don't need it. iOS's is H.264 in fragmented MP4; Android's VP8 in
    /// live WebM, a cluster a chunk, as a browser streams it.
    case chunk(header: Data, segment: Data)
    /// The recording's last chunk has been handed over.
    case recordingFinished
    /// The screen refreshed: for what changes with time.
    case tick
    /// The person closed it.
    case cancelled
    /// The app went to the background, or a call came: the camera stopped.
    case interrupted
    case failed(LiveCameraFailure)
}

/// The open screen. `close()` takes it away; nothing is sent after.
@MainActor public protocol LiveCameraSession: AnyObject {
    func update(_ overlay: LiveOverlay)
    /// From the next frame.
    func startRecording()
    /// The last chunk is handed over, then `recordingFinished`.
    func finishRecording()
    func close()
}

public enum LiveCamera {
    /// Whether this platform has it.
    public static var isAvailable: Bool { platformLiveCameraAvailable }

    /// The screen, over the app, the front camera starting. Nothing where it isn't available.
    @MainActor public static func open(_ options: LiveCameraOptions = LiveCameraOptions(), overlay: LiveOverlay,
                                       onEvent: @escaping @MainActor (LiveCameraEvent) -> Void) -> (any LiveCameraSession)? {
        openPlatformLiveCamera(options, overlay: overlay, onEvent: onEvent)
    }
}
