package com.apparence.camerawesome.cameraX

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Rect
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.params.MeteringRectangle
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.Rational
import androidx.camera.camera2.interop.Camera2CameraControl
import androidx.camera.camera2.interop.Camera2CameraInfo
import androidx.camera.camera2.interop.CaptureRequestOptions
import androidx.camera.camera2.interop.ExperimentalCamera2Interop
import androidx.camera.core.Camera
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.MeteringPoint
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import com.apparence.camerawesome.CamerawesomePlugin
import com.google.common.util.concurrent.ListenableFuture
import java.util.concurrent.Executor
import kotlin.math.abs
import kotlin.math.acos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Tap-to-focus that behaves like the system camera app (MIN-6738).
 *
 * A tap here does two things:
 *  1. Runs one CameraX AF action at the point: an immediate, active scan that
 *     locks the lens where it focused. The lock is **kept** while the point is
 *     held. Cancelling it to go back to continuous AF restarts the scan
 *     (Camera2: `FOCUSED_LOCKED` + `AF_CANCEL` → "Restart AF scan"), so focus
 *     that had just landed on the tapped item hunted again and could settle on
 *     the background (MIN-5919). Only a scan that did *not* find focus is
 *     cancelled, so continuous AF can keep trying at the point.
 *  2. Sets Camera2 `CONTROL_AF_REGIONS` / `CONTROL_AE_REGIONS` via
 *     [Camera2CameraControl]. Interop options override CameraX's own values, so
 *     the regions outlive CameraX's focus action. Exposure leans towards the
 *     tapped spot but still counts the rest of the frame (see
 *     [TapMeteringMath.exposureAreas]): metering the spot alone made brightness
 *     jump on every dark or white item. White balance is left alone: metering
 *     AWB on a small patch shifted every colour on each tap.
 *
 * A locked lens must not outlive the shot it was for, so the point is released,
 * back to full-frame auto, once a photo is taken ([releaseTap]), when the app
 * hides its focus square ([releasePoint]) or the hold time is up, when the phone
 * turns past [RELEASE_ROTATION_DEGREES] (the Android stand-in for iOS's
 * subject-area-change notification), on the next tap, on a rebind and when the
 * camera stops or the activity pauses.
 *
 * Long-press ([focusAt] with `lock = true`) is the native AE/AF lock: the AF
 * action is kept (focus stays locked) and `CONTROL_AE_LOCK` pins exposure, with
 * no release on movement. Only the next tap, a rebind or the camera stopping
 * clears it.
 *
 * Main thread only.
 */
