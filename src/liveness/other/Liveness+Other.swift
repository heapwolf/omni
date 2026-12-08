#if !os(iOS) && !os(Android)
// Not built here: macOS, Linux and Windows have no live camera.

let platformLiveCameraAvailable = false

@MainActor func openPlatformLiveCamera(_ options: LiveCameraOptions, overlay: LiveOverlay,
                                       onEvent: @escaping @MainActor (LiveCameraEvent) -> Void) -> (any LiveCameraSession)? {
    nil
}
#endif
