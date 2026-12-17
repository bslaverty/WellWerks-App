import 'dart:convert';
import 'dart:io';

import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/job_setup.dart';
import '../models/production_shift.dart';
import '../utils/flywheel_shift_calculations.dart';
import 'flywheel_ocr_parser.dart';

const flywheelManualFields = <String>[
  'Choke',
  'Wellhead Temp (°F)',
  'Separator Fluid Temp (°F)',
  'Oil Shrink (%)',
  'Gas Specific Gravity (API)',
  'Water Chloride (ppm)',
  'ST Oil Gravity',
  'H2S (ppm)',
  'CO2 (%)',
  'Sand Produced',
  'Gas Meter Run Temp (°F)',
  'Entry User',
  'Comments',
  'Final Report',
];

const flywheelReadingFields = <String>[
  'Tubing pressure',
  'Casing pressure',
  'Static pressure (flowline)',
  'Oil meter',
  'Water meter',
  'Sales gas meter',
  'Injection cumulative',
  'Injection today',
  'Injection yesterday',
  'Injection flow rate',
  'Buyback cumulative',
  'Buyback today',
  'Buyback yesterday',
];

const flywheelTemperatureFields = <String>[
  'Wellhead Temp (°F)',
  'Separator Fluid Temp (°F)',
  'Gas Meter Run Temp (°F)',
];

bool isValidFlywheelInjectionOverride(String value) =>
    RegExp(r'^(?:\d+(?:\.\d*)?|\.\d+)$').hasMatch(value) &&
    (double.tryParse(value)?.isFinite ?? false);

bool _isNumericFlywheelReading(String? value) =>
    value != null &&
    RegExp(r'^-?(?:\d+(?:\.\d*)?|\.\d+)$').hasMatch(value.trim()) &&
    (double.tryParse(value.trim())?.isFinite ?? false);

class FlywheelWellDraft {
  FlywheelWellDraft({
    this.included = true,
    this.injectionSource = 'Cumulative Total',
    this.injectionResetMinute,
    String? injectionReportedOverride,
    this.discardedInvalidInjectionOverride = false,
    this.injectionResetConfirmation,
    this.buybackSource = 'Same as Injection Gas',
    this.buybackAccumSource = 'Cumulative Total',
    this.sandUnit = 'Cups',
    Map<String, String>? manual,
    Map<String, String>? previous,
    Map<String, String>? current,
    List<String>? previousPhotos,
    List<String>? currentPhotos,
    List<String>? previousExtracted,
    List<String>? currentExtracted,
    List<String>? manualExtracted,
    Map<String, String>? previousWarnings,
    Map<String, String>? currentWarnings,
    Map<String, String>? previousPhotoSources,
    Map<String, String>? currentPhotoSources,
    Map<String, String>? manualPhotoSources,
    Map<String, String>? previousPhotoMethods,
    Map<String, String>? currentPhotoMethods,
    Map<String, String>? previousPhotoModels,
    Map<String, String>? currentPhotoModels,
    this.staleResults = false,
    this.previousTime,
    this.currentTime,
  })  : _injectionReportedOverride = injectionReportedOverride,
        manual = Map.of(manual ?? {}),
        previous = previous ?? {},
        current = current ?? {},
        previousPhotos = previousPhotos ?? [],
        currentPhotos = currentPhotos ?? [],
        previousExtracted = previousExtracted ?? [],
        currentExtracted = currentExtracted ?? [],
        manualExtracted = manualExtracted ?? [],
        previousWarnings = previousWarnings ?? {},
        currentWarnings = currentWarnings ?? {},
        previousPhotoSources = previousPhotoSources ?? {},
        currentPhotoSources = currentPhotoSources ?? {},
        manualPhotoSources = manualPhotoSources ?? {},
        previousPhotoMethods = previousPhotoMethods ?? {},
        currentPhotoMethods = currentPhotoMethods ?? {},
        previousPhotoModels = previousPhotoModels ?? {},
        currentPhotoModels = currentPhotoModels ?? {} {
    if (injectionReportedOverride != null &&
        !isValidFlywheelInjectionOverride(injectionReportedOverride)) {
      throw ArgumentError.value(
          injectionReportedOverride, 'injectionReportedOverride');
    }
    this.manual.putIfAbsent('Final Report', () => 'No');
  }

