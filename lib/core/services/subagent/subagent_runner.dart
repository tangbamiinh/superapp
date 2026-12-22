import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart' show CancelToken;

import '../../models/assistant.dart';
import '../../models/reasoning_request.dart';
import '../../models/usage_event.dart';
import '../../providers/settings_provider.dart';
import '../api/chat_api_service.dart';
import '../api/request_timeout.dart';
import '../api/tool_call_cancellation.dart';
import '../chat/chat_context_reader.dart';
import '../memory/memory_tools.dart';
import '../model_spec/model_spec_resolver.dart';
import '../search/search_tool_service.dart';
import '../search/web_fetch_tool_service.dart';
import '../tools/tool_provider_source.dart';
import '../tools/tool_schema_overrides.dart';
import '../workspace/workspace_tools_service.dart';
import 'package:Kelivo/features/home/services/local_tools_service.dart';
import 'package:Kelivo/features/home/utils/model_display_helper.dart';
import 'package:Kelivo/features/home/services/tool_handler_service.dart';

/// What a helper (subagent) is asked to do.
class SubagentTask {
  const SubagentTask({
    required this.objective,
    this.outputFormat,
    this.allowedTools,
    this.modelAlias,
    this.maxToolCalls = SubagentRunner.defaultMaxToolCalls,
    this.timeout = SubagentRunner.defaultTimeout,
    this.maxResultChars = SubagentRunner.defaultMaxResultChars,
  });

  /// The goal in the lead agent's words.
  final String objective;

  /// Required shape of the answer, if the caller needs one.
  final String? outputFormat;

  /// Tool names the helper may call. Null means every read-only tool that is
  /// available in this run. Non-read-only or unknown names are rejected.
  final List<String>? allowedTools;

  /// Model alias or id, such as `auto-cheap`. Null inherits the lead model.
  final String? modelAlias;

  final int maxToolCalls;
  final Duration timeout;
  final int maxResultChars;
}

/// Result of one helper run. Both caps and errors return this, not throw.
class SubagentResult {
  const SubagentResult({
    required this.status,
    required this.text,
    this.error,
    this.toolCalls = 0,
    this.elapsed = Duration.zero,
  });

  /// One of: `done`, `failed`, `cancelled`, `timeout`, `too_many_calls`.
  final String status;
  final String text;
  final String? error;
  final int toolCalls;
  final Duration elapsed;

  bool get ok => status == 'done';

  Map<String, dynamic> toJson() => {
    'status': status,
    'text': text,
    if (error != null) 'error': error,
    'tool_calls': toolCalls,
    'elapsed_ms': elapsed.inMilliseconds,
  };
}

/// The generation function the runner calls. Production uses
/// [ChatApiService.generateMessage]. Tests inject a fake.
typedef SubagentGenerate =
    Future<TextGenerationResult> Function({
      required ProviderConfig config,
      required String modelId,
      required List<Map<String, dynamic>> messages,
      required List<Map<String, dynamic>> tools,
      required ToolCallHandler onToolCall,
      required String requestId,
      required UsageAttribution attribution,
      required ReasoningRequest reasoning,
      required BuiltInToolMode builtInToolMode,
      required Duration timeout,
    });

/// Runs one helper: a clean model -> tool -> model loop with read-only tools
/// and no UI.
///
/// The helper sees only the helper [systemPrompt] and the task text. It never
/// sees the lead conversation history unless the task text includes it.
class SubagentRunner {
  SubagentRunner({
    required this.providers,
    required this.settings,
    this.workspaceContext,
    this.chatContextReader,
    this.generate,
  });

  final ToolServiceProviders providers;
  final SettingsProvider settings;

  /// Workspace files the helper may read. Null: no workspace tools.
  final WorkspaceToolContext? workspaceContext;

  /// Reader for `read_chat_context` references named in the task text.
  final ChatContextReader? chatContextReader;

  /// Test seam; null uses [ChatApiService.generateMessage].
  final SubagentGenerate? generate;

  static const int defaultMaxToolCalls = 12;
  static const Duration defaultTimeout = Duration(seconds: 120);
  static const int defaultMaxResultChars = 12000;

  /// Read-only tool names a helper may ever use.
  static const Set<String> readOnlyToolNames = {
    'read_file',
    'list_dir',
    'glob',
    'grep',
    'view_image',
    SearchToolService.toolName,
    WebFetchToolService.toolName,
    'read_chat_context',
    MemoryTools.memoryRead,
    MemoryTools.memorySearchProfile,
    MemoryTools.chatSearch,
  };

