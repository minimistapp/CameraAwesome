import 'dart:async';

import 'package:camerawesome/camerawesome_plugin.dart';
import 'package:camerawesome/pigeon.dart';
import 'package:camerawesome/src/orchestrator/camera_context.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// MIN-9351: a camera that can't be started used to leave its screen on a spinner, with the error unhandled.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const failure = <Object?>['camera-start-failed', 'CameraIdListIncorrectException: Expected camera missing from device.', null];
  final calls = <String>[];
  var reply = Completer<void>();

  /// What each setup is answered in turn; [failure], after [reply], once there are none left.
  final replies = <Future<List<Object?>>>[];

  final dropped = <(String, Object?)>[];

  setUp(() {
    calls.clear();
    replies.clear();
    dropped.clear();
    CamerawesomePlugin.onSetupDropped = (reason, error) => dropped.add((reason, error));
    addTearDown(() => CamerawesomePlugin.onSetupDropped = null);
    reply = Completer<void>()..complete();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final method in ['setupCamera', 'start', 'stop', 'requestPermissions', 'checkPermissions', 'setupImageAnalysisStream', 'setFilter', 'setCaptureMode', 'startAnalysis', 'stopAnalysis']) {
      messenger.setMockMessageHandler('dev.flutter.pigeon.CameraInterface.$method', (_) async {
        calls.add(method);
        if (method == 'setupCamera') {
          if (replies.isNotEmpty) return const StandardMessageCodec().encodeMessage(await replies.removeAt(0));
          await reply.future;
          return const StandardMessageCodec().encodeMessage(failure);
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

  test('a screen closed meanwhile has nothing to report, but the app can log why its camera failed', () async {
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
    expect(dropped.single.$1, 'its screen had closed when it failed');
    expect(dropped.single.$2, isA<PlatformException>());
  });

  group('while CameraX starts for the first time, a newer setup replaces the one before, which is answered false:', () {
    late Completer<List<Object?>> first, second;
    const answersToCamera = ['setCaptureMode', 'start', 'setupImageAnalysisStream'];

    setUp(() {
      first = Completer();
      second = Completer();
      replies.addAll([first.future, second.future]);
    });

    test('the screen it was for asks nothing of a camera that is not its own', () async {
      final below = context(), top = context();
      addTearDown(below.dispose);
      addTearDown(top.dispose);
      final belowStarted = start(below), topStarted = start(top);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(calls.where((c) => c == 'setupCamera'), hasLength(2));

      first.complete([false]);
      await belowStarted;
      await pumpEventQueue();
      expect(calls.toSet().intersection(answersToCamera.toSet()), isEmpty, reason: 'there is none yet: each would throw');
      expect(below.state, isA<PreparingCameraState>());
      expect(dropped, [('stopped, or another camera set up in its place, before it was up', null)]);

      second.complete([true]);
      await topStarted;
      await pumpEventQueue();
      expect(top.state, isA<PreviewCameraState>());
      expect(calls, containsAllInOrder(answersToCamera));
      expect(calls.where((c) => c == 'start'), hasLength(1));
    });

    test('a screen that set up again itself, once a permission was given, waits for that', () async {
      final camera = context();
      addTearDown(camera.dispose);
      final preparing = camera.state as PreparingCameraState;
      final started = preparing.start();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      preparing.permissionsAnswered(true, enableImageStream: true, enablePhysicalButton: false);
      await pumpEventQueue();
      expect(calls.where((c) => c == 'setupCamera'), hasLength(2));

      first.complete([false]);
      await pumpEventQueue();
      expect(calls, isNot(contains('start')));
      second.complete([true]);
      await started;
      await pumpEventQueue();
      expect(camera.state, isA<PreviewCameraState>());
      expect(calls.where((c) => c == 'start'), hasLength(1));
      expect(dropped, isEmpty);
    });

    test('and is told when that one fails', () async {
      final failures = <Object>[];
      final listening = CamerawesomePlugin.setupFailures.listen(failures.add);
      addTearDown(listening.cancel);
      final camera = context();
      addTearDown(camera.dispose);
      final preparing = camera.state as PreparingCameraState;
      final started = preparing.start();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      preparing.permissionsAnswered(true, enableImageStream: true, enablePhysicalButton: false);
      first.complete([false]);
      second.complete(failure);
      await started;
      await pumpEventQueue();
      expect(failures, hasLength(1));
      expect(calls, isNot(contains('start')));
    });
  });
}