@androidx.annotation.OptIn(ExperimentalCamera2Interop::class)
class TapMeteringController(
    context: Context,
    val lifecycleOwner: LifecycleOwner,
    private val mainExecutor: Executor,
    /// A point or lock was dropped without a new tap, with the reason. The
    /// app hides its focus square and lock label then.
    private val onReleased: (String) -> Unit,
) {
    private val handler = Handler(Looper.getMainLooper())
    private val motion = MotionReleaseWatcher(context.applicationContext) { onDeviceMoved() }
    private val lifecycleObserver = LifecycleEventObserver { _, event ->
        if (event == Lifecycle.Event.ON_PAUSE) reset("activity paused")
    }
    private var observingLifecycle = false

    private var camera: Camera? = null
    private var point: MeteringPoint? = null
    private var fallbackAspect: Rational? = null

    /// A long-press lock was asked for (it may still be acquiring).
    private var locked = false

    /// The lock has settled: exposure is pinned. Kept apart from [locked] so a
    /// zoom during acquisition can't pin exposure before the point is metered.
    private var aeLocked = false

    /// Bumped by every tap and every reset, so a callback from an older
    /// action never touches state that a newer one owns.
    private var generation = 0
    private var holdTimeout: Runnable? = null

    /**
     * Focuses and meters at [point] (a CameraX point, already in the camera's
     * surface coordinates).
     *
     * @param fallbackAspect the preview surface's aspect ratio, sensor-oriented,
     *   used when [point] doesn't carry one.
     * @param lock long-press AE/AF lock, which also pins exposure and outlives a photo.
     * @param holdMillis > 0: release back to full-frame auto after this long
     *   (minimum 1 s). <= 0: hold until a release condition above; the caller
     *   then has to end the hold itself with [releasePoint].
     */
    fun focusAt(
        camera: Camera,
        point: MeteringPoint,
        fallbackAspect: Rational?,
        lock: Boolean,
        holdMillis: Long,
    ) {
        val gen = ++generation
        cancelHoldTimeout()
        motion.stop()
        val previous = this.camera
        if (previous != null && previous !== camera) {
            clearInterop(previous, "camera changed")
        }
        this.camera = camera
        this.point = point
        this.fallbackAspect = fallbackAspect
        this.locked = lock
        this.aeLocked = false
        observeLifecycle()

        val regions = meteringRegions(camera, point, fallbackAspect)
        if (regions == null) {
            Log.w(
                CamerawesomePlugin.TAG,
                "Tap-to-focus skipped: the camera reports no active array size (point=${point.x},${point.y})",
            )
            reset("no active array")
            return
        }
        applyInterop(camera, regions, aeLock = false)
        // Watch for the release from the tap itself, not from the end of the
        // scan: a turn during the scan must still count, and a hold must last
        // as long as asked however long the scan takes. A release mid-scan
        // bumps [generation], so the scan's completion below is ignored.
        if (!lock) startHolding(gen, holdMillis)

        if (regions.af == null) {
            // Fixed-focus lens: there is nothing to scan, only exposure to meter.
            Log.d(CamerawesomePlugin.TAG, "Tap-to-focus: no AF regions on this camera, metering exposure only")
            if (lock) {
                handler.postDelayed({ if (gen == generation) settleLock(camera) }, AE_SETTLE_MS)
            }
            return
        }

        val control = camera.cameraControl
        val action = FocusMeteringAction.Builder(point, FocusMeteringAction.FLAG_AF)
            .disableAutoCancel()
            .build()
        val scan = control.startFocusAndMetering(action)
        scan.addListener({
            if (gen != generation) {
                Log.d(CamerawesomePlugin.TAG, "Tap-to-focus scan finished after a newer tap or reset; ignored")
                return@addListener
            }
            val result = runCatching { scan.get() }
            val error = result.exceptionOrNull()
            if (lock) {
                if (error != null) {
                    // No scan ran (camera inactive, action rejected), so there
                    // is no focus to hold: don't pin exposure on its own.
                    Log.w(CamerawesomePlugin.TAG, "AE/AF lock not taken, the focus scan failed: ${error.message}")
                    reset("lock scan failed")
                    return@addListener
                }
                if (result.getOrNull()?.isFocusSuccessful == false) {
                    // Like the system cameras (and our iOS lock): lock where
                    // the lens ended up rather than refuse the lock.
                    Log.d(CamerawesomePlugin.TAG, "AE/AF lock: AF didn't converge, locking at the lens position it reached")
                }
                // Focus stays locked by the (never cancelled) action; pin
                // exposure too now that it has metered the point.
                settleLock(camera)
            } else {
                if (result.getOrNull()?.isFocusSuccessful == true) {
                    // Keep the action, and with it the lens, until the release.
                    Log.d(CamerawesomePlugin.TAG, "Tap-to-focus: focused at the point, holding")
                    return@addListener
                }
                Log.w(
                    CamerawesomePlugin.TAG,
                    "Tap-to-focus found no focus (${error?.message ?: "AF didn't converge"}), continuous AF takes over at the point",
                )
                // Back to CONTINUOUS_PICTURE. The interop regions keep it
                // aimed at the tapped point.
                logFailure(control.cancelFocusAndMetering(), "resume continuous AF after the tap scan")
            }
        }, mainExecutor)
    }

    /// Pins exposure for a long-press lock, with regions for the crop as it is
    /// *now* (a crop-region zoom may have moved it while the scan ran).
    private fun settleLock(camera: Camera) {
        val p = point ?: return
        val regions = meteringRegions(camera, p, fallbackAspect)
        if (regions == null) {
            Log.w(CamerawesomePlugin.TAG, "AE/AF lock not settled: the camera reports no active array size")
            reset("no active array")
            return
        }
        aeLocked = true
        applyInterop(camera, regions, aeLock = true)
    }

    /// The held tap, to hand to [releaseTap] later, or null when there is none to
    /// release (nothing tapped, or a long-press lock).
    val heldTap: Int?
        get() = if (point != null && !locked) generation else null

    /// Releases [tap] unless a newer tap, or a lock, has replaced it since.
    fun releaseTap(tap: Int, reason: String) {
        if (tap != heldTap) {
            Log.d(CamerawesomePlugin.TAG, "Tap-to-focus point not released ($reason): it was already replaced or released")
            return
        }
        reset(reason)
    }

    /// Releases the held tap, if any. A long-press lock stays.
    fun releasePoint(reason: String) {
        heldTap?.let { releaseTap(it, reason) }
    }

    /// Back to full-frame continuous AF/AE. Safe to call when nothing is active.
    fun reset(reason: String) {
        generation++
        cancelHoldTimeout()
        motion.stop()
        stopObservingLifecycle()
        val cam = camera ?: return
        val wasActive = point != null
        if (wasActive) {
            Log.d(CamerawesomePlugin.TAG, "Tap-to-focus point released: $reason")
        }
        camera = null
        point = null
        locked = false
        aeLocked = false
        clearInterop(cam, reason)
        logFailure(cam.cameraControl.cancelFocusAndMetering(), "cancel tap focus ($reason)")
        if (wasActive) onReleased(reason)
    }

    /**
     * Zoom changed. With `CONTROL_ZOOM_RATIO` the regions are post-zoom and stay
     * valid. Only the older crop-region zoom needs them recomputed.
     */
    fun onZoomChanged() {
        val cam = camera ?: return
        val p = point ?: return
        val info = Camera2CameraInfo.from(cam.cameraInfo)
        if (usesZoomRatio(info)) return
        val regions = meteringRegions(cam, p, fallbackAspect)
        if (regions == null) {
            Log.w(CamerawesomePlugin.TAG, "Tap-to-focus regions not recomputed after zoom: no active array size")
            return
        }
        applyInterop(cam, regions, aeLock = aeLocked)
    }

    private fun startHolding(gen: Int, holdMillis: Long) {
        motion.start()
        if (holdMillis > 0) {
            val timeout = Runnable { if (gen == generation) reset("hold of ${holdMillis}ms elapsed") }
            holdTimeout = timeout
            handler.postDelayed(timeout, max(holdMillis, MIN_HOLD_MS))
        }
    }

    private fun onDeviceMoved() {
        if (point == null || locked) return
        reset("device turned more than $RELEASE_ROTATION_DEGREES°")
    }

    private fun cancelHoldTimeout() {
        holdTimeout?.let { handler.removeCallbacks(it) }
        holdTimeout = null
    }

    private fun observeLifecycle() {
        if (observingLifecycle) return
        lifecycleOwner.lifecycle.addObserver(lifecycleObserver)
        observingLifecycle = true
    }

    private fun stopObservingLifecycle() {
        if (!observingLifecycle) return
        lifecycleOwner.lifecycle.removeObserver(lifecycleObserver)
        observingLifecycle = false
    }

    private fun applyInterop(camera: Camera, regions: Regions, aeLock: Boolean) {
        val options = CaptureRequestOptions.Builder().apply {
            regions.af?.let { setCaptureRequestOption(CaptureRequest.CONTROL_AF_REGIONS, arrayOf(it)) }
            if (regions.ae.isNotEmpty()) setCaptureRequestOption(CaptureRequest.CONTROL_AE_REGIONS, regions.ae)
            if (aeLock) {
                if (regions.aeLockAvailable) {
                    setCaptureRequestOption(CaptureRequest.CONTROL_AE_LOCK, true)
                } else {
                    Log.w(CamerawesomePlugin.TAG, "AE/AF lock: this camera can't lock exposure, only focus is locked")
                }
            }
        }.build()
        logFailure(
            Camera2CameraControl.from(camera.cameraControl).setCaptureRequestOptions(options),
            "set tap metering regions (aeLock=$aeLock)",
        )
    }

    private fun clearInterop(camera: Camera, reason: String) {
        logFailure(
            Camera2CameraControl.from(camera.cameraControl).clearCaptureRequestOptions(),
            "clear tap metering regions ($reason)",
        )
    }

    /// Camera-control futures fail when the camera is inactive or a newer
    /// request supersedes them. Both are expected, but log them: a regions
    /// call that silently didn't land is exactly the bug this class fixes.
    private fun logFailure(future: ListenableFuture<*>, what: String) {
        future.addListener({
            runCatching { future.get() }.onFailure { e ->
                Log.d(CamerawesomePlugin.TAG, "Couldn't $what: ${e.message}")
            }
        }, mainExecutor)
    }

    private class Regions(
        val af: MeteringRectangle?,
        val ae: Array<MeteringRectangle>,
        val aeLockAvailable: Boolean,
    )

    @SuppressLint("RestrictedApi")
    private fun meteringRegions(camera: Camera, point: MeteringPoint, fallbackAspect: Rational?): Regions? {
        val info = Camera2CameraInfo.from(camera.cameraInfo)
        val activeArray = info.getCameraCharacteristic(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)
            ?: return null
        val zoomRatio = if (usesZoomRatio(info)) 1f else camera.cameraInfo.zoomState.value?.zoomRatio ?: 1f
        val crop = TapMeteringMath.cropRegion(activeArray.width(), activeArray.height(), zoomRatio)
        // MeteringPoint.getSurfaceAspectRatio is library-restricted, but it is
        // the very value CameraX's own FocusMeteringControl reads for this.
        val aspect = point.surfaceAspectRatio ?: fallbackAspect
        val surfaceAspect = aspect?.toDouble() ?: (crop.width.toDouble() / crop.height)
        val spot = TapMeteringMath.meteringRect(point.x, point.y, point.size, surfaceAspect, crop)

        val maxAf = info.getCameraCharacteristic(CameraCharacteristics.CONTROL_MAX_REGIONS_AF) ?: 0
        val afModes = info.getCameraCharacteristic(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES) ?: IntArray(0)
        val canFocus = maxAf > 0 && afModes.contains(CameraMetadata.CONTROL_AF_MODE_AUTO)
        val maxAe = info.getCameraCharacteristic(CameraCharacteristics.CONTROL_MAX_REGIONS_AE) ?: 0
        val aeLockAvailable = info.getCameraCharacteristic(CameraCharacteristics.CONTROL_AE_LOCK_AVAILABLE) == true
        return Regions(
            af = if (canFocus) meteringRectangle(spot, MeteringRectangle.METERING_WEIGHT_MAX) else null,
            ae = TapMeteringMath.exposureAreas(point.x, point.y, spot, surfaceAspect, crop, maxAe)
                .map { (rect, weight) -> meteringRectangle(rect, weight) }
                .toTypedArray(),
            aeLockAvailable = aeLockAvailable,
        )
    }

    private fun meteringRectangle(r: TapMeteringMath.IntRect, weight: Int) =
        MeteringRectangle(Rect(r.left, r.top, r.right, r.bottom), weight)

    /// Mirrors CameraX's ZoomControl choice: Android R zoom (CONTROL_ZOOM_RATIO)
    /// whenever the camera reports a zoom-ratio range, crop-region zoom otherwise.
    private fun usesZoomRatio(info: Camera2CameraInfo): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
            info.getCameraCharacteristic(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE) != null

    companion object {
        /// The phone turning this far from where it was at the tap means the
        /// user has moved on to something else.
        const val RELEASE_ROTATION_DEGREES = 15f

        /// Metering spot as a fraction of the frame. CameraX's default is 0.15.
        /// A smaller spot keeps focus, and the spot's half of exposure, on a small
        /// item (jewellery) instead of the background around it.
        const val TAP_POINT_SIZE = 0.1f

        private const val MIN_HOLD_MS = 1000L
        private const val AE_SETTLE_MS = 500L
    }
}

