import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../../database/extension_entity_store.dart';
import '../../providers/assistant_provider.dart';
import '../../providers/environment_provider.dart';
import '../../providers/external_mounts_provider.dart';
import '../../providers/mcp_provider.dart';
import '../../providers/memory_provider.dart';
import '../../providers/memory_provider_v2.dart';
import '../../providers/session_todo_provider.dart';
import '../../providers/tts_provider.dart';
import '../../providers/workspace_provider.dart';
import '../chat/chat_service.dart';
import '../mcp/mcp_tool_service.dart';
import '../media/media_generation_runner.dart';
import '../memory/memory_pipeline.dart';
import '../skills/skills_service.dart';
import '../workspace/tool_run_registry.dart';
import '../workspace/workspace_runtime.dart';

/// Provider lookups used by `ToolHandlerService` and its helpers.
///
/// A normal chat reads from the widget tree through
/// [BuildContextToolProviderSource]. Unattended work, such as a subagent,
/// passes a [ToolServiceProviders] record instead.
abstract interface class ToolProviderSource {
  /// Throws when the value is unavailable, like a missing provider.
  T read<T>();

  /// Returns null when the value is not available.
  T? readOrNull<T>();
}

final class BuildContextToolProviderSource implements ToolProviderSource {
  BuildContextToolProviderSource(this.context);

  final BuildContext context;

  @override
  T read<T>() => Provider.of<T>(context, listen: false);

  @override
  T? readOrNull<T>() {
    try {
      return read<T>();
    } catch (_) {
      return null;
    }
  }
}

/// Fixed set of services for a tool handler that runs without a widget tree.
///
/// Each field mirrors the provider of the same type in the widget tree.
class ToolServiceProviders {
  const ToolServiceProviders({
    required this.chatService,
    required this.mcpProvider,
    required this.mcpToolService,
    required this.assistantProvider,
    this.workspaceProvider,
    this.workspaceRuntimeProvider,
    this.externalMountsProvider,
    this.skillsService,
    this.toolRunRegistry,
    this.environmentProvider,
    this.sessionTodoProvider,
    this.extensionEntityStore,
    this.memoryProviderV2,
    this.memoryPipelineService,
    this.memoryProvider,
    this.ttsProvider,
    this.mediaGenerationRunner,
  });

  final ChatService chatService;
  final McpProvider mcpProvider;
  final McpToolService mcpToolService;
  final AssistantProvider assistantProvider;
  final WorkspaceProvider? workspaceProvider;
  final WorkspaceRuntimeProvider? workspaceRuntimeProvider;
  final ExternalMountsProvider? externalMountsProvider;
  final SkillsService? skillsService;
  final ToolRunRegistry? toolRunRegistry;
  final EnvironmentProvider? environmentProvider;
  final SessionTodoProvider? sessionTodoProvider;
  final ExtensionEntityStore? extensionEntityStore;
  final MemoryProviderV2? memoryProviderV2;
  final MemoryPipelineService? memoryPipelineService;
  final MemoryProvider? memoryProvider;
  final TtsProvider? ttsProvider;
  final MediaGenerationRunner? mediaGenerationRunner;
}

final class DirectToolProviderSource implements ToolProviderSource {
  DirectToolProviderSource(this.providers);

  final ToolServiceProviders providers;

  @override
  T read<T>() {
    final value = _find<T>();
    if (value == null) throw StateError('No provider for $T');
    return value;
  }

  @override
  T? readOrNull<T>() => _find<T>();

  T? _find<T>() {
    final T? value = switch (T) {
      const (ChatService) => providers.chatService as T,
      const (McpProvider) => providers.mcpProvider as T,
      const (McpToolService) => providers.mcpToolService as T,
      const (AssistantProvider) => providers.assistantProvider as T,
      const (WorkspaceProvider) => providers.workspaceProvider as T?,
      const (WorkspaceRuntimeProvider) =>
        providers.workspaceRuntimeProvider as T?,
      const (ExternalMountsProvider) => providers.externalMountsProvider as T?,
      const (SkillsService) => providers.skillsService as T?,
      const (ToolRunRegistry) => providers.toolRunRegistry as T?,
      const (EnvironmentProvider) => providers.environmentProvider as T?,
      const (SessionTodoProvider) => providers.sessionTodoProvider as T?,
      const (ExtensionEntityStore) => providers.extensionEntityStore as T?,
      const (MemoryProviderV2) => providers.memoryProviderV2 as T?,
      const (MemoryPipelineService) => providers.memoryPipelineService as T?,
      const (MemoryProvider) => providers.memoryProvider as T?,
      const (TtsProvider) => providers.ttsProvider as T?,
      const (MediaGenerationRunner) => providers.mediaGenerationRunner as T?,
      _ => null,
    };
    return value;
  }
}

/// Convenience for code that holds a `BuildContext` today.
ToolProviderSource toolProvidersOf(BuildContext context) =>
    BuildContextToolProviderSource(context);

/// Reads a provider the way a `context.read<T>()` call inside a `try` did.
T? readOptional<T>(ToolProviderSource source) => source.readOrNull<T>();
