import 'package:record/record.dart' show InputDevice;

import 'voice_conversation_controller.dart' show VoicePhase;

/// What a wake-word detection should do for a given [VoicePhase].
///
/// Mostly mirrors `capsLockVoiceAction`: `thinking` is ignored so a late
/// model/tool reply can never race into a new turn, and `idle`/`error` start
/// listening immediately — the spoken wake word already is the arming gesture,
/// so no hold-to-start gate is needed.
///
/// One deliberate divergence: `speaking` is **ignored** for the wake word even
/// though Caps Lock still barges in. Gerald's own TTS output is the wake
/// word's acoustic input, and without an acoustic echo-cancellation reference
/// channel (or a microphone array) a detection during playback cannot be told
/// apart from the user's voice: a reply containing "Gerald" would otherwise
/// cut itself off and start recording (US 20240363112, "self-trigger
/// prevention": suppress wake-word detections during device playback). Caps
/// Lock stays the user-intended, non-acoustic barge-in path.
enum WakeWordAction {
  /// Open the microphone and start a fresh listening turn.
  startListening,

  /// Cut off Gerald's TTS immediately and start recording (barge-in).
  ///
  /// No longer produced by [wakeWordAction] (self-wake exclusion); kept for
  /// the phase/action matrix and the Caps Lock policy.
  interruptAndListen,

  /// Ignore the detection (already listening, a turn is still running, or
  /// Gerald is speaking its own reply into the microphone).
  ignore,
}

/// Wake-word policy: `idle`/`error` start listening; `listening`, `thinking`
/// and `speaking` are ignored (see [WakeWordAction] for why `speaking` never
/// interrupts). A disabled wake word never acts.
WakeWordAction wakeWordAction(VoicePhase phase, {required bool enabled}) {
  if (!enabled) return WakeWordAction.ignore;
  return switch (phase) {
    VoicePhase.listening ||
    VoicePhase.thinking ||
    VoicePhase.speaking => WakeWordAction.ignore,
    VoicePhase.idle || VoicePhase.error => WakeWordAction.startListening,
  };
}

/// Whether the always-on keyword listener may hold the microphone in [phase].
///
/// The voice path owns the only capture session while it is recording,
/// thinking or playing its own reply, so the wake listener must be suspended
/// for `listening`, `thinking` and `speaking` and may only run while idle or
/// after an error. `speaking` is excluded because the speaker output is the
/// wake word's own acoustic input (self-trigger prevention): no reference
/// channel exists to subtract it. [listenerAvailable] lets the caller report
/// that the native keyword spotter could not be initialised.
bool shouldRunWakeListener(
  VoicePhase phase, {
  required bool enabled,
  bool listenerAvailable = true,
}) {
  if (!enabled || !listenerAvailable) return false;
  return switch (phase) {
    VoicePhase.idle || VoicePhase.error => true,
    VoicePhase.listening || VoicePhase.thinking || VoicePhase.speaking => false,
  };
}

/// Lowercased substrings that identify a *virtual* / loopback capture endpoint:
/// an endpoint that enumerates as an ordinary capture device but carries audio
/// that is NOT the physical microphone.
///
/// Windows exposes "Stereo Mix"/"What U Hear" loopbacks, VB-Audio "CABLE
/// Output", Voicemeeter's "Virtual Output" and OBS's "Virtual Audio" exactly
/// like a real microphone, and a call app switching the default communications
/// endpoint (or a user's own routing) can leave one of these as the default.
/// A wake word can never be detected on such a stream, so these endpoints must
/// never be tried before the real microphones.
const List<String> kVirtualCaptureEndpointMarkers = <String>[
  'stereo mix',
  'stereomix',
  'what u hear',
  'loopback',
  'cable output',
  'voicemeeter',
  'virtual audio',
  'virtual cable',
  'wave (',
  'obs virtual',
];

/// True when [label] looks like a virtual / loopback capture endpoint.
///
/// Case-insensitive substring match against [kVirtualCaptureEndpointMarkers].
/// A label that matches nothing (including an empty one, or a plain USB/array
/// microphone name) is treated as a real microphone: the classifier only ever
/// demotes endpoints it positively recognizes, so an unknown device is still
/// tried before `null` (the system default).
bool isVirtualCaptureEndpoint(String label) {
  final normalized = label.toLowerCase();
  if (normalized.isEmpty) return false;
  for (final marker in kVirtualCaptureEndpointMarkers) {
    if (normalized.contains(marker)) return true;
  }
  return false;
}