/// Pure geometry for [TapMeteringController], kept free of Android types so it
/// can be unit-tested on the JVM.
object TapMeteringMath {
    data class IntRect(val left: Int, val top: Int, val right: Int, val bottom: Int) {
        val width get() = right - left
        val height get() = bottom - top
        val area get() = width.toLong() * height
    }

    /**
     * A normalised point in the *displayed* (upright) preview to the same point
     * in the camera surface, which is sensor-oriented. [rotationDegrees] is the
     * clockwise rotation from surface to display (`ResolutionInfo.rotationDegrees`).
     */
    fun displayToSurface(u: Float, v: Float, rotationDegrees: Int): Pair<Float, Float> =
        when (((rotationDegrees % 360) + 360) % 360) {
            90 -> v to 1f - u
            180 -> 1f - u to 1f - v
            270 -> 1f - v to u
            else -> u to v
        }

    /**
     * The sensor region 3A coordinates refer to: the whole active array, or with
     * crop-region zoom the centred crop at [zoomRatio] (as CameraX's
     * CropRegionZoomImpl computes it). Origin is the active array's top-left.
     */
    fun cropRegion(activeWidth: Int, activeHeight: Int, zoomRatio: Float): IntRect {
        if (zoomRatio <= 1f) return IntRect(0, 0, activeWidth, activeHeight)
        val w = activeWidth / zoomRatio
        val h = activeHeight / zoomRatio
        val left = ((activeWidth - w) / 2f).toInt()
        val top = ((activeHeight - h) / 2f).toInt()
        return IntRect(left, top, (left + w).toInt(), (top + h).toInt())
    }

