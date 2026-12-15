import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wellwerks/models/job_setup.dart';
import 'package:wellwerks/screens/flywheel_shift_change_screen.dart';
import 'package:wellwerks/services/flywheel_shift_service.dart';
import 'package:wellwerks/services/flywheel_on_device_ocr.dart';
import 'package:wellwerks/services/flywheel_ocr_parser.dart';
import 'package:wellwerks/services/job_storage_service.dart';

class _FakeRecognizer implements FlywheelTextRecognizer {
  @override
  bool get available => true;

  @override
  Future<List<FlywheelOcrLine>> recognize(Uint8List photo) async => [
        const FlywheelOcrLine(
            text: 'Flowline 125.5',
            left: 0.1,
            top: 0.1,
            width: 0.5,
            height: 0.1,
            confidence: 0.99),
      ];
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
    expect(find.text('Alpha'), findsOneWidget);
    expect(find.text('Beta'), findsOneWidget);
    expect(find.textContaining('On-device photo recognition is unavailable'),
        findsOneWidget);
    await tester.tap(find.text('Alpha'));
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
}