/// Builds the wake-listener retry candidate order for one round.
///
/// The returned list holds endpoint ids with a trailing `null` entry meaning
/// "use the system default endpoint". Order:
/// 1. [rememberedId] first, whenever it is a non-empty id — a device that
///    demonstrably opened before wins regardless of how its label classifies.
/// 2. Explicit real microphones (labels that are not virtual, per
///    [isVirtualCaptureEndpoint]) in enumeration order.
/// 3. Explicit virtual endpoints, and only when there is no real microphone at
///    all: a loopback endpoint is a poor capture source, but it still beats
///    nothing when it is literally the last input on the machine.
/// 4. `null` LAST. The system default is not trusted: call apps flip the
///    default capture endpoint (eConsole vs eCommunications roles) mid-call and
///    a virtual cable can become the default, so `null` keeps following the
///    default (the original rationale) but only as the last resort.
///
/// Duplicate and empty ids are dropped; the plan always ends with `null` so a
/// round never runs out of candidates (an empty enumeration yields `[null]`).
List<String?> buildWakeCandidatePlan({
  required List<InputDevice> devices,
  String? rememberedId,
}) {
  final remembered = (rememberedId ?? '').trim();
  final physical = <String>[];
  final virtual = <String>[];
  for (final device in devices) {
    final id = device.id;
    if (id.isEmpty || id == remembered) continue;
    if (physical.contains(id) || virtual.contains(id)) continue;
    if (isVirtualCaptureEndpoint(device.label)) {
      virtual.add(id);
    } else {
      physical.add(id);
    }
  }
  return <String?>[
    if (remembered.isNotEmpty) remembered,
    ...physical,
    if (physical.isEmpty) ...virtual,
    null,
  ];
}

/// Result of looking for a spoken trigger word in a live transcript.
///
/// [cleaned] is the full transcript with the trigger removed, preserving the
/// original casing of the kept text. It is empty when the user only said the
/// trigger word; the caller decides whether an empty turn should be sent.
class ProceedStrip {
  const ProceedStrip({required this.cleaned, required this.triggered});

  /// Transcript with the trailing trigger removed (original casing kept).
  final String cleaned;

  /// True when the configured proceed word was the trailing spoken word.
  final bool triggered;

  /// True when there is still real content left to send to the model.
  bool get hasText => cleaned.trim().isNotEmpty;

  @override
  String toString() => 'ProceedStrip(triggered: $triggered, cleaned: $cleaned)';

  @override
  bool operator ==(Object other) =>
      other is ProceedStrip &&
      other.triggered == triggered &&
      other.cleaned == cleaned;

  @override
  int get hashCode => Object.hash(triggered, cleaned);
}

/// Joins the committed and partial transcript parts the same way the voice
/// controller's live `transcript` getter does, so trigger detection sees
/// exactly what the UI shows.
String joinTranscriptParts(String committed, String partial) {
  final left = committed.trim();
  final right = partial.trim();
  if (left.isEmpty) return right;
  if (right.isEmpty) return left;
  return '$left $right';
}

/// Detects a standalone trailing [proceedWord] in [transcript].
///
/// Rules:
/// * Matching is normalized only (lowercase, apostrophes kept, punctuation and
///   whitespace treated as separators, runs collapsed). The returned text keeps
///   the user's original casing.
/// * Only a trailing occurrence triggers, so "proceed to the next step" is
///   content and never ends the turn; `proceeds`/`proceeded` never match.
/// * A repeated trailing word ("do it proceed proceed") is stripped completely.
/// * `proceed` alone returns `triggered: true, cleaned: ''`; the caller must not
///   send an empty transcript.
/// * A transcript without a trailing trigger is returned unchanged.
ProceedStrip stripProceedWord(String transcript, String proceedWord) {
  final trigger = _normalizeWords(proceedWord);
  if (trigger.isEmpty || transcript.isEmpty) {
    return ProceedStrip(cleaned: transcript, triggered: false);
  }
  final tokens = _scanTokens(transcript);
  var remaining = tokens.length;
  var matched = false;
  while (remaining >= trigger.length) {
    final offset = remaining - trigger.length;
    var allMatch = true;
    for (var i = 0; i < trigger.length; i++) {
      if (tokens[offset + i].normalized != trigger[i]) {
        allMatch = false;
        break;
      }
    }
    if (!allMatch) break;
    remaining = offset;
    matched = true;
  }
  if (!matched) return ProceedStrip(cleaned: transcript, triggered: false);
  final cut = tokens[remaining].start;
  return ProceedStrip(
    cleaned: _trimTrailingSeparators(transcript.substring(0, cut)),
    triggered: true,
  );
}

