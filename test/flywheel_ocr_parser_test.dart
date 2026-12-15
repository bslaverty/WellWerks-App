import 'package:flutter_test/flutter_test.dart';
import 'package:wellwerks/services/flywheel_ocr_parser.dart';
import 'package:wellwerks/services/flywheel_shift_service.dart';
import 'package:flutter/services.dart';
import 'package:wellwerks/services/flywheel_on_device_ocr.dart';
import 'package:wellwerks/utils/flywheel_shift_calculations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  FlywheelOcrLine line(String text, double top,
          {double left = 0.1, double width = 0.3, double confidence = 0.99}) =>
      FlywheelOcrLine(
          text: text,
          left: left,
          top: top,
          width: width,
          height: 0.04,
          confidence: confidence);

  test('matches flowline to static and keeps signed decimals', () {
    final result = parseFlywheelOcr([
      [
        const FlywheelOcrLine(
            text: 'PIT-4103 Flowline',
            left: 0.1,
            top: 0.2,
            width: 0.3,
            height: 0.05,
            confidence: 0.99),
        const FlywheelOcrLine(
            text: '-12.5',
            left: 0.6,
            top: 0.2,
            width: 0.1,
            height: 0.05,
            confidence: 0.99),
      ]
    ]);
    expect(result.readings, {'Static pressure (flowline)': '-12.5'});
    expect(result.warnings, isEmpty);
  });

  test('distinguishes flow rate and separate injection daily totals', () {
    final result = parseFlywheelOcr([
      [
        line('Injection Gas', 0.05),
        line('Flow Rate', 0.1),
        line('99', 0.1, left: 0.6),
        line('Today Total', 0.2),
        line('-12.5', 0.2, left: 0.6),
        line('Yesterday Total', 0.3),
        line('40', 0.3, left: 0.6),
        line('Cumulative Total', 0.4),
        line('125', 0.4, left: 0.6)
      ],
      [
        line('Buyback Meter', 0.05),
        line('Today Total', 0.2),
        line('7', 0.2, left: 0.6),
        line('Yesterday Total', 0.3),
        line('10', 0.3, left: 0.6),
        line('Total', 0.4),
        line('300', 0.4, left: 0.6)
      ],
    ]);
    expect(result.readings, {
      'Injection today': '-12.5',
      'Injection yesterday': '40',
      'Injection cumulative': '125',
      'Buyback today': '7',
      'Buyback yesterday': '10',
      'Buyback cumulative': '300'
    });
  });

  test('omits low confidence, ambiguous, and conflicting readings', () {
    final result = parseFlywheelOcr([
      [
        line('Tubing', 0.1),
        line('100', 0.1, left: 0.6, confidence: 0.5),
        line('Casing', 0.2),
        line('10', 0.2, left: 0.6),
        line('11', 0.2, left: 0.8),
        line('Flowline', 0.3),
        line('12', 0.3, left: 0.6)
      ],
      [line('Flowline', 0.3), line('13', 0.3, left: 0.6)],
    ]);
    expect(result.readings, isEmpty);
    expect(
        result.warnings.keys,
        containsAll([
          'Tubing pressure',
          'Casing pressure',
          'Static pressure (flowline)'
        ]));
  });

  test('does not interpret sensor id or separator pressure as readings', () {
    final result = parseFlywheelOcr([
      [line('PIT-4103', 0.1), line('Separator pressure 350', 0.2)]
    ]);
    expect(result.readings, isEmpty);
    expect(result.warnings, contains('Static pressure (flowline)'));
  });

  test('does not treat equipment temperatures or valve position as pressure',
      () {
    final result = parseFlywheelOcr([
      [
        line('Flowline temperature 120', 0.1),
        line('Tubing valve position 45', 0.2)
      ]
    ]);
    expect(result.readings, isEmpty);
  });

  test('low-confidence meter heading blocks the associated total', () {
    final result = parseFlywheelOcr([
      [
        line('Injection Gas', 0.05, confidence: 0.5),
        line('Today Total', 0.2),
        line('7', 0.2, left: 0.6)
      ]
    ]);
    expect(result.readings, isEmpty);
    expect(result.warnings['Injection today'],
        'Low-confidence meter identification');
  });

  test('each well calculates from its selected OCR accumulation source', () {
    final schedule =
        FlywheelSchedule.upcoming(DateTime(2026, 12, 14, 4), 5, 10);
    final first = FlywheelWellDraft(
        injectionSource: 'Today Total', buybackSource: 'Same as Injection Gas');
    final second = FlywheelWellDraft(
        injectionSource: 'Cumulative Total',
        buybackSource: 'Separate Buyback Meter',
        buybackAccumSource: 'Today Total');
    const previous = FlywheelOcrResult({
      'Injection today': '10',
      'Injection cumulative': '100',
      'Buyback today': '20'
    }, {});
    const current = FlywheelOcrResult({
      'Injection today': '12',
      'Injection cumulative': '105',
      'Buyback today': '23'
    }, {});
    for (final well in [first, second]) {
      well.applyOcr(previous, isCurrent: false);
      well.applyOcr(current, isCurrent: true);
    }
    expect(first.injectionRate(schedule).value, 48);
    expect(first.buybackRate(schedule).value, 48);
    expect(second.injectionRate(schedule).value, 120);
    expect(second.buybackRate(schedule).value, 72);
  });

  test('ignores ambiguous meter context', () {
    final result = parseFlywheelOcr([
      [
        line('Injection', 0.1),
        line('Buyback', 0.2),
        line('Today Total', 0.3),
        line('20', 0.3, left: 0.6)
      ]
    ]);
    expect(result.readings, isEmpty);
  });

  test('OCR preserves operator corrections and persistent manual inputs', () {
    final well = FlywheelWellDraft();
    well.manual['Choke'] = '32';
    well.current['Oil meter'] = '100';
    well.current['Water meter'] = '200';
    well.currentExtracted.add('Water meter');
    well.applyOcr(
        const FlywheelOcrResult({'Oil meter': '105', 'Water meter': '210'},
            {'Injection today': 'Unreadable'}),
        isCurrent: true);
    expect(well.current['Oil meter'], '100');
    expect(well.current['Water meter'], '210');
    expect(well.manual['Choke'], '32');
    expect(well.currentWarnings['Injection today'], 'Unreadable');
    expect(
        FlywheelWellDraft.fromJson(well.toJson())
            .currentWarnings['Injection today'],
        'Unreadable');
  });

  test('Vision adapter preserves recognized text, boxes and confidence',
      () async {
    const channel = MethodChannel('wellwerks/flywheel_vision');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'recognize');
      expect(call.arguments, isA<Uint8List>());
      return [
        {
          'text': 'Flowline 25.5',
          'left': 0.1,
          'top': 0.2,
          'width': 0.3,
          'height': 0.1,
          'confidence': 0.95
        }
      ];
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    final lines = await const AppleVisionTextRecognizer()
        .recognize(Uint8List.fromList([1, 2]));
    expect(lines.single.text, 'Flowline 25.5');
    expect(lines.single.confidence, 0.95);
    expect(parseFlywheelOcr([lines]).readings['Static pressure (flowline)'],
        '25.5');
  });
}
