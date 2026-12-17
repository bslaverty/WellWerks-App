import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wellwerks/models/job_setup.dart';
import 'package:wellwerks/screens/flywheel_shift_change_screen.dart';
import 'package:wellwerks/services/flywheel_shift_service.dart';
import 'package:wellwerks/services/flywheel_on_device_ocr.dart';
import 'package:wellwerks/services/flywheel_ocr_parser.dart';
import 'package:wellwerks/services/flywheel_photo_processor.dart';
import 'package:wellwerks/services/job_storage_service.dart';
import 'package:wellwerks/services/operator_profile_service.dart';
import 'package:wellwerks/utils/flywheel_shift_calculations.dart';

Future<void> confirmIfVisible(WidgetTester tester) async {
  final confirm = find.text('Confirm and apply');
  if (confirm.evaluate().isNotEmpty) {
    await tester.tap(confirm);
    await tester.pump(const Duration(milliseconds: 300));
  }
}

class _FakeRecognizer implements FlywheelTextRecognizer {
  _FakeRecognizer({this.gate});
  final Future<void>? gate;
  int calls = 0;
  @override
  bool get available => true;

  @override
  Future<List<FlywheelOcrLine>> recognize(Uint8List photo) async {
    calls++;
    await gate;
    return [
      const FlywheelOcrLine(
          text: 'Flowline 125.5',
          left: 0.1,
          top: 0.1,
          width: 0.5,
          height: 0.1,
          confidence: 0.99),
    ];
  }
}

class _FailingCloud implements FlywheelCloudExtractor {
  _FailingCloud({this.gate});
  final Future<void>? gate;
  bool fail = true;
  int calls = 0;
  @override
  bool get available => true;
  @override
  Future<FlywheelOcrResult> extract(List<List<int>> photos) async {
    calls++;
    await gate;
    if (fail) {
      throw const FlywheelProcessingException(
          'The service request limit was reached.',
          diagnostics:
              'Cloudflare: yes; App Attest: yes; AI service: not attempted');
    }
    return const FlywheelOcrResult({'Oil meter': '45.5'},
        {'Oil meter': 'AI reading: operator review required'});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('prompts for an active job', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester
        .pumpWidget(const MaterialApp(home: FlywheelShiftChangeScreen()));
    await tester.pumpAndSettle();
    expect(
        find.text('Start a job to use Flywheel Shift Change.'), findsOneWidget);
    expect(find.byTooltip('Home'), findsOneWidget);
  });

