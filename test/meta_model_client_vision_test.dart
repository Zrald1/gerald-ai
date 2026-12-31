import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('VoiceChatMessage content parts', () {
    test('emits contentParts as the content list when set', () {
      const message = VoiceChatMessage(
        role: 'user',
        content: 'view_images returned 1 image(s)',
        contentParts: [
          {'type': 'text', 'text': 'view_images returned 1 image(s)'},
          {
            'type': 'image_url',
            'image_url': {'url': 'data:image/png;base64,AAAA'},
          },
        ],
      );
      final json = message.toJson();
      expect(json['role'], 'user');
      final content = json['content'];
      expect(content, isA<List<Object?>>());
      final parts = content! as List;
      expect(parts, hasLength(2));
      expect((parts.first as Map)['type'], 'text');
      expect((parts.last as Map)['type'], 'image_url');
      expect(
        ((parts.last as Map)['image_url'] as Map)['url'],
        'data:image/png;base64,AAAA',
      );
      // The plain string stays available for logs/transcripts.
      expect(message.content, 'view_images returned 1 image(s)');
    });

    test('a parts-less message still emits the plain string', () {
      const message = VoiceChatMessage(role: 'user', content: 'hello');
      final json = message.toJson();
      expect(json['content'], 'hello');
      expect(message.contentParts, isNull);
    });

    test('the request body carries the parts list unchanged', () async {
      late Map<String, Object?> sentBody;
      final client = MetaModelClient(
        httpClient: MockClient((request) async {
          sentBody = jsonDecode(request.body) as Map<String, Object?>;
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'I see it.'},
                  'finish_reason': 'stop',
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      final completion = await client.completeDetailed(
        apiKey: 'test-key',
        model: 'muse-spark-1.3',
        reasoningEffort: 'minimal',
        messages: const [
          VoiceChatMessage(
            role: 'user',
            content: 'look',
            contentParts: [
              {'type': 'text', 'text': 'look'},
              {
                'type': 'image_url',
                'image_url': {'url': 'data:image/png;base64,AAAA'},
              },
            ],
          ),
        ],
      );
      expect(completion.content, 'I see it.');
      final messages = sentBody['messages']! as List;
      expect(messages, hasLength(1));
      final first = messages.first as Map;
      expect(first['role'], 'user');
      expect(first['content'], isA<List<Object?>>());
      expect((first['content']! as List), hasLength(2));
    });
  });
}