  bool included;
  String injectionSource;
  int? injectionResetMinute;
  String? _injectionReportedOverride;
  bool discardedInvalidInjectionOverride;
  String? get injectionReportedOverride => _injectionReportedOverride;
  set injectionReportedOverride(String? value) {
    if (value != null && !isValidFlywheelInjectionOverride(value)) {
      throw ArgumentError.value(value, 'injectionReportedOverride');
    }
    _injectionReportedOverride = value;
  }

  String? injectionResetConfirmation;
  String buybackSource;
  String buybackAccumSource;
  String sandUnit;
  final Map<String, String> manual;
  final Map<String, String> previous;
  final Map<String, String> current;
  final List<String> previousPhotos;
  final List<String> currentPhotos;
  final List<String> previousExtracted;
  final List<String> currentExtracted;
  final List<String> manualExtracted;
  final Map<String, String> previousWarnings;
  final Map<String, String> currentWarnings;
  final Map<String, String> previousPhotoSources;
  final Map<String, String> currentPhotoSources;
  final Map<String, String> manualPhotoSources;
  final Map<String, String> previousPhotoMethods;
  final Map<String, String> currentPhotoMethods;
  final Map<String, String> previousPhotoModels;
  final Map<String, String> currentPhotoModels;
  DateTime? previousTime;
  DateTime? currentTime;
  bool staleResults;

  void applyManualDefaults({required String operatorName}) {
    if (operatorName.trim().isNotEmpty) {
      manual.putIfAbsent('Entry User', () => operatorName.trim());
    }
  }

  void applyOcr(FlywheelOcrResult result, {required bool isCurrent}) {
    final values = isCurrent ? current : previous;
    final extracted = isCurrent ? currentExtracted : previousExtracted;
    final warnings = isCurrent ? currentWarnings : previousWarnings;
    final retainedManual = isCurrent
        ? Map<String, String>.fromEntries(manual.entries
            .where((entry) => manualExtracted.contains(entry.key)))
        : <String, String>{};
    (isCurrent ? currentPhotoSources : previousPhotoSources).clear();
    if (isCurrent) manualPhotoSources.clear();
    for (final field in extracted) {
      values.remove(field);
    }
    extracted.clear();
    if (isCurrent) {
      for (final field in manualExtracted) {
        manual.remove(field);
      }
      manualExtracted.clear();
    }
    warnings
      ..clear()
      ..addAll(Map.fromEntries(result.warnings.entries.where((entry) =>
          !flywheelTemperatureFields.contains(entry.key) ||
          (isCurrent &&
              ((manual[entry.key] ?? '').trim().isEmpty ||
                  manualExtracted.contains(entry.key))))));
    for (final entry in result.readings.entries) {
      if (flywheelTemperatureFields.contains(entry.key)) {
        if (isCurrent &&
            ((manual[entry.key] ?? '').trim().isEmpty ||
                manualExtracted.contains(entry.key))) {
          manual[entry.key] = entry.value;
          if (!manualExtracted.contains(entry.key)) {
            manualExtracted.add(entry.key);
          }
        }
        continue;
      }
      if ((values[entry.key] ?? '').trim().isEmpty) {
        values[entry.key] = entry.value;
        extracted.add(entry.key);
      }
    }
    for (final entry in retainedManual.entries) {
      if (!result.readings.containsKey(entry.key)) {
        manual[entry.key] = entry.value;
        manualExtracted.add(entry.key);
      }
    }
  }

