import 'dart:io';

import 'package:flutter/services.dart';

import 'flywheel_ocr_parser.dart';

class FlywheelRecognitionPasses {
  const FlywheelRecognitionPasses(this.passes, this.errors,
      {this.normalizedDisplays = const []});
  final List<List<FlywheelOcrLine>> passes;
  final List<String> errors;
  final List<bool> normalizedDisplays;
}

abstract class FlywheelTextRecognizer {
  bool get available;
  Future<List<FlywheelOcrLine>> recognize(Uint8List photo);
}

class AppleVisionTextRecognizer implements FlywheelTextRecognizer {
  const AppleVisionTextRecognizer();
  static const _channel = MethodChannel('wellwerks/flywheel_vision');

  @override
  bool get available => Platform.isIOS;

  @override
  Future<List<FlywheelOcrLine>> recognize(Uint8List photo) async {
    final passes = await recognizePasses(photo);
    return passes.passes.first;
  }

  Future<FlywheelRecognitionPasses> recognizePasses(Uint8List photo) async {
    final result = await _channel.invokeMethod<dynamic>('recognize', photo);
    if (result == null) throw StateError('No OCR result returned');
    final rawPasses =
        result is List ? [result] : (result as Map)['passes'] as List;
    if (rawPasses.isEmpty) throw StateError('No OCR passes returned');
    final passes = rawPasses
        .map((pass) =>
            ((pass is Map ? pass['lines'] : pass) as List).map((item) {
              final line = Map<String, dynamic>.from(item as Map);
              return FlywheelOcrLine(
                text: line['text'] as String,
                left: (line['left'] as num).toDouble(),
                top: (line['top'] as num).toDouble(),
                width: (line['width'] as num).toDouble(),
                height: (line['height'] as num).toDouble(),
                confidence: (line['confidence'] as num).toDouble(),
              );
            }).toList())
        .toList();
    final errors = result is Map && result['errors'] is List
        ? (result['errors'] as List).map((value) => value.toString()).toList()
        : <String>[];
    final normalizedDisplays = rawPasses
        .map((pass) => pass is Map && pass['normalizedDisplay'] == true)
        .toList();
    return FlywheelRecognitionPasses(passes, errors,
        normalizedDisplays: normalizedDisplays);
  }
}

class FlywheelOnDeviceExtractor {
  const FlywheelOnDeviceExtractor(this.recognizer);
  final FlywheelTextRecognizer recognizer;
  bool get available => recognizer.available;

  Future<FlywheelOcrResult> extract(List<List<int>> photos) async {
    if (!available) {
      throw StateError('On-device photo recognition is unavailable');
    }
    final candidates = <String, Set<String>>{};
    final warnings = <String, String>{};
    final ambiguous = <String>{};
    final details = <String>[];
    var photoIndex = 0;
    for (final photo in photos) {
      photoIndex++;
      final bytes = Uint8List.fromList(photo);
      final result = recognizer is AppleVisionTextRecognizer
          ? await (recognizer as AppleVisionTextRecognizer)
              .recognizePasses(bytes)
          : FlywheelRecognitionPasses([await recognizer.recognize(bytes)], []);
      for (final error in result.errors) {
        details.add('Photo $photoIndex: $error');
      }
      var passIndex = 0;
      for (final pass in result.passes) {
        passIndex++;
        details.add('Photo $photoIndex, pass $passIndex:');
        for (final line in pass) {
          details.add(
              '${line.text} (confidence ${line.confidence.toStringAsFixed(2)}, box ${line.left.toStringAsFixed(3)},${line.top.toStringAsFixed(3)},${line.width.toStringAsFixed(3)},${line.height.toStringAsFixed(3)})');
        }
        final parsed = parseFlywheelOcr([pass],
            normalizedDisplay: passIndex <= result.normalizedDisplays.length &&
                result.normalizedDisplays[passIndex - 1]);
        details.add(parsed.diagnostics);
        warnings.addAll(parsed.warnings);
        ambiguous.addAll(parsed.warnings.entries
            .where((entry) =>
                entry.value.toLowerCase().contains('ambiguous') ||
                entry.value.toLowerCase().contains('conflict'))
            .map((entry) => entry.key));
        for (final entry in parsed.readings.entries) {
          candidates.putIfAbsent(entry.key, () => <String>{}).add(entry.value);
        }
      }
    }
    final readings = <String, String>{};
    for (final entry in candidates.entries) {
      final numericValues = entry.value.map(double.tryParse).toSet();
      if (numericValues.length == 1 &&
          !numericValues.contains(null) &&
          !ambiguous.contains(entry.key)) {
        readings[entry.key] = entry.value.first;
        warnings.remove(entry.key);
      } else {
        warnings[entry.key] = 'Conflicting photo readings';
      }
    }
    details.add('Mapped: $readings');
    details.add('Rejected candidates: $warnings');
    return FlywheelOcrResult(readings, warnings,
        diagnostics: details.join('\n'));
  }
}
