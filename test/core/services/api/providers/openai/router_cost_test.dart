import 'dart:convert';

import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/providers/openai/openai_provider.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _replayId = 'aa11bb22cc33dd44ee55ff6677889900';

http.Response _sse(
  List<Map<String, dynamic>> events, {
  Map<String, String>? headers,
}) => http.Response(
  [
    for (final event in events) 'data: ${jsonEncode(event)}\n\n',
    'data: [DONE]\n\n',
  ].join(),
  200,
  headers: {'content-type': 'text/event-stream', ...?headers},
);

ProviderConfig _config() => ProviderConfig(
  id: 'router',
  enabled: true,
  name: 'router',
  apiKey: 'test',
  baseUrl: 'https://router.test/v1',
  providerType: ProviderKind.openai,
);

void main() {
  test(
    'streaming request looks up the settled router cost by replay id',
    () async {
      final seen = <String>[];
      final client = MockClient((request) async {
        seen.add('${request.method} ${request.url.path}');
        if (request.method == 'POST') {
          expect(
            request.url.toString(),
            'https://router.test/v1/chat/completions',
          );
          expect(
            request.headers['Authorization'] ??
                request.headers['authorization'],
            'Bearer test',
          );
          return _sse(
            [
              {
                'choices': [
                  {
                    'delta': {'content': 'hi'},
                    'index': 0,
                  },
                ],
              },
              {
                'choices': [
                  {
                    'delta': <String, dynamic>{},
                    'finish_reason': 'stop',
                    'index': 0,
                  },
                ],
              },
              {
                'choices': <Map<String, dynamic>>[],
                'usage': {
                  'prompt_tokens': 10,
                  'completion_tokens': 2,
                  'total_tokens': 12,
                },
              },
            ],
            headers: {'x-vsr-replay-id': _replayId},
          );
        }
        expect(request.url.path, '/v1/organization/requests/$_replayId');
        expect(
          request.headers['Authorization'] ?? request.headers['authorization'],
          'Bearer test',
        );
        return http.Response(
          jsonEncode({
            'object': 'organization.request',
            'id': _replayId,
            'amount': {'value': '0.000615', 'currency': 'usd'},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      addTearDown(client.close);

      final chunks = await sendOpenAIStream(client, _config(), 'auto', [
        {'role': 'user', 'content': 'hello'},
      ]).toList();

      final costs = chunks.whereType<RouterCost>().toList();
      expect(costs, hasLength(1));
      expect(costs.single.costMicros, 615);
      expect(costs.single.currency, 'USD');
      expect(costs.single.replayId, _replayId);
      expect(seen, [
        'POST /v1/chat/completions',
        'GET /v1/organization/requests/$_replayId',
      ]);
    },
  );

  test('non-streaming request reads the router cost header directly', () async {
    final seen = <String>[];
    final client = MockClient((request) async {
      seen.add('${request.method} ${request.url.path}');
      return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {'role': 'assistant', 'content': 'ok'},
              'finish_reason': 'stop',
              'index': 0,
            },
          ],
          'usage': {
            'prompt_tokens': 8,
            'completion_tokens': 1,
            'total_tokens': 9,
          },
        }),
        200,
        headers: {
          'content-type': 'application/json',
          'x-vsr-cost': '0.0012',
          'x-vsr-cost-currency': 'USD',
          'x-vsr-replay-id': _replayId,
        },
      );
    });
    addTearDown(client.close);

    final chunks = await sendOpenAIStream(client, _config(), 'auto', [
      {'role': 'user', 'content': 'hello'},
    ], stream: false).toList();

    final costs = chunks.whereType<RouterCost>().toList();
    expect(costs, hasLength(1));
    expect(costs.single.costMicros, 1200);
    expect(costs.single.currency, 'USD');
    expect(seen, ['POST /v1/chat/completions']);
  });

  test('missing replay record leaves the stream without router cost', () async {
    final client = MockClient((request) async {
      if (request.method == 'POST') {
        return _sse(
          [
            {
              'choices': [
                {
                  'delta': {'content': 'hi'},
                  'index': 0,
                },
              ],
            },
          ],
          headers: {'x-vsr-replay-id': _replayId},
        );
      }
      return http.Response('{"error":{"code":"not_found"}}', 404);
    });
    addTearDown(client.close);

    final chunks = await sendOpenAIStream(client, _config(), 'auto', [
      {'role': 'user', 'content': 'hello'},
    ]).toList();

    expect(chunks.whereType<RouterCost>(), isEmpty);
    expect(chunks.whereType<TextDelta>(), isNotEmpty);
  });
}
