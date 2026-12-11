import 'package:camerawesome/camerawesome_plugin.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// MIN-8579: the analysis frame cap changes while the stream runs, and a rate
/// set while the camera is still starting is the one its stream opens with.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const codec = StandardMessageCodec();
  final rates = <String, Object?>{};

  setUp(() {
    rates.clear();
    messenger.setMockMessageHandler(
        'dev.flutter.pigeon.CameraInterface.setupImageAnalysisStream',
        (message) async {
      rates['setup'] = (codec.decodeMessage(message) as List)[2];
      return codec.encodeMessage(<Object?>[null]);
    });
    messenger.setMockMessageHandler(
        'dev.flutter.pigeon.CameraInterface.setAnalysisMaxFramesPerSecond',
        (message) async {
      rates['set'] = (codec.decodeMessage(message) as List)[0];
      return codec.encodeMessage(<Object?>[null]);
    });
  });

  AnalysisController controller() => AnalysisController.fromPlugin(
        onImageListener: (_) async {},
        conf: AnalysisConfig(maxFramesPerSecond: 5, autoStart: false),
      );

  test('the stream opens at the configured rate', () async {
    await controller().setup();
    expect(rates, {'setup': 5.0});
  });

  test('a rate set before setup is the one the stream opens with', () async {
    final analysis = controller();
    await analysis.setMaxFramesPerSecond(1);
    await analysis.setup();
    expect(rates, {'setup': 1.0}, reason: 'nothing sent before setup');
  });

  test('a running stream gets the new rate without a new setup', () async {
    final analysis = controller();
    await analysis.setup();
    await analysis.setMaxFramesPerSecond(1);
    expect(rates, {'setup': 5.0, 'set': 1.0});
  });

  test('a rate set while setup is on its way follows it', () async {
    final analysis = controller();
    final setup = analysis.setup();
    await analysis.setMaxFramesPerSecond(1);
    await setup;
    expect(rates, {'setup': 5.0, 'set': 1.0});
  });

  test('a stopped stream sends nothing: the camera may be another screen\'s',
      () async {
    final analysis = controller();
    await analysis.setup();
    await analysis.stop(stopNative: false);
    await analysis.setMaxFramesPerSecond(1);
    expect(rates, {'setup': 5.0});
  });
}
