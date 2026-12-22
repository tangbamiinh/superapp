import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/database/extension_entity_store.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/models/subagent_conversation.dart';
import 'package:Kelivo/core/models/subagent_run.dart';
import 'package:Kelivo/core/models/token_usage.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/mcp_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/api/tool_call_cancellation.dart';
import 'package:Kelivo/core/services/chat/chat_context_reader.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/mcp/mcp_tool_service.dart';
import 'package:Kelivo/core/services/subagent/subagent_activity.dart';
import 'package:Kelivo/core/services/subagent/subagent_runner.dart';
import 'package:Kelivo/core/services/tools/tool_provider_source.dart';

import '../../../support/business_test_harness.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';

  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

class _ChatHarness {
  _ChatHarness({
    required this.database,
    required this.repository,
    required this.store,
    required this.chat,
  });

  final AppDatabase database;
  final ChatDatabaseRepository repository;
  final ExtensionEntityStore store;
  final ChatService chat;

  Future<void> close() async {
    await chat.close();
    await repository.close();
    await Hive.close();
  }
}

Future<_ChatHarness> _openChat() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tempDir = await Directory.systemTemp.createTemp('kelivo_m3_runner_');
  addTearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });
  PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
  final database = AppDatabase(
    NativeDatabase.memory(setup: AppDatabase.installSearchFunctions),
  );
  final repository = ChatDatabaseRepository(database);
  await repository.ensureReady();
  final store = ExtensionEntityStore(database);
  final chat = ChatService(existingRepository: repository);
  await chat.init();
  final harness = _ChatHarness(
    database: database,
    repository: repository,
    store: store,
    chat: chat,
  );
  addTearDown(harness.close);
  return harness;
}

Future<AssistantProvider> _assistantProvider() async {
  final provider = AssistantProvider(
    preferences: createBusinessTestPreferences(),
  );
  await provider.loaded;
  final id = await provider.addAssistant(name: 'Lead');
  await provider.updateAssistant(
    provider
        .getById(id)!
        .copyWith(searchEnabled: true, localToolIds: ['subagent']),
  );
  return provider;
}

ProviderConfig _providerConfig(String key) => ProviderConfig(
  id: key,
  enabled: true,
  name: key,
  apiKey: 'test-key',
  baseUrl: 'http://127.0.0.1:1/v1',
  providerType: ProviderKind.openai,
  models: const ['helper-model', 'lead-model'],
  modelOverrides: const {
    'helper-model': {
      'type': 'chat',
      'input': ['text'],
      'output': ['text'],
      'abilities': ['tool'],
    },
    'lead-model': {
      'type': 'chat',
      'input': ['text'],
      'output': ['text'],
      'abilities': ['tool'],
    },
  },
);

TextGenerationResult _textResult(String text) => TextGenerationResult(
  parts: [TextPart(text)],
  usage: const TokenUsage(promptTokens: 10, completionTokens: 5),
);

Future<void> _waitFor(bool Function() condition, {int steps = 400}) async {
  for (var i = 0; i < steps; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue);
}

class _WaitingReader extends ChatContextReader {
  _WaitingReader() : super(() async => const <ChatMessage>[]);

  final started = Completer<void>();
  final finish = Completer<String>();
  int calls = 0;

  @override
  Future<String> read(String source, int offset) {
    calls++;
    if (!started.isCompleted) started.complete();
    return finish.future;
  }
}

