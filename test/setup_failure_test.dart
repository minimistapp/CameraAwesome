import 'dart:async';

import 'package:camerawesome/camerawesome_plugin.dart';
import 'package:camerawesome/pigeon.dart';
import 'package:camerawesome/src/orchestrator/camera_context.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// MIN-9351: a camera that can't be started used to leave its screen on a spinner, with the error unhandled.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <String>[];
  var reply = Completer<void>();

  setUp(() {
    calls.clear();
    reply = Completer<void>()..complete();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final method in ['setupCamera', 'start', 'stop', 'requestPermissions', 'checkPermissions', 'setupImageAnalysisStream', 'setFilter']) {
      messenger.setMockMessageHandler('dev.flutter.pigeon.CameraInterface.$method', (_) async {
        calls.add(method);
        if (method == 'setupCamera') {
          await reply.future;
          return const StandardMessageCodec().encodeMessage(<Object?>['camera-start-failed', 'CameraIdListIncorrectException: Expected camera missing from device.', null]);
        }
        return const StandardMessageCodec().encodeMessage(<Object?>[method.endsWith('Permissions') ? <String>[] : true]);
      });
      addTearDown(() => messenger.setMockMessageHandler('dev.flutter.pigeon.CameraInterface.$method', null));
    }
  });

  CameraContext context() => CameraContext.create(
        SensorConfig.single(),
        initialCaptureMode: CaptureMode.preview,
        saveConfig: null,
        exifPreferences: ExifPreferences(saveGPSLocation: false),
        filter: AwesomeFilter.None,
        enablePhysicalButton: false,
        onImageForAnalysis: (_) async {},
      );

  Future<void> start(CameraContext camera) => (camera.state as PreparingCameraState).start();

  test('a camera that cannot be started is reported, and nothing more is asked of it', () async {
    final failures = <Object>[];
    final listening = CamerawesomePlugin.setupFailures.listen(failures.add);
    addTearDown(listening.cancel);
    final camera = context();
    addTearDown(camera.dispose);

    await start(camera);
    await pumpEventQueue();

    expect(failures.single, isA<PlatformException>().having((e) => e.code, 'code', 'camera-start-failed'));
    expect(calls, contains('setupCamera'));
    expect(calls, isNot(contains('start')));
    expect(calls, isNot(contains('setupImageAnalysisStream')));
    expect(camera.state, isA<PreparingCameraState>());
  });

  test('with nobody to tell, the error is thrown', () async {
    final camera = context();
    addTearDown(camera.dispose);
    await expectLater(start(camera), throwsA(isA<PlatformException>()));
  });

  test('a screen closed meanwhile has nothing to report', () async {
    final failures = <Object>[];
    final listening = CamerawesomePlugin.setupFailures.listen(failures.add);
    addTearDown(listening.cancel);
    reply = Completer<void>();
    final camera = context();
    final started = start(camera);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(calls, contains('setupCamera'));
    camera.dispose();
    reply.complete();
    await started;
    await pumpEventQueue();
    expect(failures, isEmpty);
  });
}
