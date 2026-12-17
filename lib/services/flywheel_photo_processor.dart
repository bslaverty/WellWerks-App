import 'dart:io';

import 'package:flutter/services.dart';

import 'flywheel_ocr_parser.dart';
import 'flywheel_on_device_ocr.dart';
import 'flywheel_shift_service.dart'
    show flywheelReadingFields, flywheelTemperatureFields;

enum FlywheelProcessingMethod { ai, ocr }

class FlywheelProcessingException implements Exception {
  const FlywheelProcessingException(this.reason, {this.diagnostics = ''});
  final String reason;
  final String diagnostics;
}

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
    Map<String, dynamic>? response;
    try {
      response = await _channel.invokeMapMethod<String, dynamic>(
          'extract', {'photos': photos.map(Uint8List.fromList).toList()});
    } on PlatformException catch (error) {
      const reasons = {
        'unsupported': 'App Attest is not supported on this device.',
        'network': 'Network connection to Cloudflare failed.',
        'attestation': 'App Attest authentication failed.',
        'rate_limit': 'The service request limit was reached.',
        'daily_limit': 'The daily AI usage limit was reached.',
        'configuration': 'The Cloudflare service is not configured.',
        'attestation_unavailable': 'The App Attest service is unavailable.',
        'ai_incomplete': 'The AI service did not complete the extraction.',
        'service': 'Cloudflare or the AI service is unavailable.',
        'ai_service': 'The AI service could not complete the extraction.',
        'request': 'Cloudflare rejected the photo request.',
        'image': 'Photos could not be prepared, or exceed the AI limits.',
        'image_count': 'Select one photo for AI processing.',
        'image_decode': 'The photo format could not be decoded on this device.',
        'image_encode': 'The photo could not be converted for AI processing.',
        'payload_too_large':
            'The prepared photo is too large to send while retaining readable detail.',
        'payload_rejected':
            'Cloudflare rejected the photo payload as too large.',
        'invalid_response': 'The AI service returned an invalid response.',
        'upgrade_required':
            'The AI service needs an approved update before safe processing.',
      };
      final details = error.details;
      final diagnostic = details is Map
          ? _diagnostics(details)
          : 'Cloudflare: unknown; App Attest: unknown; AI service: unknown';
      throw FlywheelProcessingException(
          reasons[error.code] ?? 'AI processing is unavailable.',
          diagnostics:
              '$diagnostic; Error code: ${reasons.containsKey(error.code) ? error.code : 'unknown'}');
    } on MissingPluginException {
      throw const FlywheelProcessingException(
          'The iOS AI processing bridge is unavailable.');
    }
    if (response == null || response['readings'] is! Map) {
      throw FlywheelProcessingException(
          'The AI service returned an invalid response.',
          diagnostics: _diagnostics(response?['diagnostics']));
    }
    final readings = <String, String>{};
    for (final entry in (response['readings'] as Map).entries) {
      if (entry.key is! String ||
          !(flywheelReadingFields.contains(entry.key) ||
              flywheelTemperatureFields.contains(entry.key)) ||
          entry.value is! String ||
          !RegExp(r'^-?\d+(?:\.\d+)?$').hasMatch(entry.value as String)) {
        throw FlywheelProcessingException(
            'The AI service returned an invalid response.',
            diagnostics: _diagnostics(response['diagnostics']));
      }
      readings[entry.key as String] = entry.value as String;
    }
    final warnings = <String, String>{
      for (final field in readings.keys)
        field: 'AI reading: operator review required'
    };
    final rawWarnings = response['warnings'];
    if (rawWarnings is Map) {
      for (final entry in rawWarnings.entries) {
        if (entry.key is String &&
            (flywheelReadingFields.contains(entry.key) ||
                flywheelTemperatureFields.contains(entry.key)) &&
            entry.value == 'Uncertain or unreadable: review photo') {
          warnings[entry.key as String] =
              'Uncertain or unreadable: review photo';
        }
      }
    }
    String? safeText(dynamic value) => value is String &&
            value.length <= 120 &&
            !RegExp(r'[\x00-\x1f]').hasMatch(value)
        ? value
        : null;
    final model = safeText(response['model']);
    final rawStatus = response['fieldStatus'];
    const gasFields = [
      'Sales gas meter',
      'Injection cumulative',
      'Injection today',
      'Injection yesterday',
    ];
    const statusLabels = {
      'accepted': 'accepted',
      'missing': 'not found by AI',
      'uncertain': 'uncertain in AI response',
      'label_mismatch': 'rejected: label mismatch',
      'incomplete': 'incomplete AI evidence',
    };
    final gasStatus = <String>[];
    if (rawStatus is Map) {
      for (final field in gasFields) {
        final label = statusLabels[rawStatus[field]];
        if (label != null) gasStatus.add('$field: $label');
      }
    }
    return FlywheelOcrResult(readings, warnings,
        diagnostics: '${_diagnostics(response['diagnostics'])}'
            '${gasStatus.isEmpty ? '' : '; AI gas evidence: ${gasStatus.join(', ')}'}',
        displayType: safeText(response['displayType']),
        wellIdentifier: safeText(response['wellIdentifier']),
        aiModel: model != null && RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(model)
            ? model
            : null);
  }

  static String _diagnostics(dynamic value) {
    String status(String key) {
      final raw = value is Map ? value[key] : null;
      return const {'yes', 'no', 'unknown', 'not attempted'}.contains(raw)
          ? raw as String
          : 'unknown';
    }

    String safeNumber(String key) {
      final raw = value is Map ? value[key] : null;
      return raw is String && RegExp(r'^\d{1,9}$').hasMatch(raw)
          ? raw
          : 'unknown';
    }

    String dimensions(String key) {
      final raw = value is Map ? value[key] : null;
      return raw is String && RegExp(r'^\d{1,6}x\d{1,6}$').hasMatch(raw)
          ? raw
          : 'unknown';
    }

    final stage = value is Map ? value['stage'] : null;
    final safeStage = const {
      'image preparation',
      'key generation',
      'registration challenge',
      'device attestation',
      'attestation registration',
      'extraction challenge',
      'assertion generation',
      'extraction request',
      'complete'
    }.contains(stage)
        ? stage
        : 'unknown';
    final prepared = value is Map && value['imagePreparation'] == 'ready'
        ? 'ready'
        : 'not completed';
    return 'Stage: $safeStage; Image preparation: $prepared; '
        'Original dimensions: ${dimensions('originalDimensions')}; '
        'Processed dimensions: ${dimensions('processedDimensions')}; '
        'Image bytes: ${safeNumber('imageBytes')}; '
        'Payload bytes: ${safeNumber('payloadBytes')}; '
        'Last HTTP status: ${safeNumber('httpStatus')}; '
        'Cloudflare: ${status('cloudflare')}; '
        'App Attest: ${status('attest')}; '
        'AI service: ${status('ai')}';
  }
}

class FlywheelPhotoProcessor {
  const FlywheelPhotoProcessor(this.cloud, this.offline);
  final FlywheelCloudExtractor cloud;
  final FlywheelOnDeviceExtractor offline;

  bool available(FlywheelProcessingMethod method) =>
      method == FlywheelProcessingMethod.ai
          ? cloud.available
          : offline.available;

  Future<FlywheelOcrResult> extract(
      List<List<int>> photos, FlywheelProcessingMethod method) async {
    if (!available(method)) {
      throw FlywheelProcessingException(method == FlywheelProcessingMethod.ai
          ? 'AI processing is unavailable on this device.'
          : 'On-device OCR is unavailable on this device.');
    }
    return method == FlywheelProcessingMethod.ai
        ? cloud.extract(photos)
        : offline.extract(photos);
  }
}