  testWidgets('shows active job wells and offline manual review',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await JobStorageService().saveActiveJob(JobSetup(
        id: 'test-job',
        company: 'Example',
        padName: 'Pad',
        wellEntries: const [
          JobSetupWell(id: 'id-1', name: 'Alpha'),
          JobSetupWell(id: 'id-2', name: 'Beta'),
        ]));
    await tester
        .pumpWidget(const MaterialApp(home: FlywheelShiftChangeScreen()));
    await tester.pumpAndSettle();
    expect(find.text('Example • Pad'), findsWidgets);
    expect(find.text('2 wells'), findsOneWidget);
    expect(find.textContaining('On-device photo recognition is unavailable'),
        findsOneWidget);
    await tester.scrollUntilVisible(find.text('Alpha'), 250);
    expect(find.text('Alpha'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Beta'), 300);
    expect(find.text('Beta'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Alpha'), -300);
    await tester.ensureVisible(find.text('Review readings').first);
    await tester.tap(find.text('Review readings').first);
    await tester.pumpAndSettle();
    expect(find.text('Saved manual inputs'), findsOneWidget);
  });

  testWidgets('well settings exposes the injection reset time', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await JobStorageService().saveActiveJob(JobSetup(
        id: 'reset-settings-job',
        wellEntries: const [JobSetupWell(id: 'a', name: 'Alpha')]));
    await tester
        .pumpWidget(const MaterialApp(home: FlywheelShiftChangeScreen()));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Well settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alpha').last);
    await tester.pumpAndSettle();
    expect(find.text('Injection meter daily reset time'), findsOneWidget);
    expect(
        find.text('Not set - injection rate requires review'), findsOneWidget);
  });

  testWidgets('new reports retain saved manual inputs and operator defaults',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final directory = Directory.systemTemp.createTempSync('flywheel-report-');
    addTearDown(() async {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        if (!Platform.isWindows) rethrow;
      }
    });
    final profile = await OperatorProfileService.instance.load();
    addTearDown(() => OperatorProfileService.instance.save(profile));
    await OperatorProfileService.instance
        .updateProfile(name: 'Test Operator', initials: 'TO');
    final job = JobSetup(id: 'manual-job', wellEntries: const [
      JobSetupWell(id: 'a', name: 'Alpha'),
      JobSetupWell(id: 'b', name: 'Beta')
    ]);
    await JobStorageService().saveActiveJob(job);
    final storage = FlywheelShiftStorage();
    final original = FlywheelShiftDraft();
    final savedValues = {
      for (final field in flywheelManualFields)
        if (field != 'Entry User' && field != 'Final Report') field: '1.5',
      'H2S (ppm)': '0',
      'Comments': 'Keep this text',
    };
    original.forWell('a').manual.addAll(savedValues);
    original.forWell('a')
      ..injectionResetMinute = 360
      ..injectionReportedOverride = '999'
      ..injectionSource = 'Today Total'
      ..manual['Final Report'] = 'Yes'
      ..previous['Sales gas meter'] = '123'
      ..current['Injection today'] = '44'
      ..previousPhotos.add('flywheel_photos/123.jpg')
      ..currentPhotos.add('flywheel_photos/456.jpg');
    original.forWell('b').manual['Choke'] = '32';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('flywheel_shift_v1_manual-job', jsonEncode(original));

    await prefs.setString('flywheel_photo_processing_method', 'ocr');
    await tester.pumpWidget(MaterialApp(
        home: FlywheelShiftChangeScreen(
            documentsDirectory: () async => directory)));
    await tester.pumpAndSettle();
    final start = find.text('Start new report');
    await tester.ensureVisible(start);
    await tester.tap(start);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Start new report'));
    await tester.pumpAndSettle();

    final loaded = await storage.load('manual-job');
    expect(loaded.forWell('a').manual['Entry User'], 'Test Operator');
    expect(loaded.forWell('a').manual['Final Report'], 'No');
    expect(loaded.forWell('a').manual['H2S (ppm)'], '0');
    expect(loaded.forWell('a').previous, isEmpty);
    expect(loaded.forWell('a').current, isEmpty);
    expect(loaded.forWell('a').previousPhotos, isEmpty);
    expect(loaded.forWell('a').currentPhotos, isEmpty);
    expect(loaded.forWell('a').injectionReportedOverride, isNull);
    expect(loaded.forWell('a').injectionResetMinute, 360);
    expect(loaded.forWell('a').injectionSource, 'Today Total');
    expect(loaded.forWell('b').manual['Choke'], '32');
    expect(prefs.getString('flywheel_photo_processing_method'), 'ocr');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(MaterialApp(
        home: FlywheelShiftChangeScreen(
            documentsDirectory: () async => directory)));
    await tester.pumpAndSettle();
    final reopened = await storage.load('manual-job');
    expect(reopened.forWell('a').injectionSource, 'Today Total');
    expect(reopened.forWell('a').manual['Entry User'], 'Test Operator');
    expect(reopened.forWell('a').manual['Final Report'], 'No');
    final report = buildFlywheelShiftText(job, reopened,
        FlywheelSchedule.upcoming(DateTime(2026, 12, 14, 4), 5, 0));
    for (final field in flywheelManualFields) {
      final expected = field == 'Entry User'
          ? 'Test Operator'
          : field == 'Final Report'
              ? 'No'
              : savedValues[field];
      expect(reopened.forWell('a').manual[field], expected);
      expect(report, contains('$field - $expected'));
    }
    reopened.forWell('a').applyPhotoOcr(
        const FlywheelOcrResult(
            {'Injection today': '45', 'Injection cumulative': '206'}, {}),
        isCurrent: true,
        photo: 'new-current-photo');
    expect(reopened.forWell('a').reportedInjectionMeter, '45');
  });

