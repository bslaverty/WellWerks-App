import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wellwerks/models/job_setup.dart';
import 'package:wellwerks/models/production_shift.dart';
import 'package:wellwerks/services/flywheel_ocr_parser.dart';
import 'package:wellwerks/services/flywheel_shift_service.dart';
import 'package:wellwerks/utils/flywheel_shift_calculations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final job = JobSetup(
      id: 'job',
      company: 'Company',
      padName: 'Pad',
      wellEntries: const [
        JobSetupWell(id: 'one', name: 'Alpha'),
        JobSetupWell(id: 'two', name: 'Beta'),
      ]);
  final schedule = FlywheelSchedule.upcoming(DateTime(2026, 12, 14, 4), 5, 10);

  test(
      'active job well IDs keep settings and manual inputs independent and persistent',
      () async {
    SharedPreferences.setMockInitialValues({});
    final draft = FlywheelShiftDraft(referenceTime: DateTime(2026, 12, 14, 4));
    draft.forWell('one').manual['Choke'] = '32';
    draft.forWell('one').injectionSource = 'Today Total';
    draft.forWell('two').manual['Choke'] = '16';
    draft.forWell('two').buybackSource = 'Separate Buyback Meter';
    final storage = FlywheelShiftStorage();
    await storage.save(job.id, draft);
    final loaded = await storage.load(job.id);
    expect(job.resolvedWellEntries.map((e) => e.id), ['one', 'two']);
    expect(loaded.forWell('one').manual['Choke'], '32');
    expect(loaded.forWell('two').manual['Choke'], '16');
    expect(loaded.forWell('one').injectionSource, 'Today Total');
    expect(loaded.forWell('two').injectionSource, 'Cumulative Total');
    expect(loaded.forWell('two').buybackSource, 'Separate Buyback Meter');
    expect(loaded.referenceTime, draft.referenceTime);
  });

  test(
      'fluid and gas rates use actual elapsed time and selected buyback source',
      () {
    final well = FlywheelWellDraft(injectionResetMinute: 360);
    well.previous.addAll({
      'Oil meter': '100',
      'Water meter': '10',
      'Sales gas meter': '-100',
      'Injection cumulative': '500',
      'Injection today': '10',
      'Buyback cumulative': '30'
    });
    well.current.addAll({
      'Oil meter': '102',
      'Water meter': '223',
      'Sales gas meter': '-50',
      'Injection cumulative': '510',
      'Injection today': '20',
      'Buyback cumulative': '35'
    });
    expect(well.rate('Oil meter', schedule).value, 2);
    expect(well.rate('Water meter', schedule).value, 213);
    expect(well.rate('Sales gas meter', schedule, gas: true).value, 1200);
    expect(well.buybackRate(schedule).value, 240);
    well.buybackSource = 'Separate Buyback Meter';
    expect(well.buybackRate(schedule).value, 120);
    well.currentTime = schedule.current.add(const Duration(hours: 1));
    expect(well.rate('Oil meter', schedule).value, 1);
    well.current['Oil meter'] = '99';
    expect(well.rate('Oil meter', schedule).value, -.5);
    expect(well.rate('Oil meter', schedule).warning, isNotNull);
  });

  test('manual fallback and exact report field order', () async {
    expect(const UnavailableFlywheelPhotoExtractor().available, isFalse);
    await expectLater(const UnavailableFlywheelPhotoExtractor().extract([]),
        throwsStateError);
    final draft = FlywheelShiftDraft();
    final well = draft.forWell('one');
    well.manual['Choke'] = '32';
    well.current['Static pressure (flowline)'] = '120';
    well.injectionSource = 'Today Total';
    well.buybackSource = 'Separate Buyback Meter';
    well.buybackAccumSource = 'Today Total';
    well.current['Injection today'] = '7';
    well.current['Buyback today'] = '3';
    draft.forWell('two').included = false;
    final text = buildFlywheelShiftText(job, draft, schedule);
    expect(
        text,
        [
          '12/14/2026 | 5:00 AM Flowback Update',
          '',
          '━━━━ Alpha ━━━━',
          '',
          'Choke - 32',
          'Wellhead Temp (°F) -',
          'Separator Fluid Temp (°F) -',
          'Oil Shrink (%) -',
          'Gas Specific Gravity (API) -',
          'Water Chloride (ppm) -',
          'ST Oil Gravity -',
          'H2S (ppm) -',
          'CO2 (%) -',
          'Sand Produced -',
          'Casing (psig) -',
          'Tubing (psig) -',
          'Static (psig) - 120',
          'Oil (BOPH) -',
          'Water (BWPH) -',
          'Gas (MCF/hr) -',
          'Gas Meter Run Temp (°F) -',
          'Gas Buyback (MCF/hr) -',
          'Gas Injection (MCF/hr) -',
          'Entry User -',
          'Comments -',
          'Final Report - No',
          '',
          'METER ACCUMS',
          'Water Meter -',
          'Oil Meter -',
          'Sales Gas Meter -',
          'INJ Today - 7',
          'Buyback Today - 3',
        ].join('\n'));
    expect(well.rate('Oil meter', schedule).warning, 'Missing meter reading');
  });

  test('combined report uses stable well settings and cumulative labels', () {
    final draft = FlywheelShiftDraft();
    draft.forWell('one').current['Injection cumulative'] = '-12';
    draft.forWell('two').injectionSource = 'Today Total';
    draft.forWell('two').current['Injection today'] = '8';
    final text = buildFlywheelShiftText(job, draft, schedule);
    expect(text, contains('━━━━ Alpha ━━━━'));
    expect(text, contains('INJ Total - -12'));
    expect(text, contains('━━━━ Beta ━━━━'));
    expect(text, contains('INJ Today - 8'));
    expect(text, isNot(contains('Page 1')));
  });

  test('manual defaults and every saved field survive reload independently',
      () async {
    SharedPreferences.setMockInitialValues({});
    final draft = FlywheelShiftDraft();
    final one = draft.forWell('one');
    one.applyManualDefaults(operatorName: ' Operator ');
    for (final field in flywheelManualFields) {
      if (field != 'Entry User' && field != 'Final Report') {
        one.manual[field] = field == 'Comments' ? 'Keep text' : '0.5';
      }
    }
    one.manual['H2S (ppm)'] = '0';
    final two = draft.forWell('two');
    two.manual['Entry User'] = 'Other';
    two.manual['Final Report'] = 'Yes';
    two.applyManualDefaults(operatorName: 'Operator');
    final storage = FlywheelShiftStorage();
    await storage.save(job.id, draft);
    final loaded = await storage.load(job.id);
    loaded.forWell('one').applyManualDefaults(operatorName: 'Changed');
    expect(loaded.forWell('one').manual['Entry User'], 'Operator');
    expect(loaded.forWell('one').manual['Final Report'], 'No');
    expect(loaded.forWell('two').manual['Entry User'], 'Other');
    expect(loaded.forWell('two').manual['Final Report'], 'Yes');
    loaded.forWell('two').included = false;
    final text = buildFlywheelShiftText(job, loaded, schedule);
    for (final field in flywheelManualFields) {
      expect(text, contains('$field - ${loaded.forWell('one').manual[field]}'));
    }
    expect(text, contains('H2S (ppm) - 0'));
  });

  test('saved production chokes migrate only for unique wells in the same job',
      () {
    final draft = FlywheelShiftDraft();
    draft.forWell('two').manual['Choke'] = '0';
    final shift = ProductionShift.empty().copyWith(
      activeJobId: job.id,
      wellSelectedChokes: {'Alpha': '32/64"', 'Beta': '16/64"'},
    );
    applyFlywheelSavedChokes(job, draft, shift);
    expect(draft.forWell('one').manual['Choke'], '32/64"');
    expect(draft.forWell('two').manual['Choke'], '0');
    final other = FlywheelShiftDraft();
    applyFlywheelSavedChokes(job, other, shift.copyWith(activeJobId: 'other'));
    expect(other.forWell('one').manual['Choke'], isNull);
    final ambiguous = JobSetup(id: job.id, wellEntries: const [
      JobSetupWell(id: 'a', name: 'Alpha'),
      JobSetupWell(id: 'b', name: 'Alpha'),
    ]);
    applyFlywheelSavedChokes(ambiguous, other, shift);
    expect(other.forWell('a').manual['Choke'], isNull);
  });

  test('reference gas accumulators stay in their well and reading period',
      () async {
    SharedPreferences.setMockInitialValues({});
    final draft = FlywheelShiftDraft();
    final first = draft.forWell('one')..injectionResetMinute = 360;
    final second = draft.forWell('two')
      ..injectionSource = 'Today Total'
      ..injectionResetMinute = 360;
    first.applyPhotoOcr(
        const FlywheelOcrResult({
          'Sales gas meter': '7230',
          'Injection today': '360',
          'Injection cumulative': '7158',
        }, {}),
        isCurrent: false,
        photo: 'one-previous');
    first.applyPhotoOcr(
        const FlywheelOcrResult({
          'Sales gas meter': '7294',
          'Injection today': '419',
          'Injection cumulative': '7217',
        }, {}),
        isCurrent: true,
        photo: 'one-current');
    second.applyPhotoOcr(
        const FlywheelOcrResult({
          'Sales gas meter': '6411',
          'Injection today': '317',
          'Injection cumulative': '66',
        }, {}),
        isCurrent: false,
        photo: 'two-previous');
    second.applyPhotoOcr(
        const FlywheelOcrResult({
          'Sales gas meter': '6479',
          'Injection today': '377',
          'Injection cumulative': '66',
        }, {}),
        isCurrent: true,
        photo: 'two-current');
    expect(first.rate('Sales gas meter', schedule, gas: true).value, 1536);
    expect(first.injectionRate(schedule).value, 1416);
    expect(second.rate('Sales gas meter', schedule, gas: true).value, 1632);
    expect(second.injectionRate(schedule).value, 1440);
    expect(second.buybackRate(schedule).value, 1440);
    expect(second.previous['Injection cumulative'], '66');
    expect(second.current['Injection cumulative'], '66');
    final storage = FlywheelShiftStorage();
    await storage.save(job.id, draft);
    final restored = (await storage.load(job.id)).forWell('two');
    expect(restored.injectionSource, 'Today Total');
    expect(restored.previous['Injection today'], '317');
    expect(restored.current['Injection today'], '377');
    expect(restored.previous['Injection cumulative'], '66');
    expect(restored.current['Injection cumulative'], '66');
    expect(restored.injectionRate(schedule).value, 1440);
    restored.injectionSource = 'Cumulative Total';
    expect(restored.injectionRate(schedule).value, 1440);
    restored.injectionSource = 'Today Total';
    expect(restored.injectionRate(schedule).value, 1440);
  });

  test('injection settings, report correction and calculation are independent',
      () async {
    SharedPreferences.setMockInitialValues({});
    final draft = FlywheelShiftDraft();
    final first = draft.forWell('one')
      ..injectionResetMinute = 360
      ..previous['Injection today'] = '360'
      ..current
          .addAll({'Injection today': '419', 'Injection cumulative': '7217'});
    final second = draft.forWell('two')
      ..injectionResetMinute = 360
      ..injectionSource = 'Today Total'
      ..previous['Injection today'] = '317'
      ..current
          .addAll({'Injection today': '377', 'Injection cumulative': '66'});
    expect(first.injectionRate(schedule).value, 1416);
    expect(second.injectionRate(schedule).value, 1440);
    expect(first.reportedInjectionMeter, '7217');
    expect(second.reportedInjectionMeter, '377');
    second.injectionReportedOverride = '0';
    second.applyPhotoOcr(
        const FlywheelOcrResult(
            {'Injection cumulative': '67', 'Injection today': '378'}, {}),
        isCurrent: true,
        photo: 'new-photo');
    expect(second.injectionRate(schedule).value, 1440);
    expect(second.reportedInjectionMeter, '0');
    final report = buildFlywheelShiftText(job, draft, schedule);
    expect(report, contains('Gas Injection (MCF/hr) - 1416'));
    expect(report, contains('Gas Buyback (MCF/hr) - 1440'));
    expect(report, contains('INJ Total - 7217'));
    expect(report, contains('INJ Today - 0'));
    final storage = FlywheelShiftStorage();
    await storage.save(job.id, draft);
    final restored = await storage.load(job.id);
    final other = restored.forWell('two');
    expect(restored.forWell('one').injectionSource, 'Cumulative Total');
    expect(other.injectionSource, 'Today Total');
    expect(other.injectionResetMinute, 360);
    expect(other.reportedInjectionMeter, '0');
    other.injectionReportedOverride = null;
    expect(other.reportedInjectionMeter, '377');
    other.injectionSource = 'Cumulative Total';
    expect(other.reportedInjectionMeter, '66');
    expect(other.injectionRate(schedule).value, 1440);
    other.current.remove('Injection cumulative');
    expect(other.reportedInjectionMeter, isNull);
    expect(other.injectionRate(schedule).value, 1440);

    final migrated = FlywheelWellDraft.fromJson({
      'injectionSource': 'Today Total',
      'current': {'Injection today': '42'}
    });
    expect(migrated.injectionSource, 'Today Total');
    expect(migrated.injectionResetMinute, isNull);
    expect(migrated.reportedInjectionMeter, '42');
    expect(migrated.injectionRate(schedule).value, isNull);
  });

  test(
      'invalid saved injection corrections are cleared without changing source',
      () {
    for (final invalid in [
      'Today Total MCF',
      'Cumulative Total',
      '-1',
      '',
      'NaN'
    ]) {
      final restored = FlywheelWellDraft.fromJson({
        'injectionSource': 'Today Total',
        'injectionReportedOverride': invalid,
        'current': {'Injection today': '377', 'Injection cumulative': '66'}
      });
      expect(restored.injectionSource, 'Today Total');
      expect(restored.injectionReportedOverride, isNull);
      expect(restored.discardedInvalidInjectionOverride, isTrue);
      expect(restored.reportedInjectionMeter, '377');
      expect(restored.toJson()['injectionReportedOverride'], isNull);
    }
    final zero = FlywheelWellDraft.fromJson({
      'injectionReportedOverride': '0',
      'current': {'Injection cumulative': '7217'}
    });
    expect(zero.injectionReportedOverride, '0');
    expect(zero.reportedInjectionMeter, '0');
    expect(zero.discardedInvalidInjectionOverride, isFalse);
    for (final value in ['.5', '0.', ' 0.5 ']) {
      final restored =
          FlywheelWellDraft.fromJson({'injectionReportedOverride': value});
      expect(restored.injectionReportedOverride, value.trim());
      expect(restored.discardedInvalidInjectionOverride, isFalse);
    }
    expect(() => zero.injectionReportedOverride = 'Today Total MCF',
        throwsArgumentError);
    zero.injectionReportedOverride = null;
    zero.current['Injection cumulative'] = 'Cumulative Total';
    expect(zero.reportedInjectionMeter, isNull);
  });

  test(
      'injection reset confirmation is bound to the reviewed readings and times',
      () {
    final resetSchedule = FlywheelSchedule(DateTime.utc(2026, 12, 15, 7),
        DateTime.utc(2026, 12, 15, 5, 30), DateTime.utc(2026, 12, 15, 6, 30));
    final well = FlywheelWellDraft(injectionResetMinute: 360)
      ..previous['Injection today'] = '95'
      ..current.addAll({'Injection today': '3', 'Injection yesterday': '100'});
    expect(well.injectionRate(resetSchedule).value, isNull);
    well.injectionResetConfirmation =
        well.injectionResetSignature(resetSchedule);
    expect(well.injectionRate(resetSchedule).value, 192);
    final restored = FlywheelWellDraft.fromJson(well.toJson());
    expect(restored.injectionRate(resetSchedule).value, 192);
    restored.current['Injection yesterday'] = '101';
    expect(restored.injectionRate(resetSchedule).value, isNull);
    expect(restored.injectionResetIsConfirmed(resetSchedule), isFalse);
  });
}
