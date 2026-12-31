/// Wakekit-compatible wake-word manifest parsing and threshold mapping.
///
/// Ported from `9zax/wakekit` (Apache-2.0) `flutter/lib/src/models.dart` and
/// `manifest.dart`; see `assets/wakeword/NOTICE`. Pure Dart (no Flutter
/// imports) so it stays unit-testable without any plugin binding.
library;

import 'dart:convert';

/// Sensitivity value the persisted `wakeThreshold` setting is centred on
/// (`VoiceSettings.defaultWakeThreshold`). At exactly this value the
/// manifest's own measured threshold is used unchanged.
const double wakeSensitivityCenter = 0.25;

/// Normalized wake label: trimmed, lowercase, leading `@` dropped, spaces and
/// dashes folded to `_`. Empty/blank input yields an empty string.
String normalizeWakeWordLabel(String raw) {
  var value = raw.trim();
  if (value.startsWith('@')) value = value.substring(1);
  return value.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '_');
}

/// Maps any persisted/UI wake phrase onto a bundle model id.
///
/// `Gerald`, `@gerald` -> `gerald`; `Hey Gerald`, `hey gerald`,
/// `hey-gerald`, `hey_gerald` -> `hey_gerald`; anything unrecognised falls
/// back to `gerald` (the documented default phrase).
String normalizeWakeModelId(String raw) {
  final label = normalizeWakeWordLabel(raw);
  if (label == 'hey_gerald' || label == 'heygerald') return 'hey_gerald';
  return 'gerald';
}

/// Held-out measurement behind a model's [WakeWordModel.threshold].
class WakeWordModelEval {
  const WakeWordModelEval({
    required this.voices,
    required this.posClips,
    required this.negClips,
    required this.recall,
    required this.falseFiresPerMin,
  });

  factory WakeWordModelEval.fromJson(Map<String, dynamic> json) {
    final voices = json['voices'];
    final posClips = json['posClips'];
    final negClips = json['negClips'];
    final recall = json['recall'];
    final falseFires = json['falseFiresPerMin'];
    if (voices is! num ||
        posClips is! num ||
        negClips is! num ||
        recall is! num ||
        falseFires is! num) {
      throw const FormatException('wake model eval fields must be numbers');
    }
    return WakeWordModelEval(
      voices: voices.toInt(),
      posClips: posClips.toInt(),
      negClips: negClips.toInt(),
      recall: recall.toDouble(),
      falseFiresPerMin: falseFires.toDouble(),
    );
  }

  final int voices;
  final int posClips;
  final int negClips;

  /// Share of held-out positive clips that fired at the shipped threshold.
  final double recall;

  /// False fires per minute over the held-out negative clips.
  final double falseFiresPerMin;
}

/// One entry of `assets/wakeword/manifest.json`.
class WakeWordModel {
  const WakeWordModel({
    required this.id,
    required this.label,
    required this.lang,
    required this.file,
    required this.threshold,
    this.note,
    this.evalResult,
  });

  factory WakeWordModel.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final label = json['label'];
    final lang = json['lang'];
    final file = json['file'];
    final threshold = json['threshold'];
    if (id is! String || id.trim().isEmpty) {
      throw const FormatException('wake model "id" must be a non-empty string');
    }
    if (label is! String || label.trim().isEmpty) {
      throw FormatException('wake model "$id" has no "label"');
    }
    if (lang is! String || lang.trim().isEmpty) {
      throw FormatException('wake model "$id" has no "lang"');
    }
    if (file is! String ||
        !file.endsWith('.onnx') ||
        file.contains('/') ||
        file.contains('\\')) {
      throw FormatException(
        'wake model "$id" must name a bare .onnx file, got "$file"',
      );
    }
    if (threshold is! num) {
      throw FormatException('wake model "$id" threshold must be a number');
    }
    final value = threshold.toDouble();
    if (!(value > 0 && value <= 1)) {
      throw FormatException('wake model "$id" threshold must be in (0, 1]');
    }
    final evalJson = json['eval'];
    final note = json['note'];
    return WakeWordModel(
      id: id,
      label: label,
      lang: lang,
      file: file,
      threshold: value,
      note: note is String ? note : null,
      evalResult: evalJson is Map
          ? WakeWordModelEval.fromJson(evalJson.cast<String, dynamic>())
          : null,
    );
  }

  /// Stable id stored as the app's chosen wake word (`gerald`, `hey_gerald`).
  final String id;

  /// Human label for pickers ("Gerald", "Hey Gerald").
  final String label;

  /// Language tag of the phrase.
  final String lang;

  /// Head filename inside `assets/wakeword/` — the only per-phrase file.
  final String file;

  /// The measured score bar this head ships at. Never hardcode one in app
  /// code: each head puts its positives and negatives in a different place.
  final double threshold;

  /// What the head was trained on and what it measured.
  final String? note;

  /// Held-out measurement behind [threshold].
  final WakeWordModelEval? evalResult;
}

/// Parses the contents of `assets/wakeword/manifest.json`.
///
/// Throws [FormatException] when the document is not a JSON list of valid
/// entries; callers surface that as a `StateError` so a broken bundle shows
/// up in the listener's `lastError` instead of crashing the app.
List<WakeWordModel> parseWakeWordManifest(String jsonText) {
  final Object? decoded;
  try {
    decoded = jsonDecode(jsonText);
  } on FormatException catch (error) {
    throw FormatException('manifest is not valid JSON: ${error.message}');
  }
  if (decoded is! List) {
    throw const FormatException('manifest must be a JSON list of models');
  }
  if (decoded.isEmpty) {
    throw const FormatException('manifest contains no models');
  }
  final models = <WakeWordModel>[];
  for (final raw in decoded) {
    if (raw is! Map) {
      throw const FormatException('every manifest entry must be an object');
    }
    models.add(WakeWordModel.fromJson(raw.cast<String, dynamic>()));
  }
  final ids = <String>{};
  for (final model in models) {
    if (!ids.add(model.id)) {
      throw FormatException('manifest has duplicate model id "${model.id}"');
    }
  }
  return models;
}

/// Resolves [id] against [models], or `null` when the bundle has no such
/// model. Matching is exact on the normalized id; no fallback entry is chosen.
WakeWordModel? findWakeWordModel(List<WakeWordModel> models, String id) {
  final wanted = id.trim().toLowerCase();
  for (final model in models) {
    if (model.id.trim().toLowerCase() == wanted) return model;
  }
  return null;
}

/// Maps the user-facing wake sensitivity onto the manifest's raw threshold.
///
/// The persisted `wakeThreshold` setting is a *sensitivity centred at 0.25*,
/// not a raw Wakekit score (trained heads measure around 0.9-0.97). At 0.25
/// the manifest threshold is used as-is; lowering it is more permissive,
/// raising it is stricter. The result is clamped to a band where the head can
/// still fire at all.
double effectiveWakeThreshold({
  required double modelThreshold,
  required double sensitivity,
}) {
  final base = sensitivity.isNaN ? wakeSensitivityCenter : sensitivity;
  final value = modelThreshold + base - wakeSensitivityCenter;
  return value.clamp(0.5, 0.995).toDouble();
}