  testWidgets('reported injection correction restores the selected reading',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await JobStorageService().saveActiveJob(JobSetup(
        id: 'injection-job',
        wellEntries: const [JobSetupWell(id: 'a', name: 'Alpha')]));
    final draft = FlywheelShiftDraft();
    draft.forWell('a')
      ..injectionSource = 'Today Total'
      ..injectionResetMinute = 360
      ..current
          .addAll({'Injection today': '44', 'Injection cumulative': '206'});
    final storage = FlywheelShiftStorage();
    await storage.save('injection-job', draft);
    await tester
        .pumpWidget(const MaterialApp(home: FlywheelShiftChangeScreen()));
    await tester.pumpAndSettle();
    final review = find.text('Review readings');
    await tester.scrollUntilVisible(review, 250);
    await tester.ensureVisible(review);
    await tester.pumpAndSettle();
    await tester.tap(review);
    await tester.pumpAndSettle();
    var input =
        find.byKey(const ValueKey('a-injection-report-Today Total-0-44'));
    await tester.ensureVisible(input);
    await tester.pumpAndSettle();
    expect(tester.widget<TextFormField>(input).initialValue, '44');
    await tester.enterText(input, 'Today Total MCF');
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<EditableText>(
                find.descendant(of: input, matching: find.byType(EditableText)))
            .controller
            .text,
        '44');
    expect(
        (await storage.load('injection-job'))
            .forWell('a')
            .injectionReportedOverride,
        isNull);
    await tester.enterText(input, '-4');
    await tester.pumpAndSettle();
    expect(
        (await storage.load('injection-job'))
            .forWell('a')
            .injectionReportedOverride,
        isNull);
    final currentReadings = find.text('Current readings');
    await tester.ensureVisible(currentReadings);
    await tester.tap(currentReadings);
    await tester.pumpAndSettle();
    final source = find.widgetWithText(TextFormField, 'Injection today');
    await tester.ensureVisible(source);
    await tester.enterText(source, '45');
    await tester.pumpAndSettle();
    input = find.byKey(const ValueKey('a-injection-report-Today Total-0-45'));
    expect(tester.widget<TextFormField>(input).initialValue, '45');
    await tester.ensureVisible(input);
    await tester.enterText(input, '0');
    await tester.pumpAndSettle();
    expect(
        (await storage.load('injection-job'))
            .forWell('a')
            .reportedInjectionMeter,
        '0');
    final restore = find.text('Restore selected extracted INJ Meter');
    await tester.ensureVisible(restore);
    await tester.tap(restore);
    await tester.pumpAndSettle();
    expect(
        (await storage.load('injection-job'))
            .forWell('a')
            .reportedInjectionMeter,
        '45');
  });

  testWidgets('copy uses current rates and numeric accumulators for each well',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await JobStorageService().saveActiveJob(JobSetup(
        id: 'copy-job',
        wellEntries: const [
          JobSetupWell(id: 'a', name: 'Alpha'),
          JobSetupWell(id: 'b', name: 'Beta')
        ]));
    final draft = FlywheelShiftDraft(referenceTime: DateTime(2026, 12, 14, 4));
    draft.forWell('a')
      ..injectionResetMinute = 360
      ..previous['Injection today'] = '360'
      ..current
          .addAll({'Injection today': '419', 'Injection cumulative': '7217'});
    draft.forWell('b')
      ..injectionResetMinute = 360
      ..injectionSource = 'Today Total'
      ..previous['Injection today'] = '317'
      ..current
          .addAll({'Injection today': '377', 'Injection cumulative': '66'});
    await FlywheelShiftStorage().save('copy-job', draft);
    String? copied;
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await tester
        .pumpWidget(const MaterialApp(home: FlywheelShiftChangeScreen()));
    await tester.pumpAndSettle();

    Future<void> copy() async {
      final button = find.text('Copy Shift Change Text');
      await tester.scrollUntilVisible(button, 300,
          scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
    }

    await copy();
    var sections = copied!.split('━━━━ Beta ━━━━');
    expect(sections.first, contains('Gas Buyback (MCF/hr) - 1416'));
    expect(sections.first, contains('Gas Injection (MCF/hr) - 1416'));
    expect(sections.first, contains('INJ Total - 7217'));
    expect(sections.last, contains('Gas Buyback (MCF/hr) - 1440'));
    expect(sections.last, contains('Gas Injection (MCF/hr) - 1440'));
    expect(sections.last, contains('INJ Today - 377'));

    final alpha = find.byKey(const ValueKey('a'));
    await tester.scrollUntilVisible(alpha, -300);
    final firstReview =
        find.descendant(of: alpha, matching: find.text('Review readings'));
    await tester.ensureVisible(firstReview);
    await tester.tap(firstReview);
    await tester.pumpAndSettle();
    final current =
        find.descendant(of: alpha, matching: find.text('Current readings'));
    await tester.ensureVisible(current);
    await tester.pumpAndSettle();
    await tester.tap(current);
    await tester.pumpAndSettle();
    final today = find.descendant(
        of: alpha,
        matching: find.widgetWithText(TextFormField, 'Injection today'));
    await tester.ensureVisible(today);
    await tester.enterText(today, '360');
    await tester.pumpAndSettle();
    await copy();
    sections = copied!.split('━━━━ Beta ━━━━');
    expect(sections.first, contains('Gas Buyback (MCF/hr) - 0'));
    expect(sections.first, contains('Gas Injection (MCF/hr) - 0'));
    expect(sections.first, contains('INJ Total - 7217'));
    expect(sections.last, contains('Gas Injection (MCF/hr) - 1440'));
  });

  testWidgets('invalid stored INJ correction is removed and flagged on load',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await JobStorageService().saveActiveJob(JobSetup(
        id: 'invalid-inj-job',
        wellEntries: const [JobSetupWell(id: 'a', name: 'Alpha')]));
    final draft = FlywheelShiftDraft();
    draft.forWell('a')
      ..injectionSource = 'Today Total'
      ..current['Injection today'] = '377';
    final json = draft.toJson();
    final wells = json['wells'] as Map<String, dynamic>;
    (wells['a'] as Map<String, dynamic>)['injectionReportedOverride'] =
        'Today Total MCF';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        'flywheel_shift_v1_invalid-inj-job', jsonEncode(json));
    await tester
        .pumpWidget(const MaterialApp(home: FlywheelShiftChangeScreen()));
    await tester.pumpAndSettle();
    final review = find.text('Review readings');
    await tester.scrollUntilVisible(review, 250);
    await tester.ensureVisible(review);
    await tester.pumpAndSettle();
    await tester.tap(review);
    await tester.pumpAndSettle();
    expect(
        find.text(
            'Invalid saved INJ correction removed. Review the selected reading.'),
        findsOneWidget);
    final input =
        find.byKey(const ValueKey('a-injection-report-Today Total-0-377'));
    expect(tester.widget<TextFormField>(input).initialValue, '377');
    final saved =
        (await FlywheelShiftStorage().load('invalid-inj-job')).forWell('a');
    expect(saved.injectionSource, 'Today Total');
    expect(saved.injectionReportedOverride, isNull);
    expect(saved.discardedInvalidInjectionOverride, isFalse);
  });

  testWidgets('injection reset must be confirmed before its rate is calculated',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await JobStorageService().saveActiveJob(JobSetup(
        id: 'reset-job',
        wellEntries: const [JobSetupWell(id: 'a', name: 'Alpha')]));
    final draft = FlywheelShiftDraft();
    draft.forWell('a')
      ..injectionResetMinute = 360
      ..previousTime = DateTime(2026, 12, 15, 5, 30)
      ..currentTime = DateTime(2026, 12, 15, 6, 30)
      ..previous['Injection today'] = '95'
      ..current.addAll({'Injection today': '3', 'Injection yesterday': '100'});
    final storage = FlywheelShiftStorage();
    await storage.save('reset-job', draft);
    await tester
        .pumpWidget(const MaterialApp(home: FlywheelShiftChangeScreen()));
    await tester.pumpAndSettle();
    final review = find.text('Review readings');
    await tester.scrollUntilVisible(review, 250);
    await tester.ensureVisible(review);
    await tester.pumpAndSettle();
    await tester.tap(review);
    await tester.pumpAndSettle();
    final confirm = find.text('Confirm injection meter reset occurred');
    await tester.ensureVisible(confirm);
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    final restored = (await storage.load('reset-job')).forWell('a');
    final schedule =
        FlywheelSchedule.upcoming(DateTime(2026, 12, 15, 4), 7, 30);
    expect(restored.injectionResetIsConfirmed(schedule), isTrue);
    expect(restored.injectionRate(schedule).value, 192);
  });

  testWidgets('legacy active job remains compatible and well IDs persist',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'wellwerks_active_job': jsonEncode({
        'id': 'legacy-job',
        'company': 'Legacy Company',
        'padName': 'Legacy Pad',
        'wells': ['Legacy Alpha', 'Legacy Beta'],
        'notes': 'Keep existing notes',
      }),
    });
    await tester
        .pumpWidget(const MaterialApp(home: FlywheelShiftChangeScreen()));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Legacy Alpha'), 250);
    expect(find.text('Legacy Alpha'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Legacy Beta'), 300);
    expect(find.text('Legacy Beta'), findsOneWidget);

    final jobs = JobStorageService();
    final first = (await jobs.loadActiveJob())!;
    final ids = first.resolvedWellEntries.map((well) => well.id).toList();
    expect(ids.toSet(), hasLength(2));
    final storage = FlywheelShiftStorage();
    final draft = await storage.load(first.id);
    draft.forWell(ids.first).manual['Choke'] = '32';
    await storage.save(first.id, draft);

    final reopened = (await jobs.loadActiveJob())!;
    expect(reopened.notes, 'Keep existing notes');
    expect(reopened.resolvedWellEntries.map((well) => well.id), ids);
    expect((await storage.load(reopened.id)).forWell(ids.first).manual['Choke'],
        '32');
  });

  test('offline OCR saves readings without changing manual values', () async {
    SharedPreferences.setMockInitialValues({});
    final draft = FlywheelShiftDraft();
    draft.forWell('well-id').manual['Choke'] = '32';
    final result = await FlywheelOnDeviceExtractor(_FakeRecognizer()).extract([
      [1, 2, 3]
    ]);
    draft.forWell('well-id').applyOcr(result, isCurrent: true);
    await FlywheelShiftStorage().save('offline-job', draft);
    final stored = await FlywheelShiftStorage().load('offline-job');
    expect(stored.forWell('well-id').current['Static pressure (flowline)'],
        '125.5');
    expect(stored.forWell('well-id').manual['Choke'], '32');
  });

  testWidgets('photo buttons store selections by well and reading period',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final directory = Directory.systemTemp.createTempSync('flywheel-widget-');
    addTearDown(() async {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        if (!Platform.isWindows) rethrow;
      }
    });
    await JobStorageService()
        .saveActiveJob(JobSetup(id: 'photo-job', wellEntries: const [
      JobSetupWell(id: 'alpha-id', name: 'Alpha'),
      JobSetupWell(id: 'beta-id', name: 'Beta'),
    ]));
    final sources = <ImageSource>[];
    final recognizer = _FakeRecognizer();
    Future<XFile?> pick(ImageSource source) async {
      sources.add(source);
      return XFile.fromData(Uint8List.fromList([1, 2, 3]), name: 'photo.jpg');
    }

    Future<void> tapAndWaitForPhoto(
        Finder button, bool Function(FlywheelShiftDraft) saved) async {
      await tester.runAsync(() async {
        await tester.tap(button);
        for (var i = 0; i < 200; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
          if (saved(await FlywheelShiftStorage().load('photo-job'))) return;
        }
        fail('Timed out waiting for the selected photo to be saved');
      });
      await tester.pump(const Duration(milliseconds: 500));
    }

    await tester.pumpWidget(MaterialApp(
        home: FlywheelShiftChangeScreen(
      pickPhoto: pick,
      documentsDirectory: () async => directory,
      extractor: FlywheelOnDeviceExtractor(recognizer),
    )));
    await tester.pumpAndSettle();
    final alphaCamera = find.byKey(const ValueKey('alpha-id-previous-camera'));
    final alphaLibrary = find.byKey(const ValueKey('alpha-id-current-library'));
    expect(alphaCamera, findsOneWidget);
    expect(find.byKey(const ValueKey('alpha-id-previous-library')),
        findsOneWidget);
    await tester.ensureVisible(alphaCamera);
    await tester.pumpAndSettle();
    await tapAndWaitForPhoto(alphaCamera,
        (draft) => draft.forWell('alpha-id').previousPhotos.isNotEmpty);
    await tester.ensureVisible(alphaLibrary);
    await tester.pump(const Duration(milliseconds: 500));
    await tapAndWaitForPhoto(alphaLibrary,
        (draft) => draft.forWell('alpha-id').currentPhotos.isNotEmpty);
    final betaCamera = find.byKey(const ValueKey('beta-id-current-camera'));
    await tester.scrollUntilVisible(betaCamera, 300);
    await tester.ensureVisible(betaCamera);
    await tester.pump(const Duration(milliseconds: 500));
    await tapAndWaitForPhoto(betaCamera,
        (draft) => draft.forWell('beta-id').currentPhotos.isNotEmpty);
    final saved = await FlywheelShiftStorage().load('photo-job');
    expect(saved.forWell('alpha-id').previousPhotos, hasLength(1));
    expect(saved.forWell('alpha-id').currentPhotos, hasLength(1));
    expect(saved.forWell('beta-id').previousPhotos, isEmpty);
    expect(saved.forWell('beta-id').currentPhotos, hasLength(1));
    expect(
        sources, [ImageSource.camera, ImageSource.gallery, ImageSource.camera]);
    await tester.scrollUntilVisible(find.text('Process Photos'), -300);
    await tester.ensureVisible(find.text('Process Photos'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.scrollUntilVisible(find.text('OCR'), -150);
    await tester.tap(find.text('OCR'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.ensureVisible(find.text('Process Photos'));
    await tester.runAsync(() async {
      await tester.tap(find.text('Process Photos'));
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
        await confirmIfVisible(tester);
        final draft = await FlywheelShiftStorage().load('photo-job');
        if (draft.forWell('beta-id').current['Static pressure (flowline)'] ==
            '125.5') {
          return;
        }
      }
      fail('Timed out waiting for processed readings to be saved');
    });
    await tester.pumpAndSettle();
    final processed = await FlywheelShiftStorage().load('photo-job');
    expect(recognizer.calls, 3);
    expect(processed.forWell('alpha-id').previous['Static pressure (flowline)'],
        '125.5');
    expect(processed.forWell('alpha-id').current['Static pressure (flowline)'],
        '125.5');
    expect(processed.forWell('beta-id').current['Static pressure (flowline)'],
        '125.5');
    expect(find.text('OCR processing partially completed. Review the errors.'),
        findsOneWidget);
    await tester.ensureVisible(find.text('Processing Diagnostics'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('Processing Diagnostics'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('Result method: OCR'), findsOneWidget);
    expect(
        find.textContaining('Flowline 125.5 (confidence 0.99,'), findsNothing);
    String? copied;
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.ensureVisible(find.text('Copy Diagnostics'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy Diagnostics'));
    await tester.pump();
    expect(copied, contains('Alpha: Previous Readings'));
    expect(copied, contains('Result method: OCR'));
    expect(copied, isNot(contains('125.5')));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    tester.binding.imageCache.clear();
    tester.binding.imageCache.clearLiveImages();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
  });

  testWidgets('AI failure offers OCR and persists selection across reopening',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final directory = Directory.systemTemp.createTempSync('flywheel-method-');
    addTearDown(() async {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        if (!Platform.isWindows) rethrow;
      }
    });
    final photoDirectory =
        Directory('${directory.path}${Platform.pathSeparator}flywheel_photos');
    photoDirectory.createSync();
    final photo =
        File('${photoDirectory.path}${Platform.pathSeparator}123.jpg');
    photo.writeAsBytesSync([1, 2, 3]);
    await JobStorageService().saveActiveJob(JobSetup(
        id: 'method-job',
        wellEntries: const [JobSetupWell(id: 'well-id', name: 'Alpha')]));
    final draft = FlywheelShiftDraft();
    final well = draft.forWell('well-id');
    well.previousPhotos.add(photo.path);
    well.currentPhotos.add(photo.path);
    well.current['Water meter'] = '-12.5';
    well.manual['Choke'] = '32';
    await FlywheelShiftStorage(documentsDirectory: () async => directory)
        .save('method-job', draft);
    final aiGate = Completer<void>();
    final ocrGate = Completer<void>();
    final cloud = _FailingCloud(gate: aiGate.future);
    final recognizer = _FakeRecognizer(gate: ocrGate.future);
    Widget screen() => MaterialApp(
        home: FlywheelShiftChangeScreen(
            documentsDirectory: () async => directory,
            cloudExtractor: cloud,
            extractor: FlywheelOnDeviceExtractor(recognizer)));
    await tester.pumpWidget(screen());
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<SegmentedButton<FlywheelProcessingMethod>>(
                find.byType(SegmentedButton<FlywheelProcessingMethod>))
            .selected,
        {FlywheelProcessingMethod.ai});
    await tester.runAsync(() async {
      await tester.tap(find.text('Process Photos'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pump();
    expect(find.text('Processing with AI...'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Copy Shift Change Text'), 300);
    expect(
        tester
            .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Copy Shift Change Text'))
            .onPressed,
        isNull);
    await tester.scrollUntilVisible(find.text('Processing with AI...'), -300);
    aiGate.complete();
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
        await confirmIfVisible(tester);
      }
    });
    await tester.pumpAndSettle();
    expect(cloud.calls, 2);
    expect(recognizer.calls, 0);
    final afterFailure =
        (await FlywheelShiftStorage(documentsDirectory: () async => directory)
                .load('method-job'))
            .forWell('well-id');
    expect(afterFailure.staleResults, isTrue);
    expect(afterFailure.current['Water meter'], '-12.5');
    expect(afterFailure.manual['Choke'], '32');
    expect(find.text('Previous results may be stale'), findsWidgets);
    expect(
        find.textContaining('AI processing failed: The service request limit'),
        findsWidgets);
    await tester.scrollUntilVisible(find.text('Retry with AI'), 150);
    expect(find.text('Retry with AI'), findsOneWidget);
    await tester.ensureVisible(find.text('Use OCR'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Use OCR'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pump();
    await tester.scrollUntilVisible(find.text('Processing with OCR...'), -150);
    expect(find.text('Processing with OCR...'), findsOneWidget);
    ocrGate.complete();
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
        await confirmIfVisible(tester);
      }
    });
    await tester.pumpAndSettle();
    expect(recognizer.calls, 2);
    expect(find.text('OCR processing successful.'), findsOneWidget);
    final saved =
        (await FlywheelShiftStorage(documentsDirectory: () async => directory)
                .load('method-job'))
            .forWell('well-id');
    expect(saved.current['Water meter'], '-12.5');
    expect(saved.manual['Choke'], '32');
    expect(saved.previousPhotos, ['flywheel_photos/123.jpg']);
    expect(saved.currentPhotos, ['flywheel_photos/123.jpg']);
    expect(saved.current['Static pressure (flowline)'], '125.5');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(screen());
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<SegmentedButton<FlywheelProcessingMethod>>(
                find.byType(SegmentedButton<FlywheelProcessingMethod>))
            .selected,
        {FlywheelProcessingMethod.ocr});
    cloud.fail = false;
    await tester.tap(find.text('AI'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Process Photos'));
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
        await confirmIfVisible(tester);
      }
    });
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
        find.text('AI processing successful.'), 150);
    expect(find.text('AI processing successful.'), findsOneWidget);
    final reprocessed =
        (await FlywheelShiftStorage(documentsDirectory: () async => directory)
                .load('method-job'))
            .forWell('well-id');
    expect(reprocessed.current['Oil meter'], '45.5');
    expect(reprocessed.current['Water meter'], '-12.5');
    expect(reprocessed.previousPhotos, ['flywheel_photos/123.jpg']);
    expect(reprocessed.currentPhotos, ['flywheel_photos/123.jpg']);
    expect(reprocessed.staleResults, isTrue);
    await tester.scrollUntilVisible(find.text('Copy Shift Change Text'), 300);
    await tester.tap(find.text('Copy Shift Change Text'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Review and acknowledge stale results before copying.'),
        findsOneWidget);
    await tester.scrollUntilVisible(find.text('Reviewed'), -300);
    await tester.ensureVisible(find.text('Reviewed'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('Reviewed'));
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (!(await FlywheelShiftStorage().load('method-job'))
            .forWell('well-id')
            .staleResults) {
          return;
        }
      }
      fail('Review acknowledgement was not saved');
    });
  });

  testWidgets('individual photo requires assignment confirmation',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'flywheel_photo_processing_method': 'ocr'});
    final directory = Directory.systemTemp.createTempSync('flywheel-single-');
    addTearDown(() async {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        if (!Platform.isWindows) rethrow;
      }
    });
    final photoDirectory =
        Directory('${directory.path}${Platform.pathSeparator}flywheel_photos');
    photoDirectory.createSync();
    File('${photoDirectory.path}${Platform.pathSeparator}123.jpg')
        .writeAsBytesSync([1, 2, 3]);
    await JobStorageService()
        .saveActiveJob(JobSetup(id: 'single-job', wellEntries: const [
      JobSetupWell(id: 'a', name: 'Alpha'),
      JobSetupWell(id: 'b', name: 'Beta'),
    ]));
    final draft = FlywheelShiftDraft();
    draft.forWell('a').previousPhotos.add('flywheel_photos/123.jpg');
    draft.forWell('b').currentPhotos.add('flywheel_photos/123.jpg');
    await FlywheelShiftStorage(documentsDirectory: () async => directory)
        .save('single-job', draft);
    final recognizer = _FakeRecognizer();
    await tester.pumpWidget(MaterialApp(
        home: FlywheelShiftChangeScreen(
            documentsDirectory: () async => directory,
            extractor: FlywheelOnDeviceExtractor(recognizer))));
    await tester.pumpAndSettle();
    final button = find.byKey(const ValueKey('b-current-process-0'));
    await tester.scrollUntilVisible(button, 300);
    Future<void> process(String action) async {
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(button);
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
          if (find.text(action).evaluate().isNotEmpty) {
            expect(find.text('Beta - Current readings'), findsOneWidget);
            await tester.tap(find.text(action));
            for (var j = 0; j < 20; j++) {
              await Future<void>.delayed(const Duration(milliseconds: 50));
              await tester.pump();
            }
            return;
          }
        }
        fail('Assignment confirmation did not appear');
      });
      await tester.pumpAndSettle();
    }

    await process('Do not apply');
    var saved = await FlywheelShiftStorage().load('single-job');
    expect(saved.forWell('b').current, isEmpty);
    await process('Confirm and apply');
    saved = await FlywheelShiftStorage().load('single-job');
    expect(saved.forWell('b').current['Static pressure (flowline)'], '125.5');
    expect(saved.forWell('b').previous, isEmpty);
    expect(saved.forWell('a').previous, isEmpty);
    expect(saved.forWell('b').currentPhotoMethods['flywheel_photos/123.jpg'],
        'OCR');
    expect(recognizer.calls, 2);
  });

  test('reprocessing preserves corrections and updates extracted temperatures',
      () {
    final well = FlywheelWellDraft(
        current: {'Water meter': '-12.5'},
        manual: {'Choke': '32', 'Wellhead Temp (°F)': '80'});
    well.applyOcr(
        const FlywheelOcrResult({
          'Water meter': '100',
          'Tubing pressure': '12.3',
          'Wellhead Temp (°F)': '81',
          'Gas Meter Run Temp (°F)': '-5.2',
        }, {}),
        isCurrent: true);
    well.applyOcr(
        const FlywheelOcrResult({
          'Tubing pressure': '14.4',
          'Wellhead Temp (°F)': '82',
          'Gas Meter Run Temp (°F)': '-6.1',
        }, {}),
        isCurrent: true);
    final restored = FlywheelWellDraft.fromJson(well.toJson());
    expect(restored.current['Water meter'], '-12.5');
    expect(restored.current['Tubing pressure'], '14.4');
    expect(restored.manual['Wellhead Temp (°F)'], '80');
    expect(restored.manual['Gas Meter Run Temp (°F)'], '-6.1');
    expect(restored.manual['Choke'], '32');
  });

  test('missing reprocessed temperatures do not erase saved manual fields', () {
    final well = FlywheelWellDraft(manual: {'Choke': '32'});
    well.applyPhotoOcr(
        const FlywheelOcrResult({'Wellhead Temp (°F)': '80'}, {}),
        isCurrent: true,
        photo: 'current');
    well.applyPhotoOcr(const FlywheelOcrResult({}, {}),
        isCurrent: true, photo: 'current');
    expect(well.manual['Wellhead Temp (°F)'], '80');
    expect(well.manual['Choke'], '32');
    well.applyOcr(const FlywheelOcrResult({}, {}), isCurrent: true);
    expect(well.manual['Wellhead Temp (°F)'], '80');
    expect(well.manual['Choke'], '32');
  });

  test(
      'individual photo processing keeps periods, sources and corrections separate',
      () {
    final well = FlywheelWellDraft(current: {'Water meter': 'manual'});
    well.applyPhotoOcr(
        const FlywheelOcrResult({'Oil meter': '10', 'Water meter': '20'}, {}),
        isCurrent: true,
        photo: 'current-a');
    well.applyPhotoOcr(
        const FlywheelOcrResult(
            {'Oil meter': '11', 'Tubing pressure': '90'}, {}),
        isCurrent: true,
        photo: 'current-b');
    well.applyPhotoOcr(const FlywheelOcrResult({'Oil meter': '3'}, {}),
        isCurrent: false, photo: 'previous');
    expect(well.current['Oil meter'], '10');
    expect(well.currentWarnings['Oil meter'], contains('Conflicting'));
    expect(well.current['Water meter'], 'manual');
    well.applyPhotoOcr(const FlywheelOcrResult({'Oil meter': '12'}, {}),
        isCurrent: true, photo: 'current-a');
    final stored = FlywheelWellDraft.fromJson(well.toJson());
    expect(stored.previous['Oil meter'], '3');
    expect(stored.current['Oil meter'], '12');
    expect(stored.currentWarnings['Oil meter'], contains('Conflicting'));
    expect(stored.current['Tubing pressure'], '90');
    stored.clearPhotoResults('current-a', isCurrent: true);
    expect(stored.current['Oil meter'], isNull);
    expect(stored.current['Water meter'], 'manual');
    expect(stored.current['Tubing pressure'], '90');
  });

  testWidgets(
      'cancelled selection leaves photos empty and missing photos are reported',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await JobStorageService().saveActiveJob(JobSetup(
        id: 'cancel-job',
        wellEntries: const [JobSetupWell(id: 'well-id', name: 'Alpha')]));
    await tester.pumpWidget(MaterialApp(
        home: FlywheelShiftChangeScreen(
      pickPhoto: (_) async => null,
      extractor: FlywheelOnDeviceExtractor(_FakeRecognizer()),
    )));
    await tester.pumpAndSettle();
    final camera = find.byKey(const ValueKey('well-id-previous-camera'));
    await tester.ensureVisible(camera);
    await tester.pumpAndSettle();
    await tester.tap(camera);
    await tester.pumpAndSettle();
    expect(
        (await FlywheelShiftStorage().load('cancel-job'))
            .forWell('well-id')
            .previousPhotos,
        isEmpty);
    await tester.scrollUntilVisible(find.text('Process Photos'), -250);
    await tester.tap(find.text('Process Photos'));
    await tester.pumpAndSettle();
    expect(
        find.text('Alpha: Previous Readings photos missing'), findsOneWidget);
    expect(find.text('Alpha: Current Readings photos missing'), findsOneWidget);
  });

  testWidgets(
      'camera permission errors are explained and manual entry remains available',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await JobStorageService().saveActiveJob(JobSetup(
        id: 'permission-job',
        wellEntries: const [JobSetupWell(id: 'well-id', name: 'Alpha')]));
    await tester.pumpWidget(MaterialApp(
        home: FlywheelShiftChangeScreen(
      pickPhoto: (_) async =>
          throw PlatformException(code: 'camera_access_denied'),
      extractor: FlywheelOnDeviceExtractor(_FakeRecognizer()),
    )));
    await tester.pumpAndSettle();
    final camera = find.byKey(const ValueKey('well-id-previous-camera'));
    await tester.ensureVisible(camera);
    await tester.pumpAndSettle();
    await tester.tap(camera);
    await tester.pump();
    expect(find.textContaining('Check camera or photo library permissions'),
        findsOneWidget);
    await tester.ensureVisible(find.text('Review readings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Review readings'));
    await tester.pumpAndSettle();
    expect(find.text('Saved manual inputs'), findsOneWidget);
  });
}
