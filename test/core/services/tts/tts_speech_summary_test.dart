import 'dart:io';

import 'package:Kelivo/core/services/tts/tts_speech_summary.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('content hash changes with the message body', () {
    expect(
      ttsSpeechSummaryContentHash('same reply'),
      ttsSpeechSummaryContentHash('same reply'),
    );
    expect(
      ttsSpeechSummaryContentHash('same reply'),
      isNot(ttsSpeechSummaryContentHash('same reply!')),
    );
  });

  test('store reads only a matching content hash and persists', () async {
    final directory = await Directory.systemTemp.createTemp('tts_summary');
    addTearDown(() => directory.delete(recursive: true));
    final store = TtsSpeechSummaryStore(dataDirectory: () async => directory);

    expect(await store.read(messageId: 'm1', contentHash: 'h1'), isNull);

    await store.write(messageId: 'm1', contentHash: 'h1', text: 'Summary.');
    expect(await store.read(messageId: 'm1', contentHash: 'h1'), 'Summary.');
    expect(await store.read(messageId: 'm1', contentHash: 'h2'), isNull);

    final reopened = TtsSpeechSummaryStore(
      dataDirectory: () async => directory,
    );
    expect(await reopened.read(messageId: 'm1', contentHash: 'h1'), 'Summary.');
  });

  test('store evicts the oldest entries above the limit', () async {
    final directory = await Directory.systemTemp.createTemp('tts_summary');
    addTearDown(() => directory.delete(recursive: true));
    final store = TtsSpeechSummaryStore(dataDirectory: () async => directory);

    for (var i = 0; i <= TtsSpeechSummaryStore.maxEntries; i++) {
      await store.write(messageId: 'm$i', contentHash: 'h', text: 's$i');
    }

    expect(await store.read(messageId: 'm0', contentHash: 'h'), isNull);
    expect(await store.read(messageId: 'm1', contentHash: 'h'), 's1');
    expect(
      await store.read(
        messageId: 'm${TtsSpeechSummaryStore.maxEntries}',
        contentHash: 'h',
      ),
      's${TtsSpeechSummaryStore.maxEntries}',
    );
  });

  test('sanitize removes markdown and clamps long text', () {
    expect(
      TtsSpeechSummaryService.sanitize(
        '**Bold** and `code`\n\n- item\n\n[link](https://example.com)',
      ),
      'Bold and item link',
    );

    final long = List<String>.filled(200, 'word').join(' ');
    final text = TtsSpeechSummaryService.sanitize(long);
    expect(
      text.length,
      lessThanOrEqualTo(TtsSpeechSummaryService.maxSummaryChars),
    );
    expect(text.endsWith('word'), isTrue);
  });
}
