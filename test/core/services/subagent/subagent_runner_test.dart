import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/models/token_usage.dart';
import 'package:Kelivo/core/models/usage_event.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/mcp_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/api/request_timeout.dart';
import 'package:Kelivo/core/services/api/tool_call_cancellation.dart';
import 'package:Kelivo/core/services/chat/chat_context_reader.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/search/web_fetch_service.dart';
import 'package:Kelivo/core/services/mcp/mcp_tool_service.dart';
import 'package:Kelivo/core/services/subagent/subagent_runner.dart';
import 'package:Kelivo/core/services/tools/tool_provider_source.dart';

import '../../../support/business_test_harness.dart';

/// Minimal assistant provider with one tool-capable assistant.
Future<AssistantProvider> _assistantProvider() async {
  final provider = AssistantProvider(
    preferences: createBusinessTestPreferences(),
  );
  await provider.loaded;
  final id = await provider.addAssistant(name: 'Lead');
  await provider.updateAssistant(
    provider.getById(id)!.copyWith(searchEnabled: true),
  );
  return provider;
}

ProviderConfig _providerConfig(String key, String baseUrl) => ProviderConfig(
  id: key,
  enabled: true,
  name: key,
  apiKey: 'test-key',
  baseUrl: baseUrl,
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

void main() {
  late SettingsProvider settings;
  late AssistantProvider assistants;

  setUp(() async {
    settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    await settings.setProviderConfig(
      'p',
      _providerConfig('p', 'http://127.0.0.1:1/v1'),
    );
    await settings.setCurrentModel('p', 'lead-model');
    assistants = await _assistantProvider();
  });

  tearDown(() async {
    settings.dispose();
    assistants.dispose();
  });

  SubagentRunner runner({SubagentGenerate? generate}) {
    final chat = ChatService();
    final mcp = McpProvider(preferences: createBusinessTestPreferences());
    final mcpService = McpToolService();
    addTearDown(chat.dispose);
    addTearDown(mcp.dispose);
    addTearDown(mcpService.dispose);
    return SubagentRunner(
      providers: ToolServiceProviders(
        chatService: chat,
        mcpProvider: mcp,
        mcpToolService: mcpService,
        assistantProvider: assistants,
      ),
      settings: settings,
      generate: generate,
    );
  }

  TextGenerationResult textResult(String text) => TextGenerationResult(
    parts: [TextPart(text)],
    usage: const TokenUsage(promptTokens: 10, completionTokens: 5),
  );

  test('returns the helper answer with no tool calls', () async {
    final r = runner(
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
            expect(messages.first['role'], 'system');
            expect(messages.first['content'], SubagentRunner.systemPrompt);
            expect(messages[1]['content'], contains('Summarize the file'));
            expect(tools, isNotEmpty);
            expect(attribution.purpose, UsagePurpose.subagent);
            expect(builtInToolMode, BuiltInToolMode.none);
            return textResult('The file has 3 sections.');
          },
    );
    final result = await r.run(
      const SubagentTask(objective: 'Summarize the file'),
      assistant: assistants.currentAssistant,
    );
    expect(result.status, 'done');
    expect(result.text, 'The file has 3 sections.');
    expect(result.toolCalls, 0);
    expect(result.toJson()['status'], 'done');
  });

  test('runs a tool round and returns done', () async {
    var calls = 0;
    final reader = ChatContextReader(() async => const <ChatMessage>[]);
    final r = SubagentRunner(
      providers: ToolServiceProviders(
        chatService: ChatService(),
        mcpProvider: McpProvider(preferences: createBusinessTestPreferences()),
        mcpToolService: McpToolService(),
        assistantProvider: assistants,
      ),
      settings: settings,
      chatContextReader: reader,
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
            calls++;
            if (calls == 1) {
              final out = await onToolCall('read_chat_context', {
                'source_id': 'missing',
              }, toolCallId: 'c1');
              expect(
                out.toString(),
                contains('Context reference is unavailable'),
              );
            }
            return textResult('done');
          },
    );
    final result = await r.run(
      const SubagentTask(
        objective: 'Read context',
        allowedTools: ['read_chat_context'],
      ),
      assistant: assistants.currentAssistant,
    );
    expect(result.status, 'done');
    expect(result.toolCalls, 1);
  });

  test('fetch_url is advertised and runs without network when off', () async {
    await settings.setWebFetchMode(WebFetchMode.off);
    late String toolOut;
    final r = runner(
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
            final names = [
              for (final t in tools) (t['function'] as Map)['name'] as String,
            ];
            expect(names, contains('fetch_url'));
            toolOut = await onToolCall('fetch_url', {
              'url': 'https://example.com',
            }, toolCallId: 'c1').then((v) => v.toString());
            return textResult('done');
          },
    );
    final result = await r.run(
      const SubagentTask(objective: 'Read a page', allowedTools: ['fetch_url']),
      assistant: assistants.currentAssistant,
    );
    expect(result.status, 'done');
    expect(result.toolCalls, 1);
    expect(jsonDecode(toolOut), containsPair('error', contains('turned off')));
  });

  test('tool cap returns too_many_calls', () async {
    await settings.setWebFetchMode(WebFetchMode.off);
    final r = runner(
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
            for (var i = 0; i < 5; i++) {
              await onToolCall('fetch_url', {
                'url': 'https://example.com/$i',
              }, toolCallId: 'c$i');
            }
            return textResult('never');
          },
    );
    final result = await r.run(
      const SubagentTask(
        objective: 'Fetch too much',
        allowedTools: ['fetch_url'],
        maxToolCalls: 3,
      ),
      assistant: assistants.currentAssistant,
    );
    expect(result.status, 'too_many_calls');
    expect(result.error, 'tool_call_limit:3');
    expect(result.toolCalls, 3);
  });

  test('timeout returns timeout status', () async {
    final r = runner(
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
            await Future<void>.delayed(const Duration(milliseconds: 50));
            throw const RequestTimeoutException(Duration(milliseconds: 10));
          },
    );
    final result = await r.run(
      const SubagentTask(
        objective: 'Slow task',
        timeout: Duration(milliseconds: 10),
      ),
      assistant: assistants.currentAssistant,
    );
    expect(result.status, 'timeout');
    expect(result.error, contains('request_timeout'));
  });

  test('parent cancellation returns cancelled', () async {
    final cancel = Completer<void>();
    final cancellation = ToolCallCancellation(
      isCancelled: () => cancel.isCompleted,
      cancelled: cancel.future,
    );
    final r = runner(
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
            Future.microtask(() => cancel.complete());
            await Future<void>.delayed(const Duration(milliseconds: 50));
            throw StateError('cancelled');
          },
    );
    final result = await cancellation.run(
      () => r.run(
        const SubagentTask(objective: 'Do long work'),
        assistant: assistants.currentAssistant,
      ),
    );
    expect(result.status, 'cancelled');
  });

  test('blocked tool name is rejected', () async {
    String? toolResult;
    final r = runner(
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
            final out = await onToolCall('shell', {
              'command': 'ls',
            }, toolCallId: 'c1');
            toolResult = out.toString();
            return textResult('stopped');
          },
    );
    final result = await r.run(
      const SubagentTask(objective: 'List files'),
      assistant: assistants.currentAssistant,
    );
    expect(result.status, 'done');
    final decoded = jsonDecode(toolResult!) as Map<String, dynamic>;
    expect(decoded['error'], 'tool_not_allowed');
  });

  test('search tool is advertised when assistant search is enabled', () async {
    final r = runner(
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
            final names = [
              for (final t in tools) (t['function'] as Map)['name'] as String,
            ];
            expect(names, contains('search_web'));
            expect(names, isNot(contains('shell')));
            expect(names, isNot(contains('write_file')));
            return textResult('ok');
          },
    );
    final result = await r.run(
      const SubagentTask(objective: 'Search', allowedTools: ['search_web']),
      assistant: assistants.currentAssistant,
    );
    expect(result.status, 'done');
  });

  test('disallowed tool is not advertised in definitions', () async {
    List<String>? names;
    final r = runner(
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
            names = [
              for (final t in tools) (t['function'] as Map)['name'] as String,
            ];
            return textResult('ok');
          },
    );
    await r.run(
      const SubagentTask(
        objective: 'Look at files',
        allowedTools: ['read_file', 'shell', 'write_file', 'nope'],
      ),
      assistant: assistants.currentAssistant,
    );
    // Without a workspace context there are no workspace tools to advertise.
    expect(names, isEmpty);
  });

  _endToEndTests();
}

