package com.omni;

import android.Manifest;
import android.app.Activity;
import android.app.Application;
import android.app.Dialog;
import android.content.Context;
import android.content.pm.ActivityInfo;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.ImageFormat;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.PathMeasure;
import android.graphics.PorterDuff;
import android.graphics.RectF;
import android.graphics.SurfaceTexture;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CameraMetadata;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.FaceDetector;
import android.media.Image;
import android.media.ImageReader;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.util.Range;
import android.util.Size;
import android.util.TypedValue;
import android.view.Choreographer;
import android.view.Gravity;
import android.view.Surface;
import android.view.TextureView;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.widget.FrameLayout;
import android.widget.ImageButton;
import android.widget.TextView;
import java.nio.ByteBuffer;
import java.nio.ShortBuffer;
import java.util.Arrays;
import java.util.HashMap;

/// OmniLiveness's Android side (src/liveness/android/Liveness+Android.swift): a liveness check's capture,
/// the front camera on a screen of its own, each frame's face, and the recording, all from the platform alone.
///
/// - Camera2 gives the preview (a TextureView, which the camera turns and mirrors itself) and each frame
///   (an ImageReader's YUV), at the sensor's 640×480.
/// - Each frame is turned upright and mirrored here, into the recording's 480×640, so the faces, the oval
///   and the video are in the one picture the person sees.
/// - Its faces: android.media.FaceDetector, on every other frame, at half size: the point between the eyes
///   and their distance apart (the Swift side puts the rest of the face round them: EyesFace.swift).
/// - The recording: MediaCodec's VP8, a keyframe a second; the frames go to Swift, which makes WebM of
///   them (WebM.swift).
///
/// What it says goes to Swift on the main thread, posted in order. One recording an opening.
public final class OmniLiveness {
    /// OmniEventBridge.onRequestPermissionsResult's: the camera, asked for here.
    public static final int PERMISSION_REQUEST = 41010;

    // What it says: Liveness+Android.swift's `said`.
    private static final int STARTED = 0, TICK = 1, CANCELLED = 2, INTERRUPTED = 3, DENIED = 4, UNAVAILABLE = 5,
        FAILED = 6, FINISHED = 7;

    static native void nativeEvent(long handle, int kind);
    static native void nativeFaces(long handle, int count, double x, double y, double eyes);
    static native void nativeFrame(long handle, byte[] data, long microseconds, boolean key);

    private static final HashMap<Long, OmniLiveness> open = new HashMap<>();
    /// The one waiting on the camera's permission.
    private static OmniLiveness asking;

    // MARK: From Swift, on the main thread

    /// The screen, over the app; the camera starts once it may. False with no front camera.
    public static boolean open(Activity activity, long handle, int width, int height, int fps, int bitRate,
                               String closeLabel) {
        OmniLiveness camera = new OmniLiveness(activity, handle, width, height, fps, bitRate, closeLabel);
        return camera.show();
    }

    public static void overlay(long handle, String prompt, boolean hasOval, double left, double top, double width,
                               double height, double progress, int wash, int washBefore, double wipe) {
        OmniLiveness camera = open.get(handle);
        if (camera == null) return;
        camera.prompt.setText(prompt);
        camera.prompt.setContentDescription(prompt);
        camera.oval = hasOval ? new RectF((float) left, (float) top, (float) (left + width), (float) (top + height)) : null;
        camera.progress = (float) Math.max(0, Math.min(1, progress));
        camera.wash = wash;
        camera.washBefore = washBefore;
        camera.wipe = (float) Math.max(0, Math.min(1, wipe));
        camera.guide.invalidate();
        camera.washView.invalidate();
    }

    /// "start" (recording, from the next frame), "finish" (its last frames, then FINISHED), "close".
    public static void command(long handle, String what) {
        OmniLiveness camera = open.get(handle);
        if (camera == null) return;
        switch (what) {
            case "start": camera.startRecording(); break;
            case "finish": camera.finishRecording(); break;
            case "close": camera.close(); break;
            default: break;
        }
    }

