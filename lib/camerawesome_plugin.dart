import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:camerawesome/camerawesome_plugin.dart';
import 'package:camerawesome/pigeon.dart';
import 'package:camerawesome/src/logger.dart';
import 'package:camerawesome/src/orchestrator/adapters/pigeon_sensor_adapter.dart';
import 'package:camerawesome/src/orchestrator/models/camera_physical_button.dart';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

export 'pigeon.dart' show AndroidFocusSettings, IOSFocusSettings;
export 'src/camera_characteristics/camera_characteristics.dart';
export 'src/orchestrator/analysis/analysis_controller.dart';
export 'src/orchestrator/models/models.dart';
export 'src/orchestrator/models/sensor_type.dart';
export 'src/orchestrator/models/sensors.dart';
export 'src/orchestrator/states/states.dart';
export 'src/widgets/camera_awesome_builder.dart';
export 'src/orchestrator/analysis/analysis_to_image.dart';
export 'src/orchestrator/models/analysis/analysis_canvas.dart';

// filters
export 'src/orchestrator/models/filters/awesome_filters.dart';

// built in widgets
export 'src/widgets/widgets.dart';

// ignore: public_member_api_docs
enum CameraRunningState { starting, started, stopping, stopped }

/// Forces the EXIF Orientation written into captured JPEGs to a fixed value
/// instead of the one the device orientation sensor reports at capture time.
///
/// Use this when your app locks its UI to a single orientation and wants
/// every capture tagged accordingly, even if the user briefly tilts the phone
/// off-axis at the moment of capture. Pass `null` to clear the override and
/// resume sensor-driven behavior (the default).
///
/// Mapping:
///   • [portrait]  → captures are tagged as if the device were `portrait_up`.
///   • [landscape] → captures are tagged as if the device were `landscape_right`.
///
/// See [CamerawesomePlugin.setCaptureOrientationOverride].
enum CaptureOrientationOverride {
  portrait,
  landscape,
}

/// Don't use this class directly. Instead, use [CameraAwesomeBuilder].
class CamerawesomePlugin {
  static const EventChannel _orientationChannel =
      EventChannel('camerawesome/orientation');

  static const EventChannel _permissionsChannel =
      EventChannel('camerawesome/permissions');

  static const EventChannel _imagesChannel =
      EventChannel('camerawesome/images');

  static const EventChannel _physicalButtonChannel =
      EventChannel('camerawesome/physical_button');

  static const EventChannel _qrCodesChannel =
      EventChannel('camerawesome/qrcodes');

  static Stream<CameraOrientations>? _orientationStream;

  static Stream<CameraPhysicalButton>? _physicalButtonStream;

  static Stream<bool>? _permissionsStream;

  static Stream<Map<String, dynamic>>? _imagesStream;

  static Stream<dynamic>? _qrCodesStream;

  static CameraRunningState currentState = CameraRunningState.stopped;

  static int _setupGeneration = 0;

  /// Counts [init] calls (MIN-7683). The native side keeps a single camera and
  /// [init] replaces it, so a camera screen that opens while the previous one
  /// is still closing sets up first, and the previous screen's dispose would
  /// then [stop] the new screen's camera. A [CameraContext] records the
  /// generation its own [init] got and passes it to [stop], which does nothing
  /// once a newer setup has taken over.
  static int get setupGeneration => _setupGeneration;

  /// A native camera exists (set up and not yet stopped). Separate from
  /// [currentState], which [init] resets to stopped: a screen closing before
  /// its start() ran must still release the camera it set up.
  static bool _nativeCameraSetUp = false;

  static final _setupFailures = StreamController<Object>.broadcast();

  /// The camera of the screen now open could not be started, with the error
  /// (MIN-9351): there will be no preview, so whoever shows the camera has to
  /// say so. Without a listener the error is thrown, unhandled, as it always was.
  static Stream<Object> get setupFailures => _setupFailures.stream;

