class FlywheelOcrLine {
  const FlywheelOcrLine({
    required this.text,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    required this.confidence,
  });

  final String text;
  final double left;
  final double top;
  final double width;
  final double height;
  final double confidence;
}

class FlywheelOcrResult {
  const FlywheelOcrResult(this.readings, this.warnings,
      {this.diagnostics = ''});
  final Map<String, String> readings;
  final Map<String, String> warnings;
  final String diagnostics;
}

FlywheelOcrResult parseFlywheelOcr(List<List<FlywheelOcrLine>> photos) {
  final candidates = <String, List<String>>{};
  final warnings = <String, String>{};
  final diagnostics = <String>[];
  final number = RegExp(r'^(-?\d+(?:\.\d+)?)\s*(?:PSI(?:G)?|BBL|MCF)?$',
      caseSensitive: false);
  final todayLabel = RegExp(r'\bT(?:O)?DAY\b', caseSensitive: false);
  final yesterdayLabel =
      RegExp(r'\b(?:YESTERDAY|Y\s*[- ]?\s*DAY)\b', caseSensitive: false);
  final suffix = RegExp(
      r'(?:[:=]\s*|\s+)(-?\d+(?:\.\d+)?)\s*(?:PSI(?:G)?|BBL|MCF)?\s*$',
      caseSensitive: false);
  final rate = RegExp(
      r'\b(?:FLOW\s*RATE|RATE|PER\s*HOUR)\b|/\s*(?:HR|HOUR|MIN)',
      caseSensitive: false);
  final nonPressure = RegExp(
      r'\b(?:TEMP(?:ERATURE)?|VALVE|POSITION|SET\s*POINT|CHOKE|LEVEL)\b',
      caseSensitive: false);
  final meterNames = <String, RegExp>{
    'oil': RegExp(r'\bOIL\b', caseSensitive: false),
    'water': RegExp(r'\bWATER\b', caseSensitive: false),
    'sales':
        RegExp(r'\b(?:SALES\s*GAS|PRODUCTION\s*METER)\b', caseSensitive: false),
    'injection':
        RegExp(r'\b(?:INJECTION|INJ|GAS\s*LIFT)\b', caseSensitive: false),
    'buyback': RegExp(r'\bBUY\s*BACK\b', caseSensitive: false),
  };
  final pressures = <String, RegExp>{
    'Tubing pressure':
        RegExp(r'\b(?:PIT[\s-]*4101|TUBING)\b', caseSensitive: false),
    'Casing pressure':
        RegExp(r'\b(?:PIT[\s-]*4102|CASING)\b', caseSensitive: false),
    'Static pressure (flowline)':
        RegExp(r'\b(?:PIT[\s-]*4103|FLOW\s*LINE)\b', caseSensitive: false),
  };
  for (final lines in photos) {
    final beijerRows = <String, FlywheelOcrLine>{};
    final rowGroups = <String, List<FlywheelOcrLine>>{
      'rate': [],
      'today': [],
      'yesterday': [],
      'total': []
    };
    for (final line in lines) {
      final text = line.text;
      final String? row = rate.hasMatch(text)
          ? 'rate'
          : todayLabel.hasMatch(text) &&
                  RegExp(r'\bTOTAL\b', caseSensitive: false).hasMatch(text)
              ? 'today'
              : yesterdayLabel.hasMatch(text) &&
                      RegExp(r'\bTOTAL\b', caseSensitive: false).hasMatch(text)
                  ? 'yesterday'
                  : RegExp(r'\bTOTAL\b', caseSensitive: false).hasMatch(text)
                      ? 'total'
                      : null;
      if (row != null) rowGroups[row]!.add(line);
    }
    for (final entry in rowGroups.entries) {
      if (entry.value.length == 1 && entry.value.single.confidence >= .8) {
        beijerRows[entry.key] = entry.value.single;
      }
    }
    final meterAnchors = <String, FlywheelOcrLine>{};
    for (final entry in meterNames.entries) {
      final matches = lines
          .where((line) =>
              entry.value.hasMatch(line.text) &&
              line.confidence >= .8 &&
              !RegExp(r'\bTOTAL\b', caseSensitive: false).hasMatch(line.text))
          .toList();
      if (matches.length == 1) meterAnchors[entry.key] = matches.single;
    }
    final orderedMeters = ['sales', 'injection', 'oil', 'water'];
    final knownColumns = orderedMeters.where(meterAnchors.containsKey).toList();
    final validOrder = List.generate(
            knownColumns.length - (knownColumns.isEmpty ? 0 : 1),
            (index) =>
                meterAnchors[knownColumns[index]]!.left <
                meterAnchors[knownColumns[index + 1]]!.left)
        .every((valid) => valid);
    final rowOrder = ['rate', 'today', 'yesterday', 'total'];
    final knownRows = rowOrder.where(beijerRows.containsKey).toList();
    final validRows = List.generate(
        knownRows.length - (knownRows.isEmpty ? 0 : 1),
        (index) =>
            beijerRows[knownRows[index]]!.top <
            beijerRows[knownRows[index + 1]]!.top).every((valid) => valid);
    final established = knownColumns.length >= 2 &&
        knownRows.length >= 3 &&
        validOrder &&
        validRows;
    if (established) {
      diagnostics.add(
          'Beijer meter regions: ${knownColumns.map((name) => '$name x=${meterAnchors[name]!.left.toStringAsFixed(3)}').join(', ')}');
      diagnostics.add(
          'Rejected unlabeled pressure positions: pressure rows are not independently anchored');
    } else {
      diagnostics.add(
          'Beijer positional fallback rejected: insufficient ordered meter and row anchors');
    }
    final headers = <String, List<FlywheelOcrLine>>{};
    for (final meter in meterNames.entries) {
      headers[meter.key] = lines
          .where((line) =>
              meter.value.hasMatch(line.text) &&
              !RegExp(r'\bTOTAL\b', caseSensitive: false).hasMatch(line.text))
          .toList();
    }
    final activeHeaders =
        headers.entries.where((entry) => entry.value.length == 1).toList();
    if (activeHeaders.length > 1) {
      for (final row in lines) {
        if (rate.hasMatch(row.text) ||
            !RegExp(r'\bTOTAL\b', caseSensitive: false).hasMatch(row.text)) {
          continue;
        }
        final today = todayLabel.hasMatch(row.text);
        final yesterday = yesterdayLabel.hasMatch(row.text);
        if (today && yesterday) continue;
        for (final header in activeHeaders) {
          final meter = header.key;
          final heading = header.value.single;
          if (heading.top >= row.top) continue;
          final String? field;
          if (meter == 'injection' || meter == 'buyback') {
            field =
                '${meter == 'injection' ? 'Injection' : 'Buyback'} ${today ? 'today' : yesterday ? 'yesterday' : 'cumulative'}';
          } else {
            field = today || yesterday
                ? null
                : {
                    'oil': 'Oil meter',
                    'water': 'Water meter',
                    'sales': 'Sales gas meter'
                  }[meter];
          }
          if (field == null) continue;
          final values = lines.where((line) {
            final center = line.left + line.width / 2;
            final vertical =
                ((line.top + line.height / 2) - (row.top + row.height / 2))
                    .abs();
            final distances = activeHeaders
                .map((item) => (center -
                        (item.value.single.left + item.value.single.width / 2))
                    .abs())
                .toList();
            final ownDistance =
                (center - (heading.left + heading.width / 2)).abs();
            final nearest = distances
                        .where(
                            (distance) => (distance - ownDistance).abs() < .005)
                        .length ==
                    1 &&
                distances.every((distance) => distance >= ownDistance - .001);
            final nearestOther = distances
                .where((distance) => (distance - ownDistance).abs() >= .005)
                .toList()
              ..sort();
            return number.hasMatch(line.text.trim()) &&
                vertical <=
                    (row.height > line.height ? row.height : line.height) *
                        0.6 &&
                nearest &&
                nearestOther.isNotEmpty &&
                ownDistance < nearestOther.first * .75 &&
                center >= heading.left - .02 &&
                center <= heading.left + heading.width + .02 &&
                line.left >= row.left + row.width - 0.01;
          }).toList();
          if (values.isEmpty) {
            warnings.putIfAbsent(field, () => 'Unreadable photo reading');
          } else if (values.length != 1) {
            warnings[field] = 'Ambiguous photo readings';
          } else if (heading.confidence < 0.8 ||
              row.confidence < 0.8 ||
              values.single.confidence < 0.8) {
            warnings[field] = 'Low-confidence photo reading';
          } else {
            diagnostics.add(
                'Candidate $field=${values.single.text.trim()} in ${header.key} region at ${values.single.left.toStringAsFixed(3)},${values.single.top.toStringAsFixed(3)}');
            candidates
                .putIfAbsent(field, () => [])
                .add(number.firstMatch(values.single.text.trim())!.group(1)!);
          }
        }
      }
    }
    final photoMeters = meterNames.entries
        .where((entry) => lines.any((line) => entry.value.hasMatch(line.text)))
        .map((entry) => entry.key)
        .toSet();
    for (final label in lines) {
      final text = label.text;
      final pressureMatches = pressures.entries
          .where((entry) => entry.value.hasMatch(text))
          .toList();
      String? field;
      if (pressureMatches.length == 1 &&
          !rate.hasMatch(text) &&
          !nonPressure.hasMatch(text)) {
        field = pressureMatches.single.key;
      } else if (pressureMatches.isEmpty &&
          !rate.hasMatch(text) &&
          RegExp(r'\bTOTAL\b', caseSensitive: false).hasMatch(text)) {
        final localMeters = meterNames.entries
            .where((entry) => entry.value.hasMatch(text))
            .map((entry) => entry.key)
            .toSet();
        final meters = localMeters.isNotEmpty ? localMeters : photoMeters;
        final today = todayLabel.hasMatch(text);
        final yesterday = yesterdayLabel.hasMatch(text);
        if (meters.length == 1 && !(today && yesterday)) {
          final meter = meters.single;
          if (meter == 'injection' || meter == 'buyback') {
            final prefix = meter == 'injection' ? 'Injection' : 'Buyback';
            field =
                '$prefix ${today ? 'today' : yesterday ? 'yesterday' : 'cumulative'}';
          } else if (!today && !yesterday) {
            field = {
              'oil': 'Oil meter',
              'water': 'Water meter',
              'sales': 'Sales gas meter'
            }[meter];
          }
          if (field != null &&
              localMeters.isEmpty &&
              lines
                  .where((line) => meterNames[meter]!.hasMatch(line.text))
                  .any((line) => line.confidence < 0.8)) {
            warnings[field] = 'Low-confidence meter identification';
            continue;
          }
        }
      }
      if (field == null) continue;
      final match = suffix.firstMatch(text);
      final inline = match?.group(1);
      final before = match == null ? text : text.substring(0, match.start);
      final inlineValid = inline != null &&
          !RegExp(r'\bPIT\s*[-:]?\s*$', caseSensitive: false).hasMatch(before);
      final nearby = lines
          .where((line) =>
              !identical(line, label) &&
              number.hasMatch(line.text.trim()) &&
              line.left >= label.left + label.width - 0.01 &&
              ((line.top + line.height / 2) - (label.top + label.height / 2))
                      .abs() <=
                  (label.height > line.height ? label.height : line.height) *
                      0.6)
          .toList();
      final values = <String>[
        if (inlineValid) inline,
        ...nearby.map((line) => number.firstMatch(line.text.trim())!.group(1)!)
      ];
      if (values.length > 1) {
        warnings[field] = 'Ambiguous photo readings';
      } else if (label.confidence < 0.8 ||
          values.isEmpty ||
          nearby.any((line) => line.confidence < 0.8)) {
        warnings[field] = 'Unreadable or low-confidence photo reading';
      } else {
        candidates.putIfAbsent(field, () => []).add(values.single);
      }
    }
  }
  final readings = <String, String>{};
  for (final entry in candidates.entries) {
    if (entry.value.toSet().length == 1 && !warnings.containsKey(entry.key)) {
      readings[entry.key] = entry.value.first;
    } else {
      warnings[entry.key] = 'Conflicting or ambiguous photo readings';
    }
  }
  diagnostics.add('Selected: $readings');
  diagnostics.add('Rejected: $warnings');
  return FlywheelOcrResult(readings, warnings,
      diagnostics: diagnostics.join('\n'));
}
