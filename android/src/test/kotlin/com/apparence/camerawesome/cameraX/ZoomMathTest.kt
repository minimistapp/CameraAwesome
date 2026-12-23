package com.apparence.camerawesome.cameraX

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/// MIN-5919: 1× must not round to just under 1, where the ultra-wide takes over.
class ZoomMathTest {
    /// The app's inverse (`androidLinearZoomForRatio`), in doubles like Dart.
    private fun linearFor(ratio: Double, min: Double, max: Double) =
        ((1 / min - 1 / ratio) / (1 / min - 1 / max)).toFloat()

    @Test
    fun `1x is recognised on every zoom range`() {
        for (min in listOf(0.5f, 0.58f, 0.6f, 0.7f, 1f)) {
            for (max in listOf(4f, 8f, 10f, 15f, 20f, 30f, 100f)) {
                val linear = linearFor(1.0, min.toDouble(), max.toDouble())
                assertTrue("min=$min max=$max", ZoomMath.isOneTimes(linear, min, max))
            }
        }
    }

    @Test
    fun `other zooms are left alone`() {
        assertFalse(ZoomMath.isOneTimes(0f, 0.6f, 10f))
        assertFalse(ZoomMath.isOneTimes(1f, 0.6f, 10f))
        assertFalse(ZoomMath.isOneTimes(linearFor(1.1, 0.6, 10.0), 0.6f, 10f))
        assertFalse(ZoomMath.isOneTimes(0f, 0f, 0f))
    }
}
