import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/tinyasr_event_mapper.dart';

void main() {
  group('TinyAsrEventMapper', () {
    test('commit appends and emits one cumulative non-final Turn', () {
      final mapper = TinyAsrEventMapper();
      final events = mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'commit',
            'words': [
              {'text': 'Hello', 'start': 0.0, 'end': 0.4},
              {'text': 'Gerald', 'start': 0.4, 'end': 0.8},
            ],
          },
        ]),
      );
      expect(events, hasLength(1));
      expect(events.single.type, 'Turn');
      expect(events.single.transcript, 'Hello Gerald');
      expect(events.single.endOfTurn, isFalse);

      final next = mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'commit',
            'words': [
              {'text': 'how', 'start': 0.9, 'end': 1.0},
              {'text': 'are', 'start': 1.0, 'end': 1.1},
              {'text': 'you', 'start': 1.1, 'end': 1.2},
            ],
          },
        ]),
      );
      expect(next.single.transcript, 'Hello Gerald how are you');
      expect(mapper.committedText, 'Hello Gerald how are you');
    });

    test('partial replaces the previous partial and is cumulative', () {
      final mapper = TinyAsrEventMapper();
      mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'commit',
            'words': [
              {'text': 'Hello', 'start': 0.0, 'end': 0.4},
            ],
          },
        ]),
      );
      final first = mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'partial',
            'open': [
              {'text': 'Ger', 'start': 0.4, 'end': 0.6},
            ],
            'tail': [
              {'text': 'ald', 'start': 0.6, 'end': 0.8},
            ],
          },
        ]),
      );
      expect(first.single.transcript, 'Hello Ger ald');
      expect(first.single.endOfTurn, isFalse);

      final second = mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'partial',
            'open': [
              {'text': 'Gerald', 'start': 0.4, 'end': 0.8},
            ],
            'tail': <Object>[],
          },
        ]),
      );
      // The new partial replaced the previous one instead of appending.
      expect(second.single.transcript, 'Hello Gerald');
      expect(mapper.liveText, 'Hello Gerald');
    });

    test('partial with empty open and tail clears the live partial', () {
      final mapper = TinyAsrEventMapper();
      mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'partial',
            'open': [
              {'text': 'Hello', 'start': 0.0, 'end': 0.4},
            ],
            'tail': <Object>[],
          },
        ]),
      );
      final events = mapper.mapJsonArray(
        jsonEncode([
          {'type': 'partial', 'open': <Object>[], 'tail': <Object>[]},
        ]),
      );
      expect(events, isEmpty);
      expect(mapper.liveText, isEmpty);
    });

    test('join words are concatenated without a space', () {
      final mapper = TinyAsrEventMapper();
      final events = mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'commit',
            'words': [
              {'text': '你', 'start': 0.0, 'end': 0.1},
              {'text': '好', 'start': 0.1, 'end': 0.2, 'join': true},
              {'text': '世界', 'start': 0.2, 'end': 0.3},
            ],
          },
        ]),
      );
      expect(events.single.transcript, '你好 世界');
      expect(mapper.committedText, '你好 世界');
    });

    test('eou above the threshold flushes as a final Turn and clears', () {
      final mapper = TinyAsrEventMapper();
      mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'commit',
            'words': [
              {'text': 'Hello', 'start': 0.0, 'end': 0.4},
            ],
          },
          {
            'type': 'partial',
            'open': [
              {'text': 'world', 'start': 0.4, 'end': 0.8},
            ],
            'tail': <Object>[],
          },
          {'type': 'eou', 'at': 1.2, 'p': 0.9},
        ]),
      );
      // The eou above appeared in the same array as the partial, so it must be
      // in that array's output — re-run with the eou in a separate call to
      // observe the emitted final Turn.
      final events = mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'commit',
            'words': [
              {'text': 'Again', 'start': 1.3, 'end': 1.6},
            ],
          },
          {'type': 'eou', 'at': 1.7, 'p': 0.91},
        ]),
      );
      final finalTurns = events.where((e) => e.endOfTurn).toList();
      expect(finalTurns, hasLength(1));
      expect(finalTurns.single.transcript, 'Again');
      expect(finalTurns.single.type, 'Turn');
      // Everything was flushed: nothing is live any more.
      expect(mapper.liveText, isEmpty);
    });

    test('eou at or below 0.5 is ignored and keeps the text live', () {
      final mapper = TinyAsrEventMapper();
      mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'partial',
            'open': [
              {'text': 'still', 'start': 0.0, 'end': 0.4},
              {'text': 'talking', 'start': 0.4, 'end': 0.8},
            ],
            'tail': <Object>[],
          },
        ]),
      );
      final paused = mapper.mapJsonArray(
        jsonEncode([
          {'type': 'eou', 'at': 0.9, 'p': 0.5},
          {'type': 'eou', 'at': 1.0, 'p': 0.1},
        ]),
      );
      expect(paused, isEmpty);
      expect(mapper.liveText, 'still talking');
    });

    test('multiple events in one array are applied in order', () {
      final mapper = TinyAsrEventMapper();
      final events = mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'partial',
            'open': [
              {'text': 'one', 'start': 0.0, 'end': 0.2},
            ],
            'tail': <Object>[],
          },
          {
            'type': 'commit',
            'words': [
              {'text': 'one', 'start': 0.0, 'end': 0.2},
            ],
          },
          {
            'type': 'partial',
            'open': [
              {'text': 'two', 'start': 0.2, 'end': 0.4},
            ],
            'tail': <Object>[],
          },
          {'type': 'eou', 'at': 0.5, 'p': 0.95},
        ]),
      );
      expect(events, hasLength(4));
      expect(events[0].transcript, 'one');
      expect(events[0].endOfTurn, isFalse);
      expect(events[1].transcript, 'one');
      expect(events[1].endOfTurn, isFalse);
      expect(events[2].transcript, 'one two');
      expect(events[2].endOfTurn, isFalse);
      expect(events[3].transcript, 'one two');
      expect(events[3].endOfTurn, isTrue);
    });

    test('empty array yields no events and does not clear live text', () {
      final mapper = TinyAsrEventMapper();
      mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'partial',
            'open': [
              {'text': 'keep', 'start': 0.0, 'end': 0.2},
            ],
            'tail': <Object>[],
          },
        ]),
      );
      expect(mapper.mapJsonArray('[]'), isEmpty);
      expect(mapper.mapJsonArray(''), isEmpty);
      expect(mapper.liveText, 'keep');
    });

    test('malformed JSON and unknown events are ignored, never thrown', () {
      final mapper = TinyAsrEventMapper();
      expect(mapper.mapJsonArray('not json'), isEmpty);
      expect(mapper.mapJsonArray('{"type":"commit"}'), isEmpty); // not an array
      expect(mapper.mapJsonArray('["bad"]'), isEmpty);
      expect(
        mapper.mapJsonArray(
          jsonEncode([
            {'type': 'mystery', 'words': <Object>[]},
            {
              'type': 'commit',
              'words': [
                {'text': 'ok', 'start': 0.0, 'end': 0.1},
              ],
            },
          ]),
        ),
        hasLength(1),
      );
      expect(mapper.malformedCount, greaterThanOrEqualTo(2));
      expect(mapper.liveText, 'ok');
    });

    test('replace events are ignored in v1', () {
      final mapper = TinyAsrEventMapper();
      final events = mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'replace',
            'words': [
              {'text': 'replaced', 'start': 0.0, 'end': 0.2},
            ],
          },
        ]),
      );
      expect(events, isEmpty);
      expect(mapper.liveText, isEmpty);
    });

    test('finish flushes open text as exactly one final Turn and is idempotent',
        () {
      final mapper = TinyAsrEventMapper();
      mapper.mapJsonArray(
        jsonEncode([
          {
            'type': 'partial',
            'open': [
              {'text': 'unfinished', 'start': 0.0, 'end': 0.3},
              {'text': 'words', 'start': 0.3, 'end': 0.6},
            ],
            'tail': <Object>[],
          },
        ]),
      );
      final flushed = mapper.finish();
      expect(flushed, hasLength(1));
      expect(flushed.single.type, 'Turn');
      expect(flushed.single.transcript, 'unfinished words');
      expect(flushed.single.endOfTurn, isTrue);
      expect(mapper.finish(), isEmpty);
      expect(mapper.liveText, isEmpty);
    });

    test('finish with nothing open emits no event', () {
      final mapper = TinyAsrEventMapper();
      expect(mapper.finish(), isEmpty);
      final mapper2 = TinyAsrEventMapper();
      mapper2.mapJsonArray(
        jsonEncode([
          {
            'type': 'commit',
            'words': [
              {'text': 'Done', 'start': 0.0, 'end': 0.2},
            ],
          },
          {'type': 'eou', 'at': 0.3, 'p': 0.9},
        ]),
      );
      expect(mapper2.finish(), isEmpty);
    });
  });
}