  void applyPhotoOcr(FlywheelOcrResult result,
      {required bool isCurrent, required String photo}) {
    final values = isCurrent ? current : previous;
    final extracted = isCurrent ? currentExtracted : previousExtracted;
    final sources = isCurrent ? currentPhotoSources : previousPhotoSources;
    final warnings = isCurrent ? currentWarnings : previousWarnings;
    final conflicts = Map<String, String>.fromEntries(warnings.entries.where(
        (entry) =>
            entry.value == 'Conflicting photo readings: review manually'));
    final retainedManual = isCurrent
        ? Map<String, String>.fromEntries(manual.entries.where((entry) =>
            manualExtracted.contains(entry.key) &&
            manualPhotoSources[entry.key] == photo))
        : <String, String>{};
    clearPhotoResults(photo, isCurrent: isCurrent);
    for (final entry in retainedManual.entries) {
      if (!result.readings.containsKey(entry.key)) {
        manual[entry.key] = entry.value;
        manualExtracted.add(entry.key);
        manualPhotoSources[entry.key] = photo;
      }
    }
    for (final entry in result.warnings.entries) {
      if (isCurrent || !flywheelTemperatureFields.contains(entry.key)) {
        warnings[entry.key] = entry.value;
      }
    }
    for (final entry in result.readings.entries) {
      final temperature = flywheelTemperatureFields.contains(entry.key);
      if (temperature && !isCurrent) continue;
      final target = temperature ? manual : values;
      final targetExtracted = temperature ? manualExtracted : extracted;
      final targetSources = temperature ? manualPhotoSources : sources;
      final existing = (target[entry.key] ?? '').trim();
      if (existing.isEmpty) {
        target[entry.key] = entry.value;
        if (!result.warnings.containsKey(entry.key)) warnings.remove(entry.key);
        if (!targetExtracted.contains(entry.key)) {
          targetExtracted.add(entry.key);
        }
        targetSources[entry.key] = photo;
      } else if (targetExtracted.contains(entry.key) &&
          existing != entry.value) {
        warnings[entry.key] = 'Conflicting photo readings: review manually';
      }
    }
    warnings.addAll(conflicts);
  }

  void clearPhotoResults(String photo, {required bool isCurrent}) {
    final warnings = isCurrent ? currentWarnings : previousWarnings;
    void clear(Map<String, String> fields, List<String> extracted,
        Map<String, String> sources) {
      for (final field in sources.keys.toList()) {
        if (sources[field] == photo && extracted.contains(field)) {
          fields.remove(field);
          extracted.remove(field);
          sources.remove(field);
          warnings[field] = 'Photo removed or unreadable: review manually';
        }
      }
    }

    clear(
        isCurrent ? current : previous,
        isCurrent ? currentExtracted : previousExtracted,
        isCurrent ? currentPhotoSources : previousPhotoSources);
    if (isCurrent) clear(manual, manualExtracted, manualPhotoSources);
    (isCurrent ? currentPhotoMethods : previousPhotoMethods).remove(photo);
    (isCurrent ? currentPhotoModels : previousPhotoModels).remove(photo);
  }