    /// From OmniEventBridge.onRequestPermissionsResult.
    public static void permissionResult(boolean granted) {
        OmniLiveness camera = asking;
        asking = null;
        if (camera == null || camera.closed) return;
        if (granted) camera.startCamera();
        else camera.say(DENIED);
    }

    // MARK: The session

    private final Activity activity;
    private final long handle;
    /// The recording's, portrait; the sensor's is the same turned a quarter.
    private final int width, height, fps, bitRate;
    private final String closeLabel;
    private final Handler main = new Handler(Looper.getMainLooper());
    private volatile boolean closed;
    private String cameraId;

    private Dialog dialog;
    private TextureView preview;
    private Guide guide;
    private Wash washView;
    private TextView prompt;
    private int previousOrientation;
    private Choreographer.FrameCallback ticker;
    private Application.ActivityLifecycleCallbacks lifecycle;

    // The overlay, in the recording's pixels.
    private RectF oval;
    private float progress;
    private int wash = -1, washBefore = -1;
    private float wipe = 1;

    private HandlerThread cameraThread, framesThread, facesThread;
    private Handler cameraHandler, framesHandler, facesHandler;
    private CameraDevice device;
    private CameraCaptureSession session;
    private ImageReader reader;
    private int sensorOrientation;

    // On the frames thread alone.
    private byte[] planeY = new byte[0], planeU = new byte[0], planeV = new byte[0];
    private byte[] y, u, v;
    private long lastFrame = Long.MIN_VALUE;
    private int frameCount;
    private MediaCodec codec;
    private boolean recording, finished;
    private long firstFrame = -1, lastMicroseconds;

    // The faces thread's, and the frames thread's while it isn't looking.
    private volatile boolean looking;
    private Bitmap small;
    private short[] smallPixels;
    private FaceDetector detector;

    private OmniLiveness(Activity activity, long handle, int width, int height, int fps, int bitRate, String closeLabel) {
        this.activity = activity;
        this.handle = handle;
        this.width = width;
        this.height = height;
        this.fps = Math.max(1, fps);
        this.bitRate = bitRate;
        this.closeLabel = closeLabel;
    }

