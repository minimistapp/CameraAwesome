package com.apparence.camerawesome.cameraX

import kotlin.math.abs

/// CameraX's linear zoom, free of Android types so it can be unit-tested.
internal object ZoomMath {
    private const val ONE_TIMES_TOLERANCE = 0.001f

    /// The zoom ratio CameraX turns [linear] into (AOSP
    /// `ZoomControl.getZoomRatioByPercentage`: the field of view changes evenly).
    fun ratioForLinear(linear: Float, min: Float, max: Float): Float {
        if (min <= 0f || max <= min) return min
        return 1f / ((1f / min) * (1f - linear) + (1f / max) * linear)
    }

    /**
     * Whether [linear] is meant to be 1×. The curve above can round it to
     * 0.99999994, and anything below 1 may be served by the ultra-wide lens, so
     * these are sent as an exact ratio of 1 instead (MIN-5919).
     */
    fun isOneTimes(linear: Float, min: Float, max: Float): Boolean =
        min <= 1f && max >= 1f && abs(ratioForLinear(linear, min, max) - 1f) < ONE_TIMES_TOLERANCE
}