  factory FlywheelWellDraft.fromJson(Map<String, dynamic> json) {
    Map<String, String> strings(dynamic value) => value is Map
        ? value.map((key, value) => MapEntry(key.toString(), value.toString()))
        : {};
    List<String> paths(dynamic value) =>
        value is List ? value.map((e) => e.toString()).toList() : [];
    final rawOverride = json['injectionReportedOverride'];
    final trimmedOverride = rawOverride is String ? rawOverride.trim() : null;
    final validOverride = trimmedOverride != null &&
            isValidFlywheelInjectionOverride(trimmedOverride)
        ? trimmedOverride
        : null;
    return FlywheelWellDraft(
      included: json['included'] != false,
      injectionSource: json['injectionSource'] as String? ?? 'Cumulative Total',
      injectionResetMinute: json['injectionResetMinute'] is int &&
              (json['injectionResetMinute'] as int) >= 0 &&
              (json['injectionResetMinute'] as int) < 1440
          ? json['injectionResetMinute'] as int
          : null,
      injectionReportedOverride: validOverride,
      discardedInvalidInjectionOverride:
          rawOverride != null && validOverride == null,
      injectionResetConfirmation: json['injectionResetConfirmation'] as String?,
      buybackSource:
          json['buybackSource'] as String? ?? 'Same as Injection Gas',
      buybackAccumSource:
          json['buybackAccumSource'] as String? ?? 'Cumulative Total',
      sandUnit: json['sandUnit'] as String? ?? 'Cups',
      manual: strings(json['manual']),
      previous: strings(json['previous']),
      current: strings(json['current']),
      previousPhotos: paths(json['previousPhotos']),
      currentPhotos: paths(json['currentPhotos']),
      previousExtracted: paths(json['previousExtracted']),
      currentExtracted: paths(json['currentExtracted']),
      manualExtracted: paths(json['manualExtracted']),
      previousWarnings: strings(json['previousWarnings']),
      currentWarnings: strings(json['currentWarnings']),
      previousPhotoSources: strings(json['previousPhotoSources']),
      currentPhotoSources: strings(json['currentPhotoSources']),
      manualPhotoSources: strings(json['manualPhotoSources']),
      previousPhotoMethods: strings(json['previousPhotoMethods']),
      currentPhotoMethods: strings(json['currentPhotoMethods']),
      previousPhotoModels: strings(json['previousPhotoModels']),
      currentPhotoModels: strings(json['currentPhotoModels']),
      staleResults: json['staleResults'] == true,
      previousTime: DateTime.tryParse(json['previousTime'] as String? ?? ''),
      currentTime: DateTime.tryParse(json['currentTime'] as String? ?? ''),
    );
  }

  Map<String, dynamic> toJson() => {
        'included': included,
        'injectionSource': injectionSource,
        'injectionResetMinute': injectionResetMinute,
        'injectionReportedOverride': injectionReportedOverride,
        'injectionResetConfirmation': injectionResetConfirmation,
        'buybackSource': buybackSource,
        'buybackAccumSource': buybackAccumSource,
        'sandUnit': sandUnit,
        'manual': manual,
        'previous': previous,
        'current': current,
        'previousPhotos': previousPhotos,
        'currentPhotos': currentPhotos,
        'previousExtracted': previousExtracted,
        'currentExtracted': currentExtracted,
        'manualExtracted': manualExtracted,
        'previousWarnings': previousWarnings,
        'currentWarnings': currentWarnings,
        'previousPhotoSources': previousPhotoSources,
        'currentPhotoSources': currentPhotoSources,
        'manualPhotoSources': manualPhotoSources,
        'previousPhotoMethods': previousPhotoMethods,
        'currentPhotoMethods': currentPhotoMethods,
        'previousPhotoModels': previousPhotoModels,
        'currentPhotoModels': currentPhotoModels,
        'staleResults': staleResults,
        'previousTime': previousTime?.toIso8601String(),
        'currentTime': currentTime?.toIso8601String(),
      };

  FlywheelRate rate(String field, FlywheelSchedule schedule,
          {bool gas = false, bool today = false, String? yesterday}) =>
      calculateFlywheelRate(
        previous: double.tryParse(previous[field] ?? ''),
        current: double.tryParse(current[field] ?? ''),
        previousTime: previousTime ?? schedule.previous,
        currentTime: currentTime ?? schedule.current,
        gas: gas,
        todayTotal: today,
        yesterdayTotal: double.tryParse(current[yesterday] ?? ''),
      );

