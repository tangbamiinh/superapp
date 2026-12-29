import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../../utils/app_directories.dart';
import '../../models/chat_message.dart';
import '../../models/reasoning_request.dart';
import '../../models/usage_event.dart';
import '../../providers/settings_provider.dart';
import '../api/chat_api_service.dart';
import 'tts_text_selection.dart';

/// Stable content fingerprint for a message body. A changed body never reuses
/// an old spoken summary.
String ttsSpeechSummaryContentHash(String content) =>
    sha256.convert(utf8.encode(content)).toString();

class _TtsSummaryEntry {
  const _TtsSummaryEntry(this.contentHash, this.text);

  final String contentHash;
  final String text;
}

/// File-backed cache of spoken summaries, keyed by message id.
///
/// Summaries are derived data: a read failure just returns null, so the caller
/// falls back to the normal text selection mode.
class TtsSpeechSummaryStore {
  TtsSpeechSummaryStore({Future<Directory> Function()? dataDirectory})
    : _dataDirectory = dataDirectory ?? AppDirectories.getAppDataDirectory;

  static final TtsSpeechSummaryStore shared = TtsSpeechSummaryStore();

  static const String fileName = 'tts_speech_summaries.json';
  static const int maxEntries = 400;

  final Future<Directory> Function() _dataDirectory;

  Future<Map<String, _TtsSummaryEntry>>? _entries;
  Future<void> _writeChain = Future<void>.value();

  Future<File> _file() async {
    final directory = await _dataDirectory();
    return File(p.join(directory.path, fileName));
  }

  Future<Map<String, _TtsSummaryEntry>> _load() {
    return _entries ??= _read();
  }

  Future<Map<String, _TtsSummaryEntry>> _read() async {
    try {
      final file = await _file();
      if (!await file.exists()) return <String, _TtsSummaryEntry>{};
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return <String, _TtsSummaryEntry>{};
      final entries = <String, _TtsSummaryEntry>{};
      decoded.forEach((key, value) {
        if (key is! String || value is! Map) return;
        final hash = value['hash'];
        final text = value['text'];
        if (hash is String && text is String && text.trim().isNotEmpty) {
          entries[key] = _TtsSummaryEntry(hash, text);
        }
      });
      return entries;
    } catch (_) {
      return <String, _TtsSummaryEntry>{};
    }
  }

  Future<String?> read({
    required String messageId,
    required String contentHash,
  }) async {
    final entry = (await _load())[messageId];
    if (entry == null || entry.contentHash != contentHash) return null;
    return entry.text;
  }

  Future<void> write({
    required String messageId,
    required String contentHash,
    required String text,
  }) async {
    final entries = await _load();
    entries[messageId] = _TtsSummaryEntry(contentHash, text);
    if (entries.length > maxEntries) {
      final overflow = entries.length - maxEntries;
      for (final id in entries.keys.take(overflow).toList()) {
        entries.remove(id);
      }
    }
    await _persist();
  }

  Future<void> _persist() {
    final next = _writeChain.then((_) async {
      final entries = await _load();
      final file = await _file();
      await file.parent.create(recursive: true);
      final payload = jsonEncode({
        for (final item in entries.entries)
          item.key: {'hash': item.value.contentHash, 'text': item.value.text},
      });
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(payload, flush: true);
      await temporary.rename(file.path);
    });
    _writeChain = next.catchError((_) {});
    return next;
  }
}

/// Writes short spoken summaries of assistant replies with one extra model
/// call, so the TTS reads plain speech instead of the full Markdown reply.
class TtsSpeechSummaryService {
  TtsSpeechSummaryService({TtsSpeechSummaryStore? store})
    : store = store ?? TtsSpeechSummaryStore.shared;

  final TtsSpeechSummaryStore store;

  /// Replies shorter than this are read without a summary call.
  static const int minSourceLength = 300;
  static const int maxSourceChars = 6000;
  static const int maxSummaryChars = 600;
  static const Duration requestTimeout = Duration(seconds: 25);

  static const String defaultPrompt =
      '''You write a short spoken summary of an assistant reply for a text-to-speech listener.
Return only the summary: 1 to 3 short sentences of plain text.
Use the same language as the reply.
Keep the main facts and any action the user must take.
Do not use Markdown, code, lists, links, emoji, or quotation marks.

<reply>
{reply}
</reply>''';

  /// The cached summary for the current message body, if any.
  Future<String?> readCached(ChatMessage message) async {
    try {
      return await store.read(
        messageId: message.id,
        contentHash: ttsSpeechSummaryContentHash(message.content),
      );
    } catch (_) {
      return null;
    }
  }

  /// Generates and caches a spoken summary. Returns null when the reply is too
  /// short or the model returned no usable text.
  Future<String?> generate({
    required ChatMessage message,
    required ProviderConfig config,
    required String modelId,
    String? assistantId,
    bool persist = true,
  }) async {
    final content = message.content.trim();
    if (content.length < minSourceLength) return null;
    final source = content.length > maxSourceChars
        ? content.substring(0, maxSourceChars)
        : content;
    final raw = await ChatApiService.generateText(
      attribution: UsageAttribution(
        UsagePurpose.ttsSummary,
        conversationId: message.conversationId,
        assistantId: assistantId,
        messageId: message.id,
      ),
      conversationId: message.conversationId,
      config: config,
      modelId: modelId,
      prompt: defaultPrompt.replaceAll('{reply}', source),
      reasoning: ReasoningRequest.off,
      skipImageParsing: true,
    ).timeout(requestTimeout);
    final summary = sanitize(raw);
    if (summary.isEmpty) return null;
    if (persist) {
      try {
        await store.write(
          messageId: message.id,
          contentHash: ttsSpeechSummaryContentHash(message.content),
          text: summary,
        );
      } catch (_) {
        // The summary is still usable when the cache cannot be written.
      }
    }
    return summary;
  }

  static String sanitize(String raw) {
    var text = TtsTextSelection.stripMarkdown(raw);
    text = text.replaceAll(RegExp(r'[*_`#|<>]'), ' ');
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.length > maxSummaryChars) {
      final cut = text.substring(0, maxSummaryChars);
      final space = cut.lastIndexOf(' ');
      text = (space > maxSummaryChars ~/ 2 ? cut.substring(0, space) : cut)
          .trim()
          .replaceAll(RegExp(r'[.,;:\-]+$'), '')
          .trim();
    }
    return text;
  }
}