    private boolean show() {
        cameraId = frontCamera();
        if (cameraId == null) return false;
        open.put(handle, this);

        Screen screen = new Screen(activity);
        dialog = new Dialog(activity, android.R.style.Theme_DeviceDefault_Light_NoActionBar_Fullscreen);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);
        dialog.setContentView(screen);
        dialog.setOnCancelListener(d -> say(CANCELLED));
        Window window = dialog.getWindow();
        if (window != null) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
            window.setLayout(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT);
        }
        previousOrientation = activity.getRequestedOrientation();
        activity.setRequestedOrientation(ActivityInfo.SCREEN_ORIENTATION_PORTRAIT);
        dialog.show();

        ticker = new Choreographer.FrameCallback() {
            @Override public void doFrame(long frameTimeNanos) {
                if (closed) return;
                say(TICK);
                Choreographer.getInstance().postFrameCallback(this);
            }
        };
        Choreographer.getInstance().postFrameCallback(ticker);

        if (activity.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            startCamera();
        } else {
            asking = this;
            activity.requestPermissions(new String[]{ Manifest.permission.CAMERA }, PERMISSION_REQUEST);
        }
        return true;
    }

    private String frontCamera() {
        CameraManager manager = (CameraManager) activity.getSystemService(Context.CAMERA_SERVICE);
        try {
            for (String id : manager.getCameraIdList()) {
                Integer facing = manager.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING);
                if (facing != null && facing == CameraMetadata.LENS_FACING_FRONT) return id;
            }
        } catch (CameraAccessException | RuntimeException e) {
            return null;
        }
        return null;
    }

    /// Once the camera may be used: the threads, the encoder ahead of the recording (its start takes a
    /// while), and the camera once the preview has a surface.
    private void startCamera() {
        // A pause from here on is the app put away or a call: the recording has a gap.
        lifecycle = new Application.ActivityLifecycleCallbacks() {
            @Override public void onActivityPaused(Activity a) { if (a == activity) say(INTERRUPTED); }
            @Override public void onActivityCreated(Activity a, Bundle b) {}
            @Override public void onActivityStarted(Activity a) {}
            @Override public void onActivityResumed(Activity a) {}
            @Override public void onActivityStopped(Activity a) {}
            @Override public void onActivitySaveInstanceState(Activity a, Bundle b) {}
            @Override public void onActivityDestroyed(Activity a) {}
        };
        activity.getApplication().registerActivityLifecycleCallbacks(lifecycle);

        cameraThread = new HandlerThread("omni.liveness");
        framesThread = new HandlerThread("omni.liveness.frames");
        facesThread = new HandlerThread("omni.liveness.faces");
        cameraThread.start();
        framesThread.start();
        facesThread.start();
        cameraHandler = new Handler(cameraThread.getLooper());
        framesHandler = new Handler(framesThread.getLooper());
        facesHandler = new Handler(facesThread.getLooper());
        framesHandler.post(this::prepareEncoder);

        if (preview.isAvailable()) {
            openCamera();
        } else {
            preview.setSurfaceTextureListener(new TextureView.SurfaceTextureListener() {
                @Override public void onSurfaceTextureAvailable(SurfaceTexture t, int w, int h) { openCamera(); }
                @Override public void onSurfaceTextureSizeChanged(SurfaceTexture t, int w, int h) {}
                @Override public boolean onSurfaceTextureDestroyed(SurfaceTexture t) { return true; }
                @Override public void onSurfaceTextureUpdated(SurfaceTexture t) {}
            });
        }
    }

    private void openCamera() {
        if (closed) return;
        CameraManager manager = (CameraManager) activity.getSystemService(Context.CAMERA_SERVICE);
        try {
            CameraCharacteristics traits = manager.getCameraCharacteristics(cameraId);
            Integer orientation = traits.get(CameraCharacteristics.SENSOR_ORIENTATION);
            sensorOrientation = orientation == null ? 270 : orientation;
            // The sensor's landscape, turned a quarter, is the recording: a sensor already upright isn't
            // a phone's front camera.
            StreamConfigurationMap map = traits.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            Size sensor = new Size(height, width);
            if (map == null || (sensorOrientation != 90 && sensorOrientation != 270)
                    || !Arrays.asList(map.getOutputSizes(ImageFormat.YUV_420_888)).contains(sensor)
                    || !Arrays.asList(map.getOutputSizes(SurfaceTexture.class)).contains(sensor)) {
                say(UNAVAILABLE);
                return;
            }
            Range<Integer> range = frameRange(traits.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES));
            int[] focusModes = traits.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES);
            boolean continuousFocus = false;
            if (focusModes != null) {
                for (int mode : focusModes) {
                    if (mode == CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO) continuousFocus = true;
                }
            }
            final boolean focus = continuousFocus;

            SurfaceTexture texture = preview.getSurfaceTexture();
            texture.setDefaultBufferSize(sensor.getWidth(), sensor.getHeight());
            final Surface previewSurface = new Surface(texture);
            reader = ImageReader.newInstance(sensor.getWidth(), sensor.getHeight(), ImageFormat.YUV_420_888, 3);
            reader.setOnImageAvailableListener(this::frame, framesHandler);

            manager.openCamera(cameraId, new CameraDevice.StateCallback() {
                @Override public void onOpened(CameraDevice camera) {
                    if (closed) { camera.close(); return; }
                    device = camera;
                    try {
                        camera.createCaptureSession(Arrays.asList(previewSurface, reader.getSurface()),
                            new CameraCaptureSession.StateCallback() {
                                @Override public void onConfigured(CameraCaptureSession configured) {
                                    if (closed) { configured.close(); return; }
                                    session = configured;
                                    try {
                                        CaptureRequest.Builder request = camera.createCaptureRequest(CameraDevice.TEMPLATE_RECORD);
                                        request.addTarget(previewSurface);
                                        request.addTarget(reader.getSurface());
                                        if (range != null) request.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, range);
                                        if (focus) {
                                            request.set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO);
                                        }
                                        configured.setRepeatingRequest(request.build(), null, cameraHandler);
                                        say(STARTED);
                                    } catch (CameraAccessException | RuntimeException e) {
                                        say(UNAVAILABLE);
                                    }
                                }

                                @Override public void onConfigureFailed(CameraCaptureSession failed) { say(UNAVAILABLE); }
                            }, cameraHandler);
                    } catch (CameraAccessException | RuntimeException e) {
                        say(UNAVAILABLE);
                    }
                }

                @Override public void onDisconnected(CameraDevice camera) {
                    camera.close();
                    say(INTERRUPTED);
                }

                @Override public void onError(CameraDevice camera, int error) {
                    camera.close();
                    say(UNAVAILABLE);
                }
            }, cameraHandler);
        } catch (SecurityException e) {
            say(DENIED);
        } catch (CameraAccessException | RuntimeException e) {
            say(UNAVAILABLE);
        }
    }

    /// A steady `fps` if the camera has one, else the narrowest that reaches it; frames past `fps` are dropped.
    private Range<Integer> frameRange(Range<Integer>[] ranges) {
        if (ranges == null) return null;
        Range<Integer> best = null;
        for (Range<Integer> r : ranges) {
            if (r.getUpper() < fps) continue;
            if (best == null) { best = r; continue; }
            boolean steady = r.getLower() == fps && r.getUpper() == fps;
            boolean bestSteady = best.getLower() == fps && best.getUpper() == fps;
            if (steady && !bestSteady) best = r;
            else if (steady == bestSteady && r.getUpper() - r.getLower() < best.getUpper() - best.getLower()) best = r;
        }
        return best;
    }

    // MARK: Frames: on the frames thread

    private void prepareEncoder() {
        try {
            MediaFormat format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_VP8, width, height);
            format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
            format.setInteger(MediaFormat.KEY_BIT_RATE, bitRate);
            format.setInteger(MediaFormat.KEY_FRAME_RATE, fps);
            format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1);
            codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_VP8);
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            codec.start();
        } catch (Exception e) {
            if (codec != null) codec.release();
            codec = null;
            say(UNAVAILABLE);
        }
    }

    private void frame(ImageReader from) {
        Image image = from.acquireLatestImage();
        if (image == null) return;
        long time;
        try {
            if (closed) return;
            time = image.getTimestamp();
            // Past `fps`, a frame is dropped (a fifth early is still on time).
            if (lastFrame != Long.MIN_VALUE && time - lastFrame < 800_000_000L / fps) return;
            lastFrame = time;
            upright(image);
        } finally {
            image.close();
        }
        if (recording) encode(time);
        frameCount += 1;
        if (frameCount % 2 == 0 && !looking) look();
    }

    /// The sensor's frame, turned clockwise by its orientation and mirrored, into `y`, `u` and `v` (I420).
    private void upright(Image image) {
        Image.Plane[] planes = image.getPlanes();
        planeY = copy(planes[0].getBuffer(), planeY);
        planeU = copy(planes[1].getBuffer(), planeU);
        planeV = copy(planes[2].getBuffer(), planeV);
        if (y == null) {
            y = new byte[width * height];
            u = new byte[width * height / 4];
            v = new byte[width * height / 4];
        }
        int sensorWidth = height;
        turn(planeY, planes[0].getRowStride(), planes[0].getPixelStride(), y, width, height, sensorWidth);
        turn(planeU, planes[1].getRowStride(), planes[1].getPixelStride(), u, width / 2, height / 2, sensorWidth / 2);
        turn(planeV, planes[2].getRowStride(), planes[2].getPixelStride(), v, width / 2, height / 2, sensorWidth / 2);
    }

    private static byte[] copy(ByteBuffer buffer, byte[] into) {
        buffer.rewind();
        int n = buffer.remaining();
        if (into.length < n) into = new byte[n];
        buffer.get(into, 0, n);
        return into;
    }

    /// Out(x, y) is the sensor's (sx, sy). Turned clockwise and mirrored: by 90, (y, x); by 270,
    /// (sensorWidth-1-y, outWidth-1-x).
    private void turn(byte[] in, int rowStride, int pixelStride, byte[] out, int outWidth, int outHeight, int sensorWidth) {
        boolean ninety = sensorOrientation == 90;
        int o = 0;
        for (int row = 0; row < outHeight; row++) {
            int sx = ninety ? row : sensorWidth - 1 - row;
            int column = sx * pixelStride;
            if (ninety) {
                for (int x = 0; x < outWidth; x++) out[o++] = in[x * rowStride + column];
            } else {
                for (int x = 0; x < outWidth; x++) out[o++] = in[(outWidth - 1 - x) * rowStride + column];
            }
        }
    }

    private void encode(long time) {
        if (codec == null || finished) return;
        try {
            int index = codec.dequeueInputBuffer(0);
            // The encoder behind: this frame is dropped rather than the recording falling behind the clock.
            if (index < 0) { drain(false); return; }
            Image input = codec.getInputImage(index);
            if (input == null) { codec.queueInputBuffer(index, 0, 0, lastMicroseconds, 0); return; }
            Image.Plane[] planes = input.getPlanes();
            put(y, width, height, planes[0]);
            put(u, width / 2, height / 2, planes[1]);
            put(v, width / 2, height / 2, planes[2]);
            if (firstFrame < 0) firstFrame = time;
            lastMicroseconds = (time - firstFrame) / 1000;
            codec.queueInputBuffer(index, 0, width * height * 3 / 2, lastMicroseconds, 0);
            drain(false);
        } catch (RuntimeException e) {
            finished = true;
            say(FAILED);
        }
    }

    private static void put(byte[] from, int w, int h, Image.Plane plane) {
        ByteBuffer to = plane.getBuffer();
        int rowStride = plane.getRowStride(), pixelStride = plane.getPixelStride();
        for (int row = 0; row < h; row++) {
            int start = row * rowStride;
            if (pixelStride == 1) {
                to.position(start);
                to.put(from, row * w, w);
            } else {
                for (int x = 0; x < w; x++) to.put(start + x * pixelStride, from[row * w + x]);
            }
        }
    }

    /// What the encoder has made, to Swift; to the end, when `toEnd`. False if the end didn't come.
    private boolean drain(boolean toEnd) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        long deadline = System.nanoTime() + 2_000_000_000L;
        while (true) {
            int index = codec.dequeueOutputBuffer(info, toEnd ? 10_000 : 0);
            if (index == MediaCodec.INFO_TRY_AGAIN_LATER) {
                if (!toEnd) return true;
                if (System.nanoTime() > deadline) return false;
                continue;
            }
            if (index < 0) continue;
            ByteBuffer out = codec.getOutputBuffer(index);
            boolean config = (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0;
            if (out != null && !config && info.size > 0) {
                byte[] data = new byte[info.size];
                out.position(info.offset);
                out.get(data, 0, info.size);
                final long at = info.presentationTimeUs;
                final boolean key = (info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0;
                main.post(() -> { if (!closed) nativeFrame(handle, data, at, key); });
            }
            codec.releaseOutputBuffer(index, false);
            if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) return true;
        }
    }

    private void startRecording() {
        if (framesHandler == null) return;
        framesHandler.post(() -> {
            if (codec == null || finished) return;
            firstFrame = -1;
            recording = true;
        });
    }

    /// The encoder's last frames, then FINISHED.
    private void finishRecording() {
        if (framesHandler == null) { say(FAILED); return; }
        framesHandler.post(() -> {
            recording = false;
            if (codec == null || finished) { say(FAILED); return; }
            finished = true;
            try {
                int index = codec.dequeueInputBuffer(500_000);
                if (index < 0) { say(FAILED); return; }
                codec.queueInputBuffer(index, 0, 0, lastMicroseconds + 1, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
                say(drain(true) ? FINISHED : FAILED);
            } catch (RuntimeException e) {
                say(FAILED);
            }
        });
    }

    // MARK: Faces: the frame at half size, grey, on the faces thread

    private void look() {
        int w = width / 2, h = height / 2;
        if (small == null) {
            small = Bitmap.createBitmap(w, h, Bitmap.Config.RGB_565);
            smallPixels = new short[w * h];
            detector = new FaceDetector(w, h, 2);
        }
        int i = 0;
        for (int row = 0; row < h; row++) {
            int from = row * 2 * width;
            for (int x = 0; x < w; x++) {
                int l = y[from + x * 2] & 0xFF;
                smallPixels[i++] = (short) (((l >> 3) << 11) | ((l >> 2) << 5) | (l >> 3));
            }
        }
        small.copyPixelsFromBuffer(ShortBuffer.wrap(smallPixels));
        looking = true;
        facesHandler.post(() -> {
            FaceDetector.Face[] found = new FaceDetector.Face[2];
            int n = 0;
            try {
                n = detector.findFaces(small, found);
            } catch (RuntimeException e) {
                n = 0;
            }
            int count = 0;
            FaceDetector.Face face = null;
            for (int k = 0; k < n; k++) {
                if (found[k] != null && found[k].confidence() >= 0.4f) {
                    count += 1;
                    if (face == null) face = found[k];
                }
            }
            android.graphics.PointF mid = new android.graphics.PointF();
            double eyes = 0;
            if (face != null) {
                face.getMidPoint(mid);
                eyes = face.eyesDistance() * 2.0;
            }
            final int faces = count;
            final double x = mid.x * 2.0, yy = mid.y * 2.0, distance = eyes;
            looking = false;
            main.post(() -> { if (!closed) nativeFaces(handle, faces, x, yy, distance); });
        });
    }

    // MARK: Ending

    private void say(int kind) {
        main.post(() -> { if (!closed) nativeEvent(handle, kind); });
    }

    private void close() {
        if (closed) return;
        closed = true;
        open.remove(handle);
        if (asking == this) asking = null;
        if (ticker != null) Choreographer.getInstance().removeFrameCallback(ticker);
        if (lifecycle != null) activity.getApplication().unregisterActivityLifecycleCallbacks(lifecycle);
        activity.setRequestedOrientation(previousOrientation);
        // The camera, then its reader (after the camera, which may still be filling it), then the encoder.
        final ImageReader done = reader;
        reader = null;
        if (cameraHandler != null) {
            cameraHandler.post(() -> {
                if (session != null) session.close();
                if (device != null) device.close();
                session = null;
                device = null;
                if (done != null) done.close();
            });
            cameraThread.quitSafely();
        } else if (done != null) {
            done.close();
        }
        if (framesHandler != null) {
            framesHandler.post(() -> {
                if (codec != null) {
                    try { codec.stop(); } catch (RuntimeException e) { }
                    codec.release();
                    codec = null;
                }
            });
            framesThread.quitSafely();
        }
        if (facesThread != null) facesThread.quitSafely();
        dialog.setOnCancelListener(null);
        dialog.dismiss();
    }

    // MARK: The screen: the picture in its 3:4 frame, the guide over it, the colour, the prompt

    private int dp(float value) {
        return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value,
                                                    activity.getResources().getDisplayMetrics()));
    }

    /// The recording's shape, as wide as fits, centred: a fraction of one is of the other.
    private RectF pictureFrame(int screenWidth, int screenHeight) {
        float aspect = (float) width / height;
        float w = Math.min(screenWidth, screenHeight * aspect), h = w / aspect;
        float left = (screenWidth - w) / 2, top = (screenHeight - h) / 2;
        return new RectF(left, top, left + w, top + h);
    }

    private RectF onScreen(RectF r, RectF frame) {
        float scale = frame.width() / width;
        return new RectF(frame.left + r.left * scale, frame.top + r.top * scale,
                         frame.left + r.right * scale, frame.top + r.bottom * scale);
    }

    private final class Screen extends FrameLayout {
        private final ImageButton closeButton;

        Screen(Context context) {
            super(context);
            setBackgroundColor(Color.WHITE);
            preview = new TextureView(context);
            addView(preview);
            guide = new Guide(context);
            addView(guide);
            washView = new Wash(context);
            addView(washView);
            prompt = new TextView(context);
            prompt.setTextColor(Color.BLACK);
            prompt.setTextSize(TypedValue.COMPLEX_UNIT_SP, 20);
            prompt.setGravity(Gravity.CENTER);
            prompt.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
            addView(prompt);
            closeButton = new ImageButton(context);
            closeButton.setImageResource(android.R.drawable.ic_menu_close_clear_cancel);
            closeButton.setColorFilter(Color.BLACK, PorterDuff.Mode.SRC_IN);
            closeButton.setBackgroundColor(Color.TRANSPARENT);
            closeButton.setContentDescription(closeLabel);
            closeButton.setOnClickListener(view -> say(CANCELLED));
            addView(closeButton);
        }

        private int topInset() {
            WindowInsets insets = getRootWindowInsets();
            return insets == null ? 0 : insets.getSystemWindowInsetTop();
        }

        @Override protected void onMeasure(int widthSpec, int heightSpec) {
            int w = MeasureSpec.getSize(widthSpec), h = MeasureSpec.getSize(heightSpec);
            setMeasuredDimension(w, h);
            RectF frame = pictureFrame(w, h);
            preview.measure(exactly(Math.round(frame.width())), exactly(Math.round(frame.height())));
            guide.measure(exactly(w), exactly(h));
            washView.measure(exactly(w), exactly(h));
            prompt.measure(exactly(Math.max(0, w - dp(48))), exactly(dp(64)));
            closeButton.measure(exactly(dp(44)), exactly(dp(44)));
        }

        private int exactly(int size) { return MeasureSpec.makeMeasureSpec(size, MeasureSpec.EXACTLY); }

        @Override protected void onLayout(boolean changed, int l, int t, int r, int b) {
            int w = r - l, h = b - t;
            RectF frame = pictureFrame(w, h);
            preview.layout(Math.round(frame.left), Math.round(frame.top), Math.round(frame.right), Math.round(frame.bottom));
            guide.layout(0, 0, w, h);
            washView.layout(0, 0, w, h);
            int top = topInset();
            int promptTop = Math.max(top + dp(56), Math.round(frame.top) + dp(12));
            prompt.layout(dp(24), promptTop, w - dp(24), promptTop + dp(64));
            closeButton.layout(dp(12), top + dp(8), dp(56), top + dp(52));
        }
    }

    /// White but for the oval, its outline, and how near the face is drawn round it.
    private final class Guide extends View {
        private final Paint fill = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint outline = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint near = new Paint(Paint.ANTI_ALIAS_FLAG);

        Guide(Context context) {
            super(context);
            fill.setColor(Color.WHITE);
            fill.setStyle(Paint.Style.FILL);
            outline.setStyle(Paint.Style.STROKE);
            outline.setStrokeWidth(dp(2.5f));
            outline.setColor(Color.rgb(199, 199, 204));
            near.set(outline);
            near.setColor(Color.rgb(52, 199, 89));
        }

        @Override protected void onDraw(Canvas canvas) {
            if (oval == null) return;
            RectF r = onScreen(oval, pictureFrame(getWidth(), getHeight()));
            Path mask = new Path();
            mask.setFillType(Path.FillType.EVEN_ODD);
            mask.addRect(0, 0, getWidth(), getHeight(), Path.Direction.CW);
            mask.addOval(r, Path.Direction.CW);
            canvas.drawPath(mask, fill);
            canvas.drawOval(r, outline);
            if (progress > 0) {
                Path ring = new Path();
                ring.addOval(r, Path.Direction.CW);
                PathMeasure measure = new PathMeasure(ring, false);
                Path part = new Path();
                measure.getSegment(0, measure.getLength() * progress, part, true);
                canvas.drawPath(part, near);
            }
        }
    }

    /// A colour over the whole screen, lighting the face; the one before below it as it wipes down.
    private final class Wash extends View {
        private final Paint paint = new Paint();

        Wash(Context context) { super(context); }

        @Override protected void onDraw(Canvas canvas) {
            if (wash < 0) return;
            int alpha = Math.round((wipe < 1 ? 0.75f : 0.9f) * 255);
            float edge = getHeight() * wipe;
            paint.setColor(Color.argb(alpha, (wash >> 16) & 0xFF, (wash >> 8) & 0xFF, wash & 0xFF));
            canvas.drawRect(0, 0, getWidth(), edge, paint);
            int before = washBefore < 0 ? wash : washBefore;
            paint.setColor(Color.argb(alpha, (before >> 16) & 0xFF, (before >> 8) & 0xFF, before & 0xFF));
            canvas.drawRect(0, edge, getWidth(), getHeight(), paint);
        }
    }
}
