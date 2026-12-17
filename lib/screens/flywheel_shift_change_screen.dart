import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/job_setup.dart';
import '../services/flywheel_shift_service.dart';
import '../services/flywheel_on_device_ocr.dart';
import '../services/flywheel_photo_processor.dart';
import '../services/flywheel_ocr_parser.dart';
import '../services/job_storage_service.dart';
import '../services/operator_profile_service.dart';
import '../services/production_shift_service.dart';
import '../utils/flywheel_shift_calculations.dart';
import '../widgets/app_header.dart';
import 'job_management_screen.dart';

class FlywheelShiftChangeScreen extends StatefulWidget {
  const FlywheelShiftChangeScreen(
      {super.key,
      this.pickPhoto,
      this.documentsDirectory,
      this.cloudExtractor = const FlywheelAttestedCloudExtractor(),
      this.extractor =
          const FlywheelOnDeviceExtractor(AppleVisionTextRecognizer())});
  final FlywheelOnDeviceExtractor extractor;
  final FlywheelCloudExtractor cloudExtractor;
  final Future<XFile?> Function(ImageSource source)? pickPhoto;
  final Future<Directory> Function()? documentsDirectory;
  @override
  State<FlywheelShiftChangeScreen> createState() =>
      _FlywheelShiftChangeScreenState();
}

class _FlywheelShiftChangeScreenState extends State<FlywheelShiftChangeScreen> {
  late final FlywheelShiftStorage storage;
  late final FlywheelPhotoProcessor photoProcessor;
  final jobs = JobStorageService();
  final picker = ImagePicker();
  JobSetup? job;
  FlywheelShiftDraft draft = FlywheelShiftDraft();
  bool loading = true;
  bool processing = false;
  bool picking = false;
  FlywheelProcessingMethod method = FlywheelProcessingMethod.ai;
  static const methodPreference = 'flywheel_photo_processing_method';
  bool aiFailed = false;
  JobSetupWell? retryEntry;
  bool? retryCurrent;
  String? retryPhoto;
  String? processingStatus;
  final List<String> processingMessages = [];
  final List<String> ocrDiagnostics = [];
  int readingRevision = 0;
  Future<void> pendingSave = Future.value();
  FlywheelSchedule get schedule => FlywheelSchedule.upcoming(
      draft.referenceTime ?? DateTime.now(), draft.hour, draft.minute);

  @override
  void initState() {
    super.initState();
    storage =
        FlywheelShiftStorage(documentsDirectory: widget.documentsDirectory);
    photoProcessor =
        FlywheelPhotoProcessor(widget.cloudExtractor, widget.extractor);
    load();
  }

