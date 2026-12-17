import 'package:flutter_test/flutter_test.dart';
import 'package:wellwerks/services/flywheel_ocr_parser.dart';
import 'package:wellwerks/services/flywheel_shift_service.dart';
import 'package:flutter/services.dart';
import 'package:wellwerks/services/flywheel_on_device_ocr.dart';
import 'package:wellwerks/utils/flywheel_shift_calculations.dart';

class _TestVisionRecognizer extends AppleVisionTextRecognizer {
  @override
  bool get available => true;
}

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

  test('calibrated Beijer slots tolerate missing labels and values', () {
    FlywheelOcrLine box(String text, double x, double y,
            {double confidence = .99}) =>
        FlywheelOcrLine(
            text: text,
            left: x - .015,
            top: y - .005,
            width: .03,
            height: .01,
            confidence: confidence);
    final observations = [
      box('Production Meter', .225, .635),
      box('Water', .875, .635),
      box('Flow Rate', .16, .665),
      box('Tday Total', .16, .705),
      box('Y-Day Total', .16, .745),
      box('Total', .16, .785),
      box('2101 PSI', .205, .255),
      box('112 PSI', .205, .385),
      box('90 PSI', .50, .32),
      box('4250', .225, .785),
      box('525', .435, .705),
      box('-11', .435, .745),
      box('4670', .435, .785),
      box('152', .655, .785),
      box('19801', .875, .785),
    ];
    final result = parseFlywheelOcr([observations.reversed.toList()],
        normalizedDisplay: true);
    expect(result.readings, {
      'Tubing pressure': '2101',
      'Static pressure (flowline)': '112',
      'Sales gas meter': '4250',
      'Injection today': '525',
      'Injection yesterday': '-11',
      'Injection cumulative': '4670',
      'Oil meter': '152',
      'Water meter': '19801',
    });
    expect(result.readings, isNot(contains('Casing pressure')));
    final untrusted =
        parseFlywheelOcr([observations], normalizedDisplay: false);
    expect(
        untrusted.diagnostics, isNot(contains('Beijer normalized display:')));
    final ambiguous = parseFlywheelOcr([
      [...observations, box('153', .655, .785)]
    ], normalizedDisplay: true);
    expect(ambiguous.readings, isNot(contains('Oil meter')));
    expect(ambiguous.warnings['Oil meter'], contains('Ambiguous'));
  });

  test(
      'out-of-order Beijer observations map meters without shifting missing values',
      () {
    final observations = [
      line('Water Meter', .52, left: .78, width: .15),
      line('Oil Meter', .52, left: .57, width: .15),
      line('Gas Lift Meter', .52, left: .36, width: .15),
      line('Production Meter', .52, left: .16, width: .15),
      line('Flow Rate BBL', .58, left: .01, width: .12),
      line('Tday Total BBL', .66, left: .01, width: .12),
      line('Yday Total BBL', .74, left: .01, width: .12),
      line('Total BBL', .82, left: .01, width: .12),
      line('19959', .82, left: .82, width: .07),
      line('156', .82, left: .61, width: .07),
      line('4638', .82, left: .20, width: .07),
      line('5096', .74, left: .82, width: .07),
      line('2263', .66, left: .82, width: .07),
      line('115 PSI', .36, left: .05, width: .12),
      line('91 PSI', .20, left: .45, width: .12),
      line('2230 PSI', .12, left: .05, width: .12),
      line('282 PSI', .24, left: .05, width: .12),
    ];
    final result = parseFlywheelOcr([observations.reversed.toList()]);
    expect(result.readings, isNot(contains('Tubing pressure')));
    expect(result.readings, isNot(contains('Casing pressure')));
    expect(result.readings, isNot(contains('Static pressure (flowline)')));
    expect(result.diagnostics,
        contains('pressure rows are not independently anchored'));
    expect(result.readings['Water meter'], '19959');
    expect(result.readings['Oil meter'], '156');
    expect(result.readings['Sales gas meter'], '4638');
    expect(result.readings, isNot(contains('Injection cumulative')));
  });

  test('injection OCR separates flow, today, yesterday and cumulative rows',
      () {
    final result = parseFlywheelOcr([
      [
        line('Production Meter', .52, left: .16, width: .15),
        line('Gas Lift Meter', .52, left: .57, width: .15),
        line('Flow Rate MCF', .58, left: .01, width: .12),
        line('Today Total MCF', .66, left: .01, width: .12),
        line('Y-Day Total MCF', .74, left: .01, width: .12),
        line('Total MCF', .82, left: .01, width: .12),
        line('161', .58, left: .61, width: .07),
        line('38', .66, left: .61, width: .07),
        line('120', .74, left: .61, width: .07),
        line('200', .82, left: .61, width: .07),
      ]
    ]);
    expect(result.readings['Injection flow rate'], '161');
    expect(result.readings['Injection today'], '38');
    expect(result.readings['Injection yesterday'], '120');
    expect(result.readings['Injection cumulative'], '200');
  });

  test('normalized OCR requires injection and row anchors for flow rate', () {
    FlywheelOcrLine box(String text, double x, double y) => FlywheelOcrLine(
        text: text,
        left: x - .015,
        top: y - .005,
        width: .03,
        height: .01,
        confidence: .99);
    final lines = [
      box('Production Meter', .225, .635),
      box('Injection Meter', .455, .635),
      box('Flow Rate', .16, .665),
      box('Today Total', .16, .705),
      box('Y-Day Total', .16, .745),
      box('Total', .16, .785),
      box('161', .455, .665),
      box('38', .455, .705),
      box('120', .455, .745),
      box('200', .455, .785),
    ];
    final result = parseFlywheelOcr([lines], normalizedDisplay: true);
    expect(result.readings['Injection flow rate'], '161');
    expect(result.readings['Injection today'], '38');
    expect(result.readings['Injection yesterday'], '120');
    expect(result.readings['Injection cumulative'], '200');
    final missingHeading = parseFlywheelOcr(
        [lines.where((line) => line.text != 'Injection Meter').toList()],
        normalizedDisplay: true);
    expect(missingHeading.readings['Injection flow rate'], isNull);
  });

  test('identical OCR passes do not conflict', () async {
    const channel = MethodChannel('wellwerks/flywheel_vision');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final observed = {
      'text': 'Flowline 115',
      'left': .1,
      'top': .1,
      'width': .4,
      'height': .1,
      'confidence': .95
    };
    messenger.setMockMethodCallHandler(
        channel,
        (_) async => {
              'passes': [
                [observed],
                [
                  {...observed, 'text': 'Flowline 115.0'}
                ]
              ],
              'errors': []
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final result =
        await FlywheelOnDeviceExtractor(_TestVisionRecognizer()).extract([
      [1]
    ]);
    expect(result.readings['Static pressure (flowline)'], '115');
    expect(result.warnings, isNot(contains('Static pressure (flowline)')));
    expect(result.diagnostics, contains('box'));
  });

  test('four photographed well layouts keep their physical reading positions',
      () {
    FlywheelOcrLine box(String text, double x, double y) => FlywheelOcrLine(
        text: text,
        left: x - .012,
        top: y - .005,
        width: .024,
        height: .01,
        confidence: .99);
    final fixtures = [
      {
        'pressure': ['2161', '293', '114'],
        'meters': ['4582', '4732', '153', '19763'],
        'today': '558',
        'offset': -.005
      },
      {
        'pressure': ['2157', '292', '113'],
        'meters': ['4638', '4785', '156', '19959'],
        'today': '611',
        'offset': .002
      },
      {
        'pressure': ['2230', '282', '115'],
        'meters': ['4051', '47', '38', '17250'],
        'today': '478',
        'offset': .004
      },
      {
        'pressure': ['2226', '281', '115'],
        'meters': ['4105', '46', '38', '17439'],
        'today': '526',
        'offset': -.002
      },
    ];
    for (final fixture in fixtures) {
      final pressure = fixture['pressure']! as List<String>;
      final meters = fixture['meters']! as List<String>;
      final offset = fixture['offset']! as double;
      final result = parseFlywheelOcr([
        [
          box('Production Meter', .225, .635),
          box('Gas Lift Meter', .435, .635),
          box('Flow Rate', .16, .665 + offset),
          box('Tday Total', .16, .705 + offset),
          box('${pressure[0]} PSI', .205, .255 + offset),
          box('${pressure[1]} PSI', .205, .320 + offset),
          box('${pressure[2]} PSI', .205, .385 + offset),
          box('91 PSI', .50, .32),
          box(meters[0], .225, .785 + offset),
          box(meters[1], .435, .785 + offset),
          box(meters[2], .655, .785 + offset),
          box(meters[3], .875, .785 + offset),
          box(fixture['today']! as String, .435, .705 + offset),
        ]
      ], normalizedDisplay: true);
      expect(result.readings['Tubing pressure'], pressure[0]);
      expect(result.readings['Casing pressure'], pressure[1]);
      expect(result.readings['Static pressure (flowline)'], pressure[2]);
      expect(result.readings['Sales gas meter'], meters[0]);
      expect(result.readings['Injection cumulative'], meters[1]);
      expect(result.readings['Oil meter'], meters[2]);
      expect(result.readings['Water meter'], meters[3]);
      expect(result.readings['Injection today'], fixture['today']);
    }
  });

  test('corrected Vision passes combine calibrated readings without shifting',
      () async {
    const channel = MethodChannel('wellwerks/flywheel_vision');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Map<String, Object> box(String text, double x, double y) => {
          'text': text,
          'left': x - .015,
          'top': y - .005,
          'width': .03,
          'height': .01,
          'confidence': .99,
        };
    final anchors = [
      box('Production Meter', .225, .635),
      box('Water', .875, .635),
      box('Flow Rate', .16, .665),
      box('Tday Total', .16, .705)
    ];
    messenger.setMockMethodCallHandler(
        channel,
        (_) async => {
              'passes': [
                {
                  'normalizedDisplay': true,
                  'lines': [
                    ...anchors,
                    box('2101 PSI', .205, .255),
                    box('4250', .225, .785)
                  ]
                },
                {
                  'normalizedDisplay': true,
                  'lines': [
                    ...anchors,
                    box('112 PSI', .205, .385),
                    box('19801', .875, .785)
                  ]
                },
              ],
              'errors': []
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final result =
        await FlywheelOnDeviceExtractor(_TestVisionRecognizer()).extract([
      [1]
    ]);
    expect(result.readings['Tubing pressure'], '2101');
    expect(result.readings['Static pressure (flowline)'], '112');
    expect(result.readings['Sales gas meter'], '4250');
    expect(result.readings['Water meter'], '19801');
    expect(result.readings, isNot(contains('Casing pressure')));
  });

  test('an unreadable table cell in one pass does not reject another pass',
      () async {
    const channel = MethodChannel('wellwerks/flywheel_vision');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Map<String, Object> observed(String text, double left, double top,
            {double width = .15}) =>
        {
          'text': text,
          'left': left,
          'top': top,
          'width': width,
          'height': .04,
          'confidence': .99
        };
    final labels = [
      observed('Production Meter', .2, .1),
      observed('Water Meter', .7, .1),
      observed('Total', .01, .3),
    ];
    messenger.setMockMethodCallHandler(
        channel,
        (_) async => {
              'passes': [
                labels,
                [
                  ...labels,
                  observed('4638', .23, .3, width: .05),
                  observed('19959', .73, .3, width: .05)
                ]
              ],
              'errors': []
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final result =
        await FlywheelOnDeviceExtractor(_TestVisionRecognizer()).extract([
      [1]
    ]);
    expect(result.readings['Sales gas meter'], '4638');
    expect(result.readings['Water meter'], '19959');
  });

  test('matches abbreviated totals and unit-suffixed values', () {
    final result = parseFlywheelOcr([
      [
        line('Injection Meter', .05),
        line('Tday Total BBL', .2),
        line('-526 BBL', .2, left: .6),
        line('Y-Day Total BBL', .3),
        line('478 BBL', .3, left: .6)
      ],
      [line('Flowline', .1), line('115 PSI', .1, left: .6)],
    ]);
    expect(result.readings['Injection today'], '-526');
    expect(result.readings['Injection yesterday'], '478');
    expect(result.readings['Static pressure (flowline)'], '115');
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
      'Injection flow rate': '99',
      'Injection today': '-12.5',
      'Injection yesterday': '40',
      'Injection cumulative': '125',
      'Buyback today': '7',
      'Buyback yesterday': '10',
      'Buyback cumulative': '300'
    });
  });

  test('recognizes production and gas lift meter headings', () {
    final result = parseFlywheelOcr([
      [
        line('Production Meter', 0.05),
        line('Total', 0.2),
        line('4638', 0.2, left: 0.6)
      ],
      [
        line('Gas Lift Meter', 0.05),
        line('Total', 0.2),
        line('4785', 0.2, left: 0.6)
      ],
    ]);
    expect(result.readings,
        {'Sales gas meter': '4638', 'Injection cumulative': '4785'});
  });

  test(
      'matches total rows to separate meter columns and extracts injection flow rate',
      () {
    final result = parseFlywheelOcr([
      [
        line('Production Meter', .05, left: .35, width: .2),
        line('Gas Lift Meter', .05, left: .7, width: .2),
        line('Flow Rate', .15, left: .02, width: .2),
        line('900', .15, left: .4, width: .08),
        line('800', .15, left: .75, width: .08),
        line('Total', .25, left: .02, width: .2),
        line('4638', .25, left: .4, width: .08),
        line('4785', .25, left: .75, width: .08),
      ]
    ]);
    expect(result.readings, {
      'Sales gas meter': '4638',
      'Injection cumulative': '4785',
      'Injection flow rate': '800'
    });
  });

  test('conflicting Vision passes are flagged and diagnostics retain errors',
      () async {
    const channel = MethodChannel('wellwerks/flywheel_vision');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        channel,
        (_) async => {
              'passes': [
                [
                  {
                    'text': 'Flowline 113',
                    'left': .1,
                    'top': .1,
                    'width': .4,
                    'height': .1,
                    'confidence': .95
                  }
                ],
                [
                  {
                    'text': 'Flowline 115',
                    'left': .1,
                    'top': .1,
                    'width': .4,
                    'height': .1,
                    'confidence': .94
                  }
                ],
              ],
              'errors': ['contrast recognition failed'],
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final extractor = FlywheelOnDeviceExtractor(_TestVisionRecognizer());
    final result = await extractor.extract([
      [1, 2]
    ]);
    expect(result.readings, isNot(contains('Static pressure (flowline)')));
    expect(result.warnings['Static pressure (flowline)'],
        'Conflicting photo readings');
    expect(result.diagnostics, contains('contrast recognition failed'));
    expect(result.diagnostics, contains('confidence 0.95'));
  });

  test('field readings map and calculate for both supplied wells', () {
    List<List<FlywheelOcrLine>> photos(
            {required String water,
            required String oil,
            required String sales,
            required String injection,
            String? today,
            String? casing,
            String? tubing,
            String? flowline}) =>
        [
          [
            line('Water Meter', .05),
            line('Total', .2),
            line(water, .2, left: .6)
          ],
          [line('Oil Meter', .05), line('Total', .2), line(oil, .2, left: .6)],
          [
            line('Production Meter', .05),
            line('Total', .2),
            line(sales, .2, left: .6)
          ],
          [
            line('Gas Lift Meter', .05),
            line('Total', .2),
            line(injection, .2, left: .6),
            if (today != null) ...[
              line('Today Total', .3),
              line(today, .3, left: .6)
            ]
          ],
          if (casing != null)
            [
              line('Casing', .1),
              line(casing, .1, left: .6),
              line('Tubing', .2),
              line(tubing!, .2, left: .6),
              line('Flowline', .3),
              line(flowline!, .3, left: .6)
            ],
        ];
    final schedule =
        FlywheelSchedule.upcoming(DateTime(2026, 12, 14, 4), 5, 10);
    final first = FlywheelWellDraft(injectionResetMinute: 360);
    first.applyOcr(
        parseFlywheelOcr(photos(
            water: '19763', oil: '153', sales: '4582', injection: '4732')),
        isCurrent: false);
    first.applyOcr(
        parseFlywheelOcr(photos(
            water: '19959',
            oil: '156',
            sales: '4638',
            injection: '4785',
            casing: '292',
            tubing: '2157',
            flowline: '113')),
        isCurrent: true);
    expect(first.rate('Water meter', schedule).value, 196);
    expect(first.rate('Oil meter', schedule).value, 3);
    expect(first.rate('Sales gas meter', schedule, gas: true).value, 1344);
    expect(first.injectionRate(schedule).value, isNull);
    expect(first.buybackRate(schedule).value, isNull);
    expect(first.current['Static pressure (flowline)'], '113');
    expect(first.current['Casing pressure'], '292');
    expect(first.current['Tubing pressure'], '2157');

    final second = FlywheelWellDraft(
        injectionSource: 'Today Total', injectionResetMinute: 360);
    second.applyOcr(
        parseFlywheelOcr(photos(
            water: '17250',
            oil: '38',
            sales: '4051',
            injection: '47',
            today: '478')),
        isCurrent: false);
    second.applyOcr(
        parseFlywheelOcr(photos(
            water: '17439',
            oil: '38',
            sales: '4105',
            injection: '46',
            today: '526',
            casing: '281',
            tubing: '2226',
            flowline: '115')),
        isCurrent: true);
    expect(second.rate('Water meter', schedule).value, 189);
    expect(second.rate('Oil meter', schedule).value, 0);
    expect(second.rate('Sales gas meter', schedule, gas: true).value, 1296);
    expect(second.injectionRate(schedule).value, 1152);
    expect(second.buybackRate(schedule).value, 1152);
    expect(second.current['Static pressure (flowline)'], '115');
    expect(second.current['Casing pressure'], '281');
    expect(second.current['Tubing pressure'], '2226');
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

  test('each well calculates from Today independently of its reported source',
      () {
    final schedule =
        FlywheelSchedule.upcoming(DateTime(2026, 12, 14, 4), 5, 10);
    final first = FlywheelWellDraft(
        injectionSource: 'Today Total',
        buybackSource: 'Same as Injection Gas',
        injectionResetMinute: 360);
    final second = FlywheelWellDraft(
        injectionSource: 'Cumulative Total',
        injectionResetMinute: 360,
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
    expect(second.injectionRate(schedule).value, 48);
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