  String get injectionField => injectionSource == 'Today Total'
      ? 'Injection today'
      : 'Injection cumulative';
  String? get selectedInjectionMeter =>
      _isNumericFlywheelReading(current[injectionField])
          ? current[injectionField]
          : null;
  String? get reportedInjectionMeter =>
      injectionReportedOverride ?? selectedInjectionMeter;
  String injectionResetSignature(FlywheelSchedule schedule) => jsonEncode([
        (previousTime ?? schedule.previous).toIso8601String(),
        (currentTime ?? schedule.current).toIso8601String(),
        injectionResetMinute,
        previous['Injection today'],
        current['Injection today'],
        current['Injection yesterday'],
      ]);
  bool injectionResetIsConfirmed(FlywheelSchedule schedule) =>
      injectionResetConfirmation != null &&
      injectionResetConfirmation == injectionResetSignature(schedule);
  FlywheelRate injectionRate(FlywheelSchedule schedule) =>
      calculateFlywheelInjectionRate(
        previousToday: double.tryParse(previous['Injection today'] ?? ''),
        currentToday: double.tryParse(current['Injection today'] ?? ''),
        currentYesterday: double.tryParse(current['Injection yesterday'] ?? ''),
        previousTime: previousTime ?? schedule.previous,
        currentTime: currentTime ?? schedule.current,
        resetMinute: injectionResetMinute,
        resetConfirmed: injectionResetIsConfirmed(schedule),
      );
  String get buybackField => buybackAccumSource == 'Today Total'
      ? 'Buyback today'
      : 'Buyback cumulative';
  FlywheelRate buybackRate(FlywheelSchedule schedule) {
    if (buybackSource == 'No Buyback') return const FlywheelRate(null, null);
    if (buybackSource == 'Same as Injection Gas') {
      return injectionRate(schedule);
    }
    return rate(buybackField, schedule,
        gas: true,
        today: buybackAccumSource == 'Today Total',
        yesterday: 'Buyback yesterday');
  }
}

class FlywheelShiftDraft {
  FlywheelShiftDraft(
      {this.hour = 5,
      this.minute = 0,
      this.referenceTime,
      Map<String, FlywheelWellDraft>? wells})
      : wells = wells ?? {};
  int hour;
  int minute;
  DateTime? referenceTime;
  final Map<String, FlywheelWellDraft> wells;
  FlywheelWellDraft forWell(String id) =>
      wells.putIfAbsent(id, FlywheelWellDraft.new);
  Map<String, dynamic> toJson() => {
        'hour': hour,
        'minute': minute,
        'referenceTime': referenceTime?.toIso8601String(),
        'wells': wells.map((key, value) => MapEntry(key, value.toJson()))
      };
  factory FlywheelShiftDraft.fromJson(Map<String, dynamic> json) =>
      FlywheelShiftDraft(
        hour: (json['hour'] as int? ?? 5).clamp(0, 23),
        minute: (json['minute'] as int? ?? 0).clamp(0, 59),
        referenceTime:
            DateTime.tryParse(json['referenceTime'] as String? ?? ''),
        wells: (json['wells'] as Map? ?? {}).map((key, value) => MapEntry(
            key.toString(),
            FlywheelWellDraft.fromJson(
                Map<String, dynamic>.from(value as Map)))),
      );
}

void applyFlywheelSavedChokes(
    JobSetup job, FlywheelShiftDraft draft, ProductionShift shift) {
  if (job.id.isEmpty || shift.activeJobId != job.id) return;
  final entries = job.resolvedWellEntries;
  for (final well in entries) {
    final name = well.name.trim();
    if (name.isEmpty ||
        entries.where((entry) => entry.name.trim() == name).length != 1) {
      continue;
    }
    final matches = shift.wellSelectedChokes.entries
        .where((entry) =>
            entry.key.trim() == name && entry.value.trim().isNotEmpty)
        .toList();
    if (matches.length == 1) {
      draft
          .forWell(well.id)
          .manual
          .putIfAbsent('Choke', () => matches.single.value);
    }
  }
}