void main() {
  late SettingsProvider settings;
  late AssistantProvider assistants;

  setUp(() async {
    settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    await settings.setProviderConfig('p', _providerConfig('p'));
    await settings.setCurrentModel('p', 'lead-model');
    assistants = await _assistantProvider();
  });

  tearDown(() async {
    settings.dispose();
    assistants.dispose();
  });

  SubagentRunner runner({
    required ChatService chat,
    ExtensionEntityStore? store,
    SubagentGenerate? generate,
    ChatContextReader? reader,
  }) {
    final mcp = McpProvider(preferences: createBusinessTestPreferences());
    final mcpService = McpToolService();
    addTearDown(mcp.dispose);
    addTearDown(mcpService.dispose);
    return SubagentRunner(
      providers: ToolServiceProviders(
        chatService: chat,
        mcpProvider: mcp,
        mcpToolService: mcpService,
        assistantProvider: assistants,
        extensionEntityStore: store,
      ),
      settings: settings,
      chatContextReader: reader,
      generate: generate,
    );
  }

  test('subagent is parallel safe and caps helper workers at four', () async {
    expect(parallelSafeToolNames, contains('subagent'));
    expect(SubagentRunner.maxParallelSubagents, 4);

    final completers = List.generate(
      5,
      (_) => Completer<TextGenerationResult>(),
    );
    var calls = 0;
    var active = 0;
    var peak = 0;
    final r = runner(
      chat: ChatService(),
      generate:
          ({
            required config,
            required modelId,
            required messages,
            required tools,
            required onToolCall,
            required requestId,
            required attribution,
            required reasoning,
            required builtInToolMode,
            required timeout,
          }) async {
            final index = calls++;
            active++;
            if (active > peak) peak = active;
            try {
              return await completers[index].future;
            } finally {
              active--;
            }
          },
    );

    final futures = [
      for (var i = 0; i < 5; i++)
        r.run(
          SubagentTask(objective: 'Task $i'),
          assistant: assistants.currentAssistant,
        ),
    ];
    await _waitFor(() => calls == 4);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(calls, 4);
    completers[0].complete(_textResult('first'));
    await _waitFor(() => calls == 5);
    for (var i = 1; i < 5; i++) {
      completers[i].complete(_textResult('done $i'));
    }
    final results = await Future.wait(futures);
    expect(results.every((result) => result.status == 'done'), isTrue);
    expect(peak, SubagentRunner.maxParallelSubagents);
  });

  test(
    'persists a hidden helper transcript, ids, model, status, and tool card',
    () async {
      final harness = await _openChat();
      final parent = await harness.chat.createConversation(title: 'Lead chat');
      var toolContent = '';
      final r = runner(
        chat: harness.chat,
        store: harness.store,
        reader: ChatContextReader(() async => const <ChatMessage>[]),
        generate:
            ({
              required config,
              required modelId,
              required messages,
              required tools,
              required onToolCall,
              required requestId,
              required attribution,
              required reasoning,
              required builtInToolMode,
              required timeout,
            }) async {
              final result = await onToolCall('read_chat_context', const {
                'source_id': 'source-1',
              }, toolCallId: 'tool-1');
              toolContent = result.toString();
              return _textResult('helper final answer');
            },
      );

      final result = await r.run(
        const SubagentTask(
          objective: 'Compare the two papers in detail',
          allowedTools: ['read_chat_context'],
        ),
        assistant: assistants.currentAssistant,
        parentConversationId: parent.id,
        callId: 'call-1',
      );

      expect(result.status, 'done');
      expect(result.text, 'helper final answer');
      expect(result.conversationId, isNotNull);
      expect(toolContent, contains('unavailable'));

      final child = harness.chat.getConversation(result.conversationId!)!;
      expect(child.title, 'Compare the two papers in detail');
      expect(SubagentConversation.parentId(child.extras), parent.id);
      expect(child.extras[SubagentConversation.statusKey], 'done');
      expect(child.extras[SubagentConversation.modelProviderKey], 'p');
      expect(child.extras[SubagentConversation.modelIdKey], 'lead-model');
      expect(child.extras[SubagentConversation.callIdKey], 'call-1');

      expect(
        harness.chat.getAllConversations().any((c) => c.id == child.id),
        isFalse,
      );
      expect(
        harness.chat.getAllConversationsIncludingHidden().any(
          (c) => c.id == child.id,
        ),
        isTrue,
      );

      final messages = await harness.chat.loadMessages(child.id);
      expect(messages, hasLength(2));
      expect(messages.first.role, 'user');
      expect(messages.first.content, contains('Compare the two papers'));
      final assistant = messages.last;
      expect(assistant.role, 'assistant');
      expect(assistant.content, 'helper final answer');
      final toolPart = assistant.parts.whereType<ToolCallPart>().single;
      expect(toolPart.payloadJson, contains('read_chat_context'));
      expect(toolPart.payloadJson, contains('source-1'));

      final rows = await harness.store.listByOwner(
        ExtensionEntityStore.kindSubagent,
        parent.id,
      );
      expect(rows, hasLength(1));
      final run = SubagentRun.fromEntity(rows.single)!;
      expect(run.parentConversationId, parent.id);
      expect(run.callId, 'call-1');
      expect(run.objective, 'Compare the two papers in detail');
      expect(run.status, 'done');
      expect(run.childConversationId, child.id);
      expect(run.startedAt.isUtc, isTrue);
    },
  );

  test(
    'parent cancellation stops three helpers and leaves no running child or row',
    () async {
      final harness = await _openChat();
      final parent = await harness.chat.createConversation(title: 'Lead');
      var cancelled = false;
      final cancellation = Completer<void>();
      final token = ToolCallCancellation(
        isCancelled: () => cancelled,
        cancelled: cancellation.future,
      );
      var started = 0;
      final allStarted = Completer<void>();
      final r = runner(
        chat: harness.chat,
        store: harness.store,
        generate:
            ({
              required config,
              required modelId,
              required messages,
              required tools,
              required onToolCall,
              required requestId,
              required attribution,
              required reasoning,
              required builtInToolMode,
              required timeout,
            }) async {
              started++;
              if (started == 3 && !allStarted.isCompleted) {
                allStarted.complete();
              }
              final done = Completer<TextGenerationResult>();
              ToolCallCancellation.current?.onCancel(() {
                if (!done.isCompleted) {
                  done.completeError(StateError('tool_call_cancelled'));
                }
              });
              return done.future;
            },
      );

      final run = token.run(() async {
        final futures = [
          for (var i = 0; i < 3; i++)
            r.run(
              SubagentTask(objective: 'Helper task $i'),
              assistant: assistants.currentAssistant,
              parentConversationId: parent.id,
              callId: 'call-$i',
            ),
        ];
        await allStarted.future;
        final liveRows = await harness.store.listByOwner(
          ExtensionEntityStore.kindSubagent,
          parent.id,
        );
        expect(liveRows, hasLength(3));
        expect(
          liveRows.every((row) => row.payload['status'] == 'running'),
          isTrue,
        );
        cancelled = true;
        cancellation.complete();
        return Future.wait(futures);
      });

      final results = await run;
      expect(results.every((result) => result.status == 'cancelled'), isTrue);
      final rows = await harness.store.listByOwner(
        ExtensionEntityStore.kindSubagent,
        parent.id,
      );
      expect(rows, hasLength(3));
      for (final entity in rows) {
        final run = SubagentRun.fromEntity(entity)!;
        expect(run.status, 'cancelled');
        expect(run.childConversationId, isNotNull);
        final child = harness.chat.getConversation(run.childConversationId!)!;
        expect(child.extras[SubagentConversation.statusKey], 'cancelled');
      }
      expect(
        harness.chat.getAllConversationsIncludingHidden().where(
          (c) =>
              SubagentConversation.parentId(c.extras) == parent.id &&
              c.extras[SubagentConversation.statusKey] == 'running',
        ),
        isEmpty,
      );
    },
  );

  test(
    'a tool call cancelled after it starts reports unknown outcome and is not retried',
    () async {
      final harness = await _openChat();
      final parent = await harness.chat.createConversation(title: 'Lead');
      final reader = _WaitingReader();
      var cancelled = false;
      final cancellation = Completer<void>();
      final token = ToolCallCancellation(
        isCancelled: () => cancelled,
        cancelled: cancellation.future,
      );
      final r = runner(
        chat: harness.chat,
        store: harness.store,
        reader: reader,
        generate:
            ({
              required config,
              required modelId,
              required messages,
              required tools,
              required onToolCall,
              required requestId,
              required attribution,
              required reasoning,
              required builtInToolMode,
              required timeout,
            }) async {
              await onToolCall('read_chat_context', const {
                'source_id': 'source-1',
              }, toolCallId: 'tool-1');
              return _textResult('late answer');
            },
      );

      final future = token.run(
        () => r.run(
          const SubagentTask(
            objective: 'Wait on one tool',
            allowedTools: ['read_chat_context'],
          ),
          assistant: assistants.currentAssistant,
          parentConversationId: parent.id,
          callId: 'call-tool',
        ),
      );
      await reader.started.future;
      cancelled = true;
      cancellation.complete();
      await Future<void>.delayed(Duration.zero);
      reader.finish.complete('late tool result');
      final result = await future;

      expect(reader.calls, 1);
      expect(result.status, 'cancelled');
      expect(result.unknownOutcome, isTrue);
      expect(result.toJson()['outcome_unknown'], isTrue);

      final rows = await harness.store.listByOwner(
        ExtensionEntityStore.kindSubagent,
        parent.id,
      );
      expect(rows, hasLength(1));
      expect(rows.single.payload['status'], 'cancelled');
      expect(rows.single.payload['outcomeUnknown'], isTrue);

      final messages = await harness.chat.loadMessages(result.conversationId!);
      final assistant = messages.last;
      final toolPart = assistant.parts.whereType<ToolCallPart>().single;
      expect(toolPart.payloadJson, contains('outcome is unknown'));
      expect(toolPart.payloadJson, contains('Do not retry'));
    },
  );

  test(
    'assistant delete cancels registered helpers and removes child records and rows',
    () async {
      final harness = await _openChat();
      final assistant = assistants.currentAssistant!;
      final parent = await harness.chat.createConversation(
        title: 'Lead',
        assistantId: assistant.id,
      );
      final r = runner(
        chat: harness.chat,
        store: harness.store,
        generate:
            ({
              required config,
              required modelId,
              required messages,
              required tools,
              required onToolCall,
              required requestId,
              required attribution,
              required reasoning,
              required builtInToolMode,
              required timeout,
            }) async => _textResult('helper answer'),
      );
      final result = await r.run(
        const SubagentTask(objective: 'Remove me'),
        assistant: assistant,
        parentConversationId: parent.id,
        callId: 'call-delete',
      );
      expect(result.status, 'done');
      final childId = result.conversationId!;
      expect(
        (await harness.store.listByOwner(
          ExtensionEntityStore.kindSubagent,
          parent.id,
        )),
        hasLength(1),
      );

      var cancelled = false;
      void cancel() => cancelled = true;
      SubagentActivity.register(parent.id, cancel);
      SubagentActivity.register(childId, cancel);
      addTearDown(() {
        SubagentActivity.unregister(parent.id, cancel);
        SubagentActivity.unregister(childId, cancel);
      });

      await harness.chat.deleteConversationsForAssistant(assistant.id);

      expect(cancelled, isTrue);
      expect(harness.chat.getConversation(parent.id), isNull);
      expect(harness.chat.getConversation(childId), isNull);
      expect(
        await harness.store.listByOwner(
          ExtensionEntityStore.kindSubagent,
          parent.id,
        ),
        isEmpty,
      );
    },
  );

  test('lead delete removes child transcripts and status rows', () async {
    final harness = await _openChat();
    final parent = await harness.chat.createConversation(title: 'Lead');
    final r = runner(
      chat: harness.chat,
      store: harness.store,
      generate:
          ({
            required config,
            required modelId,
            required messages,
            required tools,
            required onToolCall,
            required requestId,
            required attribution,
            required reasoning,
            required builtInToolMode,
            required timeout,
          }) async => _textResult('helper answer'),
    );
    final result = await r.run(
      const SubagentTask(objective: 'Child transcript'),
      assistant: assistants.currentAssistant,
      parentConversationId: parent.id,
      callId: 'call-delete-lead',
    );
    final childId = result.conversationId!;
    expect(harness.chat.getConversation(childId), isNotNull);

    await harness.chat.deleteConversation(parent.id);

    expect(harness.chat.getConversation(parent.id), isNull);
    expect(harness.chat.getConversation(childId), isNull);
    expect(
      await harness.store.listByOwner(
        ExtensionEntityStore.kindSubagent,
        parent.id,
      ),
      isEmpty,
    );
  });
}