  /// Reports [error] on [setupFailures]; false when nobody listens there.
  static bool reportSetupFailure(Object error) {
    if (!_setupFailures.hasListener) return false;
    _setupFailures.add(error);
    return true;
  }

  /// Told of each camera setup that came to nothing and isn't on [setupFailures], with the error if it had one: its
  /// screen had closed, or another camera was set up in its place. For the app's own log, as [printLogs] is off.
  static void Function(String reason, Object? error)? onSetupDropped;

  /// Set it to true to print dart logs from camerawesome
  static bool printLogs = false;

  static Future<bool?> checkiOSPermissions(
      List<String?> permissionsName) async {
    final permissions =
        await CameraInterface().checkPermissions(permissionsName);
    return permissions.isEmpty;
  }

  static Future<bool> start() async {
    if (currentState == CameraRunningState.started ||
        currentState == CameraRunningState.starting) {
      return true;
    }
    final generation = _setupGeneration;
    currentState = CameraRunningState.starting;
    bool res = await CameraInterface().start();
    // A newer setup reset the state while this was in flight: it is that
    // camera's to report now.
    if (res && generation == _setupGeneration) {
      currentState = CameraRunningState.started;
    }
    return res;
  }

  /// Stops and disposes the native camera. With [generation] (the
  /// [setupGeneration] of the caller's own [init]), does nothing when a newer
  /// setup has replaced that camera (MIN-7683).
  static Future<bool> stop({int? generation}) async {
    if (generation != null && generation != _setupGeneration) {
      printLog(
          'camerawesome: not stopping camera setup #$generation, setup #$_setupGeneration has replaced it');
      return true;
    }
    if (currentState == CameraRunningState.stopping ||
        (currentState == CameraRunningState.stopped && !_nativeCameraSetUp)) {
      return true;
    }
    final stopping = _setupGeneration;
    _orientationStream = null;
    currentState = CameraRunningState.stopping;
    bool res;
    try {
      res = await CameraInterface().stop();
    } catch (e) {
      return false;
    }
    // Same as start(): a setup that happened meanwhile owns the state.
    if (stopping == _setupGeneration) {
      currentState = CameraRunningState.stopped;
      _nativeCameraSetUp = false;
    }
    return res;
  }

  static Stream<CameraOrientations>? getNativeOrientation() {
    _orientationStream ??= _orientationChannel
        .receiveBroadcastStream('orientationChannel')
        .transform(StreamTransformer<dynamic, CameraOrientations>.fromHandlers(
            handleData: (data, sink) {
      CameraOrientations? newOrientation;
      switch (data) {
        case 'LANDSCAPE_LEFT':
          newOrientation = CameraOrientations.landscape_left;
          break;
        case 'LANDSCAPE_RIGHT':
          newOrientation = CameraOrientations.landscape_right;
          break;
        case 'PORTRAIT_UP':
          newOrientation = CameraOrientations.portrait_up;
          break;
        case 'PORTRAIT_DOWN':
          newOrientation = CameraOrientations.portrait_down;
          break;
        default:
      }
      sink.add(newOrientation!);
    }));
    return _orientationStream;
  }

  static Stream<CameraPhysicalButton>? listenPhysicalButton() {
    _physicalButtonStream ??= _physicalButtonChannel
        .receiveBroadcastStream('physicalButtonChannel')
        .transform(
            StreamTransformer<dynamic, CameraPhysicalButton>.fromHandlers(
                handleData: (data, sink) {
      CameraPhysicalButton? physicalButton;
      switch (data) {
        case 'VOLUME_UP':
          physicalButton = CameraPhysicalButton.volume_up;
          break;
        case 'VOLUME_DOWN':
          physicalButton = CameraPhysicalButton.volume_down;
          break;
        default:
      }
      sink.add(physicalButton!);
    }));
    return _physicalButtonStream;
  }