class _FlywheelSaveQueue {
  Future<void> tail = Future<void>.value();
}

class FlywheelShiftStorage {
  FlywheelShiftStorage({Future<Directory> Function()? documentsDirectory})
      : _documentsDirectory =
            documentsDirectory ?? getApplicationDocumentsDirectory;

  static const _prefix = 'flywheel_shift_v1_';
  static final Expando<_FlywheelSaveQueue> _saveQueues = Expando();
  final Future<Directory> Function() _documentsDirectory;

  static String? portablePhotoPath(String path) {
    final normalized = path.replaceAll('\\', '/');
    final match =
        RegExp(r'(?:^|/)flywheel_photos/(\d+\.jpg)$').firstMatch(normalized);
    return match == null ? null : 'flywheel_photos/${match.group(1)}';
  }

  Future<File?> resolvePhoto(String path) async {
    final relative = portablePhotoPath(path);
    if (relative == null) return null;
    final documents = await _documentsDirectory();
    return File(
        '${documents.path}${Platform.pathSeparator}flywheel_photos${Platform.pathSeparator}${relative.split('/').last}');
  }

  static Set<String> _photoPaths(FlywheelShiftDraft draft) => {
        for (final well in draft.wells.values) ...well.previousPhotos,
        for (final well in draft.wells.values) ...well.currentPhotos,
      };
  Future<FlywheelShiftDraft> load(String jobId) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('$_prefix$jobId');
    if (raw == null) {
      return FlywheelShiftDraft(
          hour: prefs.getInt('${_prefix}hour') ?? 5,
          minute: prefs.getInt('${_prefix}minute') ?? 0);
    }
    try {
      final draft =
          FlywheelShiftDraft.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      for (final well in draft.wells.values) {
        for (final paths in [well.previousPhotos, well.currentPhotos]) {
          for (var index = 0; index < paths.length; index++) {
            paths[index] = portablePhotoPath(paths[index]) ?? paths[index];
          }
        }
      }
      return draft;
    } catch (_) {
      return FlywheelShiftDraft();
    }
  }

  Future<void> save(String jobId, FlywheelShiftDraft draft) async {
    final encoded = jsonEncode(draft.toJson());
    final prefs = await SharedPreferences.getInstance();
    final queue = _saveQueues[prefs] ??= _FlywheelSaveQueue();
    final operation = queue.tail.then((_) => _save(prefs, jobId, encoded));
    queue.tail =
        operation.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return operation;
  }

  Future<void> _save(
      SharedPreferences prefs, String jobId, String encoded) async {
    final key = '$_prefix$jobId';
    final oldRaw = prefs.getString(key);
    final next = FlywheelShiftDraft.fromJson(
        jsonDecode(encoded) as Map<String, dynamic>);
    Set<String> removed = {};
    if (oldRaw != null) {
      try {
        removed = _photoPaths(FlywheelShiftDraft.fromJson(
                jsonDecode(oldRaw) as Map<String, dynamic>))
            .difference(_photoPaths(next));
      } catch (_) {
        removed = {};
      }
    }
    if (!await prefs.setString(key, encoded)) {
      throw StateError('Could not save Flywheel draft');
    }
    await prefs.setInt('${_prefix}hour', next.hour);
    await prefs.setInt('${_prefix}minute', next.minute);
    if (removed.isEmpty) return;
    for (final existingKey in prefs.getKeys().where((item) =>
        item.startsWith(_prefix) &&
        item != '${_prefix}hour' &&
        item != '${_prefix}minute')) {
      final raw = prefs.getString(existingKey);
      if (raw == null) return;
      try {
        final referenced = _photoPaths(FlywheelShiftDraft.fromJson(
            jsonDecode(raw) as Map<String, dynamic>));
        final portableReferenced =
            referenced.map(portablePhotoPath).whereType<String>().toSet();
        removed.removeWhere((path) =>
            referenced.contains(path) ||
            portableReferenced.contains(portablePhotoPath(path)));
      } catch (_) {
        return;
      }
    }
    if (removed.isEmpty) return;
    try {
      final documents = await _documentsDirectory();
      final directory =
          Directory('${documents.path}${Platform.pathSeparator}flywheel_photos')
              .absolute;
      if (await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return;
      }
      final canonicalDirectory = await directory.resolveSymbolicLinks();
      for (final path in removed) {
        final resolved = await resolvePhoto(path);
        if (resolved == null) continue;
        final file = resolved.absolute;
        if (file.parent.path != directory.path ||
            !RegExp(r'^\d+\.jpg$').hasMatch(file.uri.pathSegments.last)) {
          continue;
        }
        if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        if (await file.parent.resolveSymbolicLinks() != canonicalDirectory) {
          continue;
        }
        try {
          await file.delete();
        } on FileSystemException {
          continue;
        }
      }
    } on FileSystemException {
      return;
    }
  }
}