  /// Tools a helper must never call, even when the model asks for them.
  static const Set<String> forbiddenToolNames = {
    'shell',
    'write_file',
    'edit_file',
    'subagent',
    LocalToolNames.askUser,
    LocalToolNames.phoneControl,
    LocalToolNames.deviceShell,
    LocalToolNames.shizukuStatus,
    LocalToolNames.browser,
    LocalToolNames.generateImage,
    LocalToolNames.generateVideo,
    LocalToolNames.generateMusic,
    LocalToolNames.textToSpeech,
    LocalToolNames.sessionTodo,
    LocalToolNames.calendarCreate,
    LocalToolNames.remindersCreate,
    LocalToolNames.remindersComplete,
  };

  static const String systemPrompt =
      'You are a helper subagent. Complete the given objective and return '
      'only the result. Rules: never ask the user a question; never request '
      'a tool that is not in your tool list; cite tool results; stop as soon '
      'as the objective is met; keep the final answer within the stated '
      'limit; do not claim work you did not do.';

  /// Whether a tool name is allowed for a helper.
  static bool isAllowedTool(String name) =>
      readOnlyToolNames.contains(name) && !forbiddenToolNames.contains(name);

  Future<SubagentResult> run(
    SubagentTask task, {
    String? parentConversationId,
    Assistant? assistant,
    Future<void>? cancel,
    String? parentMessageId,
    String? leadProviderKey,
    String? leadModelId,
  }) async {
    final watch = Stopwatch()..start();
    final objective = task.objective.trim();
    if (objective.isEmpty) {
      return _failed('empty_objective', watch.elapsed);
    }
    final conversationId = parentConversationId;
    final lead = (leadProviderKey != null && leadModelId != null)
        ? (providerKey: leadProviderKey, modelId: leadModelId)
        : resolveChatModel(
            settings,
            conversation: conversationId == null
                ? null
                : providers.chatService.getConversation(conversationId),
            assistant: assistant,
          );
    final resolved = _resolveModel(
      task.modelAlias,
      lead.providerKey,
      lead.modelId,
    );
    if (resolved == null) {
      return _failed('model_not_found', watch.elapsed);
    }
    final (providerKey, modelId) = resolved;
    final config = settings.getProviderConfig(providerKey);
    if (!config.enabled || !config.isModelEnabled(modelId)) {
      return _failed('model_disabled', watch.elapsed);
    }
    if (!ModelSpecResolver.instance.spec(config, modelId).supportsTool) {
      return _failed('model_without_tools', watch.elapsed);
    }

    final allowed = _effectiveTools(task.allowedTools);
    final toolDefs = _buildToolDefinitions(allowed, assistant: assistant);

    var toolCalls = 0;
    var capped = false;
    final requestId = 'subagent_${DateTime.now().microsecondsSinceEpoch}';
    final cancelToken = CancelToken();
    final parentCancellation = ToolCallCancellation.current;
    void Function()? removeParentListener;
    if (parentCancellation != null) {
      removeParentListener = parentCancellation.onCancel(() {
        _abort(requestId, cancelToken, 'subagent_cancelled');
      });
    }
    if (cancel != null) {
      unawaited(
        cancel.then((_) {
          _abort(requestId, cancelToken, 'subagent_cancelled');
        }),
      );
    }
    final timeoutTimer = Timer(task.timeout, () {
      _abort(requestId, cancelToken, 'subagent_timeout');
    });

    final handlerService = ToolHandlerService.fromProviders(
      DirectToolProviderSource(providers),
    );
    final handler = handlerService.buildToolCallHandler(
      settings,
      assistant,
      conversationId: conversationId,
      workspaceContext: workspaceContext,
    )!;
    Future<Object?> onToolCall(
      String name,
      Map<String, dynamic> args, {
      String? toolCallId,
    }) async {
      if (forbiddenToolNames.contains(name) || !allowed.contains(name)) {
        return _toolError(
          'tool_not_allowed',
          'This tool is not available to a subagent.',
          name,
        );
      }
      if (toolCalls >= task.maxToolCalls) {
        capped = true;
        throw StateError('subagent_tool_limit');
      }
      toolCalls++;
      if (name == 'read_chat_context') {
        final reader = chatContextReader;
        if (reader == null) return 'Context recall is unavailable.';
        return reader.read(
          (args['source_id'] ?? '').toString(),
          args['offset'] is int ? args['offset'] as int : 0,
        );
      }
      return handler(name, args, toolCallId: toolCallId);
    }

    final messages = <Map<String, dynamic>>[
      {'role': 'system', 'content': systemPrompt},
      {'role': 'user', 'content': _userPrompt(task)},
    ];
    final attribution = UsageAttribution(
      UsagePurpose.subagent,
      conversationId: conversationId,
      assistantId: assistant?.id,
      messageId: parentMessageId,
    );
    final generateFn = generate ?? _defaultGenerate;
    final reasoning = _reasoningFor(config, modelId);

    TextGenerationResult result;
    try {
      result = await generateFn(
        config: config,
        modelId: modelId,
        messages: messages,
        tools: toolDefs,
        onToolCall: onToolCall,
        requestId: requestId,
        attribution: attribution,
        reasoning: reasoning,
        builtInToolMode: BuiltInToolMode.none,
        timeout: task.timeout,
      );
    } on RequestTimeoutException catch (e) {
      return SubagentResult(
        status: 'timeout',
        text: '',
        error: e.toString(),
        toolCalls: toolCalls,
        elapsed: watch.elapsed,
      );
    } catch (e) {
      final status = _statusForError(e, cancelToken, capped);
      return SubagentResult(
        status: status,
        text: '',
        error: status == 'too_many_calls'
            ? 'tool_call_limit:${task.maxToolCalls}'
            : e.toString(),
        toolCalls: toolCalls,
        elapsed: watch.elapsed,
      );
    } finally {
      timeoutTimer.cancel();
      removeParentListener?.call();
    }

    if (capped) {
      return SubagentResult(
        status: 'too_many_calls',
        text: '',
        error: 'tool_call_limit:${task.maxToolCalls}',
        toolCalls: toolCalls,
        elapsed: watch.elapsed,
      );
    }
    if (cancelToken.isCancelled) {
      return SubagentResult(
        status: cancelToken.cancelError?.error == 'subagent_timeout'
            ? 'timeout'
            : 'cancelled',
        text: '',
        error: '${cancelToken.cancelError?.error ?? 'cancelled'}',
        toolCalls: toolCalls,
        elapsed: watch.elapsed,
      );
    }
    final text = _finalText(result, task.maxResultChars);
    if (text.isEmpty) {
      return SubagentResult(
        status: 'failed',
        text: '',
        error: 'empty_result',
        toolCalls: toolCalls,
        elapsed: watch.elapsed,
      );
    }
    return SubagentResult(
      status: 'done',
      text: text,
      toolCalls: toolCalls,
      elapsed: watch.elapsed,
    );
  }

