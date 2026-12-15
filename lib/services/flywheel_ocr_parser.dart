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
  final number = RegExp(r'^-?\d+(?:\.\d+)?$');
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
        final today =
            RegExp(r'\bTODAY\b', caseSensitive: false).hasMatch(row.text);
        final yesterday =
            RegExp(r'\bYESTERDAY\b', caseSensitive: false).hasMatch(row.text);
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
            return number.hasMatch(line.text.trim()) &&
                vertical <=
                    (row.height > line.height ? row.height : line.height) *
                        0.6 &&
                center >= heading.left &&
                center <= heading.left + heading.width &&
                line.left >= row.left + row.width - 0.01;
          }).toList();
          if (heading.confidence < 0.8 ||
              row.confidence < 0.8 ||
              values.length != 1 ||
              values.single.confidence < 0.8) {
            warnings[field] =
                'Unreadable, low-confidence, or ambiguous photo reading';
          } else {
            candidates
                .putIfAbsent(field, () => [])
                .add(values.single.text.trim());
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
        final today = RegExp(r'\bTODAY\b', caseSensitive: false).hasMatch(text);
        final yesterday =
            RegExp(r'\bYESTERDAY\b', caseSensitive: false).hasMatch(text);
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
        ...nearby.map((line) => line.text.trim())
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
  return FlywheelOcrResult(readings, warnings);
}
