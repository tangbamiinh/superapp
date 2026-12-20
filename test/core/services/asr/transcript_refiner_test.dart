import 'dart:async';

import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/asr/transcript_refiner.dart';
import 'package:flutter_test/flutter_test.dart';

ProviderConfig _config() => ProviderConfig(
  id: 'openai',
  enabled: true,
  name: 'OpenAI',
  apiKey: 'test-key',
  baseUrl: 'https://example.test/v1',
);

TranscriptRefinementCall _reply(String text) {
  return ({
    required ProviderConfig config,
    required String modelId,
    required String prompt,
    String? conversationId,
  }) async => text;
}

void main() {
  group('TranscriptRefiner', () {
    test(
      'sends context with the transcript and returns the cleaned reply',
      () async {
        String? seenModel;
        String? seenConversation;
        var seenPrompt = '';
        final refiner = TranscriptRefiner(
          generateText:
              ({
                required ProviderConfig config,
                required String modelId,
                required String prompt,
                String? conversationId,
              }) async {
                seenModel = modelId;
                seenConversation = conversationId;
                seenPrompt = prompt;
                return 'Please check the Cartesia quota.';
              },
        );

        final result = await refiner.refine(
          transcript: 'please check the cartesia quota',
          config: _config(),
          modelId: 'test-model',
          context:
              'User: Did the Cartesia key run out?\n\n'
              'Assistant: Yes, it hit the quota.',
          conversationId: 'conv-1',
        );

        expect(result, 'Please check the Cartesia quota.');
        expect(seenModel, 'test-model');
        expect(seenConversation, 'conv-1');
        expect(seenPrompt, contains('Conversation context:'));
        expect(seenPrompt, contains('Did the Cartesia key run out?'));
        expect(seenPrompt, contains('please check the cartesia quota'));
      },
    );

    test('omits the context section when there is no context', () {
      final refiner = TranscriptRefiner(generateText: _reply('ok'));
      final prompt = refiner.buildPrompt(transcript: 'hello');
      expect(prompt, isNot(contains('Conversation context:')));
      expect(prompt, contains('Transcript:\nhello'));
    });

    test('returns the raw transcript when the model call fails', () async {
      final refiner = TranscriptRefiner(
        generateText:
            ({
              required ProviderConfig config,
              required String modelId,
              required String prompt,
              String? conversationId,
            }) async {
              throw StateError('boom');
            },
      );

      expect(
        await refiner.refine(
          transcript: ' raw text ',
          config: _config(),
          modelId: 'm',
        ),
        'raw text',
      );
    });

    test('returns the raw transcript when the model call times out', () async {
      final refiner = TranscriptRefiner(
        generateText:
            ({
              required ProviderConfig config,
              required String modelId,
              required String prompt,
              String? conversationId,
            }) {
              return Completer<String>().future;
            },
      );

      final result = await refiner.refine(
        transcript: 'hello',
        config: _config(),
        modelId: 'm',
        timeout: const Duration(milliseconds: 10),
      );
      expect(result, 'hello');
    });

    test('skips the model for an empty transcript', () async {
      var calls = 0;
      final refiner = TranscriptRefiner(
        generateText:
            ({
              required ProviderConfig config,
              required String modelId,
              required String prompt,
              String? conversationId,
            }) async {
              calls++;
              return 'x';
            },
      );

      expect(
        await refiner.refine(
          transcript: '   ',
          config: _config(),
          modelId: 'm',
        ),
        '',
      );
      expect(calls, 0);
    });

    test('keeps the raw transcript when the reply is empty or too long', () {
      expect(TranscriptRefiner.sanitizeReply('  ', 'hello'), 'hello');
      expect(
        TranscriptRefiner.sanitizeReply('hello there ' * 30, 'hello'),
        'hello',
      );
    });

    test('unwraps fenced code and wrapping quotes', () {
      expect(
        TranscriptRefiner.sanitizeReply('```text\nHello world.\n```', 'hello'),
        'Hello world.',
      );
      expect(
        TranscriptRefiner.sanitizeReply('"Hello world."', 'hello world'),
        'Hello world.',
      );
      expect(TranscriptRefiner.sanitizeReply('“Hello.”', 'hello'), 'Hello.');
    });

    test('joins a multi-line reply into one line', () {
      expect(
        TranscriptRefiner.sanitizeReply('Hello\nworld.', 'hello world'),
        'Hello world.',
      );
    });

    test('keeps only the tail of a long context', () {
      final refiner = TranscriptRefiner(generateText: _reply('ok'));
      final prompt = refiner.buildPrompt(
        transcript: 'test',
        context: '${'a' * 2000}TAIL',
      );
      expect(prompt, isNot(contains('a' * 1500)));
      expect(prompt, contains('TAIL'));
    });
  });
}