    /**
     * A normalised surface point to its metering rectangle in [crop], the same
     * way CameraX's FocusMeteringControl does it: when the surface's aspect
     * ratio differs from the crop's, the surface only covers the centre of the
     * crop, so the point is moved into that part first.
     */
    fun meteringRect(
        x: Float,
        y: Float,
        size: Float,
        surfaceAspect: Double,
        crop: IntRect,
    ): IntRect {
        val cropAspect = crop.width.toDouble() / crop.height
        var ax = x
        var ay = y
        if (abs(surfaceAspect - cropAspect) > 1e-3) {
            if (surfaceAspect > cropAspect) {
                // Wider surface: it spans the crop's width, not all of its height.
                val heightOfFov = (surfaceAspect / cropAspect).toFloat()
                ay = ((heightOfFov - 1f) / 2f + y) / heightOfFov
            } else {
                val widthOfFov = (cropAspect / surfaceAspect).toFloat()
                ax = ((widthOfFov - 1f) / 2f + x) / widthOfFov
            }
        }
        val cx = crop.left + ax.coerceIn(0f, 1f) * crop.width
        val cy = crop.top + ay.coerceIn(0f, 1f) * crop.height
        val halfW = max(1f, size * crop.width / 2f)
        val halfH = max(1f, size * crop.height / 2f)
        val left = (cx - halfW).roundToInt().coerceIn(crop.left, crop.right - 1)
        val top = (cy - halfH).roundToInt().coerceIn(crop.top, crop.bottom - 1)
        val right = (cx + halfW).roundToInt().coerceIn(left + 1, crop.right)
        val bottom = (cy + halfH).roundToInt().coerceIn(top + 1, crop.bottom)
        return IntRect(left, top, right, bottom)
    }