/// End-to-end: real ChatApiService against a local fake OpenAI endpoint that
/// asks for two tool rounds before the final answer.
void _endToEndTests() {
  test('runs two tool rounds through the real ChatApiService loop', () async {
    {
      var requests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => server.close(force: true));
      server.listen((request) async {
        requests++;
        await utf8.decoder.bind(request).join();
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        if (requests <= 2) {
          request.response.write(
            jsonEncode({
              'choices': [
                {
                  'finish_reason': 'tool_calls',
                  'message': {
                    'role': 'assistant',
                    'content': null,
                    'tool_calls': [
                      {
                        'id': 'call_$requests',
                        'type': 'function',
                        'function': {
                          'name': 'fetch_url',
                          'arguments': jsonEncode({
                            'url': 'https://example.com/$requests',
                          }),
                        },
                      },
                    ],
                  },
                },
              ],
              'usage': {
                'prompt_tokens': 10,
                'completion_tokens': 5,
                'total_tokens': 15,
              },
            }),
          );
        } else {
          request.response.write(
            jsonEncode({
              'choices': [
                {
                  'finish_reason': 'stop',
                  'message': {'role': 'assistant', 'content': 'final answer'},
                },
              ],
              'usage': {
                'prompt_tokens': 20,
                'completion_tokens': 2,
                'total_tokens': 22,
              },
            }),
          );
        }
        await request.response.close();
      });

      final baseUrl = 'http://${server.address.address}:${server.port}/v1';
      final localSettings = SettingsProvider(createBusinessTestPreferences());
      await localSettings.loaded;
      await localSettings.setProviderConfig(
        'e2e',
        ProviderConfig(
          id: 'e2e',
          enabled: true,
          name: 'e2e',
          apiKey: 'test-key',
          baseUrl: baseUrl,
          providerType: ProviderKind.openai,
          models: const ['helper'],
          modelOverrides: const {
            'helper': {
              'type': 'chat',
              'input': ['text'],
              'output': ['text'],
              'abilities': ['tool'],
            },
          },
        ),
      );
      await localSettings.setCurrentModel('e2e', 'helper');
      await localSettings.setWebFetchMode(WebFetchMode.off);
      addTearDown(localSettings.dispose);

      final chat = ChatService();
      final mcp = McpProvider(preferences: createBusinessTestPreferences());
      final mcpService = McpToolService();
      final localAssistants = await _assistantProvider();
      addTearDown(chat.dispose);
      addTearDown(mcp.dispose);
      addTearDown(mcpService.dispose);
      addTearDown(localAssistants.dispose);
      final r = SubagentRunner(
        providers: ToolServiceProviders(
          chatService: chat,
          mcpProvider: mcp,
          mcpToolService: mcpService,
          assistantProvider: localAssistants,
        ),
        settings: localSettings,
      );
      final result = await r.run(
        const SubagentTask(
          objective: 'Fetch two pages',
          allowedTools: ['fetch_url'],
        ),
        assistant: localAssistants.currentAssistant,
      );
      expect(result.status, 'done');
      expect(result.text, 'final answer');
      expect(result.toolCalls, 2);
      expect(requests, 3);
    }
  });
}