  Future<void> load() async {
    final active = await jobs.loadActiveJob();
    final loaded =
        active == null ? FlywheelShiftDraft() : await storage.load(active.id);
    final operatorName = (await OperatorProfileService.instance.load()).name;
    if (active != null) {
      applyFlywheelSavedChokes(
          active, loaded, await ProductionShiftService().loadActiveShift());
      for (final well in active.resolvedWellEntries) {
        loaded.forWell(well.id).applyManualDefaults(operatorName: operatorName);
      }
    }
    final preferences = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      job = active;
      draft = loaded;
      method = preferences.getString(methodPreference) == 'ocr'
          ? FlywheelProcessingMethod.ocr
          : FlywheelProcessingMethod.ai;
      draft.referenceTime ??= DateTime.now();
      loading = false;
    });
    save();
  }

  Future<void> selectMethod(FlywheelProcessingMethod selected) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!await preferences.setString(methodPreference, selected.name)) {
        throw StateError('Preference could not be saved');
      }
      if (mounted) setState(() => method = selected);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Could not save processing selection. Try again.')));
      }
    }
  }

  void save() {
    final id = job?.id;
    if (id == null) return;
    final snapshot = FlywheelShiftDraft.fromJson(draft.toJson());
    pendingSave = pendingSave.then((_) => storage.save(id, snapshot),
        onError: (Object _, StackTrace __) => storage.save(id, snapshot));
  }

  Future<void> chooseReportHour() async {
    final selected = await showTimePicker(
        context: context,
        initialTime: TimeOfDay(hour: draft.hour, minute: 0),
        helpText: 'Reporting hour (minutes ignored)');
    if (selected == null) return;
    setState(() {
      draft.hour = selected.hour;
    });
    save();
  }

  Future<void> chooseMinute() async {
    final value = await showDialog<int>(
        context: context,
        builder: (context) => SimpleDialog(
              title: const Text('Reading minute'),
              children: [
                SizedBox(
                    width: 300,
                    height: 360,
                    child: ListView.builder(
                        itemCount: 60,
                        itemBuilder: (context, index) => ListTile(
                            title: Text(index.toString().padLeft(2, '0')),
                            onTap: () => Navigator.pop(context, index))))
              ],
            ));
    if (value == null) return;
    setState(() {
      draft.minute = value;
    });
    save();
  }

  Future<void> editTime(FlywheelWellDraft well, bool current) async {
    final original = current
        ? well.currentTime ?? schedule.current
        : well.previousTime ?? schedule.previous;
    final date = await showDatePicker(
        context: context,
        initialDate: original,
        firstDate: DateTime(2000),
        lastDate: DateTime(2100));
    if (date == null || !mounted) return;
    final time = await showTimePicker(
        context: context, initialTime: TimeOfDay.fromDateTime(original));
    if (time == null) return;
    setState(() {
      final selected =
          DateTime(date.year, date.month, date.day, time.hour, time.minute);
      if (current) {
        well.currentTime = selected;
      } else {
        well.previousTime = selected;
      }
    });
    save();
  }

  Future<void> addPhoto(
      FlywheelWellDraft well, bool current, ImageSource source,
      {String? replace}) async {
    if (picking || processing) return;
    setState(() => picking = true);
    try {
      final image = await (widget.pickPhoto?.call(source) ??
          picker.pickImage(source: source));
      if (image == null) return;
      final directory = await (widget.documentsDirectory?.call() ??
          getApplicationDocumentsDirectory());
      final photos = Directory(
          '${directory.path}${Platform.pathSeparator}flywheel_photos');
      await photos.create(recursive: true);
      final path =
          '${photos.path}${Platform.pathSeparator}${DateTime.now().microsecondsSinceEpoch}.jpg';
      await File(path).writeAsBytes(await image.readAsBytes());
      if (!mounted) {
        await File(path).delete();
        return;
      }
      final list = current ? well.currentPhotos : well.previousPhotos;
      final index = replace == null ? -1 : list.indexOf(replace);
      if (replace != null && index < 0) {
        await File(path).delete();
        return;
      }
      setState(() {
        processingMessages.clear();
        if (replace == null) {
          list.add(FlywheelShiftStorage.portablePhotoPath(path)!);
        } else {
          well.clearPhotoResults(replace, isCurrent: current);
          list[index] = FlywheelShiftStorage.portablePhotoPath(path)!;
        }
      });
      save();
    } on PlatformException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(
                'Photo access failed (${error.code}). Check camera or photo library permissions in Settings.')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Could not save photo. Please try again.')));
      }
    } finally {
      if (mounted) setState(() => picking = false);
    }
  }

  Future<void> replacePhoto(
      FlywheelWellDraft well, bool current, String path) async {
    final source = await showModalBottomSheet<ImageSource>(
        context: context,
        builder: (context) => SafeArea(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
              ListTile(
                  leading: const Icon(Icons.camera_alt),
                  title: const Text('Take Photo'),
                  onTap: () => Navigator.pop(context, ImageSource.camera)),
              ListTile(
                  leading: const Icon(Icons.photo_library),
                  title: const Text('Photo Library'),
                  onTap: () => Navigator.pop(context, ImageSource.gallery)),
            ])));
    if (source != null && mounted) {
      await addPhoto(well, current, source, replace: path);
    }
  }

  Future<bool> confirmPhotoAssignment(JobSetupWell entry, bool current,
      String path, FlywheelOcrResult result) async {
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
              title: const Text('Confirm photo assignment'),
              content: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(
                      '${entry.name} - ${current ? 'Current' : 'Previous'} readings',
                      style: Theme.of(context).textTheme.titleMedium),
                  const Text(
                      'Verify the well and reading period before applying. The photo cannot verify the period.'),
                  if (result.displayType != null)
                    Text('Detected display: ${result.displayType}'),
                  if (result.wellIdentifier != null)
                    Text('Detected well label: ${result.wellIdentifier}'),
                  const Text('AI identification can be wrong.'),
                  SizedBox(height: 220, child: photoImage(path)),
                ]),
              ),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('Do not apply')),
                FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('Confirm and apply')),
              ],
            ));
    return confirmed == true;
  }

  Future<void> processPhotos(
      {JobSetupWell? onlyEntry, bool? onlyCurrent, String? onlyPhoto}) async {
    final included = onlyEntry != null
        ? [onlyEntry]
        : job!.resolvedWellEntries
            .where((entry) => draft.forWell(entry.id).included)
            .toList();
    if (included.isEmpty) {
      setState(() {
        processingMessages
          ..clear()
          ..add('Include at least one well before processing photos.');
      });
      return;
    }
    final missing = <String>[];
    for (final entry in onlyPhoto == null ? included : <JobSetupWell>[]) {
      final well = draft.forWell(entry.id);
      if (well.previousPhotos.isEmpty) {
        well.staleResults = true;
        missing.add('${entry.name}: Previous Readings photos missing');
      }
      if (well.currentPhotos.isEmpty) {
        well.staleResults = true;
        missing.add('${entry.name}: Current Readings photos missing');
      }
    }
    if (!photoProcessor.available(method)) {
      setState(() {
        for (final entry in included) {
          draft.forWell(entry.id).staleResults = true;
        }
        aiFailed = method == FlywheelProcessingMethod.ai;
        retryEntry = onlyEntry;
        retryCurrent = onlyCurrent;
        retryPhoto = onlyPhoto;
        ocrDiagnostics
          ..clear()
          ..add('Cloudflare: not attempted; App Attest: not attempted; '
              'AI service: not attempted; Result method: none');
        processingMessages
          ..clear()
          ..addAll(missing)
          ..add(method == FlywheelProcessingMethod.ai
              ? 'AI processing failed: AI processing is unavailable on this device.'
              : 'OCR processing failed: On-device OCR is unavailable on this device.');
      });
      save();
      return;
    }
    final selected = method;
    final methodName = selected == FlywheelProcessingMethod.ai ? 'AI' : 'OCR';
    var succeeded = 0;
    var failed = missing.isNotEmpty;
    setState(() {
      processing = true;
      aiFailed = false;
      retryEntry = onlyEntry;
      retryCurrent = onlyCurrent;
      retryPhoto = onlyPhoto;
      processingStatus = 'Processing with $methodName...';
      ocrDiagnostics.clear();
      ocrDiagnostics.addAll(missing);
      processingMessages
        ..clear()
        ..addAll(missing);
    });
    try {
      for (final entry in included) {
        final well = draft.forWell(entry.id);
        for (final current in [false, true]) {
          if (onlyCurrent != null && current != onlyCurrent) continue;
          final paths = current ? well.currentPhotos : well.previousPhotos;
          if (paths.isEmpty) continue;
          for (var index = 0; index < paths.length; index++) {
            final path = paths[index];
            if (onlyPhoto != null && path != onlyPhoto) continue;
            final label = '${entry.name}: ${current ? 'Current' : 'Previous'} '
                'Readings, photo ${index + 1}';
            try {
              final photo = await storage.resolvePhoto(path);
              if (photo == null || !await photo.exists()) {
                throw const FileSystemException(
                    'Photo unavailable. Please reselect it.');
              }
              final result = await photoProcessor
                  .extract([await photo.readAsBytes()], selected);
              if (!mounted) return;
              if (!await confirmPhotoAssignment(entry, current, path, result)) {
                failed = true;
                well.staleResults = true;
                if (mounted) {
                  setState(() => processingMessages.add(
                      '$label: Not applied; photo assignment was not confirmed.'));
                }
                continue;
              }
              final required = requiredReadingFields(well, current);
              final filteredWarnings = Map<String, String>.fromEntries(
                  result.warnings.entries.where((entry) =>
                      current ||
                      !flywheelTemperatureFields.contains(entry.key)));
              well.applyPhotoOcr(
                  FlywheelOcrResult(result.readings, filteredWarnings),
                  isCurrent: current,
                  photo: path);
              (current
                  ? well.currentPhotoMethods
                  : well.previousPhotoMethods)[path] = methodName;
              if (selected == FlywheelProcessingMethod.ai) {
                (current
                        ? well.currentPhotoModels
                        : well.previousPhotoModels)[path] =
                    result.aiModel ?? 'unknown';
              }
              final values = current ? well.current : well.previous;
              final missingFields = required
                  .where((field) => (values[field] ?? '').trim().isEmpty)
                  .toList();
              succeeded++;
              ocrDiagnostics.add('$label\n'
                  '${selected == FlywheelProcessingMethod.ai ? result.diagnostics : 'Cloudflare: not attempted; App Attest: not attempted; AI service: not attempted'}\n'
                  'Result method: $methodName\n'
                  '${selected == FlywheelProcessingMethod.ai ? 'AI model: ${result.aiModel ?? 'unknown'}\n' : ''}'
                  'Required populated: ${required.length - missingFields.length}/${required.length}');
              if (mounted && selected == FlywheelProcessingMethod.ai) {
                setState(() => processingMessages
                    .add('$label: AI model: ${result.aiModel ?? 'unknown'}'));
              }
              if (mounted && filteredWarnings.isNotEmpty) {
                setState(() => processingMessages.add(
                    '$label: ${filteredWarnings.length} reading(s) need review'));
              }
              if (mounted &&
                  selected == FlywheelProcessingMethod.ai &&
                  flywheelReadingFields
                      .any((field) => !result.readings.containsKey(field))) {
                setState(() => processingMessages.add(
                    '$label: Missing or unreadable AI readings require manual review.'));
              }
            } on FileSystemException {
              failed = true;
              well.staleResults = true;
              ocrDiagnostics.add('$label\n'
                  'Cloudflare: not attempted; App Attest: not attempted; '
                  'AI service: not attempted; Result method: none; photo unavailable.');
              if (mounted) {
                setState(() => processingMessages.add(
                    '$label: $methodName processing failed: Photo unavailable. Please remove or replace it.'));
              }
            } catch (error) {
              failed = true;
              well.staleResults = true;
              final reason = error is FlywheelProcessingException
                  ? error.reason
                  : error is FormatException &&
                          selected == FlywheelProcessingMethod.ai
                      ? 'The AI service returned an invalid response.'
                      : 'Photo processing could not be completed.';
              ocrDiagnostics.add('$label\n'
                  '${error is FlywheelProcessingException && error.diagnostics.isNotEmpty ? error.diagnostics : 'Cloudflare: unknown; App Attest: unknown; AI service: unknown'}\n'
                  'AI model: not reported; Result method: none');
              if (mounted) {
                setState(() => processingMessages
                    .add('$label: $methodName processing failed: $reason'));
              }
            }
          }
        }
      }
      save();
      try {
        await pendingSave;
      } catch (_) {
        failed = true;
        for (final entry in included) {
          draft.forWell(entry.id).staleResults = true;
        }
        if (mounted) {
          setState(() => processingMessages.add(
              'Could not save processed readings. Keep this screen open and try again.'));
        }
      }
      if (mounted) {
        setState(() {
          aiFailed = failed && selected == FlywheelProcessingMethod.ai;
          if (!failed && succeeded > 0) {
            processingMessages.add('$methodName processing successful.');
          } else if (failed && succeeded > 0) {
            processingMessages.add(
                '$methodName processing partially completed. Review the errors.');
          }
        });
        if (succeeded > 0) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('Review all extracted readings before copying.')));
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          processing = false;
          processingStatus = null;
          readingRevision++;
        });
      }
    }
  }

  Widget field(String label, Map<String, String> values,
          {bool numeric = false,
          List<String>? extracted,
          Map<String, String>? warnings,
          Map<String, String>? photoSources}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextFormField(
          key: ValueKey(
              '${identityHashCode(values)}-$label-${numeric || label == 'Final Report' ? readingRevision : 0}'),
          initialValue: values[label] ?? '',
          keyboardType: numeric
              ? const TextInputType.numberWithOptions(
                  decimal: true, signed: true)
              : TextInputType.text,
          decoration: InputDecoration(
              labelText: label,
              helperText: extracted == null
                  ? null
                  : (extracted.contains(label)
                      ? 'Photo extracted'
                      : 'Manual entry or missing'),
              border: const OutlineInputBorder()),
          onChanged: (value) {
            values[label] = value;
            extracted?.remove(label);
            photoSources?.remove(label);
            warnings?.remove(label);
            save();
            if (numeric) setState(() {});
          },
        ),
      );

  Widget photoImage(String path, {bool thumbnail = false}) =>
      FutureBuilder<File?>(
        future: storage.resolvePhoto(path),
        builder: (context, snapshot) {
          final file = snapshot.data;
          if (snapshot.connectionState != ConnectionState.done) {
            return const SizedBox(
                width: 100,
                height: 85,
                child: Center(child: CircularProgressIndicator()));
          }
          if (file == null) {
            return const SizedBox(
                width: 100,
                height: 85,
                child: Text('Photo unavailable. Replace it.'));
          }
          return Image.file(file,
              width: thumbnail ? 100 : null,
              height: thumbnail ? 85 : null,
              fit: thumbnail ? BoxFit.cover : BoxFit.contain,
              errorBuilder: (_, __, ___) => const SizedBox(
                  width: 100,
                  height: 85,
                  child: Text('Photo unavailable. Replace it.')));
        },
      );

  Widget photos(JobSetupWell entry, FlywheelWellDraft well, bool current) {
    final paths = current ? well.currentPhotos : well.previousPhotos;
    final period = current ? 'current' : 'previous';
    final time = current
        ? well.currentTime ?? schedule.current
        : well.previousTime ?? schedule.previous;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const SizedBox(height: 12),
      Text(current ? 'Current Readings' : 'Previous Readings',
          style: Theme.of(context).textTheme.titleMedium),
      Text(
          'Scheduled: ${DateFormat('MM/dd/yyyy h:mm a').format(current ? schedule.current : schedule.previous)}'),
      if ((current ? well.currentTime : well.previousTime) != null)
        Text('Actual: ${DateFormat('MM/dd/yyyy h:mm a').format(time)}'),
      Text('${paths.length} ${paths.length == 1 ? 'photo' : 'photos'}'),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 8, children: [
        FilledButton.tonalIcon(
            key: ValueKey('${entry.id}-$period-camera'),
            style: FilledButton.styleFrom(minimumSize: const Size(150, 52)),
            onPressed: picking || processing
                ? null
                : () => addPhoto(well, current, ImageSource.camera),
            icon: const Icon(Icons.camera_alt),
            label: const Text('Take Photo')),
        FilledButton.tonalIcon(
            key: ValueKey('${entry.id}-$period-library'),
            style: FilledButton.styleFrom(minimumSize: const Size(150, 52)),
            onPressed: picking || processing
                ? null
                : () => addPhoto(well, current, ImageSource.gallery),
            icon: const Icon(Icons.photo_library),
            label: const Text('Photo Library')),
      ]),
      Wrap(spacing: 8, runSpacing: 8, children: [
        for (var index = 0; index < paths.length; index++)
          SizedBox(
              width: 150,
              child: Column(children: [
                InkWell(
                    key: ValueKey('${entry.id}-$period-preview-$index'),
                    onTap: () => showDialog<void>(
                        context: context,
                        builder: (context) => Dialog(
                                child: Stack(children: [
                              InteractiveViewer(
                                  child: photoImage(paths[index])),
                              Positioned(
                                  right: 0,
                                  top: 0,
                                  child: IconButton(
                                      tooltip: 'Close photo',
                                      onPressed: () => Navigator.pop(context),
                                      icon: const Icon(Icons.close))),
                            ]))),
                    child: photoImage(paths[index], thumbnail: true)),
                Text(
                    (current
                                ? well.currentPhotoMethods
                                : well.previousPhotoMethods)[paths[index]] ==
                            null
                        ? 'Method: unknown'
                        : (current
                                    ? well.currentPhotoMethods
                                    : well
                                        .previousPhotoMethods)[paths[index]] ==
                                'AI'
                            ? 'Last: AI (${(current ? well.currentPhotoModels : well.previousPhotoModels)[paths[index]] ?? 'unknown'})'
                            : 'Last: OCR',
                    textAlign: TextAlign.center),
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  IconButton(
                      key: ValueKey('${entry.id}-$period-process-$index'),
                      tooltip: 'Process this photo',
                      onPressed: picking || processing
                          ? null
                          : () => processPhotos(
                              onlyEntry: entry,
                              onlyCurrent: current,
                              onlyPhoto: paths[index]),
                      icon: const Icon(Icons.document_scanner)),
                  IconButton(
                      tooltip: 'Replace photo',
                      onPressed: picking || processing
                          ? null
                          : () => replacePhoto(well, current, paths[index]),
                      icon: const Icon(Icons.swap_horiz)),
                  IconButton(
                      tooltip: 'Remove photo',
                      onPressed: picking || processing
                          ? null
                          : () {
                              setState(() {
                                well.clearPhotoResults(paths[index],
                                    isCurrent: current);
                                paths.removeAt(index);
                                processingMessages.clear();
                              });
                              save();
                            },
                      icon: const Icon(Icons.delete_outline)),
                ]),
              ])),
      ]),
    ]);
  }

  Widget settings(BuildContext sheetContext, JobSetupWell entry,
          FlywheelWellDraft well, VoidCallback refresh) =>
      ExpansionTile(
        title: Text(entry.name),
        childrenPadding: const EdgeInsets.all(12),
        children: [
          ListTile(
            title: const Text('Injection meter daily reset time'),
            subtitle: Text(well.injectionResetMinute == null
                ? 'Not set - injection rate requires review'
                : TimeOfDay(
                        hour: well.injectionResetMinute! ~/ 60,
                        minute: well.injectionResetMinute! % 60)
                    .format(context)),
            trailing: const Icon(Icons.schedule),
            onTap: () async {
              final existing = well.injectionResetMinute;
              final selected = await showTimePicker(
                  context: context,
                  initialTime: existing == null
                      ? TimeOfDay.now()
                      : TimeOfDay(hour: existing ~/ 60, minute: existing % 60),
                  helpText: 'Injection meter daily reset time');
              if (!mounted || !sheetContext.mounted || selected == null) return;
              setState(() => well.injectionResetMinute =
                  selected.hour * 60 + selected.minute);
              refresh();
              save();
            },
          ),
          dropdown('Injection Gas Accum Source', well.injectionSource,
              ['Cumulative Total', 'Today Total'], (value) {
            well.injectionSource = value;
            refresh();
          }),
          dropdown('Gas Buyback Source', well.buybackSource, [
            'Same as Injection Gas',
            'Separate Buyback Meter',
            'No Buyback'
          ], (value) {
            well.buybackSource = value;
            refresh();
          }),
          if (well.buybackSource == 'Separate Buyback Meter')
            dropdown('Buyback Accum Source', well.buybackAccumSource,
                ['Cumulative Total', 'Today Total'], (value) {
              well.buybackAccumSource = value;
              refresh();
            }),
        ],
      );

  Widget dropdown(String label, String selected, List<String> options,
          void Function(String) update) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: DropdownButtonFormField<String>(
          key: ValueKey('$label-$selected'),
          initialValue: selected,
          isExpanded: true,
          decoration: InputDecoration(
              labelText: label, border: const OutlineInputBorder()),
          items: [
            for (final option in options)
              DropdownMenuItem(value: option, child: Text(option))
          ],
          onChanged: (value) {
            if (value != null) {
              setState(() => update(value));
              save();
            }
          },
        ),
      );

  void openSettings() => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
            builder: (sheetContext, updateSheet) => SizedBox(
                height: MediaQuery.sizeOf(sheetContext).height * .8,
                child: Column(children: [
                  const ListTile(title: Text('Well settings')),
                  Expanded(
                      child: ListView(children: [
                    for (final entry in job!.resolvedWellEntries)
                      settings(sheetContext, entry, draft.forWell(entry.id),
                          () => updateSheet(() {}))
                  ])),
                ])),
          ));

  Future<void> startNewReport() async {
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
              title: const Text('Start new report?'),
              content: const Text(
                  'Reading values, photos, and time overrides will be cleared. Saved manual inputs and well settings will remain.'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('Cancel')),
                FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('Start new report'))
              ],
            ));
    if (confirmed != true) return;
    setState(() {
      draft.referenceTime = DateTime.now();
      for (final well in draft.wells.values) {
        well.staleResults = false;
        well.previous.clear();
        well.current.clear();
        well.previousPhotos.clear();
        well.currentPhotos.clear();
        well.previousExtracted.clear();
        well.currentExtracted.clear();
        well.previousPhotoSources.clear();
        well.currentPhotoSources.clear();
        well.previousPhotoMethods.clear();
        well.currentPhotoMethods.clear();
        well.previousPhotoModels.clear();
        well.currentPhotoModels.clear();
        well.manualExtracted.clear();
        well.manualPhotoSources.clear();
        well.injectionReportedOverride = null;
        well.discardedInvalidInjectionOverride = false;
        well.injectionResetConfirmation = null;
        well.manual['Final Report'] = 'No';
        well.previousWarnings.clear();
        well.currentWarnings.clear();
        well.previousTime = null;
        well.currentTime = null;
      }
      processingMessages.clear();
      ocrDiagnostics.clear();
      processingStatus = null;
      aiFailed = false;
      retryEntry = null;
      retryCurrent = null;
      retryPhoto = null;
      readingRevision++;
    });
    save();
  }

  Set<String> requiredReadingFields(FlywheelWellDraft well, bool current) {
    final previous = well.previousTime ?? schedule.previous;
    final currentTime = well.currentTime ?? schedule.current;
    final crossedDay = previous.year != currentTime.year ||
        previous.month != currentTime.month ||
        previous.day != currentTime.day;
    return {
      'Oil meter',
      'Injection today',
      if (current) well.injectionField,
      if (current &&
          well.injectionRate(schedule).warning ==
              'Injection reset requires Yesterday reading and review')
        'Injection yesterday',
      'Water meter',
      'Sales gas meter',
      if (well.buybackSource == 'Separate Buyback Meter') well.buybackField,
      if (current &&
          crossedDay &&
          well.buybackSource == 'Separate Buyback Meter' &&
          well.buybackAccumSource == 'Today Total')
        'Buyback yesterday',
      if (current) ...[
        'Tubing pressure',
        'Casing pressure',
        'Static pressure (flowline)'
      ],
    };
  }

  Widget readingGroup(FlywheelWellDraft well, bool current) {
    final values = current ? well.current : well.previous;
    final warnings = current ? well.currentWarnings : well.previousWarnings;
    final required = requiredReadingFields(well, current);
    final time = current
        ? well.currentTime ?? schedule.current
        : well.previousTime ?? schedule.previous;
    return ExpansionTile(
        title: Text(current ? 'Current readings' : 'Previous readings'),
        subtitle: Text(DateFormat('MM/dd/yyyy h:mm a').format(time)),
        childrenPadding: const EdgeInsets.all(12),
        children: [
          OutlinedButton.icon(
              onPressed: () => editTime(well, current),
              icon: const Icon(Icons.schedule),
              label: const Text('Override reading time')),
          TextButton(
              onPressed: () {
                setState(() {
                  if (current) {
                    well.currentTime = null;
                  } else {
                    well.previousTime = null;
                  }
                });
                save();
              },
              child: const Text('Use scheduled time')),
          const Text(
              'Photo-extracted or manually entered readings. Blank values require review.'),
          for (final name in required.where((name) =>
              (values[name] ?? '').trim().isEmpty &&
              !warnings.containsKey(name)))
            ListTile(title: Text('$name: Missing reading requires review')),
          for (final warning in warnings.entries.where((entry) =>
              required.contains(entry.key) ||
              entry.value == 'AI reading: operator review required' ||
              entry.value == 'Uncertain or unreadable: review photo' ||
              entry.value == 'Conflicting photo readings: review manually' ||
              entry.value == 'Photo removed or unreadable: review manually'))
            ListTile(title: Text('${warning.key}: ${warning.value}')),
          for (final label in flywheelReadingFields)
            field(label, values,
                numeric: true,
                warnings: warnings,
                photoSources: current
                    ? well.currentPhotoSources
                    : well.previousPhotoSources,
                extracted:
                    current ? well.currentExtracted : well.previousExtracted),
        ]);
  }

  Widget review(JobSetupWell entry, FlywheelWellDraft well) {
    final rates = <String, FlywheelRate>{
      'Oil (BOPH)': well.rate('Oil meter', schedule),
      'Water (BWPH)': well.rate('Water meter', schedule),
      'Sales gas (MCF/day)': well.rate('Sales gas meter', schedule, gas: true),
      'Injection gas (MCF/day)': well.injectionRate(schedule),
      'Buyback gas (MCF/day)': well.buybackRate(schedule),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(entry.name, style: Theme.of(context).textTheme.titleLarge),
        if (well.staleResults)
          ListTile(
            title: const Text('Previous results may be stale'),
            subtitle: const Text(
                'Photo processing failed or was not applied. Review retained readings and calculated rates before reporting.'),
            trailing: TextButton(
              onPressed: processing
                  ? null
                  : () {
                      setState(() => well.staleResults = false);
                      save();
                    },
              child: const Text('Reviewed'),
            ),
          ),
        SwitchListTile(
            title: const Text('Include in text update'),
            value: well.included,
            onChanged: processing
                ? null
                : (value) {
                    setState(() => well.included = value);
                    save();
                  }),
        photos(entry, well, false),
        photos(entry, well, true),
        ExpansionTile(
          key: ValueKey(entry.id),
          title: const Text('Review readings',
              style: TextStyle(fontWeight: FontWeight.bold)),
          subtitle: Text(well.included ? 'Included' : 'Excluded'),
          childrenPadding: const EdgeInsets.all(12),
          children: [
            readingGroup(well, false),
            readingGroup(well, true),
            TextFormField(
              key: ValueKey(
                  '${entry.id}-injection-report-${well.injectionSource}-$readingRevision-${well.current[well.injectionField] ?? ''}'),
              initialValue: well.reportedInjectionMeter ?? '',
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              autocorrect: false,
              enableSuggestions: false,
              inputFormatters: [
                TextInputFormatter.withFunction((oldValue, newValue) =>
                    newValue.text.isEmpty ||
                            isValidFlywheelInjectionOverride(newValue.text)
                        ? newValue
                        : oldValue),
              ],
              decoration: InputDecoration(
                labelText: 'Reported INJ Meter',
                helperText: well.injectionReportedOverride == null
                    ? 'Source: ${well.injectionSource} (blank uses source)'
                    : 'Manual correction',
                border: const OutlineInputBorder(),
              ),
              onChanged: (value) {
                setState(() {
                  well.injectionReportedOverride = value.isEmpty ? null : value;
                  well.discardedInvalidInjectionOverride = false;
                });
                save();
              },
            ),
            if (well.discardedInvalidInjectionOverride)
              const ListTile(
                title: Text(
                    'Invalid saved INJ correction removed. Review the selected reading.'),
              ),
            TextButton(
              onPressed: well.injectionReportedOverride == null
                  ? null
                  : () {
                      setState(() {
                        well.injectionReportedOverride = null;
                        well.discardedInvalidInjectionOverride = false;
                        readingRevision++;
                      });
                      save();
                    },
              child: const Text('Restore selected extracted INJ Meter'),
            ),
            if (well.selectedInjectionMeter == null)
              ListTile(
                title: Text(
                    '${well.injectionSource} INJ accumulator missing: review manually'),
              ),
            if (well.injectionRate(schedule).warning ==
                    'Confirm the injection meter reset occurred' ||
                well.injectionResetIsConfirmed(schedule))
              CheckboxListTile(
                title: const Text('Confirm injection meter reset occurred'),
                value: well.injectionResetIsConfirmed(schedule),
                onChanged: (value) {
                  setState(() => well.injectionResetConfirmation = value == true
                      ? well.injectionResetSignature(schedule)
                      : null);
                  save();
                },
              ),
            ExpansionTile(
                title: const Text('Calculated rates and review'),
                children: [
                  if (well.staleResults)
                    const ListTile(
                        title:
                            Text('Previous calculated rates: review required')),
                  for (final rate in rates.entries)
                    ListTile(
                        title: Text(rate.key),
                        subtitle: Text(rate.value.warning ?? ''),
                        trailing:
                            Text(rate.value.value?.toStringAsFixed(2) ?? '—')),
                  if ((well.current['Static pressure (flowline)'] ?? '')
                          .isEmpty ||
                      (well.current['Tubing pressure'] ?? '').isEmpty ||
                      (well.current['Casing pressure'] ?? '').isEmpty)
                    const ListTile(
                        title:
                            Text('Missing pressure readings require review')),
                ]),
            ExpansionTile(
                title: const Text('Saved manual inputs'),
                childrenPadding: const EdgeInsets.all(12),
                children: [
                  for (final label in flywheelManualFields) ...[
                    field(label, well.manual,
                        numeric: flywheelTemperatureFields.contains(label),
                        extracted: flywheelTemperatureFields.contains(label)
                            ? well.manualExtracted
                            : null,
                        photoSources: flywheelTemperatureFields.contains(label)
                            ? well.manualPhotoSources
                            : null,
                        warnings: flywheelTemperatureFields.contains(label)
                            ? well.currentWarnings
                            : null),
                    if (label == 'Sand Produced')
                      dropdown(
                          'Sand unit',
                          well.sandUnit,
                          ['Cups', 'Gallons', 'Pounds'],
                          (value) => well.sandUnit = value),
                  ],
                ]),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppHeader(
            title: 'Flywheel Shift Change',
            showBack: true,
            trailingActions: [
              IconButton(
                  tooltip: 'Well settings',
                  onPressed: job == null ? null : openSettings,
                  icon: const Icon(Icons.settings)),
              IconButton(
                  tooltip: 'Home',
                  onPressed: () =>
                      Navigator.of(context).popUntil((route) => route.isFirst),
                  icon: const Icon(Icons.home)),
            ]),
        body: loading
            ? const Center(child: CircularProgressIndicator())
            : job == null
                ? Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const Text('Start a job to use Flywheel Shift Change.'),
                    FilledButton(
                        onPressed: () async {
                          await Navigator.push(
                              context,
                              MaterialPageRoute(
                                  builder: (_) => const JobManagementScreen()));
                          await load();
                        },
                        child: const Text('Start a job'))
                  ]))
                : ListView(padding: const EdgeInsets.all(16), children: [
                    Text('${job!.company} • ${job!.padName}',
                        style: Theme.of(context).textTheme.titleLarge),
                    Text('${job!.resolvedWellEntries.length} wells'),
                    const SizedBox(height: 12),
                    ListTile(
                        title: const Text('Reporting hour'),
                        subtitle:
                            Text(DateFormat('h:mm a').format(schedule.report)),
                        trailing: const Icon(Icons.edit),
                        onTap: chooseReportHour),
                    ListTile(
                        title: const Text('Reading minute'),
                        subtitle: Text(draft.minute.toString().padLeft(2, '0')),
                        trailing: const Icon(Icons.edit),
                        onTap: chooseMinute),
                    Text(
                        'Report: ${DateFormat('MM/dd/yyyy h:mm a').format(schedule.report)}'),
                    Row(children: [
                      Expanded(
                          child: TextButton.icon(
                              onPressed:
                                  processing || picking ? null : startNewReport,
                              icon: const Icon(Icons.note_add_outlined),
                              label: const Text('Start new report'))),
                      Expanded(
                          child: TextButton.icon(
                              onPressed:
                                  processing || picking ? null : openSettings,
                              icon: const Icon(Icons.settings),
                              label: const Text('Well settings'))),
                    ]),
                    if (!widget.extractor.available)
                      const Padding(
                          padding: EdgeInsets.symmetric(vertical: 12),
                          child: Text(
                              'On-device photo recognition is unavailable on this device. Manual entry is available.')),
                    const Text('Photo processing method',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                    SegmentedButton<FlywheelProcessingMethod>(
                      segments: const [
                        ButtonSegment(
                            value: FlywheelProcessingMethod.ai,
                            label: Text('AI')),
                        ButtonSegment(
                            value: FlywheelProcessingMethod.ocr,
                            label: Text('OCR')),
                      ],
                      selected: {method},
                      onSelectionChanged: processing || picking
                          ? null
                          : (selection) => selectMethod(selection.first),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                            onPressed: processing || picking
                                ? null
                                : () => processPhotos(),
                            icon: const Icon(Icons.document_scanner),
                            label: const Text('Process Photos'))),
                    if (processing) ...[
                      const LinearProgressIndicator(),
                      Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child:
                              Text(processingStatus ?? 'Preparing photos...'))
                    ],
                    if (job!.resolvedWellEntries
                        .any((entry) => draft.forWell(entry.id).staleResults))
                      const Text('Previous results may be stale'),
                    for (final message in processingMessages)
                      Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Text(message)),
                    if (aiFailed)
                      Wrap(spacing: 8, children: [
                        OutlinedButton(
                            onPressed: processing
                                ? null
                                : () async {
                                    await selectMethod(
                                        FlywheelProcessingMethod.ai);
                                    if (mounted &&
                                        method == FlywheelProcessingMethod.ai) {
                                      await processPhotos(
                                          onlyEntry: retryEntry,
                                          onlyCurrent: retryCurrent,
                                          onlyPhoto: retryPhoto);
                                    }
                                  },
                            child: const Text('Retry with AI')),
                        OutlinedButton(
                            onPressed: processing
                                ? null
                                : () async {
                                    await selectMethod(
                                        FlywheelProcessingMethod.ocr);
                                    if (mounted &&
                                        method ==
                                            FlywheelProcessingMethod.ocr) {
                                      await processPhotos(
                                          onlyEntry: retryEntry,
                                          onlyCurrent: retryCurrent,
                                          onlyPhoto: retryPhoto);
                                    }
                                  },
                            child: const Text('Use OCR')),
                      ]),
                    ExpansionTile(
                      title: const Text('Processing Diagnostics'),
                      children: [
                        SelectableText(ocrDiagnostics.isEmpty
                            ? 'No photos processed yet.'
                            : ocrDiagnostics.join('\n\n')),
                        TextButton.icon(
                          onPressed: ocrDiagnostics.isEmpty
                              ? null
                              : () async {
                                  await Clipboard.setData(ClipboardData(
                                      text: ocrDiagnostics.join('\n\n')));
                                  if (context.mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                        const SnackBar(
                                            content: Text(
                                                'Processing diagnostics copied')));
                                  }
                                },
                          icon: const Icon(Icons.copy),
                          label: const Text('Copy Diagnostics'),
                        ),
                      ],
                    ),
                    for (final entry in job!.resolvedWellEntries)
                      review(entry, draft.forWell(entry.id)),
                    const SizedBox(height: 20),
                    SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                            onPressed: processing || picking
                                ? null
                                : () async {
                                    if (job!.resolvedWellEntries.any((entry) =>
                                        draft.forWell(entry.id).included &&
                                        draft.forWell(entry.id).staleResults)) {
                                      final messenger =
                                          ScaffoldMessenger.of(context);
                                      messenger.removeCurrentSnackBar();
                                      messenger.showSnackBar(const SnackBar(
                                          content: Text(
                                              'Review and acknowledge stale results before copying.')));
                                      return;
                                    }
                                    await Clipboard.setData(ClipboardData(
                                        text: buildFlywheelShiftText(
                                            job!, draft, schedule)));
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(const SnackBar(
                                              content: Text(
                                                  'Shift change text copied')));
                                    }
                                  },
                            icon: const Icon(Icons.copy),
                            label: const Text('Copy Shift Change Text'))),
                    const SizedBox(height: 24),
                  ]),
      );
}