    /**
     * The areas a tap meters exposure on, with their Camera2 weights: the tapped
     * [spot] and the whole frame, half the say each, so a tap leans exposure
     * towards the item without the whole picture jumping to it (MIN-5919).
     *
     * A Camera2 weight counts per pixel, so the frame's is scaled down by how
     * much bigger it is. A camera that takes a single area ([maxAreas] 1, common)
     * can't mix two, so it gets one box around the point, wide enough to take in
     * the item's surroundings.
     */
    fun exposureAreas(
        x: Float,
        y: Float,
        spot: IntRect,
        surfaceAspect: Double,
        crop: IntRect,
        maxAreas: Int,
    ): List<Pair<IntRect, Int>> = when {
        maxAreas <= 0 -> emptyList()
        maxAreas == 1 -> listOf(meteringRect(x, y, SINGLE_AREA_SIZE, surfaceAspect, crop) to MAX_WEIGHT)
        else -> {
            val frameWeight = (MAX_WEIGHT.toDouble() * spot.area / crop.area).roundToInt().coerceAtLeast(1)
            listOf(spot to MAX_WEIGHT, crop to frameWeight)
        }
    }

    /// `MeteringRectangle.METERING_WEIGHT_MAX`, kept out of this Android-free object.
    private const val MAX_WEIGHT = 1000
    private const val SINGLE_AREA_SIZE = 0.5f

