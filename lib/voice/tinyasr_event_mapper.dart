import 'dart:convert';

import 'assemblyai_stt_client.dart';

/// One word as TinyASR reports it in its JSON event stream.
///
/// `join` is TinyASR's "no space before this word" flag (Khmer syllables,
/// Chinese characters); every other word is separated by a single space.
class TinyAsrWord {
  const TinyAsrWord({
    required this.text,
    this.start = 0,
    this.end = 0,
    this.join = false,
  });

  final String text;
  final double start;
  final double end;
  final bool join;
}

/// WHY this is needed:
/// `tinyasr_session_push` / `tinyasr_session_finish` return a JSON **array**
/// of events (`commit`, `replace`, `partial`, `eou`) whose JSON is owned by
/// the native session and dies on its next call. This pure Dart mapper turns
/// one array into the [AssemblySttEvent] sequence the controller already
/// consumes (`_handleSttEvent`):
///
/// * `endOfTurn: false` **replaces** the live partial transcript;
/// * `endOfTurn: true` **appends** to the committed transcript and clears the
///   partial.
///
/// Because the controller only accepts cumulative partials, the mapper keeps
/// the committed text of this session and reports the full live transcript
/// (`committed + open`) on every `commit`/`partial`.
///
/// Rules (merged plan §5):
/// * `commit` appends its words to the session text and replaces the partial;
///   emits one cumulative `Turn` (`endOfTurn: false`).
/// * `partial` replaces the previous partial with `open + tail`; emits one
///   cumulative `Turn` (`endOfTurn: false`).
/// * `eou` with `p > 0.5` flushes everything shown so far as one
///   `endOfTurn: true` event; `p <= 0.5` pauses are ignored (the text stays
///   live in the partial).
/// * `replace` is ignored in v1 (the controller has no transcript-replace
///   event; `tinypar` is bundled but not wired).
/// * An empty array produces no events; malformed JSON or unknown event types
///   are ignored and counted in [malformedCount] instead of throwing.
/// * [finish] flushes any still-open text as exactly one final
///   `endOfTurn: true` event.
class TinyAsrEventMapper {
  /// TinyASR end-of-turn probability above which a pause is a finished turn.
  static const double eouThreshold = 0.5;

  /// Tokens committed so far in this session that were not yet flushed by an
  /// `eou`. Kept as tokens (not one string) so a following `join` word still
  /// concatenates correctly.
  final List<_Token> _committed = <_Token>[];

  /// Live text after the committed tokens (`partial`), as tokens.
  final List<_Token> _partial = <_Token>[];

  /// Count of malformed JSON payloads / unknown events ignored so far.
  int malformedCount = 0;

  /// True once [finish] emitted (or found nothing left to emit).
  bool _finished = false;

  /// The cumulative committed text (no live partial).
  String get committedText => _joinTokens(_committed);

  /// The full live transcript (`committed + partial`), trimmed.
  String get liveText => _joinTokens([..._committed, ..._partial]).trim();

  /// The full live transcript exactly as [AssemblySttEvent.transcript] would
  /// carry it.
  String get transcript => liveText;

  /// Feeds one raw JSON array from `session_push` and returns every event the
  /// controller must see, in order. Never throws.
  List<AssemblySttEvent> mapJsonArray(String json) {
    final events = <AssemblySttEvent>[];
    final trimmed = json.trim();
    if (trimmed.isEmpty) return events;
    Object? decoded;
    try {
      decoded = _decode(trimmed);
    } catch (_) {
      malformedCount++;
      return events;
    }
    if (decoded is! List) {
      malformedCount++;
      return events;
    }
    for (final raw in decoded) {
      if (raw is! Map) {
        malformedCount++;
        continue;
      }
      _applyEvent(raw, events);
    }
    return events;
  }