  /// Decoded QR strings from the hardware `AVCaptureMetadataOutput` reader
  /// (MIN-3077). Each event is the `stringValue` of a detected QR code. The
  /// detector is event-driven and ISP-accelerated, so callers can scan QR
  /// codes without running the CPU image-analysis stream.
  ///
  /// iOS-only: on other platforms the stream completes empty (the channel is
  /// never registered there — Android keeps its own MLKit analysis path — and
  /// listening would otherwise surface a MissingPluginException as a stream
  /// error).
  static Stream<String> listenQrCodes() async* {
    if (!Platform.isIOS) return;
    yield* _machineReadableCodes().where((data) => data is String).cast<String>();
  }

  /// 1D barcodes in view of the hardware reader — retail (EAN-13/8, UPC-E;
  /// UPC-A arrives as EAN-13) and Code 128 (format `code128`) — with their
  /// on-screen geometry. Shares the
  /// `camerawesome/qrcodes` channel with [listenQrCodes]: the native side
  /// sends a QR as a plain string and the codes' geometry as a map.
  ///
  /// Each event is the barcodes the hardware reader reported in one callback.
  /// `AVCaptureMetadataOutput` decodes at most one 1D code per callback
  /// (Apple TN2325), so in practice this is the one code in view. An empty
  /// list means none were reported — but the reader isn't guaranteed to call
  /// back once a code leaves the frame, so consumers should also drop a
  /// barcode that stops being reported. iOS-only, like [listenQrCodes].
  ///
  /// A malformed entry is skipped rather than failing the whole event.
  static Stream<List<NativeBarcode>> listenBarcodes() => _codesUnder('barcodes');

  /// Every QR code in view of the hardware reader, with its on-screen
  /// geometry (format `qr`) — so a camera can show which code it is reading
  /// before it acts on one (MIN-6670). Same events and rules as
  /// [listenBarcodes], except that several QR codes can be in one event.
  ///
  /// [listenQrCodes] is unchanged: it still gets only the first QR code of
  /// each callback, as a plain string. Callers that need every code in view
  /// use this stream.
  static Stream<List<NativeBarcode>> listenQrCodeOutlines() => _codesUnder('qrCodes');

  static Stream<List<NativeBarcode>> _codesUnder(String key) async* {
    if (!Platform.isIOS) return;
    await for (final data in _machineReadableCodes()) {
      if (NativeBarcode.listFromEvent(data, key) case final codes?) yield codes;
    }
  }

  static Stream<dynamic> _machineReadableCodes() =>
      _qrCodesStream ??= _qrCodesChannel.receiveBroadcastStream('qrCodesChannel');

  static Stream<bool>? listenPermissionResult() {
    _permissionsStream ??= _permissionsChannel
        .receiveBroadcastStream('permissionsChannel')
        .transform(StreamTransformer<dynamic, bool>.fromHandlers(
            handleData: (data, sink) {
      sink.add(data);
    }));
    return _permissionsStream;
  }

  static Future<void> setupAnalysis({
    int width = 0,
    double? maxFramesPerSecond,
    required InputAnalysisImageFormat format,
    required bool autoStart,
  }) async {
    return CameraInterface().setupImageAnalysisStream(
      format.name,
      width,
      maxFramesPerSecond,
      autoStart,
    );
  }

  static Stream<Map<String, dynamic>>? listenCameraImages() {
    _imagesStream ??=
        _imagesChannel.receiveBroadcastStream('imagesChannel').transform(
      StreamTransformer<dynamic, Map<String, dynamic>>.fromHandlers(
        handleData: (data, sink) {
          sink.add(Map<String, dynamic>.from(data));
        },
      ),
    );
    return _imagesStream;
  }

  static Future receivedImageFromStream() {
    return CameraInterface().receivedImageFromStream();
  }

