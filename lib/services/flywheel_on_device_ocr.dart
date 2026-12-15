import 'dart:io';

import 'package:flutter/services.dart';

import 'flywheel_ocr_parser.dart';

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
    final result = await _channel.invokeListMethod<dynamic>('recognize', photo);
    if (result == null) throw StateError('No OCR result returned');
    return result.map((item) {
      final line = Map<String, dynamic>.from(item as Map);
      return FlywheelOcrLine(
        text: line['text'] as String,
        left: (line['left'] as num).toDouble(),
        top: (line['top'] as num).toDouble(),
        width: (line['width'] as num).toDouble(),
        height: (line['height'] as num).toDouble(),
        confidence: (line['confidence'] as num).toDouble(),
      );
    }).toList();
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
    final lines = <List<FlywheelOcrLine>>[];
    for (final photo in photos) {
      lines.add(await recognizer.recognize(Uint8List.fromList(photo)));
    }
    return parseFlywheelOcr(lines);
  }
}
