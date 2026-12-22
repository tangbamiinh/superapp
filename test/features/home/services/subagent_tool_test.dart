import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/models/token_usage.dart';
import 'package:Kelivo/core/models/usage_event.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/mcp_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/mcp/mcp_tool_service.dart';
import 'package:Kelivo/core/services/memory/memory_prompts.dart';
import 'package:Kelivo/core/services/tools/built_in_tool_catalog.dart';
import 'package:Kelivo/core/services/tools/tool_provider_source.dart';
import 'package:Kelivo/features/home/services/local_tools_service.dart';
import 'package:Kelivo/features/home/services/tool_handler_service.dart';

import '../../../support/business_test_harness.dart';

const _assistant = Assistant(
  id: 'subagent-assistant',
  name: 'Subagent',
  localToolIds: [LocalToolNames.subagent],
);

ProviderConfig _providerConfig(String key) => ProviderConfig(
  id: key,
  enabled: true,
  name: key,
  apiKey: 'test-key',
  baseUrl: 'http://127.0.0.1:1/v1',
  providerType: ProviderKind.openai,
  models: const ['lead-model'],
  modelOverrides: const {
    'lead-model': {
      'type': 'chat',
      'input': ['text'],
      'output': ['text'],
      'abilities': ['tool'],
    },
  },
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('subagent definition exposes objective, format, tools and model', () {
    final def = LocalToolsService.definitionFor(LocalToolNames.subagent);
    final function = def['function'] as Map<String, dynamic>;
    expect(function['name'], LocalToolNames.subagent);
    expect(function['description'], isNotEmpty);
    final parameters = function['parameters'] as Map<String, dynamic>;
    expect(parameters['required'], ['objective']);
    final properties = parameters['properties'] as Map<String, dynamic>;
    expect(
      properties.keys,
      containsAll(['objective', 'output_format', 'tools', 'model']),
    );
    final tools = properties['tools'] as Map<String, dynamic>;
    final items = tools['items'] as Map<String, dynamic>;
    expect(items['enum'], LocalToolNames.subagentReadOnlyTools);
    expect(
      items['enum'],
      containsAll(<String>['read_file', 'grep', 'search_web']),
    );
    expect(items['enum'], isNot(contains('shell')));
    expect(items['enum'], isNot(contains(LocalToolNames.subagent)));
  });

  test('subagent is available on every platform and needs no approval', () {
    expect(
      LocalToolsService.isAvailableOnThisPlatform(LocalToolNames.subagent),
      isTrue,
    );
    expect(
      LocalToolNames.requiresUserApproval,
      isNot(contains(LocalToolNames.subagent)),
    );
    expect(LocalToolNames.all, contains(LocalToolNames.subagent));
  });

  test('subagent appears in the built-in tool catalog', () {
    final entries = BuiltInToolCatalog.entries(
      lang: MemoryPromptLang.en,
      legacyMemoryMode: false,
    );
    final entry = entries.singleWhere(
      (item) => item.name == LocalToolNames.subagent,
    );
    expect(entry.group, BuiltInToolGroup.local);
    expect(
      entry.defaultDefinition,
      LocalToolsService.definitionFor(LocalToolNames.subagent),
    );
  });

  test('subagent dispatcher routes to the runner callback', () async {
    Map<String, dynamic>? seen;
    final result = await LocalToolsService.tryHandleToolCall(
      LocalToolNames.subagent,
      {
        'objective': 'Compare two papers',
        'output_format': 'bullets',
        'tools': ['search_web', 'fetch_url'],
        'model': 'auto-cheap',
      },
      _assistant,
      onSubagentTool: (args, callId) async {
        seen = args;
        expect(callId, 'call-9');
        return jsonEncode({
          'status': 'done',
          'text': 'helper answer',
          'tool_calls': 2,
          'elapsed_ms': 12,
        });
      },
      toolCallId: 'call-9',
    );
    expect(seen?['objective'], 'Compare two papers');
    expect(jsonDecode(result!), {
      'status': 'done',
      'text': 'helper answer',
      'tool_calls': 2,
      'elapsed_ms': 12,
    });
  });

  test('subagent without a runner fails honestly without throwing', () async {
    final result = await LocalToolsService.tryHandleToolCall(
      LocalToolNames.subagent,
      const {'objective': 'Do work'},
      _assistant,
    );
    final decoded = jsonDecode(result!) as Map<String, dynamic>;
    expect(decoded['status'], 'failed');
    expect(decoded['error'], contains('not available'));
  });

  test(
    'tool handler runs the subagent runner and returns JSON content',
    () async {
      final settings = SettingsProvider(createBusinessTestPreferences());
      await settings.loaded;
      addTearDown(settings.dispose);
      await settings.setProviderConfig('p', _providerConfig('p'));
      await settings.setCurrentModel('p', 'lead-model');
      final assistants = AssistantProvider(
        preferences: createBusinessTestPreferences(),
      );
      await assistants.loaded;
      addTearDown(assistants.dispose);
      final id = await assistants.addAssistant(name: 'Lead');
      await assistants.updateAssistant(
        assistants
            .getById(id)!
            .copyWith(localToolIds: [LocalToolNames.subagent]),
      );
      final chat = ChatService();
      final mcp = McpProvider(preferences: createBusinessTestPreferences());
      final mcpService = McpToolService();
      addTearDown(chat.dispose);
      addTearDown(mcp.dispose);
      addTearDown(mcpService.dispose);
      final providers = ToolServiceProviders(
        chatService: chat,
        mcpProvider: mcp,
        mcpToolService: mcpService,
        assistantProvider: assistants,
      );
      final handler =
          ToolHandlerService.fromProviders(
            DirectToolProviderSource(providers),
          ).buildToolCallHandler(
            settings,
            assistants.currentAssistant,
            conversationId: null,
            subagentGenerate:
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
                  expect(
                    messages.last['content'],
                    contains('Compare two papers'),
                  );
                  expect(attribution.purpose, UsagePurpose.subagent);
                  return TextGenerationResult(
                    parts: const [TextPart('helper answer')],
                    usage: const TokenUsage(
                      promptTokens: 10,
                      completionTokens: 5,
                    ),
                  );
                },
          )!;
      final result = await handler(LocalToolNames.subagent, {
        'objective': 'Compare two papers',
        'tools': <String>[],
      }, toolCallId: 'call-1');
      final decoded = jsonDecode(result.toString()) as Map<String, dynamic>;
      expect(decoded['status'], 'done');
      expect(decoded['text'], 'helper answer');
      expect(decoded['tool_calls'], 0);
    },
  );

  test('subagent stays out of the face-to-face approval tool list', () {
    expect(
      LocalToolNames.requiresUserApproval,
      isNot(contains(LocalToolNames.subagent)),
    );
  });
}
