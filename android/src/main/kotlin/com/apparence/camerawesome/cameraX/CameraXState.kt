package com.apparence.camerawesome.cameraX

import android.annotation.SuppressLint
import android.app.Activity
import android.content.res.Configuration
import android.hardware.camera2.CameraCharacteristics
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.Rational
import android.util.Size
import android.view.Surface
import androidx.camera.camera2.internal.compat.CameraCharacteristicsCompat
import androidx.camera.camera2.internal.compat.quirk.CamcorderProfileResolutionQuirk
import androidx.camera.camera2.interop.Camera2CameraInfo
import androidx.camera.core.*
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.video.*
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner
import com.apparence.camerawesome.CamerawesomePlugin
import com.apparence.camerawesome.models.FlashMode
import com.apparence.camerawesome.sensors.SensorOrientation
import com.apparence.camerawesome.utils.isMultiCamSupported
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.plugin.common.EventChannel
import io.flutter.view.TextureRegistry
import java.util.concurrent.Executor

/// Hold the settings of the camera and use cases in this class and
/// call updateLifecycle() to refresh the state
data class CameraXState(
    private var cameraProvider: ProcessCameraProvider,
    val textureEntries: Map<String, TextureRegistry.SurfaceTextureEntry>,
//    var cameraSelector: CameraSelector,
    var sensors: List<PigeonSensor>,
    var imageCaptures: MutableList<ImageCapture> = mutableListOf(),
    var videoCaptures: MutableMap<PigeonSensor, VideoCapture<Recorder>> = mutableMapOf(),
    var previews: MutableList<Preview>? = null,
    var concurrentCamera: ConcurrentCamera? = null,
    var previewCamera: Camera? = null,
    private var currentCaptureMode: CaptureModes,
    var enableAudioRecording: Boolean = true,
    var recordings: MutableList<Recording>? = null,
    var enableImageStream: Boolean = false,
    var photoSize: Size? = null,
    var previewSize: Size? = null,
    var aspectRatio: Int? = null,
    /// The bound ViewPort's ratio: 9:16 for 16:9, 3:4 otherwise. 1:1 photos bind
    /// the 4:3 viewport too and are cropped after capture ([squareCapture]).
    var rational: Rational = Rational(3, 4),
    /// 1:1: photos are a centred square cropped from the saved 4:3 still, like
    /// the native camera apps (the sensor is 4:3). The camera binds exactly as
    /// for 4:3, so 4:3 ↔ 1:1 never rebinds and the preview never freezes.
    var squareCapture: Boolean = false,
    var flashMode: FlashMode = FlashMode.NONE,
    val onStreamReady: (state: CameraXState) -> Unit,
    var mirrorFrontCamera: Boolean = false,
    val videoRecordingQuality: VideoRecordingQuality?,
    val videoOptions: AndroidVideoOptions?,
) : EventChannel.StreamHandler, SensorOrientation {

    var imageAnalysisBuilder: ImageAnalysisBuilder? = null
    private var imageAnalysis: ImageAnalysis? = null

    /// MIN-3655: camera-control values a rebind silently throws away.
    ///
    /// [updateLifecycle] unbinds every use case before rebinding, and while
    /// nothing is attached CameraX drops the camera control to inactive
    /// (`Camera2CameraImpl.detachUseCases` → `CameraControlInternal.setActive(false)`),
    /// which resets `ZoomControl` to 1.0x, `ExposureControl` to index 0 and the
    /// torch to off. The Flutter widgets keep showing whatever the user dialled
    /// in, so the UI and the sensor silently disagree.
    ///
    /// Every rebind path is affected (aspect ratio, capture mode, analysis
    /// start/stop, display rotation, MIN-2437's first-attach rebind), but a
    /// colour profile crossing the identity boundary made it easy to hit: pick a
    /// profile at 2x and the preview jumps back to 1x under an unchanged zoom
    /// pill. Remember what was last asked for and re-assert it on the new
    /// control after each bind.
    private var lastLinearZoom: Float? = null
    private var lastExposureIndex: Int? = null

    /// The rotation last pushed to the analysis use case. A rebind builds a fresh
    /// [ImageAnalysis], which starts at the default target rotation — and
    /// [onOrientationChanged] only re-asserts when the device actually moves, so
    /// without this the analysis stream silently reverts to the bind-time
    /// rotation and stays there. (Alongside MIN-3577's config re-assertion.)
    private var lastAnalysisRotation: Int? = null

    private val mainHandler = Handler(Looper.getMainLooper())

    /// Tap-to-focus at a point, held like the system camera (MIN-6738). One
    /// per activity: it watches that activity's lifecycle.
    private var tapMetering: TapMeteringController? = null

    /// Set by [CameraAwesomeX]: forwards [TapMeteringController] releases to Dart.
    var onTapMeteringReleased: ((String) -> Unit)? = null

    /// Native preview surface (Android port of iOS SingleCameraPreview's
    /// AVCaptureVideoPreviewLayer, MIN-2406). Owned here; set by
    /// [CameraAwesomeX.setupCamera] for the single-sensor preview path and read
    /// by the `camerawesome/preview` platform view via [PreviewViewProvider].
    /// Null → the Preview use case keeps rendering into the Flutter Texture.
    var previewView: PreviewView? = null

    /// MIN-3655: the active preview colour matrix, or null for identity. Held
    /// here so [updateLifecycle] can install the matching [PreviewColorMatrixEffect]
    /// across rebinds — see [applyPreviewColorFilter].
    var previewColorMatrix: List<Double>? = null

    /// MIN-3655: the GPU effect carrying [previewColorMatrix] on the PREVIEW
    /// stream. Null while the matrix is identity — an unfiltered preview has
    /// nothing in the pipeline at all.
    private var previewColorEffect: PreviewColorMatrixEffect? = null

    /// MIN-3655: forces the preview onto `COMPATIBLE` (TextureView) instead of
    /// `PERFORMANCE` (SurfaceView). Deliberately **independent of the colour
    /// matrix**: a SurfaceView lives on its own hardware-composer overlay plane
    /// and therefore ignores the scale/slide mutators Flutter applies to a
    /// platform view, so a caller animating the preview widget (the colour-profile
    /// editor's shrink animation) has to ask for a TextureView explicitly. Costs
    /// a per-frame round trip through Flutter's compositor, so it is opt-in and
    /// off by default.
    var previewCompatibilityMode: Boolean = false

    private val mainCameraInfos: CameraInfo
        @SuppressLint("RestrictedApi") get() {
            if (previewCamera == null && concurrentCamera == null) {
                throw Exception("Trying to access main camera infos before setting the preview")
            }
            return previewCamera?.cameraInfo ?: concurrentCamera?.cameras?.first()?.cameraInfo!!
        }

    private val mainCameraControl: CameraControl
        @SuppressLint("RestrictedApi") get() {
            if (previewCamera == null && concurrentCamera == null) {
                throw Exception("Trying to access main camera control before setting the preview")
            }
            return previewCamera?.cameraControl
                ?: concurrentCamera?.cameras?.first()?.cameraControl!!
        }

    // CameraX's ZoomState is a LiveData that's null until the camera connects
    // after bindToLifecycle. Return a sentinel of 1.0 in that case and let the
    // caller retry rather than crash with NPE.
    val maxZoomRatio: Double
        @SuppressLint("RestrictedApi") get() = mainCameraInfos.zoomState.value?.maxZoomRatio?.toDouble() ?: 1.0


    val minZoomRatio: Double
        get() = mainCameraInfos.zoomState.value?.minZoomRatio?.toDouble() ?: 1.0


    val portrait: Boolean
        get() = mainCameraInfos.sensorRotationDegrees % 180 == 0

    fun executor(activity: Activity): Executor {
        return ContextCompat.getMainExecutor(activity)
    }

    /**
     * Returns a CameraSelector for the back-facing camera, preferring one whose
     * Camera2 CONTROL_ZOOM_RATIO_RANGE goes below 1.0 — i.e. a logical
     * multi-camera that includes the ultra-wide. This is what unlocks 0.5x
     * via `setLinearZoom(0)` on phones (e.g. many Samsung Galaxy models)
     * whose `DEFAULT_BACK_CAMERA` otherwise resolves to the standalone wide.
     *
     * Falls back to `DEFAULT_BACK_CAMERA` on API < 30 (where CONTROL_ZOOM_RATIO_RANGE
     * isn't reported) or when no sub-1.0 camera is available.
     *
     * A device with no back camera at all but an external (USB/V4L2) one uses
     * the external camera instead: Cuttlefish test devices fed a recording
     * (MIN-6862), USB-camera tablets. Phones always have a back camera, so they
     * never take this branch.
     */
    @SuppressLint("UnsafeOptInUsageError", "RestrictedApi")
    private fun backCameraSelector(): CameraSelector {
        externalCameraSelectorIfNoBackCamera()?.let { return it }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return CameraSelector.DEFAULT_BACK_CAMERA
        }
        return try {
            val backInfos = cameraProvider.availableCameraInfos.filter {
                it.lensFacing == CameraSelector.LENS_FACING_BACK
            }
            // Among the back cameras, find any that exposes a min zoom < 1.0.
            // If multiple, pick the one with the widest total range (so we
            // keep telephoto reach too).
            val sub1 = backInfos.mapNotNull { info ->
                val range = runCatching {
                    Camera2CameraInfo.from(info)
                        .getCameraCharacteristic(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)
                }.getOrNull() ?: return@mapNotNull null
                if (range.lower >= 1f) null else info to range
            }
            if (sub1.isEmpty()) return CameraSelector.DEFAULT_BACK_CAMERA
            val best = sub1.maxByOrNull { it.second.upper - it.second.lower } ?: sub1.first()
            val bestId = Camera2CameraInfo.from(best.first).cameraId
            CameraSelector.Builder()
                .requireLensFacing(CameraSelector.LENS_FACING_BACK)
                .addCameraFilter { infos ->
                    infos.filter { Camera2CameraInfo.from(it).cameraId == bestId }
                }
                .build()
        } catch (e: Exception) {
            Log.w(CamerawesomePlugin.TAG, "Falling back to DEFAULT_BACK_CAMERA: ${e.message}")
            CameraSelector.DEFAULT_BACK_CAMERA
        }
    }

    /**
     * The first external camera, when the device has external cameras but no
     * back camera; otherwise null (CameraX's `DEFAULT_BACK_CAMERA` would find
     * nothing to bind there).
     */
    @SuppressLint("UnsafeOptInUsageError")
    private fun externalCameraSelectorIfNoBackCamera(): CameraSelector? {
        val infos = try {
            cameraProvider.availableCameraInfos
        } catch (e: Exception) {
            Log.w(CamerawesomePlugin.TAG, "Cannot list cameras to look for an external one: ${e.message}")
            return null
        }
        if (infos.any { it.lensFacing == CameraSelector.LENS_FACING_BACK }) return null
        if (infos.none { it.lensFacing == CameraSelector.LENS_FACING_EXTERNAL }) {
            Log.w(CamerawesomePlugin.TAG, "No back or external camera among ${infos.size} camera(s)")
            return null
        }
        Log.i(CamerawesomePlugin.TAG, "No back camera; using the external camera instead")
        return CameraSelector.Builder()
            .requireLensFacing(CameraSelector.LENS_FACING_EXTERNAL)
            .build()
    }

    @SuppressLint("RestrictedApi", "UnsafeOptInUsageError")
    // Window rotation the shared ViewPort was last built with, so we only rebind
    // when it actually changes. (MIN-2437)
    private var lastViewPortRotation: Int = Surface.ROTATION_0

    /// Rotation to build the shared ViewPort with — follows the window, not the
    /// physical device. A portrait-locked window (phones) keeps ROTATION_0 because
    /// its Configuration never flips to landscape; an unlocked window (tablets)
    /// reports the display rotation so the preview crop fills the screen upright in
    /// landscape. Capture EXIF still follows the physical sensor via
    /// onOrientationChanged, so photos stay upright regardless. (MIN-2437)
    private fun viewPortRotation(activity: Activity): Int {
        val isLandscape = activity.resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
        if (!isLandscape) return Surface.ROTATION_0
        val display = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            activity.display
        } else {
            @Suppress("DEPRECATION") activity.windowManager.defaultDisplay
        }
        return display?.rotation ?: Surface.ROTATION_0
    }

    /// Rebind only when the window's effective rotation changed, so rotating a
    /// tablet updates the ViewPort/crop while a portrait-locked phone (whose
    /// Configuration stays portrait) never rebinds. (MIN-2437)
    fun refreshDisplayRotation(activity: Activity) {
        if (viewPortRotation(activity) != lastViewPortRotation) {
            updateLifecycle(activity)
        }
    }

    fun updateLifecycle(activity: Activity) {
        // The tapped point's regions belong to the bound geometry (sensor,
        // resolution, ViewPort). Release it while the camera can still take
        // the request; the user taps again on the new preview. (MIN-6738)
        tapMetering?.reset("rebind")
        lastViewPortRotation = viewPortRotation(activity)
        previews = mutableListOf()
        imageCaptures.clear()
        videoCaptures.clear()
        // Set again below if this bind gets the analysis use case.
        imageAnalysis = null
        val resolutionSelector = getResolutionSelector(aspectRatio ?: AspectRatio.RATIO_4_3)
        // Keep the image-analysis use case on the same aspect ratio as the
        // preview/capture. The analysis builder is configured once (with the
        // initial ratio) so without this it stays pinned to e.g. 16:9 while the
        // user switches to 4:3; the shared ViewPort then intersects the 4:3
        // preview/capture with the 16:9 analysis FOV and crops the photo's
        // top/bottom relative to the (full-frame) preview (MIN-1991).
        imageAnalysisBuilder?.aspectRatio = aspectRatio ?: AspectRatio.RATIO_4_3
        if (cameraProvider.isMultiCamSupported() && sensors.size > 1) {
            val singleCameraConfigs = mutableListOf<ConcurrentCamera.SingleCameraConfig>()
            var isFirst = true
            for ((index, sensor) in sensors.withIndex()) {
                val useCaseGroupBuilder = UseCaseGroup.Builder()

                val cameraSelector =
                    if (isFirst) backCameraSelector() else CameraSelector.DEFAULT_FRONT_CAMERA
                // TODO Find cameraSelectors based on the sensor and the cameraProvider.availableConcurrentCameraInfos
//                val cameraSelector = CameraSelector.Builder()
//                    .requireLensFacing(if (sensor.position == PigeonSensorPosition.FRONT) CameraSelector.LENS_FACING_FRONT else CameraSelector.LENS_FACING_BACK)
//                    .addCameraFilter(CameraFilter { cameraInfos ->
//                        val list = mutableListOf<CameraInfo>()
//                        cameraInfos.forEach { cameraInfo ->
//                            Camera2CameraInfo.from(cameraInfo).let {
//                                if (it.getPigeonPosition() == sensor.position && (it.getSensorType() == sensor.type || it.getSensorType() == PigeonSensorType.UNKNOWN)) {
//                                    list.add(cameraInfo)
//                                }
//                            }
//                        }
//                        if (list.isEmpty()) {
//                            // If no camera found, only filter based on the sensor position and ignore sensor type
//                            cameraInfos.forEach { cameraInfo ->
//                                Camera2CameraInfo.from(cameraInfo).let {
//                                    if (it.getPigeonPosition() == sensor.position) {
//                                        list.add(cameraInfo)
//                                    }
//                                }
//                            }
//                        }
//                        return@CameraFilter list
//                    })
//                    .build()


                val preview = if (aspectRatio != null) {
                    Preview.Builder().setTargetAspectRatio(aspectRatio!!)
                        .build()
                } else {
                    Preview.Builder().build()
                }

                useCaseGroupBuilder.addUseCase(preview)
                previews!!.add(preview)

                if (currentCaptureMode == CaptureModes.PHOTO) {
                    val imageCapture = ImageCapture.Builder()
//                .setJpegQuality(100)
                        .apply {
                            if (viewPortRational().let { it.denominator != it.numerator }) {
                                setResolutionSelector(resolutionSelector)
                            }

                            setFlashMode(
                                if (isFirst) when (flashMode) {
                                    FlashMode.ALWAYS, FlashMode.ON -> ImageCapture.FLASH_MODE_ON
                                    FlashMode.AUTO -> ImageCapture.FLASH_MODE_AUTO
                                    else -> ImageCapture.FLASH_MODE_OFF
                                }
                                else ImageCapture.FLASH_MODE_OFF
                            )
                        }.build()
                    useCaseGroupBuilder.addUseCase(imageCapture)
                    imageCaptures.add(imageCapture)
                } else {
                    val videoCapture = buildVideoCapture(videoOptions)
                    useCaseGroupBuilder.addUseCase(videoCapture)
                    videoCaptures[sensor] = videoCapture
                }
                if (isFirst && enableImageStream && imageAnalysisBuilder != null) {
                    imageAnalysis = buildAnalysisUseCase()
                    useCaseGroupBuilder.addUseCase(imageAnalysis!!)
                }

                isFirst = false
                useCaseGroupBuilder.setViewPort(
                    ViewPort.Builder(viewPortRational(), lastViewPortRotation).build()
                )
                singleCameraConfigs.add(
                    ConcurrentCamera.SingleCameraConfig(
                        cameraSelector,
                        useCaseGroupBuilder.build(), activity as LifecycleOwner,
                    )
                )
            }

            cameraProvider.unbindAll()
            previewCamera = null
            concurrentCamera = cameraProvider.bindToLifecycle(
                singleCameraConfigs
            )
            // Torch, zoom and exposure all reset with the unbind above, and only
            // the main camera (the first one) carries them. (MIN-3655)
            restoreCameraControlState(activity)
        } else {
            val useCaseGroupBuilder = UseCaseGroup.Builder()
            // Handle single camera
            val cameraSelector =
                if (sensors.first().position == PigeonSensorPosition.FRONT) CameraSelector.DEFAULT_FRONT_CAMERA else backCameraSelector()
            // Preview
            if (currentCaptureMode != CaptureModes.ANALYSIS_ONLY) {
                previews!!.add(
                    if (aspectRatio != null) {
                        Preview.Builder()
                            .setResolutionSelector(resolutionSelector)
                            .build()
                    } else {
                        Preview.Builder().build()
                    }
                )

                // Single-sensor preview renders into the native PreviewView when
                // available (MIN-2406); otherwise fall back to the Flutter
                // Texture-backed SurfaceTexture. PreviewView.getSurfaceProvider()
                // is itself a Preview.SurfaceProvider, so it's a drop-in.
                val nativePreview = previewView
                if (sensors.size <= 1 && nativePreview != null) {
                    previews!!.first().setSurfaceProvider(nativePreview.surfaceProvider)
                } else {
                    previews!!.first().setSurfaceProvider(
                        surfaceProvider(executor(activity), sensors.first().deviceId ?: "0")
                    )
                }
                useCaseGroupBuilder.addUseCase(previews!!.first())
                // MIN-3655: tint the preview on the GPU, inside the pipeline, so
                // the display surface can stay a SurfaceView. PREVIEW only —
                // captures must reach the backend unbaked. At identity nothing is
                // added, so an unfiltered preview is bit-for-bit the old path.
                // Only ever on the single-camera branch: CameraX does not support
                // effects on a concurrent (multi-sensor) session, which keeps the
                // Flutter texture + Dart ColorFiltered anyway.
                previewColorEffect()?.let { useCaseGroupBuilder.addEffect(it) }
            }

            if (currentCaptureMode == CaptureModes.PHOTO) {
                val imageCapture = ImageCapture.Builder()
//                .setJpegQuality(100)
                    .apply {
                        //photoSize?.let { setTargetResolution(it) }
                        if (viewPortRational().let { it.denominator != it.numerator }) {
                            setResolutionSelector(resolutionSelector)
                        }
                        setFlashMode(
                            when (flashMode) {
                                FlashMode.ALWAYS, FlashMode.ON -> ImageCapture.FLASH_MODE_ON
                                FlashMode.AUTO -> ImageCapture.FLASH_MODE_AUTO
                                else -> ImageCapture.FLASH_MODE_OFF
                            }
                        )
                    }.build()
                useCaseGroupBuilder.addUseCase(imageCapture)
                imageCaptures.add(imageCapture)
            } else if (currentCaptureMode == CaptureModes.VIDEO) {
                val videoCapture = buildVideoCapture(videoOptions)
                useCaseGroupBuilder.addUseCase(videoCapture)
                videoCaptures[sensors.first()] = videoCapture
            }


            val addAnalysisUseCase = enableImageStream && imageAnalysisBuilder != null
            val cameraLevel = CameraCapabilities.getCameraLevel(
                cameraSelector, cameraProvider
            )
            cameraProvider.unbindAll()
            if (addAnalysisUseCase) {
                if (currentCaptureMode == CaptureModes.VIDEO && cameraLevel < CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL_3) {
                    Log.w(
                        CamerawesomePlugin.TAG,
                        "Trying to bind too many use cases for this device (level $cameraLevel), ignoring image analysis"
                    )
                } else {
                    imageAnalysis = buildAnalysisUseCase()
                    useCaseGroupBuilder.addUseCase(imageAnalysis!!)

                }
            }
            // ViewPort rotation follows the window so the preview crop fills the
            // screen upright when a tablet rotates; stays ROTATION_0 on a
            // portrait-locked phone. (MIN-2437)
            useCaseGroupBuilder.setViewPort(ViewPort.Builder(viewPortRational(), lastViewPortRotation).build())
                .build()

            concurrentCamera = null
            previewCamera = cameraProvider.bindToLifecycle(
                activity as LifecycleOwner,
                cameraSelector,
                useCaseGroupBuilder.build(),
            )
            // Torch, zoom and exposure all reset with the unbind above. (MIN-3655)
            restoreCameraControlState(activity)
        }
    }

    /**
     * MIN-3655: re-asserts the camera-control state that the rebind dropped —
     * torch, zoom and exposure compensation — on the freshly bound control.
     *
     * Retried because `bindToLifecycle` returns before CameraX has attached the
     * use cases: `setActive(true)` happens later, on the camera executor, and a
     * control call that lands first is rejected outright
     * (`ZoomControl.submitCameraZoomRatio` completes with
     * `OperationCanceledException("Camera is not active.")` — and, worse, resets
     * the zoom state again on its way out). Each attempt re-reads the fields, so
     * a retry that overlaps a user gesture applies the *current* target, never a
     * stale one.
     */
    private fun restoreCameraControlState(activity: Activity, attempt: Int = 0) {
        val camera = previewCamera
            ?: concurrentCamera?.cameras?.firstOrNull()
            ?: return
        val cameraControl = camera.cameraControl
        val futures = mutableListOf<ListenableFuture<*>>()
        futures.add(cameraControl.enableTorch(flashMode == FlashMode.ALWAYS))
        lastLinearZoom?.let { futures.add(applyLinearZoom(camera, it)) }
        lastExposureIndex?.let { futures.add(cameraControl.setExposureCompensationIndex(it)) }
        if (attempt >= MAX_CONTROL_RESTORE_ATTEMPTS) return
        // Watching one of them is enough: they fail together, for the same
        // reason (the control isn't active yet), and a single retry chain keeps
        // this from fanning out.
        val probe = futures.first()
        probe.addListener({
            if (runCatching { probe.get() }.isFailure) {
                mainHandler.postDelayed(
                    { restoreCameraControlState(activity, attempt + 1) },
                    CONTROL_RESTORE_RETRY_MS,
                )
            }
        }, executor(activity))
    }

    /**
     * Turns analysis frames on. A stream that is already bound just gets its
     * analyzer back: a rebind restarts the camera, so exposure and focus had to
     * settle all over again after every pause (MIN-5919). Only a session bound
     * without the use case has to rebind for it.
     */
    fun startAnalysis(activity: Activity) {
        enableImageStream = true
        val analysis = imageAnalysis
        val builder = imageAnalysisBuilder
        if (analysis == null || builder == null) {
            updateLifecycle(activity)
            return
        }
        builder.attachAnalyzer(analysis)
    }

    /// A new [imageAnalysisBuilder]: rebind when its stream starts now or when it
    /// replaces a bound one. A stream set up stopped changes nothing that is bound,
    /// so the preview is left running.
    fun rebindForAnalysisSetup(activity: Activity) {
        if (!enableImageStream && imageAnalysis == null) {
            Log.d(CamerawesomePlugin.TAG, "Analysis set up stopped: bound on the first startAnalysis")
            return
        }
        updateLifecycle(activity)
    }

    /// Pauses analysis frames without touching the preview, see [startAnalysis].
    fun stopAnalysis() {
        enableImageStream = false
        val analysis = imageAnalysis
        if (analysis == null) {
            Log.d(CamerawesomePlugin.TAG, "stopAnalysis: no analysis use case bound, nothing to pause")
            return
        }
        analysis.clearAnalyzer()
    }

    /// Builds the analysis use case for a (re)bind, carrying the rotation the
    /// stream was last configured with — a fresh [ImageAnalysis] would otherwise
    /// start at the default one. Assigned before binding, so it costs no
    /// reconfiguration (MIN-3577).
    private fun buildAnalysisUseCase(): ImageAnalysis =
        imageAnalysisBuilder!!.build().apply {
            lastAnalysisRotation?.let { if (targetRotation != it) targetRotation = it }
        }

    private fun getResolutionSelector(aspectRatio: Int): ResolutionSelector {
        val resolutionStrategy = when (aspectRatio) {
            AspectRatio.RATIO_16_9 -> ResolutionStrategy.HIGHEST_AVAILABLE_STRATEGY
            AspectRatio.RATIO_4_3 -> ResolutionStrategy.HIGHEST_AVAILABLE_STRATEGY
            else -> ResolutionStrategy.HIGHEST_AVAILABLE_STRATEGY
        }

        return ResolutionSelector.Builder()
            .setAspectRatioStrategy(
                when (aspectRatio) {
                    AspectRatio.RATIO_16_9 -> AspectRatioStrategy.RATIO_16_9_FALLBACK_AUTO_STRATEGY
                    AspectRatio.RATIO_4_3 -> AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY
                    else -> AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY
                }
            )
            .setResolutionStrategy(resolutionStrategy)
            .build()
    }

    private fun buildVideoCapture(videoOptions: AndroidVideoOptions?): VideoCapture<Recorder> {
        val recorderBuilder = Recorder.Builder()
        // The recording's own shape (MIN-4185): the app asks 4:3 on 4:3-ish
        // screens and 16:9 elsewhere, and a Quality alone always picks 16:9.
        // The viewport still crops to the same ratio, so the two agree.
        aspectRatio?.let { recorderBuilder.setAspectRatio(it) }
        if (videoRecordingQuality != null) {
            val quality = when (videoRecordingQuality) {
                VideoRecordingQuality.LOWEST -> Quality.LOWEST
                VideoRecordingQuality.SD -> Quality.SD
                VideoRecordingQuality.HD -> Quality.HD
                VideoRecordingQuality.FHD -> Quality.FHD
                VideoRecordingQuality.UHD -> Quality.UHD
                else -> Quality.HIGHEST
            }
            recorderBuilder.setQualitySelector(
                QualitySelector.from(
                    quality,
                    if (videoOptions?.fallbackStrategy == QualityFallbackStrategy.LOWER) FallbackStrategy.lowerQualityOrHigherThan(
                        quality
                    )
                    else FallbackStrategy.higherQualityOrLowerThan(quality)
                )
            )
        }
        if (videoOptions?.bitrate != null) {
            recorderBuilder.setTargetVideoEncodingBitRate(videoOptions.bitrate.toInt())
        }
        val recorder = recorderBuilder.build()
        return VideoCapture.Builder<Recorder>(recorder)
            .setMirrorMode(if (mirrorFrontCamera) MirrorMode.MIRROR_MODE_ON_FRONT_ONLY else MirrorMode.MIRROR_MODE_OFF)
            .build()
    }

    /**
     * MIN-3655: builds the native preview surface. The colour filter is *not* a
     * factor here any more — it is applied inside the CameraX pipeline by
     * [PreviewColorMatrixEffect] — so the preview stays on `PERFORMANCE` (a
     * SurfaceView on its own hardware-composer overlay plane) whether or not a
     * matrix is active. Only an explicit [previewCompatibilityMode] request
     * moves it to `COMPATIBLE`.
     */
    fun buildPreviewView(activity: Activity): PreviewView {
        return PreviewView(activity).apply {
            implementationMode = if (previewCompatibilityMode) {
                PreviewView.ImplementationMode.COMPATIBLE
            } else {
                PreviewView.ImplementationMode.PERFORMANCE
            }
            scaleType = PreviewView.ScaleType.FIT_CENTER
            isClickable = false
            isFocusable = false
            isFocusableInTouchMode = false
        }
    }

    /**
     * MIN-3655: the effect carrying the current matrix, or null at identity.
     * Reuses the live instance across rebinds so the GL thread/context is set up
     * once per filtered session.
     */
    private fun previewColorEffect(): PreviewColorMatrixEffect? {
        val matrix = previewColorMatrix ?: return null
        previewColorEffect?.let {
            it.updateMatrix(matrix)
            return it
        }
        return PreviewColorMatrixEffect(matrix).also { previewColorEffect = it }
    }

    /**
     * MIN-3655: applies (or clears, with null) the preview colour matrix, and
     * sets whether the preview must be a TextureView ([previewCompatibilityMode]).
     *
     * Three cases, cheapest first:
     * - **Retune** (matrix values change, still non-identity): nothing rebinds
     *   and nothing is recreated — the effect reads the new matrix on its next
     *   frame. This is the slider-drag path.
     * - **Implementation-mode change**: the PreviewView is recreated and the
     *   Preview use case re-pointed at it, no rebind.
     * - **Crossing the identity boundary**: the effect has to enter or leave the
     *   UseCaseGroup, so [updateLifecycle] rebinds. That rebuilds every use case
     *   from this state, so the analysis-stream configuration (MIN-3577) is
     *   re-asserted by construction.
     *
     * Returns true when the PreviewView instance was replaced (the platform view
     * must re-attach). No-op (false) on the texture path (multi-sensor /
     * ANALYSIS_ONLY), where Dart's ColorFiltered tints the texture directly.
     */
    fun applyPreviewColorFilter(
        matrix: List<Double>?,
        compatiblePreview: Boolean,
        activity: Activity,
    ): Boolean {
        val filterednessChanged = (previewColorMatrix != null) != (matrix != null)
        val modeChanged = previewCompatibilityMode != compatiblePreview
        previewColorMatrix = matrix
        previewCompatibilityMode = compatiblePreview
        if (previewView == null) return false
        var recreated = false
        if (modeChanged) {
            previewView = buildPreviewView(activity)
            recreated = true
        }
        if (filterednessChanged) {
            updateLifecycle(activity)
            if (matrix == null) {
                // Unbound above, so the effect is out of the pipeline and its GL
                // thread can go.
                previewColorEffect?.release()
                previewColorEffect = null
            }
        } else {
            if (matrix != null) previewColorEffect?.updateMatrix(matrix)
            if (recreated) previews?.firstOrNull()?.setSurfaceProvider(previewView!!.surfaceProvider)
        }
        return recreated
    }

    @SuppressLint("RestrictedApi")
    private fun surfaceProvider(executor: Executor, cameraId: String): Preview.SurfaceProvider {
//        Log.d("SurfaceProviderCamX", "Creating surface provider for $cameraId")
        return Preview.SurfaceProvider { request: SurfaceRequest ->
            val resolution = request.resolution
            //Log.d("CameraX", "surfaceProvider -> Preview size: width=${resolution.width}, height=${resolution.height}")
            val texture = textureEntries[cameraId]!!.surfaceTexture()
            texture.setDefaultBufferSize(resolution.width, resolution.height)
            val surface = Surface(texture)
            request.provideSurface(surface, executor) {
//                Log.d("CameraX", "Surface request result: ${it.resultCode}")
                surface.release()
            }
        }
    }

    fun setLinearZoom(zoom: Float) {
        // Remembered so the next rebind can put it back — see
        // [restoreCameraControlState]. (MIN-3655)
        lastLinearZoom = zoom
        val camera = previewCamera ?: concurrentCamera?.cameras?.firstOrNull()
            ?: throw Exception("Trying to set the zoom before setting the preview")
        val applied = applyLinearZoom(camera, zoom)
        // Crop-region zoom moves what the tap regions refer to. (MIN-6738)
        tapMetering?.let { metering ->
            applied.addListener({ metering.onZoomChanged() }, { mainHandler.post(it) })
        }
    }

    /// Sends 1× as an exact ratio, see [ZoomMath.isOneTimes].
    private fun applyLinearZoom(camera: Camera, zoom: Float): ListenableFuture<Void> {
        val range = camera.cameraInfo.zoomState.value
        val oneTimes = range != null && ZoomMath.isOneTimes(zoom, range.minZoomRatio, range.maxZoomRatio)
        return if (oneTimes) camera.cameraControl.setZoomRatio(1f) else camera.cameraControl.setLinearZoom(zoom)
    }

    /// Exposure compensation, in device index steps (MIN-2312 maps the app's
    /// normalised brightness onto them). Remembered for the same reason as the
    /// zoom: an unbind resets `ExposureControl` to index 0. (MIN-3655)
    fun setExposureCompensationIndex(index: Int) {
        lastExposureIndex = index
        mainCameraControl.setExposureCompensationIndex(index)
    }

    fun startFocusAndMetering(autoFocusAction: FocusMeteringAction) {
        mainCameraControl.startFocusAndMetering(autoFocusAction)
    }

    /**
     * Tap-to-focus at ([u], [v]), normalised over the *displayed* preview frame
     * (0,0 top-left, upright). See [TapMeteringController] for what a tap and
     * a long-press [lock] do. (MIN-6738)
     */
    @SuppressLint("RestrictedApi")
    fun focusOnPreviewPoint(activity: Activity, u: Float, v: Float, lock: Boolean, holdMillis: Long) {
        val camera = previewCamera ?: concurrentCamera?.cameras?.firstOrNull()
        if (camera == null) {
            Log.w(CamerawesomePlugin.TAG, "Tap-to-focus at ($u, $v) ignored: no camera bound")
            return
        }
        val preview = previews?.firstOrNull()
        val point = previewMeteringPoint(u, v, preview)
        if (point == null) {
            Log.w(CamerawesomePlugin.TAG, "Tap-to-focus at ($u, $v) ignored: the preview has no resolution yet")
            return
        }
        val aspect = preview?.resolutionInfo?.resolution?.let { Rational(it.width, it.height) }
        val metering = tapMetering?.takeIf { it.lifecycleOwner === activity }
            ?: TapMeteringController(
                activity,
                activity as LifecycleOwner,
                executor(activity),
                onReleased = { reason -> onTapMeteringReleased?.invoke(reason) },
            ).also {
                tapMetering?.reset("activity changed")
                tapMetering = it
            }
        metering.focusAt(camera, point, aspect, lock, holdMillis)
    }

    /**
     * The tap as a CameraX point in the camera's surface coordinates.
     *
     * The PreviewView's own factory is the source of truth: it knows the
     * display rotation, the ViewPort crop and the scale type the frame is
     * drawn with. The old `SurfaceOrientedMeteringPointFactory` call took the
     * upright screen point as if it were already sensor-oriented, so on a
     * portrait phone a tap focused about a quarter-turn away from the finger,
     * and only taps near the centre landed. (MIN-6738)
     *
     * Without a laid-out PreviewView (multi-camera, or the instant after a
     * rebind) the preview's rotation is applied by hand instead.
     */
    @SuppressLint("RestrictedApi")
    private fun previewMeteringPoint(u: Float, v: Float, preview: Preview?): MeteringPoint? {
        val view = previewView
        if (view != null && sensors.size <= 1 && view.width > 0 && view.height > 0) {
            val point = view.meteringPointFactory.createPoint(
                u * view.width, v * view.height, TapMeteringController.TAP_POINT_SIZE,
            )
            // An unready PreviewView hands back an out-of-range point.
            if (point.x in 0f..1f && point.y in 0f..1f) return point
            Log.d(CamerawesomePlugin.TAG, "PreviewView can't map taps yet; using the preview rotation instead")
        }
        if (preview == null) return null
        val info = preview.resolutionInfo ?: return null
        val (sx, sy) = TapMeteringMath.displayToSurface(u, v, info.rotationDegrees)
        return SurfaceOrientedMeteringPointFactory(1f, 1f, preview)
            .createPoint(sx, sy, TapMeteringController.TAP_POINT_SIZE)
    }

    /// The tap to release once the photo being taken now is saved: focus stays put
    /// for the shot, and the next item starts from full-frame auto (MIN-5919).
    val heldTap: Int?
        get() = tapMetering?.heldTap

    fun releaseTap(tap: Int, reason: String) {
        tapMetering?.releaseTap(tap, reason)
    }

    fun releaseTapPoint(reason: String) {
        tapMetering?.releasePoint(reason)
    }

    fun setCaptureMode(captureMode: CaptureModes) {
        currentCaptureMode = captureMode
        when (currentCaptureMode) {
            CaptureModes.PHOTO -> {
                // Release video related stuff
                videoCaptures.clear()
                recordings?.forEach { it.close() }
                recordings = null

            }

            CaptureModes.VIDEO -> {
                // Release photo related stuff
                imageCaptures.clear()
            }

            else -> {
                // Preview and analysis only modes

                // Release video related stuff
                videoCaptures.clear()
                recordings?.forEach { it.close() }
                recordings = null

                // Release photo related stuff
                imageCaptures.clear()
            }
        }
    }

    @SuppressLint("RestrictedApi", "UnsafeOptInUsageError")
    fun previewSizes(): List<Size> {
        val characteristics = CameraCharacteristicsCompat.toCameraCharacteristicsCompat(
            Camera2CameraInfo.extractCameraCharacteristics(mainCameraInfos),
            Camera2CameraInfo.from(mainCameraInfos).cameraId
        )
        return CamcorderProfileResolutionQuirk(characteristics).supportedResolutions
    }

    fun qualityAvailableSizes(): List<String> {
        val supportedQualities = QualitySelector.getSupportedQualities(mainCameraInfos)
        return supportedQualities.map {
            when (it) {
                Quality.UHD -> {
                    "UHD"
                }

                Quality.HIGHEST -> {
                    "HIGHEST"
                }

                Quality.FHD -> {
                    "FHD"
                }

                Quality.HD -> {
                    "HD"
                }

                Quality.LOWEST -> {
                    "LOWEST"
                }

                Quality.SD -> {
                    "SD"
                }

                else -> {
                    "unknown"
                }
            }
        }
    }

    /// Before this state is replaced by a new setup: drop any tap (telling Dart,
    /// it is gone) and stop forwarding, so only the current state reports
    /// releases from here on. (MIN-6738)
    fun retireTapMetering(reason: String) {
        tapMetering?.reset(reason)
        tapMetering = null
        onTapMeteringReleased = null
    }

    fun stop() {
        // Stops the motion listener and clears the interop regions. (MIN-6738)
        tapMetering?.reset("camera stopped")
        cameraProvider.unbindAll()
        imageAnalysis = null
        // MIN-3655: after the unbind, so CameraX has already asked the effect's
        // surfaces to close.
        previewColorEffect?.release()
        previewColorEffect = null
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        val previous = imageAnalysisBuilder?.previewStreamSink
        imageAnalysisBuilder?.previewStreamSink = events
        if (previous == null && events != null) {
            onStreamReady(this)
        }
    }

    override fun onCancel(arguments: Any?) {
        this.imageAnalysisBuilder?.previewStreamSink?.endOfStream()
        this.imageAnalysisBuilder?.previewStreamSink = null
    }

    override fun onOrientationChanged(orientation: Int) {
        val rotation = when (orientation) {
            in 225 until 315 -> {
                Surface.ROTATION_90
            }

            in 135 until 225 -> {
                Surface.ROTATION_180
            }

            in 45 until 135 -> {
                Surface.ROTATION_270
            }

            else -> {
                Surface.ROTATION_0
            }
        }
        // Recorded even when there is no analysis use case right now, so the next
        // (re)bind starts at the current rotation instead of the default one.
        // (MIN-3655)
        lastAnalysisRotation = rotation
        // Assigning targetRotation is not free — it reconfigures the analysis use
        // case — and four orientation buckets mean most callbacks resolve to the
        // rotation already in effect. Second line of defence behind the dedupe in
        // OrientationStreamListener (MIN-3577).
        val analysis = imageAnalysis ?: return
        if (analysis.targetRotation != rotation) {
            analysis.targetRotation = rotation
        }
    }

    /// Drops the remembered zoom/exposure so the next bind starts neutral.
    /// Called when the *physical* camera changes (a sensor switch already resets
    /// flash and aspect ratio) — carrying a 5x zoom over to the front camera
    /// would be the surprising behaviour, unlike carrying it across a rebind of
    /// the same sensor. (MIN-3655)
    fun resetCameraControlState() {
        lastLinearZoom = null
        lastExposureIndex = null
    }

    /// Applies a capture ratio and returns whether the camera must rebind for it.
    /// Only 16:9 ↔ 4:3 changes what is bound (resolution + ViewPort); 4:3 ↔ 1:1
    /// differ only in the photo's crop, applied after capture.
    fun updateAspectRatio(newAspectRatio: String): Boolean {
        val boundBefore = boundConfig()
        // In CameraX, aspect ratio is an Int. RATIO_4_3 = 0 (default), RATIO_16_9 = 1
        aspectRatio = if (newAspectRatio == "RATIO_16_9") 1 else 0
        rational = if (newAspectRatio == "RATIO_16_9") Rational(9, 16) else Rational(3, 4)
        squareCapture = newAspectRatio == "RATIO_1_1"
        return boundConfig() != boundBefore
    }

    /// The ViewPort to bind. A 1:1 *video* can't be cropped after the fact, so
    /// only video keeps a square ViewPort; 1:1 photos bind the 4:3 one.
    private fun viewPortRational(): Rational =
        if (squareCapture && currentCaptureMode == CaptureModes.VIDEO) Rational(1, 1) else rational

    private fun boundConfig() = Pair(aspectRatio, viewPortRational())

    companion object {
        /// How many times [restoreCameraControlState] retries while CameraX is
        /// still attaching the use cases. Three attempts over ~360ms comfortably
        /// covers the gap the pre-existing 200ms `postDelayed` in
        /// `setupCamera`'s initial zoom was guessing at.
        private const val MAX_CONTROL_RESTORE_ATTEMPTS = 3
        private const val CONTROL_RESTORE_RETRY_MS = 120L
    }
}