    /// Angle in degrees between two orientations given as unit quaternions
    /// (`SensorManager.getQuaternionFromVector` order: w, x, y, z).
    fun rotationDegreesBetween(a: FloatArray, b: FloatArray): Float {
        val dot = abs(a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3])
        return Math.toDegrees(2.0 * acos(min(1f, dot).toDouble())).toFloat()
    }
}

/// Reports when the phone has turned more than
/// [TapMeteringController.RELEASE_ROTATION_DEGREES] since [start].
private class MotionReleaseWatcher(
    context: Context,
    private val onMoved: () -> Unit,
) : SensorEventListener {
    private val sensorManager = context.getSystemService(Context.SENSOR_SERVICE) as? SensorManager

    /// Game rotation vector: gyro + accelerometer, no magnetometer, so a nearby
    /// metal shelf can't make it drift.
    private val sensor: Sensor? = sensorManager?.getDefaultSensor(Sensor.TYPE_GAME_ROTATION_VECTOR)
        ?: sensorManager?.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)
    private var running = false
    private var baseline: FloatArray? = null
    private val current = FloatArray(4)

    fun start() {
        baseline = null
        if (running) return
        val sm = sensorManager
        val s = sensor
        if (sm == null || s == null) {
            Log.d(CamerawesomePlugin.TAG, "No rotation-vector sensor: a tap point is held until the next tap")
            return
        }
        running = sm.registerListener(this, s, SensorManager.SENSOR_DELAY_UI)
        if (!running) {
            Log.w(CamerawesomePlugin.TAG, "Rotation-vector listener refused: a tap point is held until the next tap")
        }
    }

    fun stop() {
        if (running) sensorManager?.unregisterListener(this)
        running = false
        baseline = null
    }

    override fun onSensorChanged(event: SensorEvent) {
        SensorManager.getQuaternionFromVector(current, event.values)
        val base = baseline
        if (base == null) {
            baseline = current.copyOf()
            return
        }
        if (TapMeteringMath.rotationDegreesBetween(base, current) > TapMeteringController.RELEASE_ROTATION_DEGREES) {
            onMoved()
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}
}
