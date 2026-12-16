import 'dart:io';

import 'package:flutter/services.dart';

import 'flywheel_ocr_parser.dart';
import 'flywheel_on_device_ocr.dart';
import 'flywheel_shift_service.dart' show flywheelReadingFields;

abstract class FlywheelCloudExtractor {
  bool get available;
  Future<FlywheelOcrResult> extract(List<List<int>> photos);
}

class FlywheelAttestedCloudExtractor implements FlywheelCloudExtractor {
  const FlywheelAttestedCloudExtractor();
  static const _channel = MethodChannel('wellwerks/flywheel_attest');

  @override
  bool get available => Platform.isIOS;

  @override
  Future<FlywheelOcrResult> extract(List<List<int>> photos) async {
    final response = await _channel.invokeMapMethod<String, dynamic>(
        'extract', {'photos': photos.map(Uint8List.fromList).toList()});
    if (response == null || response['readings'] is! Map) {
      throw const FormatException('Invalid cloud extraction response');
    }
    final readings = <String, String>{};
    for (final entry in (response['readings'] as Map).entries) {
      if (entry.key is! String ||
          !flywheelReadingFields.contains(entry.key) ||
          entry.value is! String ||
          !RegExp(r'^-?\d+(?:\.\d+)?$').hasMatch(entry.value as String)) {
        throw const FormatException('Invalid cloud reading');
      }
      readings[entry.key as String] = entry.value as String;
    }
    return FlywheelOcrResult(
        readings,
        {
          for (final field in readings.keys)
            field: 'AI reading: operator review required'
        },
        diagnostics: 'Cloud AI candidates: $readings');
  }
}

class FlywheelPhotoProcessor {
  const FlywheelPhotoProcessor(this.cloud, this.offline);
  final FlywheelCloudExtractor cloud;
  final FlywheelOnDeviceExtractor offline;

  bool get available => cloud.available || offline.available;

  Future<FlywheelOcrResult> extract(List<List<int>> photos) async {
    if (cloud.available) {
      try {
        return await cloud.extract(photos);
      } catch (_) {
        if (!offline.available) rethrow;
        final result = await offline.extract(photos);
        return FlywheelOcrResult(result.readings, result.warnings,
            diagnostics:
                'Cloud AI unavailable; used on-device OCR.\n${result.diagnostics}');
      }
    }
    return offline.extract(photos);
  }
}
