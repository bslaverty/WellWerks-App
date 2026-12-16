import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wellwerks/services/flywheel_on_device_ocr.dart';
import 'package:wellwerks/services/flywheel_ocr_parser.dart';
import 'package:wellwerks/services/flywheel_photo_processor.dart';

class FakeCloud implements FlywheelCloudExtractor {
  FakeCloud({this.fail = false});
  final bool fail;
  int calls = 0;
  @override
  bool get available => true;
  @override
  Future<FlywheelOcrResult> extract(List<List<int>> photos) async {
    calls++;
    if (fail) throw StateError('offline');
    return const FlywheelOcrResult(
        {'Water meter': '123'}, {'Water meter': 'review'});
  }
}

class FakeRecognizer implements FlywheelTextRecognizer {
  int calls = 0;
  @override
  bool get available => true;
  @override
  Future<List<FlywheelOcrLine>> recognize(Uint8List photo) async {
    calls++;
    return [
      const FlywheelOcrLine(
          text: 'Flowline 115',
          left: .1,
          top: .1,
          width: .3,
          height: .05,
          confidence: .99)
    ];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('cloud candidates are validated and always flagged for review',
      () async {
    const channel = MethodChannel('wellwerks/flywheel_attest');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        channel,
        (_) async => {
              'readings': {'Water meter': '-123.5'}
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const cloud = FlywheelAttestedCloudExtractor();
    final result = await cloud.extract([
      [1]
    ]);
    expect(result.readings['Water meter'], '-123.5');
    expect(result.warnings['Water meter'], contains('review required'));
    messenger.setMockMethodCallHandler(
        channel,
        (_) async => {
              'readings': {'Water meter': '123 PSI'}
            });
    await expectLater(
        cloud.extract([
          [1]
        ]),
        throwsFormatException);
  });
  test('uses cloud first and falls back to local OCR on failure', () async {
    final recognizer = FakeRecognizer();
    final cloud = FakeCloud();
    final online =
        FlywheelPhotoProcessor(cloud, FlywheelOnDeviceExtractor(recognizer));
    expect(
        (await online.extract([
          [1]
        ]))
            .readings['Water meter'],
        '123');
    expect(recognizer.calls, 0);
    final offline = FlywheelPhotoProcessor(
        FakeCloud(fail: true), FlywheelOnDeviceExtractor(recognizer));
    final result = await offline.extract([
      [1]
    ]);
    expect(result.readings['Static pressure (flowline)'], '115');
    expect(result.diagnostics, contains('used on-device OCR'));
  });
}