  /// Flushes whatever text is still live as exactly one final
  /// `Turn(endOfTurn: true)` event.
  ///
  /// Called after `session_finish`. Idempotent: a second call emits nothing
  /// (an empty finish emits nothing). If a `session_finish` already flushed
  /// the text through an `eou p > 0.5`, [liveText] is empty and this is a
  /// no-op.
  List<AssemblySttEvent> finish() {
    if (_finished) return const [];
    _finished = true;
    final text = liveText;
    if (text.isEmpty) {
      _committed.clear();
      _partial.clear();
      return const [];
    }
    _committed.clear();
    _partial.clear();
    return [
      AssemblySttEvent(type: 'Turn', transcript: text, endOfTurn: true),
    ];
  }

  void reset() {
    _committed.clear();
    _partial.clear();
    _finished = false;
    malformedCount = 0;
  }

  void _applyEvent(Map<Object?, Object?> raw, List<AssemblySttEvent> out) {
    final type = raw['type']?.toString() ?? '';
    switch (type) {
      case 'commit':
        final words = _parseWords(raw['words']);
        if (words.isEmpty) return;
        _committed.addAll(words);
        _partial.clear();
        final text = liveText;
        if (text.isEmpty) return;
        out.add(
          AssemblySttEvent(type: 'Turn', transcript: text, endOfTurn: false),
        );
      case 'partial':
        final open = _parseWords(raw['open']);
        final tail = _parseWords(raw['tail']);
        _partial
          ..clear()
          ..addAll(open)
          ..addAll(tail);
        final text = liveText;
        if (text.isEmpty) return;
        out.add(
          AssemblySttEvent(type: 'Turn', transcript: text, endOfTurn: false),
        );
      case 'eou':
        final p = raw['p'];
        final probability = p is num ? p.toDouble() : 0.0;
        if (probability <= eouThreshold) return;
        final text = liveText;
        _committed.clear();
        _partial.clear();
        if (text.isEmpty) return;
        out.add(
          AssemblySttEvent(type: 'Turn', transcript: text, endOfTurn: true),
        );
      case 'replace':
        // v1: ignored (see class doc).
        return;
      default:
        malformedCount++;
    }
  }

  /// Decodes a TinyASR word list (`words`/`open`/`tail`); non-list → empty.
  List<_Token> _parseWords(Object? value) {
    if (value is! List) {
      if (value != null) malformedCount++;
      return const [];
    }
    final tokens = <_Token>[];
    for (final item in value) {
      if (item is String) {
        if (item.isEmpty) continue;
        tokens.add(_Token(item, join: false));
        continue;
      }
      if (item is! Map) {
        malformedCount++;
        continue;
      }
      final text = item['text']?.toString() ?? '';
      if (text.isEmpty) continue;
      tokens.add(_Token(text, join: item['join'] == true));
    }
    return tokens;
  }

  /// Joins tokens with TinyASR's `join` rule: a `join` token is concatenated
  /// with no space (and the first token never gets a leading space).
  static String _joinTokens(List<_Token> tokens) {
    final buffer = StringBuffer();
    var first = true;
    for (final token in tokens) {
      if (token.text.isEmpty) continue;
      if (!first && !token.join) buffer.write(' ');
      buffer.write(token.text);
      first = false;
    }
    return buffer.toString();
  }

  static Object? _decode(String text) => jsonDecode(text);

  /// Convenience for tests: parses a raw JSON word list into [TinyAsrWord]s.
  static List<TinyAsrWord> parseWords(Object? value) {
    if (value is! List) return const [];
    final words = <TinyAsrWord>[];
    for (final item in value) {
      if (item is! Map) continue;
      final text = item['text']?.toString() ?? '';
      if (text.isEmpty) continue;
      words.add(
        TinyAsrWord(
          text: text,
          start: (item['start'] as num?)?.toDouble() ?? 0,
          end: (item['end'] as num?)?.toDouble() ?? 0,
          join: item['join'] == true,
        ),
      );
    }
    return words;
  }

}

// Local alias so the mapper stays import-light while still using dart:convert.
class _Token {
  const _Token(this.text, {required this.join});
  final String text;
  final bool join;
}