  /// Cancels the active model request and records why.
  static void _abort(String requestId, CancelToken token, String reason) {
    if (!token.isCancelled) token.cancel(reason);
    ChatApiService.cancelRequest(requestId);
  }

  static String _statusForError(Object error, CancelToken token, bool capped) {
    final text = error.toString();
    if (capped || text.contains('subagent_tool_limit')) {
      return 'too_many_calls';
    }
    if (token.isCancelled) {
      return token.cancelError?.error == 'subagent_timeout'
          ? 'timeout'
          : 'cancelled';
    }
    if (error is StateError && text.contains('tool_call_cancelled')) {
      return 'cancelled';
    }
    return 'failed';
  }

  /// The production generate function for this runner.
  Future<TextGenerationResult> _defaultGenerate({
    required ProviderConfig config,
    required String modelId,
    required List<Map<String, dynamic>> messages,
    required List<Map<String, dynamic>> tools,
    required ToolCallHandler onToolCall,
    required String requestId,
    required UsageAttribution attribution,
    required ReasoningRequest reasoning,
    required BuiltInToolMode builtInToolMode,
    required Duration timeout,
  }) {
    return ChatApiService.generateMessage(
      config: config,
      modelId: modelId,
      messages: messages,
      tools: tools.isEmpty ? null : tools,
      onToolCall: onToolCall,
      requestId: requestId,
      reasoning: reasoning,
      builtInToolMode: builtInToolMode,
      requestTimeout: timeout,
      attribution: attribution,
    );
  }

