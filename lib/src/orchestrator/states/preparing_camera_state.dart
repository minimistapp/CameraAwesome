import 'dart:async';
import 'dart:io';

import 'package:camerawesome/camerawesome_plugin.dart';
import 'package:camerawesome/pigeon.dart';
import 'package:camerawesome/src/logger.dart';
import 'package:camerawesome/src/orchestrator/exceptions/camera_states_exceptions.dart';
import 'package:camerawesome/src/orchestrator/models/camera_physical_button.dart';
import 'package:flutter/foundation.dart';

/// When is not ready
class PreparingCameraState extends CameraState {
  /// this is the next state we are preparing to
  final CaptureMode nextCaptureMode;

  /// plugin user can execute some code once the permission has been granted
  final OnPermissionsResult? onPermissionsResult;

  PreparingCameraState(
    super.cameraContext,
    this.nextCaptureMode, {
    this.onPermissionsResult,
  });

  @override
  CaptureMode? get captureMode => null;

  Future<void> start() async {
    final filter = cameraContext.filterController.valueOrNull;
    if (filter != null) {
      await setFilter(filter);
    }
    switch (nextCaptureMode) {
      case CaptureMode.photo:
        await _startPhotoMode();
        break;
      case CaptureMode.video:
        await _startVideoMode();
        break;
      case CaptureMode.preview:
        await _startPreviewMode();
        break;
      case CaptureMode.analysis_only:
        await _startAnalysisMode();
        break;
    }
    if (cameraContext.isDisposed) {
      printLog('camerawesome: screen closed while its camera started, skipping analysis setup');
      return;
    }
    // Reported on CamerawesomePlugin.setupFailures (MIN-9351).
    if (!_isReady) {
      printLog('camerawesome: the camera could not be set up, skipping analysis setup');
      return;
    }
    await cameraContext.analysisController?.setup();
    if (nextCaptureMode == CaptureMode.analysis_only) {
      // Analysis controller needs to be setup before going to AnalysisCameraState
      cameraContext.changeState(AnalysisCameraState.from(cameraContext));
    }

    if (cameraContext.enablePhysicalButton) {
      initPhysicalButton();
    }
  }

  /// subscription for permissions
  StreamSubscription? _permissionStreamSub;

  /// subscription for physical button
  StreamSubscription? _physicalButtonStreamSub;

  // FIXME: Remove enableImageStream & enablePhysicalButton options here
  Future<void> initPermissions(
    SensorConfig sensorConfig, {
    required bool enableImageStream,
    required bool enablePhysicalButton,
  }) async {
    // wait user accept permissions to init widget completely on android
    if (Platform.isAndroid) {
      _permissionStreamSub =
          CamerawesomePlugin.listenPermissionResult()!.listen(
        (res) => permissionsAnswered(
          res,
          enableImageStream: enableImageStream,
          enablePhysicalButton: enablePhysicalButton,
        ),
      );
    }
    final grantedPermissions =
        await CamerawesomePlugin.checkAndRequestPermissions(
      cameraContext.exifPreferences.saveGPSLocation,
      checkCameraPermissions: true,
      checkMicrophonePermissions:
          cameraContext.initialCaptureMode == CaptureMode.video,
    );
    if (cameraContext.exifPreferences.saveGPSLocation &&
        !(grantedPermissions?.contains(CamerAwesomePermission.location) ==
            true)) {
      cameraContext.exifPreferences = ExifPreferences(saveGPSLocation: false);
      cameraContext.state
          .when(onPhotoMode: (pm) => pm.shouldSaveGpsLocation(false));
    }
    if (onPermissionsResult != null) {
      onPermissionsResult!(
          grantedPermissions?.hasRequiredPermissions() == true);
    }
  }

  /// Android answered a permission request, any of the app's: a camera not up yet is set up again.
  @visibleForTesting
  void permissionsAnswered(
    bool granted, {
    required bool enableImageStream,
    required bool enablePhysicalButton,
  }) {
    if (granted && !_isReady) {
      _init(
        enableImageStream: enableImageStream,
        enablePhysicalButton: enablePhysicalButton,
      );
    }
    onPermissionsResult?.call(granted);
  }

  void initPhysicalButton() {
    _physicalButtonStreamSub?.cancel();
    _physicalButtonStreamSub =
        CamerawesomePlugin.listenPhysicalButton()!.listen(
      (res) async {
        if (res == CameraPhysicalButton.volume_down ||
            res == CameraPhysicalButton.volume_up) {
          cameraContext.state.when(
            onPhotoMode: (pm) => pm.takePhoto(),
            onVideoMode: (vm) => vm.startRecording(),
            onVideoRecordingMode: (vrm) => vrm.stopRecording(),
          );
        }
      },
    );
  }