  /// False when the camera was stopped, or another one set up, before this one was: it is not there to be used.
  static Future<bool> init(
    SensorConfig sensorConfig,
    bool enableImageStream,
    bool enablePhysicalButton, {
    CaptureMode captureMode = CaptureMode.photo,
    required ExifPreferences exifPreferences,
    required VideoOptions? videoOptions,
    required bool mirrorFrontCamera,
  }) async {
    // Synchronous, before the first await, so a caller can read its own
    // generation right after calling init (MIN-7683). setupCamera disposes any
    // native camera that is still running, so the new one starts out stopped
    // and the next start() really starts it.
    _setupGeneration++;
    currentState = CameraRunningState.stopped;
    _nativeCameraSetUp = true;
    return CameraInterface().setupCamera(
      sensorConfig.sensors.map((e) {
        return e.toPigeon();
      }).toList(),
      sensorConfig.aspectRatio.name.toUpperCase(),
      sensorConfig.zoom,
      mirrorFrontCamera,
      enablePhysicalButton,
      sensorConfig.flashMode.name.toUpperCase(),
      captureMode.name.toUpperCase(),
      enableImageStream,
      exifPreferences,
      videoOptions,
    );
  }

  static Future<List<Size>> getSizes() async {
    final availableSizes = await CameraInterface().availableSizes();
    return availableSizes
        .whereType<PreviewSize>()
        .map((e) => Size(e.width, e.height))
        .toList();
  }

  static Future<num?> getPreviewTexture(final int cameraPosition) {
    return CameraInterface().getPreviewTextureId(cameraPosition);
  }

  static Future<void> setPreviewSize(int width, int height) {
    return CameraInterface().setPreviewSize(
        PreviewSize(width: width.toDouble(), height: height.toDouble()));
  }

  static Future<void> refresh() {
    return CameraInterface().refresh();
  }

  /// android has a limits on preview size and fallback to 1920x1080 if preview is too big
  /// So to prevent having different ratio we get the real preview Size directly from nativ side
  static Future<PreviewSize> getEffectivPreviewSize(int index) async {
    final ps = await CameraInterface().getEffectivPreviewSize(index);
    if (ps != null) {
      return PreviewSize(width: ps.width, height: ps.height);
    } else {
      return PreviewSize(width: 0, height: 0);
    }
  }

  /// you can set a different size for preview and for photo
  /// for iOS, when taking a photo, best quality is automatically used
  static Future<void> setPhotoSize(int width, int height) {
    return CameraInterface().setPhotoSize(
      PreviewSize(
        width: width.toDouble(),
        height: height.toDouble(),
      ),
    );
  }

  static Future<bool> takePhoto(CaptureRequest captureRequest) async {
    final request = captureRequest.when(
      single: (single) => {
        single.sensor.toPigeon(): single.file?.path,
      },
      multiple: (multiple) => multiple.fileBySensor.map((key, value) {
        return MapEntry(key.toPigeon(), value?.path);
      }),
    );

    return CameraInterface().takePhoto(
      request.keys.toList(),
      request.values.toList(),
    );
  }

  static Future<void> recordVideo(CaptureRequest request) {
    final pathBySensor = request.when(
      single: (single) => {
        single.sensor.toPigeon(): single.file?.path,
      },
      multiple: (multiple) => multiple.fileBySensor
          .map((key, value) => MapEntry(key.toPigeon(), value?.path)),
    );
    if (Platform.isAndroid) {
      return CameraInterface().recordVideo(
        pathBySensor.keys.toList(),
        pathBySensor.values.toList(),
      );
    } else {
      return CameraInterface().recordVideo(
        pathBySensor.keys.toList(),
        pathBySensor.values.toList(),
      );
    }
  }

  static pauseVideoRecording() {
    CameraInterface().pauseVideoRecording();
  }

  static resumeVideoRecording() {
    return CameraInterface().resumeVideoRecording();
  }

  static stopRecordingVideo() {
    return CameraInterface().stopRecordingVideo();
  }

  /// Switch flash mode from Android / iOS
  static Future<void> setFlashMode(FlashMode flashMode) {
    return CameraInterface().setFlashMode(flashMode.name.toUpperCase());
  }

  static startAutoFocus() {
    return CameraInterface().handleAutoFocus();
  }

