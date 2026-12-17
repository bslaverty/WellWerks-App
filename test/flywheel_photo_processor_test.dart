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
        throwsA(isA<FlywheelProcessingException>()));
  });
  test('selection is explicit and AI failures never invoke OCR', () async {
    final recognizer = FakeRecognizer();
    final cloud = FakeCloud();
    final online =
        FlywheelPhotoProcessor(cloud, FlywheelOnDeviceExtractor(recognizer));
    expect(
        (await online.extract([
          [1]
        ], FlywheelProcessingMethod.ai))
            .readings['Water meter'],
        '123');
    expect(recognizer.calls, 0);
    final offline = FlywheelPhotoProcessor(
        FakeCloud(fail: true), FlywheelOnDeviceExtractor(recognizer));
    await expectLater(
        offline.extract([
          [1]
        ], FlywheelProcessingMethod.ai),
        throwsStateError);
    expect(recognizer.calls, 0);
    final result = await offline.extract([
      [1]
    ], FlywheelProcessingMethod.ocr);
    expect(result.readings['Static pressure (flowline)'], '115');
    expect(recognizer.calls, 1);
  });
  test('native errors are sanitized and retain safe stage diagnostics',
      () async {
    const channel = MethodChannel('wellwerks/flywheel_attest');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(
          code: 'rate_limit',
          message: 'sensitive server message',
          details: {
            'cloudflare': 'yes',
            'attest': 'yes',
            'ai': 'not attempted'
          });
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    try {
      await const FlywheelAttestedCloudExtractor().extract([
        [1]
      ]);
      fail('Expected a processing error');
    } on FlywheelProcessingException catch (error) {
      expect(error.reason, contains('limit'));
      expect(error.reason, isNot(contains('sensitive')));
      expect(error.diagnostics, contains('Cloudflare: yes'));
      expect(error.diagnostics, contains('App Attest: yes'));
    }
  });

  test('AI result preserves safe model metadata and uncertain warnings',
      () async {
    const channel = MethodChannel('wellwerks/flywheel_attest');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        channel,
        (_) async => {
              'readings': {'Water meter': '-12.5'},
              'warnings': {
                'Oil meter': 'Uncertain or unreadable: review photo'
              },
              'model': 'gpt-6-astra',
              'displayType': 'Production display',
              'wellIdentifier': 'Well 2',
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final result = await const FlywheelAttestedCloudExtractor().extract([
      [1]
    ]);
    expect(result.aiModel, 'gpt-6-astra');
    expect(result.displayType, 'Production display');
    expect(result.wellIdentifier, 'Well 2');
    expect(result.warnings['Oil meter'], contains('Uncertain'));
    expect(result.readings['Water meter'], '-12.5');
  });

  test('gas diagnostics distinguish missing and rejected evidence safely',
      () async {
    const channel = MethodChannel('wellwerks/flywheel_attest');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        channel,
        (_) async => {
              'readings': {'Injection today': '317'},
              'fieldStatus': {
                'Sales gas meter': 'label_mismatch',
                'Injection today': 'accepted',
                'Injection cumulative': 'missing',
                'Injection yesterday': 'private response text',
              }
            });

    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final result = await const FlywheelAttestedCloudExtractor().extract([
      [1]
    ]);
    expect(result.readings['Injection today'], '317');
    expect(result.diagnostics,
        contains('Sales gas meter: rejected: label mismatch'));
    expect(
        result.diagnostics, contains('Injection cumulative: not found by AI'));
    expect(result.diagnostics, isNot(contains('private response text')));
  });

  test('AI response keeps the four injection readings separate', () async {
    const channel = MethodChannel('wellwerks/flywheel_attest');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        channel,
        (_) async => {
              'readings': {
                'Injection cumulative': '206',
                'Injection today': '44',
                'Injection yesterday': '120',
                'Injection flow rate': '-1.5'
              }
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final result = await const FlywheelAttestedCloudExtractor().extract([
      [1]
    ]);
    expect(result.readings, {
      'Injection cumulative': '206',
      'Injection today': '44',
      'Injection yesterday': '120',
      'Injection flow rate': '-1.5'
    });
  });

  test('image errors expose only allowlisted preparation diagnostics',
      () async {
    const channel = MethodChannel('wellwerks/flywheel_attest');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'payload_too_large', details: {
        'stage': 'image preparation',
        'originalDimensions': '4000x3000',
        'processedDimensions': '1600x1200',
        'payloadBytes': '8389000',
        'httpStatus': 'sensitive',
        'cloudflare': 'unknown',
        'attest': 'unknown',
        'ai': 'not attempted',
      });
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    try {
      await const FlywheelAttestedCloudExtractor().extract([
        [1]
      ]);
      fail('Expected preparation failure');
    } on FlywheelProcessingException catch (error) {
      expect(error.reason, contains('too large'));
      expect(error.diagnostics, contains('Original dimensions: 4000x3000'));
      expect(error.diagnostics, contains('Payload bytes: 8389000'));
      expect(error.diagnostics, contains('Error code: payload_too_large'));
      expect(error.diagnostics, isNot(contains('sensitive')));
    }
  });
}
