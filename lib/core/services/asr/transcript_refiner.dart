import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../models/reasoning_request.dart';
import '../../providers/settings_provider.dart';
import '../api/chat_api_service.dart';

/// Sends one refinement prompt to a chat model and returns its text.
typedef TranscriptRefinementCall =
    Future<String> Function({
      required ProviderConfig config,
      required String modelId,
      required String prompt,
      String? conversationId,
    });

/// Cleans up a speech-to-text transcript with the conversation's chat model.
///
/// Refinement is best effort: a failed or degenerate reply never blocks the
/// transcript, it just returns the original text.
class TranscriptRefiner {
  TranscriptRefiner({TranscriptRefinementCall? generateText})
    : _generateText = generateText ?? _defaultGenerateText;

  final TranscriptRefinementCall _generateText;

  /// Recent conversation text kept in the prompt; older turns add latency and
  /// rarely change how a dictated sentence should be spelled.
  static const int maxContextChars = 1500;

  static Future<String> _defaultGenerateText({
    required ProviderConfig config,
    required String modelId,
    required String prompt,
    String? conversationId,
  }) {
    return ChatApiService.generateText(
      config: config,
      modelId: modelId,
      prompt: prompt,
      conversationId: conversationId,
      reasoning: ReasoningRequest.off,
      skipImageParsing: true,
    );
  }

  String buildPrompt({required String transcript, String context = ''}) {
    final trimmedContext = _contextTail(context);
    final buffer = StringBuffer()
      ..writeln('You clean up speech-to-text transcripts for a chat app.')
      ..writeln('Rewrite the transcript as the text the speaker meant.')
      ..writeln(
        'Fix recognition errors, punctuation, capitalization, and filler sounds.',
      )
      ..writeln(
        'Use the conversation context only to spell names and terms correctly.',
      )
      ..writeln(
        'Do not answer the transcript. Do not add facts the speaker did not say.',
      )
      ..writeln('Keep the wording and language of the speaker.')
      ..writeln('Reply with only the corrected transcript on a single line.');
    if (trimmedContext.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('Conversation context:')
        ..writeln(trimmedContext);
    }
    buffer
      ..writeln()
      ..writeln('Transcript:')
      ..writeln(transcript.trim());
    return buffer.toString();
  }

  Future<String> refine({
    required String transcript,
    required ProviderConfig config,
    required String modelId,
    String context = '',
    String? conversationId,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final raw = transcript.trim();
    if (raw.isEmpty) return '';
    try {
      final reply = await _generateText(
        config: config,
        modelId: modelId,
        prompt: buildPrompt(transcript: raw, context: context),
        conversationId: conversationId,
      ).timeout(timeout);
      return sanitizeReply(reply, raw);
    } catch (_) {
      return raw;
    }
  }

  static String _contextTail(String context) {
    final trimmed = context.trim();
    if (trimmed.length <= maxContextChars) return trimmed;
    return trimmed.substring(trimmed.length - maxContextChars).trim();
  }

  /// Drops code fences, wrapping quotes, and answers that ignore the rewrite
  /// task instead of replacing the transcript with them.
  @visibleForTesting
  static String sanitizeReply(String reply, String fallback) {
    var text = reply.trim();
    if (text.isEmpty) return fallback;
    final fenced = RegExp(r'^```[^\n]*\n?([\s\S]*?)\n?```$');
    final fencedMatch = fenced.firstMatch(text);
    if (fencedMatch != null) {
      text = (fencedMatch.group(1) ?? '').trim();
    }
    text = text.replaceAll(RegExp(r'[ \t]*\r?\n[ \t]*'), ' ').trim();
    if (text.length >= 2) {
      const pairs = <String, String>{
        '"': '"',
        "'": "'",
        '`': '`',
        '\u201c': '\u201d',
        '\u00ab': '\u00bb',
      };
      final first = text.substring(0, 1);
      final close = pairs[first];
      if (close != null && text.endsWith(close)) {
        final unwrapped = text.substring(1, text.length - 1).trim();
        if (unwrapped.isNotEmpty &&
            !fallback.startsWith(first) &&
            !fallback.endsWith(close)) {
          text = unwrapped;
        }
      }
    }
    if (text.isEmpty) return fallback;
    if (text.length > fallback.length * 2 + 80) return fallback;
    return text;
  }
}
