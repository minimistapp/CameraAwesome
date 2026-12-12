import 'dart:async';

import 'package:camerawesome/camerawesome_plugin.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// MIN-7934: a frame still in the listener when its camera is torn down (a quick
/// Capture mode switch) must not be acked: the ack would reach the next camera,
/// or none, and throw CAMERA_MUST_BE_INIT uncaught.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <String>[];
  late MockStreamHandlerEventSink frames;
  var ackFails = false;

  final frame = <String, dynamic>{
    'format': 'jpeg',
    'jpegImage': Uint8List(4),
    'width': 4,
    'height': 4,
    'rotation': 'rotation0deg',
  };

  setUp(() {
    calls.clear();
    ackFails = false;
    for (final method in [
      'startAnalysis',
      'stopAnalysis',
      'receivedImageFromStream',
      'setupImageAnalysisStream',
    ]) {
      messenger.setMockMessageHandler(
          'dev.flutter.pigeon.CameraInterface.$method', (_) async {
        calls.add(method);
        if (method == 'receivedImageFromStream' && ackFails) {
          return const StandardMessageCodec().encodeMessage(<Object?>[
            'CAMERA_MUST_BE_INIT',
            'init must be call before start',
            null
          ]);
        }
        return const StandardMessageCodec().encodeMessage(<Object?>[null]);
      });
    }
    messenger.setMockStreamHandler(
      const EventChannel('camerawesome/images'),
      MockStreamHandler.inline(onListen: (_, sink) => frames = sink),
    );
  });

  Future<(AnalysisController, Completer<void>)> started() async {
    final listener = Completer<void>();
    final controller = AnalysisController.fromPlugin(
      onImageListener: (_) => listener.future,
      conf: AnalysisConfig(autoStart: false),
    );
    await controller.start();
    return (controller, listener);
  }

  test('a frame finished after stop is not acked', () async {
    final (controller, listener) = await started();
    frames.success(frame);
    await pumpEventQueue();
    await controller.stop(stopNative: false);
    listener.complete();
    await pumpEventQueue();
    expect(calls, ['startAnalysis']);
  });

  test('a running stream acks each frame', () async {
    final (controller, listener) = await started();
    listener.complete();
    frames.success(frame);
    await pumpEventQueue();
    expect(calls, ['startAnalysis', 'receivedImageFromStream']);
    await controller.stop(stopNative: false);
  });

  // An uncaught error from the listener fails the test by itself.
  test('a failed ack is swallowed, not thrown', () async {
    ackFails = true;
    final (controller, listener) = await started();
    listener.complete();
    frames.success(frame);
    await pumpEventQueue();
    expect(calls, ['startAnalysis', 'receivedImageFromStream']);
    await controller.stop(stopNative: false);
  });

  // MIN-8577: a stream set up stopped starts later from the app
  // (CamerawesomePlugin.startAnalysis); its frames must reach the listener.
  test('setup without autoStart listens, and starts nothing', () async {
    final received = <AnalysisImage>[];
    final controller = AnalysisController.fromPlugin(
      onImageListener: (image) async => received.add(image),
      conf: AnalysisConfig(autoStart: false),
    );
    await controller.setup();
    expect(calls, ['setupImageAnalysisStream']);
    expect(controller.enabled, isFalse);
    frames.success(frame);
    await pumpEventQueue();
    expect(received, hasLength(1));
    expect(await controller.start(), isTrue);
    expect(calls, ['setupImageAnalysisStream', 'receivedImageFromStream', 'startAnalysis']);
    await controller.stop(stopNative: false);
  });
}