  /// Start auto focus on a specific [position] with a given [previewSize].
  ///
  /// On Android, [position] is in [previewSize]'s space (the upright preview
  /// frame). A tap focuses once at the point and holds focus there, with
  /// exposure leaning towards it, until a photo is taken, the phone turns away,
  /// [releaseFocusPoint], the next call, or a rebind.
  /// [AndroidFocusSettings.autoCancelDurationInMillis] > 0 also releases it back
  /// to full-frame auto after that long. Without settings it is 5 s.
  /// [AndroidFocusSettings.lockFocusAndExposure] is the long-press AE/AF lock:
  /// focus and exposure stay pinned until the next [focusOnPoint], or until
  /// the camera lets go of it on its own: a rebind (capture mode, aspect ratio
  /// 4:3 ↔ 16:9, sensor switch, colour filter on/off,
  /// display rotation), [init] again, [stop], or the activity pausing.
  /// Each of those fires [tapMeteringReleased]; call [focusOnPoint] again to
  /// re-take the lock. A plain point is also released when the phone turns
  /// away from it.
  static Future<void> focusOnPoint({
    required PreviewSize previewSize,
    required Offset position,
    required AndroidFocusSettings? androidFocusSettings,
    IOSFocusSettings? iosFocusSettings,
  }) {
    return CameraInterface().focusOnPoint(
      previewSize,
      position.dx,
      position.dy,
      androidFocusSettings,
      iosFocusSettings,
    );
  }

  /// calls zoom from Android / iOS --
  static Future<void> setZoom(num zoom) {
    return CameraInterface().setZoom(zoom.toDouble());
  }

  /// switch camera sensor between [Sensors.back] and [Sensors.front]
  /// on iOS, you can specify the deviceId if you have multiple cameras
  /// call [getSensors] to get the list of available cameras
  static Future<void> setSensor(List<Sensor?> sensors) {
    return CameraInterface().setSensor(
      sensors.map((e) {
        return PigeonSensor(
          position: e?.position?.name != null
              ? PigeonSensorPosition.values.byName(e!.position!.name)
              : PigeonSensorPosition.unknown,
          deviceId: e?.deviceId,
          type: e?.type?.name != null
              ? PigeonSensorType.values.byName(e!.type!.name)
              : PigeonSensorType.unknown,
        );
      }).toList(),
    );
  }

  /// change capture mode between [CaptureMode.photo] and [CaptureMode.video]
  static Future<void> setCaptureMode(CaptureMode captureMode) {
    return CameraInterface().setCaptureMode(captureMode.name.toUpperCase());
  }

  /// enable audio mode recording or not
  static Future<void> setAudioMode(bool enableAudio) {
    return CameraInterface().setRecordingAudioMode(enableAudio);
  }

  static const MethodChannel _videoAudioChannel = MethodChannel('camerawesome/video_audio');

  /// Whether the next video recording takes sound (MIN-6820), for a sound
  /// toggle. On iOS, unlike [setAudioMode] — which detaches the microphone
  /// from the running session, so another recorder can take it — this leaves
  /// the session alone: detaching froze the preview and flashed it black. The
  /// microphone is attached as video mode starts whenever it is allowed.
  /// Android only ever sets a flag, so it goes through [setAudioMode].
  static Future<void> setRecordsAudio(bool recordsAudio) {
    if (!Platform.isIOS) return setAudioMode(recordsAudio);
    return _videoAudioChannel.invokeMethod('setRecordsAudio', recordsAudio);
  }

  /// set exif preferences when a photo is saved
  ///
  /// The GPS value can be null on Android if:
  /// - Location is disabled on the phone
  /// - ExifPreferences.saveGPSLocation is false
  /// - Permission ACCESS_FINE_LOCATION has not been granted
  static Future<bool> setExifPreferences(ExifPreferences savedExifData) {
    return CameraInterface().setExifPreferences(savedExifData);
  }