abstract class FlywheelPhotoExtractor {
  bool get available;
  Future<Map<String, String>> extract(List<List<int>> photos);
}

class UnavailableFlywheelPhotoExtractor implements FlywheelPhotoExtractor {
  const UnavailableFlywheelPhotoExtractor();
  @override
  bool get available => false;
  @override
  Future<Map<String, String>> extract(List<List<int>> photos) =>
      Future.error(StateError('Photo processing is not configured'));
}

String buildFlywheelShiftText(
    JobSetup job, FlywheelShiftDraft draft, FlywheelSchedule schedule) {
  final lines = <String>[
    '${DateFormat('MM/dd/yyyy | h:mm a').format(schedule.report)} Flowback Update'
  ];
  String number(FlywheelRate rate) => rate.value == null
      ? ''
      : rate.value!.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
  for (final well in job.resolvedWellEntries) {
    final data = draft.forWell(well.id);
    if (!data.included) continue;
    final manual = data.manual;
    String line(String label, String? value) =>
        '$label - ${value?.trim() ?? ''}'.trimRight();
    final sand = (manual['Sand Produced'] ?? '').trim();
    lines.addAll(['', '━━━━ ${well.name} ━━━━', '']);
    for (final field in flywheelManualFields.take(10)) {
      lines.add(line(
          field,
          field == 'Sand Produced' && sand.isNotEmpty
              ? '$sand ${data.sandUnit}'
              : manual[field]));
    }
    lines.addAll([
      line('Casing (psig)', data.current['Casing pressure']),
      line('Tubing (psig)', data.current['Tubing pressure']),
      line('Static (psig)', data.current['Static pressure (flowline)']),
      line('Oil (BOPH)', number(data.rate('Oil meter', schedule))),
      line('Water (BWPH)', number(data.rate('Water meter', schedule))),
      line('Gas (MCF/hr)',
          number(data.rate('Sales gas meter', schedule, gas: true))),
      line('Gas Meter Run Temp (°F)', manual['Gas Meter Run Temp (°F)']),
      line('Gas Buyback (MCF/hr)', number(data.buybackRate(schedule))),
      line('Gas Injection (MCF/hr)', number(data.injectionRate(schedule))),
      for (final field in flywheelManualFields.skip(11))
        line(field, manual[field]),
      '',
      'METER ACCUMS',
      line('Water Meter', data.current['Water meter']),
      line('Oil Meter', data.current['Oil meter']),
      line('Sales Gas Meter', data.current['Sales gas meter']),
      line(data.injectionSource == 'Today Total' ? 'INJ Today' : 'INJ Total',
          data.reportedInjectionMeter),
      if (data.buybackSource == 'Separate Buyback Meter')
        line(
            'Buyback ${data.buybackAccumSource == 'Today Total' ? 'Today' : 'Total'}',
            data.current[data.buybackField]),
    ]);
  }
  return lines.join('\n');
}
