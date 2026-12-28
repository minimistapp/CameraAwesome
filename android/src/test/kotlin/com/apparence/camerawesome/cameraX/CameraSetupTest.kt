package com.apparence.camerawesome.cameraX

import android.Manifest
import android.app.Application
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.Rect
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.util.Size
import androidx.activity.ComponentActivity
import androidx.camera.camera2.Camera2Config
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraXConfig
import androidx.camera.lifecycle.ExperimentalCameraProviderConfiguration
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.view.TextureRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.kotlin.doReturn
import org.mockito.kotlin.mock
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowCameraCharacteristics
import org.robolectric.shadows.ShadowSystemClock
import org.robolectric.shadows.StreamConfigurationMapBuilder
import java.time.Duration
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

private const val BACK = CameraCharacteristics.LENS_FACING_BACK
private const val FRONT = CameraCharacteristics.LENS_FACING_FRONT

/**
 * [CameraAwesomeX.setupCamera] called on the main thread, as Pigeon does, with the real CameraX over Robolectric's
 * camera service (MIN-9351). The device has cameras facing [listed], and says that it has a [rear] and a [front] one.
 *
 * CameraX starts once per process, so each test class needs a JVM of its own (`forkEvery` in build.gradle) and has one
 * test. No CI runs these: from an app that has the plugin, `cd android && ./gradlew :camerawesome:testDebugUnitTest`.
 */
@RunWith(RobolectricTestRunner::class)
@LooperMode(LooperMode.Mode.INSTRUMENTATION_TEST)
@Config(sdk = [35])
abstract class CameraSetupTest(private val listed: List<Int>, private val rear: Boolean, private val front: Boolean) {
    protected val plugin = CameraAwesomeX()

    protected fun <T> onMain(block: () -> T): T {
        var result: Result<T>? = null
        InstrumentationRegistry.getInstrumentation().runOnMainSync { result = runCatching(block) }
        return result!!.getOrThrow()
    }

    /** How long it held up the main thread, in ms, and its answer. */
    protected class Setup(val blockedFor: Long, private val reply: CompletableFuture<Result<Boolean>>) {
        val answer: Result<Boolean> get() = reply.get(60, TimeUnit.SECONDS)
    }

    protected fun setUp(): Setup {
        val reply = CompletableFuture<Result<Boolean>>()
        val before = System.nanoTime()
        onMain {
            plugin.setupCamera(
                listOf(PigeonSensor(PigeonSensorPosition.BACK, PigeonSensorType.WIDEANGLE, null)),
                "RATIO_4_3", 0.0, false, false, "NONE", "PREVIEW", false, ExifPreferences(false), null,
            ) { reply.complete(it) }
        }
        return Setup((System.nanoTime() - before) / 1_000_000, reply)
    }

    protected fun openScreen() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(app).grantPermissions(Manifest.permission.CAMERA)
        shadowOf(app.packageManager).apply {
            setSystemFeature(PackageManager.FEATURE_CAMERA, rear)
            setSystemFeature(PackageManager.FEATURE_CAMERA_FRONT, front)
        }
        val cameras = shadowOf(app.getSystemService(Context.CAMERA_SERVICE) as CameraManager)
        listed.forEachIndexed { id, facing -> cameras.addCamera("$id", camera(facing)) }
        runClock()
        onMain {
            val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
            val textures = mock<TextureRegistry> { on { createSurfaceTexture() } doReturn mock<TextureRegistry.SurfaceTextureEntry>() }
            plugin.onAttachedToEngine(mock<FlutterPlugin.FlutterPluginBinding> {
                on { binaryMessenger } doReturn mock()
                on { textureRegistry } doReturn textures
                on { platformViewRegistry } doReturn mock()
                on { applicationContext } doReturn app
            })
            plugin.onAttachedToActivity(mock<ActivityPluginBinding> { on { this.activity } doReturn activity })
        }
    }

    /** With what CameraX asks of a camera, so that it has no other reason to refuse it. */
    private fun camera(facing: Int): CameraCharacteristics {
        val sizes = StreamConfigurationMapBuilder.newBuilder()
        for (size in listOf(Size(4160, 3120), Size(1920, 1080), Size(1440, 1080), Size(1280, 720), Size(640, 480))) {
            // JPEG by the camera service's own number for it.
            for (format in listOf(0x21, ImageFormat.YUV_420_888, ImageFormat.PRIVATE)) sizes.addOutputSize(format, size)
        }
        val camera = ShadowCameraCharacteristics.newCameraCharacteristics()
        shadowOf(camera).apply {
            set(CameraCharacteristics.LENS_FACING, facing)
            set(CameraCharacteristics.SENSOR_ORIENTATION, 90)
            set(CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL, 0)
            set(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP, sizes.build())
            set(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE, Rect(0, 0, 4160, 3120))
            set(CameraCharacteristics.SENSOR_INFO_PIXEL_ARRAY_SIZE, Size(4160, 3120))
            set(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES, intArrayOf(0))
            set(CameraCharacteristics.FLASH_INFO_AVAILABLE, false)
        }
        return camera
    }

    /** Robolectric's clock stands still, and with it the timer CameraX tries again by. */
    private fun runClock() = thread(isDaemon = true) {
        var last = System.nanoTime()
        while (true) {
            Thread.sleep(5)
            val now = System.nanoTime()
            ShadowSystemClock.advanceBy(Duration.ofNanos(now - last))
            last = now
        }
    }
}