  @override
  void setState(CaptureMode captureMode) {
    throw CameraNotReadyException(
      message:
          '''You can't change current state while camera is in PreparingCameraState''',
    );
  }

  /////////////////////////////////////
  // PRIVATES
  /////////////////////////////////////

  Future _startVideoMode() async {
    await Future.delayed(const Duration(milliseconds: 500));
    if (!await _init(
      enableImageStream: cameraContext.imageAnalysisEnabled,
      enablePhysicalButton: cameraContext.enablePhysicalButton,
    )) {
      return;
    }
    cameraContext.changeState(VideoCameraState.from(cameraContext));

    return CamerawesomePlugin.start();
  }

  Future _startPhotoMode() async {
    await Future.delayed(const Duration(milliseconds: 500));
    if (!await _init(
      enableImageStream: cameraContext.imageAnalysisEnabled,
      enablePhysicalButton: cameraContext.enablePhysicalButton,
    )) {
      return;
    }
    cameraContext.changeState(PhotoCameraState.from(cameraContext));

    return CamerawesomePlugin.start();
  }

  Future _startPreviewMode() async {
    await Future.delayed(const Duration(milliseconds: 500));
    if (!await _init(
      enableImageStream: cameraContext.imageAnalysisEnabled,
      enablePhysicalButton: cameraContext.enablePhysicalButton,
    )) {
      return;
    }
    cameraContext.changeState(PreviewCameraState.from(cameraContext));

    return CamerawesomePlugin.start();
  }

  Future _startAnalysisMode() async {
    await Future.delayed(const Duration(milliseconds: 500));
    if (!await _init(
      enableImageStream: cameraContext.imageAnalysisEnabled,
      enablePhysicalButton: cameraContext.enablePhysicalButton,
    )) {
      return;
    }

    // On iOS, we need to start the camera to get the first frame because there
    // is no "AnalysisMode" at all.
    if (Platform.isIOS) {
      return CamerawesomePlugin.start();
    }
  }

  bool _isReady = false;

  /// The newest setup: a permission given meanwhile makes for a second one.
  Future<bool>? _setup;

  Future<bool> _init({
    required bool enableImageStream,
    required bool enablePhysicalButton,
  }) =>
      _setup = _setUp(
        enableImageStream: enableImageStream,
        enablePhysicalButton: enablePhysicalButton,
      );

  // TODO Refactor this (make it stream providing state)
  Future<bool> _setUp({
    required bool enableImageStream,
    required bool enablePhysicalButton,
  }) async {
    // Disposed during the start delay: setting up now would replace the camera
    // of the screen that took over (MIN-7683).
    if (cameraContext.isDisposed) {
      printLog('camerawesome: screen closed before its camera was set up, skipping setup');
      return false;
    }
    initPermissions(
      sensorConfig,
      enableImageStream: enableImageStream,
      enablePhysicalButton: enablePhysicalButton,
    );
    final setup = CamerawesomePlugin.init(
      sensorConfig,
      enableImageStream,
      enablePhysicalButton,
      captureMode: nextCaptureMode,
      exifPreferences: cameraContext.exifPreferences,
      videoOptions: saveConfig?.videoOptions,
      mirrorFrontCamera: saveConfig?.mirrorFrontCamera ?? false,
    );
    // init bumps the generation before its first await, so this is our own
    // setup's number even if another screen sets up while we wait (MIN-7683).
    final generation = cameraContext.setupGeneration = CamerawesomePlugin.setupGeneration;
    final bool isUp;
    try {
      isUp = await setup;
    } catch (e) {
      if (cameraContext.isDisposed) {
        _dropped('its screen had closed when it failed', e);
        return false;
      }
      if (!CamerawesomePlugin.reportSetupFailure(e)) rethrow;
      return false;
    }
    // Disposed while setting up: dispose already stopped this camera (it owned
    // the generation), so don't start it again.
    if (cameraContext.isDisposed) {
      printLog('camerawesome: screen closed while its camera was set up, not starting it');
      return false;
    }
    if (!isUp) {
      // By this very screen (see [permissionsAnswered]): that one is its camera.
      if (cameraContext.setupGeneration != generation) return _setup!;
      _dropped('stopped, or another camera set up in its place, before it was up');
      return false;
    }
    _isReady = true;
    return _isReady;
  }

  void _dropped(String reason, [Object? error]) {
    printLog('camerawesome: camera setup dropped, $reason${error == null ? '' : ': $error'}');
    CamerawesomePlugin.onSetupDropped?.call(reason, error);
  }

  @override
  void dispose() {
    _permissionStreamSub?.cancel();
    _physicalButtonStreamSub?.cancel();
  }
}