  ReasoningRequest _reasoningFor(ProviderConfig config, String modelId) {
    // Helpers do not need deep reasoning; honor an explicit model choice.
    return settings.reasoningChoiceFor(config.id, modelId) ??
        ReasoningRequest.off;
  }

  static String _finalText(TextGenerationResult result, int maxChars) {
    final raw = result.text.trim();
    if (raw.length <= maxChars) return raw;
    return '${raw.substring(0, maxChars)}…';
  }

  static String _userPrompt(SubagentTask task) {
    final b = StringBuffer()..writeln('Objective:');
    b.writeln(task.objective.trim());
    if ((task.outputFormat ?? '').trim().isNotEmpty) {
      b
        ..writeln()
        ..writeln('Output format:')
        ..writeln(task.outputFormat!.trim());
    }
    b
      ..writeln()
      ..writeln('Final answer limit: ${task.maxResultChars} characters.');
    return b.toString();
  }

  (String, String)? _resolveModel(
    String? alias,
    String? leadProviderKey,
    String? leadModelId,
  ) {
    if (alias == null || alias.trim().isEmpty) {
      if (leadProviderKey == null || leadModelId == null) return null;
      return (leadProviderKey, leadModelId);
    }
    final wanted = alias.trim();
    if (leadProviderKey != null &&
        settings.getProviderConfig(leadProviderKey).isModelEnabled(wanted)) {
      return (leadProviderKey, wanted);
    }
    for (final entry in settings.providerConfigs.entries) {
      final cfg = entry.value;
      if (cfg.enabled && cfg.isModelEnabled(wanted)) {
        return (entry.key, wanted);
      }
    }
    return null;
  }

  Set<String> _effectiveTools(List<String>? requested) {
    if (requested == null) return {...readOnlyToolNames};
    final out = <String>{};
    for (final name in requested) {
      final trimmed = name.trim();
      if (isAllowedTool(trimmed)) out.add(trimmed);
    }
    return out;
  }

  List<Map<String, dynamic>> _buildToolDefinitions(
    Set<String> allowed, {
    required Assistant? assistant,
  }) {
    final defs = <Map<String, dynamic>>[];
    final ws = workspaceContext;
    if (ws != null) {
      // Workspace definitions are static and know only the path vocabulary;
      // the live tool handler checks the workspace's enabled switches.
      final paths = ws.paths;
      final shell = ws.runtimeStatus?.shell;
      final vocab = paths.sandboxed
          ? const ['/workspace', '/chat', '/skills', '/tmp']
          : [
              paths.modelRoot,
              paths.modelSessionDir,
              paths.modelSkillsDir,
              '/tmp',
            ];
      final outputHint = paths.sandboxed
          ? '${paths.modelSessionDir}/outputs/<id>.txt'
          : '${ws.sessionDir.path}/outputs/<id>.txt';
      for (final def in WorkspaceToolsService.definitions(
        vocab: vocab,
        outputHint: outputHint,
        shell: shell,
      )) {
        final name = (def['function'] as Map)['name'] as String;
        if (allowed.contains(name)) defs.add(def);
      }
    }
    if (allowed.contains(SearchToolService.toolName)) {
      defs.add(SearchToolService.getToolDefinition());
    }
    if (allowed.contains(WebFetchToolService.toolName)) {
      defs.add(WebFetchToolService.getToolDefinition());
    }
    if (allowed.contains('read_chat_context')) {
      defs.add(readChatContextDefinition);
    }
    if (assistant != null) {
      for (final def in MemoryTools.buildDefinitions(
        lang: settings.resolvedMemoryPromptLang,
        assistant: assistant,
        allowMemoryWrites: false,
      )) {
        final name = (def['function'] as Map)['name'] as String;
        if (allowed.contains(name)) defs.add(def);
      }
    }
    final overrides = settings.toolSchemaOverrides;
    if (overrides.isEmpty) return defs;
    return ToolSchemaOverrides.apply(defs, overrides);
  }

  static SubagentResult _failed(String error, Duration elapsed) =>
      SubagentResult(
        status: 'failed',
        text: '',
        error: error,
        elapsed: elapsed,
      );

  static String _toolError(String error, String message, String tool) =>
      jsonEncode({
        'type': 'tool_error',
        'error': error,
        'message': message,
        'tool': tool,
      });
}