  /// Force the EXIF Orientation of captured photos to a fixed value, ignoring
  /// the device orientation sensor. Pass `null` to clear and resume the
  /// sensor-driven path. See [CaptureOrientationOverride].
  ///
  /// The override survives subsequent captures but is cleared when the camera
  /// is fully re-initialised via [setupCamera] — call this again after
  /// re-setting up the camera if you need the override to persist.
  static Future<void> setCaptureOrientationOverride(
    CaptureOrientationOverride? override,
  ) {
    return CameraInterface().setCaptureOrientationOverride(override?.name);
  }

  static const MethodChannel _previewOrientationChannel =
      MethodChannel('camerawesome/preview_orientation');

  /// Pin the *preview* connection to a fixed orientation (iOS only — Android's
  /// preview ViewPort follows the window natively). When the app locks its
  /// window orientation, transient interface-orientation excursions from
  /// native controllers presented above the app (image croppers, system
  /// pickers) must not be able to re-orient the preview; pass the lock here
  /// and `null` to resume following the window (default). `landscape` pins to
  /// the interface-landscapeLeft pose, matching the canonical landscape value
  /// of [setCaptureOrientationOverride].
  static Future<void> setPreviewOrientationOverride(
    CaptureOrientationOverride? override,
  ) {
    if (!Platform.isIOS) return Future.value();
    return _previewOrientationChannel.invokeMethod(
      'setPreviewOrientationOverride',
      override?.name,
    );
  }

  static const MethodChannel _tapMeteringChannel =
      MethodChannel('camerawesome/tap_metering');
  static StreamController<String>? _tapMeteringReleases;

  /// Fires, with the native reason, when a [focusOnPoint] point or AE/AF lock
  /// is dropped back to full-frame auto without a new [focusOnPoint]: the phone
  /// turned away or the scene changed, a photo was taken or the hold ended
  /// (Android), the camera rebound, stopped or the app paused. Hide any focus indicator then (MIN-6738).
  static Stream<String> get tapMeteringReleased {
    final controller = _tapMeteringReleases ??= StreamController<String>.broadcast(
      onListen: () => _tapMeteringChannel.setMethodCallHandler((call) async {
        if (call.method == 'released') {
          _tapMeteringReleases?.add(call.arguments is String ? call.arguments as String : '');
        }
      }),
    );
    return controller.stream;
  }

  /// The [tapMeteringReleased] reason for a [releaseFocusPoint] call. It can
  /// arrive after a newer tap, so an indicator should ignore it.
  static const String releasedByApp = 'released by the app';

