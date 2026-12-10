#if os(Android)
// Android's liveness capture: src/ui/android/OmniLiveness.java (Camera2; each frame turned upright and
// mirrored; MediaCodec's VP8; android.media.FaceDetector's eyes; a full-screen dialog over the app),
// through JNIBridge.c. Java posts all it says to the main thread, in the order it says it, so the
// last frame comes before `recordingFinished`. The frames are put into WebM here (WebM.swift), a
// cluster a chunk: what a browser streams.

import CAndroid
import Foundation

let platformLiveCameraAvailable = true

@MainActor func openPlatformLiveCamera(_ options: LiveCameraOptions, overlay: LiveOverlay,
                                       onEvent: @escaping @MainActor (LiveCameraEvent) -> Void) -> (any LiveCameraSession)? {
    let camera = AndroidLiveCamera(options: options, onEvent: onEvent)
    AndroidLiveCamera.open[camera.handle] = camera
    guard omni_jni_liveness_open(camera.handle, Int32(options.width), Int32(options.height),
                                   Int32(options.framesPerSecond), Int32(options.bitRate), options.closeLabel) == 1 else {
        AndroidLiveCamera.open[camera.handle] = nil
        return nil
    }
    let s = options.style
    if let family = s.fontFamily {
        omni_jni_liveness_style(camera.handle, Int32(s.background), Int32(s.ink), Int32(s.track), Int32(s.progress),
                                  s.ringWidth, family)
    } else {
        omni_jni_liveness_style(camera.handle, Int32(s.background), Int32(s.ink), Int32(s.track), Int32(s.progress),
                                  s.ringWidth, nil)
    }
    camera.update(overlay)
    return camera
}

@MainActor
final class AndroidLiveCamera: LiveCameraSession {
    /// The open ones, by the handle Java names them by.
    static var open: [Int64: AndroidLiveCamera] = [:]
    private static var next: Int64 = 1

    let handle: Int64
    private let options: LiveCameraOptions
    private var onEvent: (@MainActor (LiveCameraEvent) -> Void)?
    private var webm: LiveWebM

    init(options: LiveCameraOptions, onEvent: @escaping @MainActor (LiveCameraEvent) -> Void) {
        handle = Self.next
        Self.next += 1
        self.options = options
        self.onEvent = onEvent
        webm = LiveWebM(width: options.width, height: options.height,
                        clusterMilliseconds: Int64(options.chunkSeconds) * 1000)
    }

    func update(_ overlay: LiveOverlay) {
        let oval = overlay.oval
        omni_jni_liveness_overlay(handle, overlay.prompt, oval == nil ? 0 : 1, oval?.left ?? 0, oval?.top ?? 0,
                                    oval?.width ?? 0, oval?.height ?? 0, overlay.progress, Self.rgb(overlay.wash),
                                    Self.rgb(overlay.washBefore ?? overlay.wash), overlay.wipe)
    }

    func startRecording() {
        webm = LiveWebM(width: options.width, height: options.height, clusterMilliseconds: Int64(options.chunkSeconds) * 1000)
        omni_jni_liveness_command(handle, "start")
    }

    func finishRecording() { omni_jni_liveness_command(handle, "finish") }

    func close() {
        guard onEvent != nil else { return }
        onEvent = nil
        Self.open[handle] = nil
        omni_jni_liveness_command(handle, "close")
    }

    // MARK: From Java

    func said(_ kind: Int32) {
        switch kind {
        case 0: emit(.started)
        case 1: emit(.tick)
        case 2: emit(.cancelled)
        case 3: emit(.interrupted)
        case 4: emit(.failed(.denied))
        case 5: emit(.failed(.unavailable))
        case 7:
            if let last = webm.finish() { emit(.chunk(header: webm.header, segment: last)) }
            emit(.recordingFinished)
        default: emit(.failed(.failed))
        }
    }

    func found(_ faces: LiveFaces) { emit(.faces(faces)) }

    func frame(_ data: Data, microseconds: Int64, key: Bool) {
        if let cluster = webm.add(data, at: microseconds / 1000, key: key) {
            emit(.chunk(header: webm.header, segment: cluster))
        }
    }

    private func emit(_ event: LiveCameraEvent) { onEvent?(event) }

    /// 0xRRGGBB, or -1 for none.
    private static func rgb(_ colour: [Int]?) -> Int32 {
        guard let colour, colour.count == 3 else { return -1 }
        let c = colour.map { Int32(max(0, min(255, $0))) }
        return c[0] << 16 | c[1] << 8 | c[2]
    }
}

// MARK: - JNI dispatch: on the main thread (OmniLiveness.java posts each)

@_cdecl("omni_liveness_event")
public func omni_liveness_event(_ handle: Int64, _ kind: Int32) {
    MainActor.assumeIsolated { AndroidLiveCamera.open[handle]?.said(kind) }
}

/// `count` faces; for one, the point between its eyes and their distance apart, in the recording's pixels.
@_cdecl("omni_liveness_faces")
public func omni_liveness_faces(_ handle: Int64, _ count: Int32, _ x: Double, _ y: Double, _ eyes: Double) {
    let faces: LiveFaces = count == 0 ? .none : count > 1 ? .several
        : .one(LiveFace.fromEyes(midpoint: LivePoint(x: x, y: y), distance: eyes))
    MainActor.assumeIsolated { AndroidLiveCamera.open[handle]?.found(faces) }
}

@_cdecl("omni_liveness_frame")
public func omni_liveness_frame(_ handle: Int64, _ bytes: UnsafePointer<UInt8>?, _ length: Int32, _ microseconds: Int64,
                                  _ key: Int32) {
    guard let bytes, length > 0 else { return }
    let data = Data(bytes: bytes, count: Int(length))
    MainActor.assumeIsolated { AndroidLiveCamera.open[handle]?.frame(data, microseconds: microseconds, key: key != 0) }
}
#endif
