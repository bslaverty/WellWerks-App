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
import 'package:wellwerks/services/job_storage_service.dart';

class _FakeRecognizer implements FlywheelTextRecognizer {
  int calls = 0;
  @override
  bool get available => true;

  @override
  Future<List<FlywheelOcrLine>> recognize(Uint8List photo) async {
    calls++;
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
    expect(find.text('Alpha'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Beta'), 300);
    expect(find.text('Beta'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Alpha'), -300);
    await tester.ensureVisible(find.text('Review readings').first);
    await tester.tap(find.text('Review readings').first);
    await tester.pumpAndSettle();
    expect(find.text('Saved manual inputs'), findsOneWidget);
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
    await tester.runAsync(() async {
      await tester.tap(alphaCamera);
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await tester.pumpAndSettle();
    await tester.ensureVisible(alphaLibrary);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(alphaLibrary);
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await tester.pumpAndSettle();
    final betaCamera = find.byKey(const ValueKey('beta-id-current-camera'));
    await tester.scrollUntilVisible(betaCamera, 300);
    await tester.ensureVisible(betaCamera);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(betaCamera);
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await tester.pumpAndSettle();
    final saved = await FlywheelShiftStorage().load('photo-job');
    expect(saved.forWell('alpha-id').previousPhotos, hasLength(1));
    expect(saved.forWell('alpha-id').currentPhotos, hasLength(1));
    expect(saved.forWell('beta-id').previousPhotos, isEmpty);
    expect(saved.forWell('beta-id').currentPhotos, hasLength(1));
    expect(
        sources, [ImageSource.camera, ImageSource.gallery, ImageSource.camera]);
    await tester.scrollUntilVisible(find.text('Process Photos'), -300);
    await tester.ensureVisible(find.text('Process Photos'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Process Photos'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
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
    await tester.ensureVisible(find.text('OCR Diagnostics'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OCR Diagnostics'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Flowline 125.5 (confidence 0.99,'),
        findsOneWidget);
    expect(find.textContaining('Unmatched required:'), findsOneWidget);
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
    expect(copied, contains('Mapped:'));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    tester.binding.imageCache.clear();
    tester.binding.imageCache.clearLiveImages();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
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