  /// Android: lets go of a [focusOnPoint] point, back to full-frame auto. The
  /// lens is locked while the point is held, so call it when the focus indicator
  /// goes away. An AE/AF lock stays, and iOS releases a point by itself when the
  /// scene changes (MIN-5919).
  static Future<void> releaseFocusPoint() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    await _tapMeteringChannel.invokeMethod<void>('release');
  }

  static const MethodChannel _previewFreezeChannel =
      MethodChannel('camerawesome/preview_freeze');

  /// A small blurred copy of what the preview shows now, [width] px wide —
  /// the still a photo/video switch runs under (MIN-4185, [PreviewFreeze]).
  /// Null when nothing is on screen, or no frame came in time.
  static Future<ui.Image?> capturePreviewStill({int width = 120}) async {
    final frame = await _previewFreezeChannel.invokeMapMethod<String, Object?>('capture', width);
    if (frame == null) return null;
    final pixels = frame['pixels'];
    final frameWidth = frame['width'];
    final frameHeight = frame['height'];
    if (pixels is! Uint8List || frameWidth is! int || frameHeight is! int) return null;
    final image = Completer<ui.Image>();
    ui.decodeImageFromPixels(pixels, frameWidth, frameHeight, ui.PixelFormat.rgba8888, image.complete);
    return image.future;
  }

  /// Completes once the session has applied a capture-mode switch queued
  /// before it and the preview shows the new stream (MIN-4185).
  static Future<void> previewSettled() => _previewFreezeChannel.invokeMethod('settled');

  static const MethodChannel _closeRangeScanChannel =
      MethodChannel('camerawesome/close_range_scan');

  /// Bias the iOS session for scanning a code held close to the device
  /// (MIN-3475). Re-allows the virtual multi-camera's focus-driven fallback to
  /// the ultra-wide/macro constituent — suppressed everywhere else since
  /// MIN-3071 — which is the only way a triple-camera device (wide lens
  /// minimum focus ~20cm) can sharpen a small code held closer than that. Also
  /// restricts autofocus to the near range and disables smooth AF for faster
  /// convergence. The request survives camera (re)creation, so set it when
  /// entering a scanner screen (before or after camera init) and clear it on
  /// dispose. No-op on Android.
  static Future<void> setCloseRangeScanMode(bool enabled) {
    if (!Platform.isIOS) return Future.value();
    return _closeRangeScanChannel.invokeMethod(
      'setCloseRangeScanMode',
      enabled,
    );
  }

  /// set brightness manually with range [0,1]
  static Future<void> setBrightness(double brightness) {
    if (brightness < 0 || brightness > 1) {
      throw "Value must be between [0,1]";
    }
    return CameraInterface().setCorrection(brightness);
  }

  /// returns the max zoom available on device
  static Future<double?> getMaxZoom() {
    return CameraInterface().getMaxZoom();
  }

  /// returns the min zoom available on device
  static Future<double?> getMinZoom() {
    return CameraInterface().getMinZoom();
  }

  static Future<bool> isMultiCamSupported() {
    return CameraInterface().isMultiCamSupported();
  }

  /// Change aspect ratio when a photo is taken
  static Future<void> setAspectRatio(String ratio) {
    return CameraInterface().setAspectRatio(ratio.toUpperCase());
  }

  // TODO: implement it on Android
  /// Returns the list of available sensors on device.
  ///
  /// The list contains the back and front sensors
  /// with their name, type, uid, iso and flash availability
  ///
  /// Only available on iOS for now
  static Future<SensorDeviceData> getSensors() async {
    if (Platform.isAndroid) {
      return Future.value(SensorDeviceData());
    } else {
      // Can't use getter with pigeon, so we have to map the data manually...
      final frontSensors = await CameraInterface().getFrontSensors();
      final backSensors = await CameraInterface().getBackSensors();

      final frontSensorsData = frontSensors
          .map(
            (data) => SensorTypeDevice(
              flashAvailable: data!.flashAvailable,
              iso: data.iso,
              name: data.name,
              uid: data.uid,
              nativeZoomFactor: data.nativeZoomFactor,
              sensorType: SensorType.values.firstWhere(
                (element) => element.name == data.sensorType.name,
              ),
            ),
          )
          .toList();
      final backSensorsData = backSensors
          .map(
            (data) => SensorTypeDevice(
              flashAvailable: data!.flashAvailable,
              iso: data.iso,
              name: data.name,
              uid: data.uid,
              nativeZoomFactor: data.nativeZoomFactor,
              sensorType: SensorType.values.firstWhere(
                (element) => element.name == data.sensorType.name,
              ),
            ),
          )
          .toList();

      return SensorDeviceData(
        ultraWideAngle: backSensorsData
            .where(
              (element) => element.sensorType == SensorType.ultraWideAngle,
            )
            .toList()
            .firstOrNull,
        telephoto: backSensorsData
            .where(
              (element) => element.sensorType == SensorType.telephoto,
            )
            .toList()
            .firstOrNull,
        wideAngle: backSensorsData
            .where(
              (element) => element.sensorType == SensorType.wideAngle,
            )
            .toList()
            .firstOrNull,
        trueDepth: frontSensorsData
            .where(
              (element) => element.sensorType == SensorType.trueDepth,
            )
            .toList()
            .firstOrNull,
      );
    }
  }

  // ---------------------------------------------------
  // UTILITY METHODS
  // ---------------------------------------------------
  static Future<List<CamerAwesomePermission>?> checkAndRequestPermissions(
    bool saveGpsLocation, {
    bool checkMicrophonePermissions = true,
    bool checkCameraPermissions = true,
  }) async {
    try {
      if (Platform.isAndroid) {
        return CameraInterface()
            .requestPermissions(saveGpsLocation)
            .then((givenPermissions) {
          return givenPermissions
              .map((e) => CamerAwesomePermission.values
                  .firstWhere((element) => element.name == e))
              .toList();
        });
      } else if (Platform.isIOS) {
        // TODO iOS Return only permissions that were given

        List<String> permissions = [];
        if (checkMicrophonePermissions) {
          permissions.add("microphone");
        }
        if (checkCameraPermissions) {
          permissions.add("camera");
        }

        return CamerawesomePlugin.checkiOSPermissions(permissions)
            .then((givenPermissions) => CamerAwesomePermission.values);
      }
    } catch (e) {
      printLog("failed to check permissions here...");
      // ignore: avoid_print
      print(e);
    }
    return Future.value([]);
  }

  static Future<void> startAnalysis() {
    return CameraInterface().startAnalysis();
  }

  static Future<void> stopAnalysis() {
    return CameraInterface().stopAnalysis();
  }

  /// Changes the running analysis stream's frame cap natively, without
  /// rebinding the camera (MIN-8579). Null or 0 removes the cap.
  static Future<void> setAnalysisMaxFramesPerSecond(double? maxFramesPerSecond) {
    return CameraInterface().setAnalysisMaxFramesPerSecond(maxFramesPerSecond);
  }

  static Future<void> setFilter(AwesomeFilter filter) {
    // MIN-3655: bakeCaptures crosses to Android, where the capture bake is
    // native. iOS bakes in Dart ([FilterHandler]) and ignores the flag, as it
    // does compatiblePreview (an Android PreviewView implementation mode).
    return CameraInterface().setFilter(
      filter.matrix,
      filter.bakeCaptures,
      filter.compatiblePreview,
    );
  }

  static Future<void> setMirrorFrontCamera(bool mirrorFrontCamera) {
    return CameraInterface().setMirrorFrontCamera(mirrorFrontCamera);
  }
}

