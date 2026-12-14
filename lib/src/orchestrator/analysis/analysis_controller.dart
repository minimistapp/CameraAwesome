import 'dart:async';
import 'dart:io';

import 'package:camerawesome/camerawesome_plugin.dart';
import 'package:camerawesome/src/logger.dart';

class AnalysisController {
  final OnImageForAnalysis? onImageListener;

  final Stream<Map<String, dynamic>>? _images$;

  final AnalysisConfig conf;

  StreamSubscription? imageSubscription;

  bool _analysisEnabled;

  /// Set by [setMaxFramesPerSecond]; wins over [conf]'s rate, also when it
  /// comes before [setup] (MIN-8579).
  double? _maxFramesPerSecond;

  /// This controller's stream is set up natively and not stopped: only then
  /// does a rate change reach the camera, which may otherwise be another
  /// screen's (MIN-8579).
  bool _streamSetUp = false;

  AnalysisController._({
    required Stream<Map<String, dynamic>>? images$,
    required this.conf,
    this.onImageListener,
    required bool analysisEnabled,
  })  : _images$ = images$,
        _analysisEnabled = analysisEnabled;

  factory AnalysisController.fromPlugin({
    OnImageForAnalysis? onImageListener,
    required AnalysisConfig? conf,
  }) =>
      AnalysisController._(
        onImageListener: onImageListener,
        conf: conf ?? AnalysisConfig(),
        images$: CamerawesomePlugin.listenCameraImages(),
        analysisEnabled: conf?.autoStart ?? true,
      );

  Future<void> setup() async {
    if (onImageListener == null) {
      printLog("...AnalysisController off, no onImageListener");
      return;
    }
    if (imageSubscription != null) {
      printLog('AnalysisController controller already started');
      return;
    }

    final maxFramesPerSecond = _maxFramesPerSecond ?? conf.maxFramesPerSecond;
    if (Platform.isIOS) {
      await CamerawesomePlugin.setupAnalysis(
        format: conf.cupertinoOptions.outputFormat,
        // Long-edge request; 0 keeps the native 1024 default (MIN-3475).
        width: conf.cupertinoOptions.width,
        maxFramesPerSecond: maxFramesPerSecond,
        autoStart: conf.autoStart,
      );
    } else {
      await CamerawesomePlugin.setupAnalysis(
        format: conf.androidOptions.outputFormat,
        width: conf.androidOptions.width,
        maxFramesPerSecond: maxFramesPerSecond,
        autoStart: conf.autoStart,
      );
    }
    _streamSetUp = true;
    // Changed while the setup call was on its way: it carried the old rate.
    final changed = _maxFramesPerSecond;
    if (changed != null && changed != maxFramesPerSecond) {
      await CamerawesomePlugin.setAnalysisMaxFramesPerSecond(changed);
    }

    if (conf.autoStart) {
      await start();
    } else {
      // Listening already: the native stream starts later (start(), or
      // CamerawesomePlugin.startAnalysis from the app), and its frames must
      // reach the listener then (MIN-8577).
      _listen();
    }
    printLog("...AnalysisController setup");
  }

  get enabled => onImageListener != null && _analysisEnabled;

  // this should not return a bool but just throw an exception if something goes wrong
  Future<bool> start() async {
    if (onImageListener == null || (imageSubscription != null && _analysisEnabled)) {
      return false;
    }
    await CamerawesomePlugin.startAnalysis();
    _listen();
    _analysisEnabled = true;
    printLog("...AnalysisController started");
    return _analysisEnabled;
  }

  /// Subscribes to the frames (once). Without a native start nothing arrives:
  /// setup() with autoStart off listens ahead of it (MIN-8577).
  void _listen() {
    if (imageSubscription != null) return;
    late final StreamSubscription? subscription;
    subscription = _images$?.listen((event) async {
      await onImageListener!(AnalysisImage.from(event));
      // Stopped while the listener ran (the screen closed, or a mode switch
      // replaced its camera): the native camera this frame came from is gone,
      // and the ack would land on the next one or fail with
      // CAMERA_MUST_BE_INIT, uncaught (MIN-7934).
      if (imageSubscription != subscription) {
        printLog(
            'camerawesome: analysis stopped during a frame, not acking it');
        return;
      }
      await CamerawesomePlugin.receivedImageFromStream().catchError((Object e) {
        printLog(
            'camerawesome: frame ack failed, the camera was torn down: $e');
      });
    });
    imageSubscription = subscription;
  }

  /// Changes how many frames a second the camera sends for analysis, while it
  /// runs (MIN-8579). Frames above the cap are dropped natively, before they
  /// are copied, and the preview keeps running: re-running [setup] would
  /// rebind the camera on Android. A rate set before [setup] has reached the
  /// camera is kept for it: the builder can show the camera while it starts.
  /// After [stop] the camera may be another screen's, so nothing is sent.
  Future<void> setMaxFramesPerSecond(double maxFramesPerSecond) async {
    if (onImageListener == null) {
      printLog('...AnalysisController off, frame rate not changed');
      return;
    }
    _maxFramesPerSecond = maxFramesPerSecond;
    if (!_streamSetUp) {
      printLog('...AnalysisController not set up, frame rate kept for setup');
      return;
    }
    await CamerawesomePlugin.setAnalysisMaxFramesPerSecond(maxFramesPerSecond);
  }

  /// Stops listening to analysis frames. [stopNative] false leaves the native
  /// stream alone: used when another camera screen has already replaced this
  /// one's camera and owns the stream now (MIN-7683).
  Future<void> stop({bool stopNative = true}) async {
    _streamSetUp = false;
    if (onImageListener == null || imageSubscription == null) {
      return;
    }
    _analysisEnabled = false;
    // Detached before the native call: CameraContext.dispose doesn't await this
    // and stops the camera next, so a frame finishing meanwhile must already see
    // the stream stopped (MIN-7934).
    final subscription = imageSubscription;
    imageSubscription = null;
    unawaited(subscription?.cancel());
    if (stopNative) {
      await CamerawesomePlugin.stopAnalysis();
    }
  }
}