/// Runs [stripProceedWord] against the live committed + partial transcript.
///
/// The returned [ProceedStrip.cleaned] is the cleaned **full** transcript so
/// the caller can store it safely before sending; it is never a delta.
ProceedStrip stripProceedFromParts(
  String committed,
  String partial,
  String proceedWord,
) {
  return stripProceedWord(joinTranscriptParts(committed, partial), proceedWord);
}

/// Removes one standalone leading [wakeWord] from [transcript].
///
/// Multi-word wake phrases ("hey gerald") are supported. A standalone wake word
/// leaves an empty string; any transcript whose first tokens are not the wake
/// word is returned unchanged.
String stripWakeWordPrefix(String transcript, String wakeWord) {
  final trigger = _normalizeWords(wakeWord);
  if (trigger.isEmpty || transcript.isEmpty) return transcript;
  final tokens = _scanTokens(transcript);
  if (tokens.length < trigger.length) return transcript;
  for (var i = 0; i < trigger.length; i++) {
    if (tokens[i].normalized != trigger[i]) return transcript;
  }
  var index = tokens[trigger.length - 1].end;
  while (index < transcript.length && _isSeparator(transcript[index])) {
    index++;
  }
  return transcript.substring(index).trim();
}

/// Spoken cancel word: saying *only* this word cancels the in-flight turn
/// (listening, thinking or speaking) instead of sending it to the model.
const String kVoiceCancelWord = 'silence';

/// True when [utterance] is nothing but the cancel [word].
///
/// Matching is whole-utterance and normalized (case, punctuation and
/// whitespace insensitive), so "Silence." / "  SILENCE!  " cancel but
/// "silence the notification" is ordinary content and never matches. The
/// comparison uses the same tokenizer as the proceed/wake-word detectors.
bool isVoiceCancelUtterance(String utterance, {String word = kVoiceCancelWord}) {
  final trigger = _normalizeWords(word);
  if (trigger.isEmpty) return false;
  final tokens = _normalizeWords(utterance);
  if (tokens.length != trigger.length) return false;
  for (var i = 0; i < trigger.length; i++) {
    if (tokens[i] != trigger[i]) return false;
  }
  return true;
}

/// Characters that separate spoken words: whitespace and punctuation.
///
/// Apostrophes are deliberately absent so contractions ("don't") stay one
/// token; leading/trailing apostrophes are trimmed per token instead. Letters,
/// digits and non-Latin scripts are never separators, so accented or non-ASCII
/// speech is never split or dropped.
const String _punctuationChars =
    '.,!?;:"“”()[]{}_-/\\<>|@#\$%^&*+=~`–—…';

bool _isSeparator(String char) =>
    char.trim().isEmpty || _punctuationChars.contains(char);

class _Token {
  const _Token(this.start, this.end, this.normalized);

  /// Offset of the token in the source transcript.
  final int start;

  /// Exclusive end offset of the token in the source transcript.
  final int end;

  /// Lowercased, apostrophe-trimmed form used for matching only.
  final String normalized;
}

List<_Token> _scanTokens(String value) {
  final tokens = <_Token>[];
  final length = value.length;
  var index = 0;
  while (index < length) {
    while (index < length && _isSeparator(value[index])) {
      index++;
    }
    final start = index;
    while (index < length && !_isSeparator(value[index])) {
      index++;
    }
    if (index > start) {
      final normalized = _normalizeToken(value.substring(start, index));
      if (normalized.isNotEmpty) tokens.add(_Token(start, index, normalized));
    }
  }
  return tokens;
}

List<String> _normalizeWords(String value) => [
  for (final token in _scanTokens(value)) token.normalized,
];

String _normalizeToken(String raw) {
  final value = raw.toLowerCase().replaceAll('\u2019', "'");
  var start = 0;
  var end = value.length;
  while (start < end && value.codeUnitAt(start) == 0x27) {
    start++;
  }
  while (end > start && value.codeUnitAt(end - 1) == 0x27) {
    end--;
  }
  return value.substring(start, end);
}

String _trimTrailingSeparators(String value) {
  var end = value.length;
  while (end > 0 && _isSeparator(value[end - 1])) {
    end--;
  }
  return value.substring(0, end);
}