/// A barcode or QR code decoded by the iOS hardware reader (see
/// [CamerawesomePlugin.listenBarcodes] and [CamerawesomePlugin.listenQrCodeOutlines]).
class NativeBarcode {
  const NativeBarcode({required this.value, required this.format, required this.corners});

  factory NativeBarcode.fromMap(Map<dynamic, dynamic> map) => NativeBarcode(
        value: map['value'] as String,
        format: map['format'] as String,
        corners: (map['corners'] as List<dynamic>).map((v) => (v as num).toDouble()).toList(),
      );

  /// The codes under [key] (`barcodes` or `qrCodes`) of one event on the
  /// `camerawesome/qrcodes` channel, or null when the event carries none — a
  /// plain QR string, or a map with only the other kind. A malformed entry is
  /// skipped rather than failing the whole event.
  static List<NativeBarcode>? listFromEvent(Object? event, String key) {
    if (event is! Map || event[key] is! List) return null;
    return [
      for (final c in event[key] as List)
        if (tryFromMap(c) case final barcode?) barcode,
    ];
  }

  /// [fromMap], or null when [map] isn't a well-formed barcode entry.
  static NativeBarcode? tryFromMap(Object? map) {
    if (map is! Map) return null;
    final value = map['value'];
    final format = map['format'];
    final corners = map['corners'];
    // The native side always sends a full quadrilateral (four points, falling
    // back to the bounds), so anything else is malformed.
    if (value is! String || format is! String || corners is! List || corners.length != 8 || corners.any((v) => v is! num)) {
      return null;
    }
    return NativeBarcode.fromMap(map);
  }

  final String value;

  /// `ean13`, `ean8`, `upce`, `code128`, or `qr` (from [CamerawesomePlugin.listenQrCodeOutlines]).
  final String format;

  /// Flat `[x0, y0, x1, y1, x2, y2, x3, y3]` — four points, each normalised
  /// (0–1) to the on-screen preview rect.
  final List<double> corners;
}
