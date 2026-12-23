import 'package:camerawesome/camerawesome_plugin.dart';
import 'package:camerawesome/pigeon.dart';
import 'package:camerawesome/src/orchestrator/camera_context.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// MIN-5919: opening the camera must not push the seeded zoom 0, which Android
/// reads as the widest lens. A zoom that was asked for survives a state change.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const codec = StandardMessageCodec();
  final zooms = <Object?>[];

  setUp(() {
    zooms.clear();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler('dev.flutter.pigeon.CameraInterface.setZoom', (message) async {
      zooms.add((codec.decodeMessage(message) as List).first);
      return codec.encodeMessage(<Object?>[null]);
    });
    messenger.setMockMessageHandler(
      'dev.flutter.pigeon.CameraInterface.setCaptureMode',
      (_) async => codec.encodeMessage(<Object?>[null]),
    );
  });

  tearDown(() => debugDefaultTargetPlatformOverride = null);

  CameraContext open(SensorConfig config) => CameraContext.create(
        config,
        initialCaptureMode: CaptureMode.photo,
        saveConfig: SaveConfig.photo(),
        exifPreferences: ExifPreferences(saveGPSLocation: false),
        filter: AwesomeFilter.None,
        enablePhysicalButton: false,
      );

  Future<void> toPhoto(CameraContext context) => context.changeState(PhotoCameraState.from(context));

  test('Android: opening leaves the camera at its own 1x', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await toPhoto(open(SensorConfig.single()));
    expect(zooms, isEmpty);
  });

  test('Android: a zoom that was asked for is kept, the widest (0) included', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final config = SensorConfig.single();
    await config.setZoom(0);
    await toPhoto(open(config));
    expect(zooms, [0.0, 0.0]);

    zooms.clear();
    await toPhoto(open(SensorConfig.single(zoom: 0.4)));
    expect(zooms, [0.4]);
  });

  test('Android: opening with an explicit zoom of 0 opens on the widest lens', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await toPhoto(open(SensorConfig.single(zoom: 0)));
    expect(zooms, [0.0]);
  });

  test('switching the lens does not turn an untouched zoom into a requested one', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMessageHandler(
      'dev.flutter.pigeon.CameraInterface.setSensor',
      (_) async => codec.encodeMessage(<Object?>[null]),
    );
    final context = open(SensorConfig.single());
    context.state.setSensorType(0, SensorType.wideAngle, '0');
    await pumpEventQueue();
    expect(context.sensorConfig.zoomRequested, isFalse);

    await context.sensorConfig.setZoom(0.4);
    context.state.setSensorType(0, SensorType.telephoto, '1');
    await pumpEventQueue();
    expect(context.sensorConfig.zoomRequested, isTrue);
    expect(context.sensorConfig.zoom, 0.4);
  });

  test('iOS still gets the zoom on every state change', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await toPhoto(open(SensorConfig.single()));
    expect(zooms, [0.0]);
  });
}
