import '../../database/chat_database_repository.dart';
import '../../models/assistant.dart';
import '../../models/memory_entry.dart';
import '../../utils/token_estimator.dart';
import 'memory_block_builder.dart';
import 'memory_prompts.dart';

typedef MemorySnapshotState = ({
  String prefix,
  String hash,
  bool isEmpty,
  // Every visible entry line per type, without the token cap.
  Map<MemoryType, Set<String>> lines,
  // Entry lines that fit the token cap and reach the prompt.
  Map<MemoryType, Set<String>> shown,
});

/// The same effective profile and memory blocks for requests and usage caches.
Future<MemorySnapshotState> readMemorySnapshot({
  required ChatDatabaseRepository repository,
  required Assistant assistant,
  required MemoryPromptLang lang,
  required int maxItems,
}) async {
  final data = await repository.readMemorySnapshotData(
    assistantId: assistant.id,
    includeUserProfile: assistant.canUseUserProfile,
  );
  final fields = data.profile;
  final visible = data.memories;
  final totals = <MemoryType, int>{};
  for (final entry in visible) {
    totals.update(entry.type, (count) => count + 1, ifAbsent: () => 1);
  }
  final profileBlock = assistant.canUseUserProfile
      ? MemoryBlockBuilder.buildProfileBlock(fields: fields, lang: lang)
      : '';
  final prefixReserve =
      estimateTokens(profileBlock) +
      estimateTokens(MemoryPrompts.introFullFor(lang)) +
      4;
  final memoryBlock = MemoryBlockBuilder.buildMemoryBlock(
    visible: visible,
    totalByType: totals,
    lang: lang,
    maxItems: maxItems,
    fullInjectionTypes: assistant.memoryFullInjectionTypes,
    maxTokens: MemoryBlockBuilder.snapshotMaxTokens - prefixReserve,
  );
  final lines = <MemoryType, Set<String>>{};
  for (final entry in visible) {
    lines
        .putIfAbsent(entry.type, () => <String>{})
        .add(MemoryBlockBuilder.entryLine(entry));
  }
  return (
    prefix: MemoryBlockBuilder.buildFullSnapshotPrefix(
      profileBlock,
      memoryBlock,
      lang,
    ),
    hash: MemoryBlockBuilder.hashBlocks(profileBlock, memoryBlock),
    isEmpty:
        visible.isEmpty && fields.every((field) => field.value.trim().isEmpty),
    lines: lines,
    shown: MemoryBlockBuilder.memoryLinesOf(memoryBlock),
  );
}