class CameraThatStartsTest : CameraSetupTest(listOf(BACK, FRONT), rear = true, front = true) {
    @Test
    fun `is up, also the next time`() {
        openScreen()
        repeat(2) {
            assertEquals(true, setUp().answer.getOrThrow())
            assertNotNull(onMain { plugin.currentPreviewView() })
            onMain { plugin.stop() }
        }
    }
}

/** A tablet's only camera, a front one, listed as the rear one: CameraX looks for the front one in vain. */
class CameraThatCannotStartTest : CameraSetupTest(listOf(BACK), rear = false, front = true) {
    @Test
    fun `neither freezes the app nor goes untold, also the next time`() {
        openScreen()
        repeat(2) {
            val setup = setUp()
            val error = setup.answer.exceptionOrNull() as FlutterError
            assertEquals("camera-start-failed", error.code)
            assertTrue(error.message, error.message!!.startsWith("CameraUnavailableException: Device reporting less cameras"))
            // 36 s before; Android offers to close an app after 5.
            assertTrue("the main thread was blocked for ${setup.blockedFor} ms", setup.blockedFor < 5000)
            onMain { plugin.stop() }
        }
    }
}

/** The same tablet in an app that told CameraX, before the plugin could, to look for rear cameras only. */
class CameraOfAppThatLimitsCameraXTest : CameraSetupTest(listOf(BACK), rear = false, front = true) {
    @Test
    @androidx.annotation.OptIn(ExperimentalCameraProviderConfiguration::class)
    fun `is up, also the next time`() {
        ProcessCameraProvider.configureInstance(
            CameraXConfig.Builder.fromConfig(Camera2Config.defaultConfig())
                .setAvailableCamerasLimiter(CameraSelector.DEFAULT_BACK_CAMERA)
                .build(),
        )
        openScreen()
        repeat(2) {
            assertEquals(true, setUp().answer.getOrThrow())
            assertNotNull(onMain { plugin.currentPreviewView() })
            onMain { plugin.stop() }
        }
    }
}

/** CameraX takes about 6 s to start on a device that says it has a camera it doesn't list: long enough to close a screen. */
class ScreenClosedWhileCameraStartsTest : CameraSetupTest(listOf(BACK), rear = true, front = true) {
    @Test
    fun `its camera is not started`() {
        openScreen()
        val setup = setUp()
        onMain { plugin.stop() }
        assertEquals(false, setup.answer.getOrThrow())
        assertNull(onMain { plugin.currentPreviewView() })
    }
}

class ScreenReplacedWhileCameraStartsTest : CameraSetupTest(listOf(BACK), rear = true, front = true) {
    @Test
    fun `only the newer one gets the camera`() {
        openScreen()
        val replaced = setUp()
        val newer = setUp()
        assertEquals(false, replaced.answer.getOrThrow())
        assertEquals(true, newer.answer.getOrThrow())
        assertNotNull(onMain { plugin.currentPreviewView() })
    }
}
