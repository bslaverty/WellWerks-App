import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wellwerks/services/flywheel_shift_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('removing and replacing photos deletes only unreferenced owned copies',
      () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('flywheel-cleanup-');
    addTearDown(() => root.delete(recursive: true));
    final directory =
        await Directory('${root.path}${Platform.pathSeparator}flywheel_photos')
            .create();
    final removed = File('${directory.path}${Platform.pathSeparator}101.jpg');
    final shared = File('${directory.path}${Platform.pathSeparator}102.jpg');
    final replacement =
        File('${directory.path}${Platform.pathSeparator}103.jpg');
    final outside = File('${root.path}${Platform.pathSeparator}104.jpg');
    for (final file in [removed, shared, replacement, outside]) {
      await file.writeAsBytes([1]);
    }
    final storage = FlywheelShiftStorage(documentsDirectory: () async => root);
    final first = FlywheelShiftDraft();
    first
        .forWell('one')
        .previousPhotos
        .addAll([removed.path, shared.path, outside.path]);
    await storage.save('first', first);
    final other = FlywheelShiftDraft();
    other.forWell('two').currentPhotos.add(shared.path);
    await storage.save('other', other);
    first.forWell('one').previousPhotos
      ..clear()
      ..add(replacement.path);
    await storage.save('first', first);
    expect(await removed.exists(), isFalse);
    expect(await shared.exists(), isTrue);
    expect(await outside.exists(), isTrue);
    expect(await replacement.exists(), isTrue);
    other.forWell('two').currentPhotos.clear();
    await storage.save('other', other);
    expect(await shared.exists(), isFalse);
    expect((await storage.load('first')).forWell('one').previousPhotos,
        ['flywheel_photos/103.jpg']);
  });

  test('corrupt drafts and non-owned filenames prevent unsafe deletion',
      () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('flywheel-cleanup-');
    addTearDown(() => root.delete(recursive: true));
    final directory =
        await Directory('${root.path}${Platform.pathSeparator}flywheel_photos')
            .create();
    final photo = File('${directory.path}${Platform.pathSeparator}201.jpg');
    final unrelated =
        File('${directory.path}${Platform.pathSeparator}notes.jpg');
    await photo.writeAsBytes([1]);
    await unrelated.writeAsBytes([1]);
    final storage = FlywheelShiftStorage(documentsDirectory: () async => root);
    final draft = FlywheelShiftDraft();
    draft.forWell('one').currentPhotos.addAll([photo.path, unrelated.path]);
    await storage.save('first', draft);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('flywheel_shift_v1_other', '{');
    draft.forWell('one').currentPhotos.clear();
    await storage.save('first', draft);
    expect(await photo.exists(), isTrue);
    expect(await unrelated.exists(), isTrue);
  });

  test('queued saves retain the final referenced replacement', () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('flywheel-cleanup-');
    addTearDown(() => root.delete(recursive: true));
    final directory =
        await Directory('${root.path}${Platform.pathSeparator}flywheel_photos')
            .create();
    final oldPhoto = File('${directory.path}${Platform.pathSeparator}301.jpg');
    final newPhoto = File('${directory.path}${Platform.pathSeparator}302.jpg');
    await oldPhoto.writeAsBytes([1]);
    await newPhoto.writeAsBytes([2]);
    final storage = FlywheelShiftStorage(documentsDirectory: () async => root);
    final draft = FlywheelShiftDraft();
    draft.forWell('well').currentPhotos.add(oldPhoto.path);
    await storage.save('job', draft);
    draft.forWell('well').currentPhotos[0] = newPhoto.path;
    final replacementSave = storage.save('job', draft);
    draft.forWell('well').manual['Choke'] = '32';
    final manualSave = storage.save('job', draft);
    await Future.wait([replacementSave, manualSave]);
    expect(await oldPhoto.exists(), isFalse);
    expect(await newPhoto.exists(), isTrue);
    expect((await storage.load('job')).forWell('well').manual['Choke'], '32');
  });

  test('legacy absolute paths resolve in the current documents container',
      () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('flywheel-migrate-');
    addTearDown(() => root.delete(recursive: true));
    final directory =
        await Directory('${root.path}${Platform.pathSeparator}flywheel_photos')
            .create();
    final photo = File('${directory.path}${Platform.pathSeparator}123.jpg');
    await photo.writeAsBytes([1]);
    final storage = FlywheelShiftStorage(documentsDirectory: () async => root);
    final draft = FlywheelShiftDraft();
    draft
        .forWell('well')
        .previousPhotos
        .add('/old/container/Documents/flywheel_photos/123.jpg');
    await storage.save('legacy', draft);
    final loaded = await storage.load('legacy');
    expect(loaded.forWell('well').previousPhotos.single,
        'flywheel_photos/123.jpg');
    expect(
        await (await storage
                .resolvePhoto(loaded.forWell('well').previousPhotos.single))!
            .readAsBytes(),
        [1]);
    final other = FlywheelShiftDraft();
    other.forWell('well').currentPhotos.add('flywheel_photos/123.jpg');
    await storage.save('other', other);
    loaded.forWell('well').previousPhotos.clear();
    await storage.save('legacy', loaded);
    expect(await photo.exists(), isTrue);
    other.forWell('well').currentPhotos.clear();
    await storage.save('other', other);
    expect(await photo.exists(), isFalse);
  });
}
