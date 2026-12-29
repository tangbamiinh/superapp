import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../features/home/services/tool_approval_service.dart';
import '../../../utils/app_directories.dart';
import '../../../utils/mcp_structured_image.dart';
import '../../../utils/sandbox_path_resolver.dart';
import '../api/tool_call_cancellation.dart';
import '../tool_image.dart';
import '../../models/workspace_binding.dart';
import '../../models/external_mount.dart';
import '../../models/environment_variable.dart';
import '../../providers/external_mounts_provider.dart';
import '../../providers/remote_workspace_provider.dart';
import '../../providers/workspace_provider.dart';
import '../chat/chat_service.dart';
import 'environment_output_redactor.dart';
import 'file_link_resolver.dart';
import '../remote_workspace/microvm_errors.dart';
import '../remote_workspace/microvm_workspace_client.dart';
import 'edit_matchers.dart';
import 'host_file_tools.dart';
import 'rtk_command_rewriter.dart';
import 'rtk_provisioner.dart';
import 'workspace_file_access.dart';
import 'workspace_image_download.dart';
import '../conversation_tool_permissions.dart';
import '../../models/tool_permission_mode.dart';
import 'output_buffer.dart';
import 'tool_run_registry.dart';
import 'unified_diff.dart';
import 'workspace_paths.dart';
import 'workspace_runtime.dart';
import 'desktop_shell.dart';
import 'workspace_tool_context.dart';
import 'workspace_tool_metadata.dart';

export 'workspace_session_sync.dart' show AttachmentInfo, syncAttachments;
export 'workspace_tool_context.dart';
export 'workspace_tool_metadata.dart';

typedef ConversationExtrasUpdater =
    Future<void> Function(
      String conversationId,
      Map<String, dynamic> Function(Map<String, dynamic> extras) update,
    );

/// Per-generation workspace tool definitions, approval, and execution.
class WorkspaceToolsService {
  WorkspaceToolsService({
    ToolRunRegistry? registry,
    WorkspaceRuntimeProvider? runtimeProvider,
    this.remoteWorkspaces,
    this.updateConversationExtras,
    this.readPermissionState,
    this.permissionChanges,
    this.touchLastUsed,
    this.onSkillRead,
    this.refreshSkills,
    this.isLinkedSkillEntrypoint,
    this.isToolEnabled,
    this.loadEnvironment,
  }) : registry = registry ?? ToolRunRegistry(),
       runtimeProvider = runtimeProvider ?? WorkspaceRuntimeProvider();

  static const Set<String> toolNames = {
    'shell',
    'read_file',
    'view_image',
    'write_file',
    'edit_file',
    'list_dir',
    'glob',
    'grep',
  };

  static const int _previewLimit = WorkspaceToolMetadata.previewMaxChars;
  static const String _androidShellHint =
      'Uses the Shell path configured in Environment > PRoot settings; '
      'when unset, prefers /bin/bash if available, otherwise /bin/sh. '
      'This is not an interactive shell; do not assume ~/.bashrc is loaded.';

  static String _shellInvocation(DesktopShell? shell) {
    if (shell != null) return shell.invocation;
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => 'configured shell -lc',
      TargetPlatform.iOS => 'sh -lc',
      _ => 'native shell selected in Environment settings',
    };
  }

  static String _shellInstructions(DesktopShell? shell) =>
      'Fresh non-interactive ${_shellInvocation(shell)} per call; no cwd/env persists. '
      '${shell?.syntaxHint ?? 'Use the syntax of the selected shell.'}';

  final ToolRunRegistry registry;
  final WorkspaceRuntimeProvider runtimeProvider;
  final RemoteWorkspaceProvider? remoteWorkspaces;
  final ConversationExtrasUpdater? updateConversationExtras;
  final Listenable? permissionChanges;
  final ToolPermissionState? Function(String conversationId)?
  readPermissionState;
  final Future<void> Function(String workspaceId)? touchLastUsed;
  final Future<void> Function(String skillId)? onSkillRead;
  final Future<void> Function()? refreshSkills;
  final bool Function(String resolvedHostPath)? isLinkedSkillEntrypoint;
  final bool Function(String workspaceId, String tool)? isToolEnabled;
  final Future<EnvironmentExecutionConfig> Function()? loadEnvironment;

  bool _enabled(WorkspaceToolContext ctx, String name) =>
      isToolEnabled?.call(ctx.workspace.id, name) ??
      ctx.workspace.isToolEnabled(name);

  static Future<WorkspaceToolContext?> resolve({
    required String? conversationId,
    required WorkspaceProvider workspaceProvider,
    required WorkspaceRuntimeProvider runtimeProvider,
    required ChatService chatService,
    ExternalMountsProvider? externalMounts,
  }) async {
    if (conversationId == null || conversationId.isEmpty) return null;
    try {
      await workspaceProvider.loaded;
    } catch (_) {}
    final conversation = chatService.getConversation(conversationId);
    if (conversation == null) return null;
    final binding = WorkspaceBinding.fromExtras(conversation.extras);
    if (!binding.isBound) return null;
    final workspace = workspaceProvider.byId(binding.workspaceId!);
    if (workspace == null) return null;

    late final String hostRoot;
    if (workspace.isRemote) {
      final cache = await AppDirectories.getCacheDirectory();
      hostRoot = p.join(
        cache.path,
        'remote_workspaces',
        workspace.id,
        'workspace',
      );
      await Directory(hostRoot).create(recursive: true);
    } else {
      try {
        hostRoot = await workspaceProvider.hostRootFor(workspace);
      } catch (e) {
        debugPrint('Workspace host root unavailable: $e');
        return null;
      }
    }

    final runtime = runtimeProvider.runtimeFor(workspace);
    RuntimeStatus? status;
    if (runtime != null) {
      try {
        status = await runtime.status();
      } catch (e) {
        debugPrint('Workspace runtime status failed: $e');
      }
    }
    final sandboxed =
        workspace.isRemote ||
        (runtime != null
            ? (status?.sandboxed ?? false)
            : (Platform.isAndroid || Platform.isIOS));

    final sessionDir = await AppDirectories.sessionDir(
      conversation.fileSessionId,
    );
    final skillsDir = await AppDirectories.getSkillsDirectory();
    final paths = sandboxed
        ? WorkspacePaths.sandboxed(
            workspaceHostRoot: hostRoot,
            sessionHostDir: sessionDir.path,
            skillsHostDir: skillsDir.path,
            externalMounts: await externalMounts?.resolveMounts() ?? const [],
            loadExternalMounts: externalMounts?.resolveMounts,
          )
        : WorkspacePaths.native(
            workspaceHostRoot: hostRoot,
            sessionHostDir: sessionDir.path,
            skillsHostDir: skillsDir.path,
          );

    await Directory(paths.tmpHostRoot).create(recursive: true);

    return WorkspaceToolContext(
      workspace: workspace,
      binding: binding,
      paths: paths,
      sessionDir: sessionDir,
      outputsDir: Directory(p.join(sessionDir.path, 'outputs')),
      conversationId: conversationId,
      assistantId: conversation.assistantId,
      chatScope: conversation.fileSessionId,
      runtimeStatus: status,
      runtimeRegistered: runtime != null,
    );
  }

  List<Map<String, dynamic>> buildToolDefinitions(WorkspaceToolContext ctx) {
    if (ctx.skillsOnly) {
      return [
        _fn(
          'read_file',
          [
            'Read a skill file as numbered lines. Use offset/limit to page through long files.',
            'Paths are limited to /skills/...',
          ],
          {
            'path': {
              'type': 'string',
              'description': 'Skill file path under /skills/...',
            },
            'offset': {
              'type': 'integer',
              'description': '1-based line number to start from.',
            },
            'limit': {
              'type': 'integer',
              'description': 'Maximum number of lines to return.',
            },
          },
          ['path'],
        ),
      ];
    }
    return definitions(
          shell: ctx.runtimeStatus?.shell,
          vocab: _pathVocab(ctx.paths),
          outputHint: ctx.paths.sandboxed
              ? '${WorkspacePaths.guestChat}/outputs/<id>.txt'
              : '${ctx.paths.sessionHostDir}/outputs/<id>.txt',
        )
        .where(
          (definition) =>
              _enabled(ctx, (definition['function'] as Map)['name'] as String),
        )
        .toList();
  }

  /// Shared schemas for execution and the ungated description editor.
  static List<Map<String, dynamic>> definitions({
    List<String> vocab = const ['/workspace', '/chat', '/skills', '/tmp'],
    String outputHint = '/chat/outputs/<id>.txt',
    DesktopShell? shell,
  }) {
    return [
      _fn(
        'shell',
        [
          _shellInstructions(shell),
          if (defaultTargetPlatform == TargetPlatform.android)
            _androidShellHint,
          'Use non-interactive flags (e.g. -y). Output is capped; long output is saved',
          'to $outputHint. Network is available on mobile sandboxes.',
          'Write description before command: the user sees it as the title of this step.',
        ],
        {
          'description': {
            'type': 'string',
            'description':
                'One short sentence in the user\'s language saying what this '
                'command does, in the active voice (e.g. "Install project '
                'dependencies"). No trailing period, no command text.',
          },
          'command': {
            'type': 'string',
            'description':
                'Shell command to run with ${_shellInvocation(shell)}.',
          },
          'cwd': {
            'type': 'string',
            'description':
                'Working directory in model path vocabulary (${vocab.join(', ')}).',
          },
          'timeout_seconds': {
            'type': 'integer',
            'description':
                'Command timeout in seconds (default 900, range 1-3600). '
                'Choose a longer timeout for package installs, downloads, builds, '
                'or other long-running commands. Values outside this range are clamped.',
            'default': 900,
            'minimum': 1,
            'maximum': 3600,
          },
        },
        ['description', 'command'],
      ),
      _fn(
        'read_file',
        [
          'Read a file as numbered lines. Use offset/limit to page through long files.',
          'Paths: ${vocab.join(', ')}.',
        ],
        {
          'path': {'type': 'string', 'description': 'File path to read.'},
          'offset': {
            'type': 'integer',
            'description': '1-based line number to start from.',
          },
          'limit': {
            'type': 'integer',
            'description': 'Maximum number of lines to return.',
          },
        },
        ['path'],
      ),
      _fn(
        'view_image',
        [
          'Inspect a local image or a direct public HTTP(S) image URL.',
          'Local paths: ${vocab.join(', ')}. Supports PNG, JPEG, GIF, WebP, and BMP; animated images use the first frame.',
          'Returns image content to inspect. Large images are resized to at most ${ToolImage.maxLongEdge} pixels on the longest edge.',
        ],
        {
          'path': {
            'type': 'string',
            'description': 'Local image file path or public HTTP(S) image URL.',
          },
        },
        ['path'],
      ),
      _fn(
        'write_file',
        [
          'Create or overwrite a file with the given content.',
          'Write to the workspace, chat, skills, and tmp directories, or to writable external mounts.',
        ],
        {
          'path': {'type': 'string', 'description': 'File path to write.'},
          'content': {'type': 'string', 'description': 'Full file contents.'},
        },
        ['path', 'content'],
      ),
      _fn(
        'edit_file',
        [
          'Replace old_string with new_string. Matching is whitespace-tolerant',
          '(exact, then line-trimmed, then block-anchor). old_string must match a',
          'unique location unless replace_all is true. Read the file before editing.',
        ],
        {
          'path': {'type': 'string', 'description': 'File path to edit.'},
          'old_string': {
            'type': 'string',
            'description': 'Exact or whitespace-tolerant text to find.',
          },
          'new_string': {'type': 'string', 'description': 'Replacement text.'},
          'replace_all': {
            'type': 'boolean',
            'description':
                'Replace every match instead of requiring a unique one.',
          },
        },
        ['path', 'old_string', 'new_string'],
      ),
      _fn(
        'list_dir',
        [
          'List directory entries. Directories are suffixed with /; files include size.',
          'Default path is the current workspace cwd.',
        ],
        {
          'path': {'type': 'string', 'description': 'Directory to list.'},
          'depth': {
            'type': 'integer',
            'description': 'How many directory levels to walk (default 1).',
          },
        },
        const [],
      ),
      _fn(
        'glob',
        [
          'Find files whose relative paths match a glob pattern (e.g. **/*.dart).',
        ],
        {
          'pattern': {
            'type': 'string',
            'description': 'Glob pattern to match.',
          },
          'path': {
            'type': 'string',
            'description': 'Directory to search (default: workspace root).',
          },
        },
        ['pattern'],
      ),
      _fn(
        'grep',
        [
          'Search file contents with a regex (falls back to a literal if invalid).',
        ],
        {
          'pattern': {
            'type': 'string',
            'description': 'Regex or literal to find.',
          },
          'path': {
            'type': 'string',
            'description':
                'File or directory to search (default: workspace root).',
          },
          'ignore_case': {
            'type': 'boolean',
            'description': 'Case-insensitive search.',
          },
          'limit': {
            'type': 'integer',
            'description': 'Maximum matches to return (default 100).',
          },
        },
        ['pattern'],
      ),
    ];
  }

  static String buildPromptFragment(
    WorkspaceToolContext ctx, {
    Iterable<String> environmentVariableNames = const [],
  }) {
    if (ctx.skillsOnly) return '';
    final paths = ctx.paths;
    final shell = ctx.runtimeStatus?.shell;
    final workspace = paths.sandboxed
        ? WorkspacePaths.guestWorkspace
        : paths.workspaceHostRoot;
    final chat = paths.sandboxed
        ? WorkspacePaths.guestChat
        : paths.sessionHostDir;
    final skills = paths.modelSkillsDir;
    final tmp = paths.sandboxed ? WorkspacePaths.guestTmp : paths.tmpHostRoot;
    // Expose session facts and file link formatting here. Per-tool
    // instructions (including the shell output path) belong in definitions().
    final buf = StringBuffer()
      ..writeln('<workspace>')
      ..writeln('Path zones:')
      ..writeln('- $workspace — project files (writable)')
      ..writeln('- $chat — this chat\'s attachments/ and outputs/ (writable)')
      ..writeln(
        '- $skills — shared skill library (writable). Use write_file to install '
        'skills and edit_file to update them when those tools are enabled. '
        'Save supporting files first, then write <name>/SKILL.md.',
      );
    if (paths.sandboxed) {
      final source = defaultTargetPlatform == TargetPlatform.iOS
          ? 'from iOS Files (e.g. Downloads or iCloud Drive)'
          : 'from Environment settings (on-device folders)';
      final readOnly = paths.externalMounts
          .where((mount) => mount.readOnly)
          .map((mount) => mount.guest)
          .join(', ');
      buf.writeln(
        '- ${ExternalMount.root}/<name>/ — user-mounted external folders '
        '$source, shared across workspaces. '
        'Names and availability vary: list ${ExternalMount.root}/ first for external/user files. '
        'File tools reject writes to read-only mounts; respect this in Shell too.'
        '${readOnly.isEmpty ? '' : ' Read-only: $readOnly.'}',
      );
    }
    buf
      ..writeln('- $tmp — scratch (writable, ephemeral)')
      ..writeln('cwd: ${ctx.cwd}')
      ..writeln(
        'The current tool definitions and workspace path permissions take '
        'precedence over descriptions of tool availability or path access '
        'in installed skills.',
      );
    if (ctx.workspace.isToolEnabled('shell') &&
        environmentVariableNames.isNotEmpty) {
      buf
        ..writeln()
        ..writeln(
          'User-configured environment variables are already injected: '
          '${environmentVariableNames.join(', ')}. '
          'Use ${shell?.environmentReference ?? (defaultTargetPlatform == TargetPlatform.windows ? 'the selected shell’s environment variable syntax' : r'$NAME')} references; '
          'do not print or attempt to discover their values.',
        );
    }
    buf
      ..writeln()
      ..writeln(
        'Cite files as [name](kelivo://workspace/rel/path), outputs as '
        'kelivo://chat/outputs/x.txt, images as ![alt](kelivo://workspace/plot.png). '
        'Percent-encode each path segment (spaces, non-ASCII); raw UTF-8 is also accepted. '
        'Shell results do not list written files: link or embed any file a '
        'command produced for the user.',
      )
      ..writeln()
      ..writeln(_engineLine(ctx));
    buf.write('</workspace>');
    return buf.toString();
  }

  Future<Object?> handle(
    WorkspaceToolContext ctx,
    String name,
    Map<String, dynamic> args, {
    required String toolCallId,
    ToolApprovalService? approvalService,
    String? conversationId,
  }) async {
    final environment =
        await loadEnvironment?.call() ?? EnvironmentExecutionConfig();
    final redactor = EnvironmentOutputRedactor(environment);
    final id = conversationId ?? ctx.conversationId;
    final access = WorkspaceFileAccess(
      paths: ctx.paths,
      skillsOnly: ctx.skillsOnly,
      arguments: args,
      permission: ToolCallPermission(
        toolName: name,
        toolCallId: toolCallId,
        conversationId: id,
        workspaceId: ctx.skillsOnly ? null : ctx.workspace.id,
        assistantId: ctx.assistantId,
        approvals: approvalService,
        stateChanges: permissionChanges,
        isEnabled: () => ctx.skillsOnly || _enabled(ctx, name),
        readState: () => readPermissionState != null && id != null
            ? readPermissionState!(id)
            : ToolPermissionState(
                mode: ctx.permissionMode,
                workspaceId: ctx.skillsOnly ? null : ctx.workspace.id,
                assistantId: ctx.assistantId,
              ),
      ),
    );
    final result = await _handle(
      ctx,
      name,
      args,
      toolCallId: toolCallId,
      approvalService: approvalService,
      conversationId: conversationId,
      environment: environment.variables,
      access: access,
    );
    final client = ClientToolResult.fromHandler(result);
    return redactor.redact(
      ClientToolResult(
        client.content,
        metadata: {
          ...?client.metadata,
          if (access.permission.byFullAccess) 'toolPermission': 'fullAccess',
        },
      ),
    );
  }

  Future<Object?> _handle(
    WorkspaceToolContext ctx,
    String name,
    Map<String, dynamic> args, {
    required String toolCallId,
    ToolApprovalService? approvalService,
    String? conversationId,
    required Map<String, String> environment,
    required WorkspaceFileAccess access,
  }) async {
    if (ctx.skillsOnly && name != 'read_file') {
      return _errorResult(
        tool: name,
        error: 'skills_only',
        message: 'Only read_file is available without a workspace',
      );
    }
    if (!ctx.skillsOnly && !_enabled(ctx, name)) {
      return _errorResult(
        tool: name,
        error: 'tool_disabled',
        message: 'This tool is disabled for the workspace',
      );
    }
    try {
      ToolCallCancellation.current?.throwIfCancelled();
      await ctx.paths.refreshExternalMounts();
      ToolCallCancellation.current?.throwIfCancelled();
      switch (name) {
        case 'shell':
          return await _handleShell(
            ctx,
            args,
            access: access,
            toolCallId: toolCallId,
            approvalService: approvalService,
            conversationId: conversationId,
            environment: environment,
          );
        case 'read_file':
          if (_useRemoteFileTool(ctx, args['path'])) {
            return await _handleRemoteReadFile(ctx, args, access);
          }
          return await _handleReadFile(ctx, args, access);
        case 'view_image':
          if (_useRemoteFileTool(ctx, args['path'], allowUrl: true)) {
            return await _handleRemoteViewImage(ctx, args, access);
          }
          return await _handleViewImage(ctx, args, access);
        case 'write_file':
          if (_useRemoteFileTool(ctx, args['path'])) {
            return await _handleRemoteWriteFile(
              ctx,
              args,
              access: access,
              conversationId: conversationId,
            );
          }
          return await _handleWriteFile(
            ctx,
            args,
            access: access,
            toolCallId: toolCallId,
            approvalService: approvalService,
            conversationId: conversationId,
          );
        case 'edit_file':
          if (_useRemoteFileTool(ctx, args['path'])) {
            return await _handleRemoteEditFile(
              ctx,
              args,
              access: access,
              conversationId: conversationId,
            );
          }
          return await _handleEditFile(
            ctx,
            args,
            access: access,
            toolCallId: toolCallId,
            approvalService: approvalService,
            conversationId: conversationId,
          );
        case 'list_dir':
          if (_useRemoteFileTool(ctx, args['path'] ?? ctx.cwd)) {
            return await _handleRemoteListDir(ctx, args, access);
          }
          return await _handleListDir(ctx, args, access);
        case 'glob':
          if (_useRemoteFileTool(ctx, args['path'])) {
            return await _handleRemoteGlob(ctx, args, access);
          }
          return await _handleGlob(ctx, args, access);
        case 'grep':
          if (_useRemoteFileTool(ctx, args['path'])) {
            return await _handleRemoteGrep(ctx, args, access);
          }
          return await _handleGrep(ctx, args, access);
        default:
          return _errorResult(
            tool: name,
            error: 'unknown_tool',
            message: 'Unknown workspace tool: $name',
          );
      }
    } on ToolPermissionException catch (e) {
      access.permission.byFullAccess = false;
      return _deniedResult(tool: name, error: e.code, message: e.message);
    } catch (e) {
      return _errorResult(
        tool: name,
        error: 'tool_failed',
        message: e.toString(),
      );
    }
  }

  static String? linkFor(
    ResolvedPath resolved, {
    required WorkspacePaths paths,
  }) {
    switch (resolved.zone) {
      case WorkspaceZone.workspace:
        final rel = WorkspacePaths.relativeToHostRoot(
          paths.workspaceHostRoot,
          resolved.hostPath,
        );
        if (rel == null) return null;
        return 'kelivo://workspace/${KelivoLink.encodePath(rel)}';
      case WorkspaceZone.chat:
        final rel = WorkspacePaths.relativeToHostRoot(
          paths.sessionHostDir,
          resolved.hostPath,
        );
        if (rel == null) return null;
        if (rel == 'attachments' ||
            rel == 'outputs' ||
            rel.startsWith('attachments/') ||
            rel.startsWith('outputs/')) {
          return 'kelivo://chat/${KelivoLink.encodePath(rel)}';
        }
        return 'kelivo://session/${KelivoLink.encodePath(rel)}';
      case WorkspaceZone.skills:
        final rel = WorkspacePaths.relativeToHostRoot(
          paths.skillsHostDir,
          resolved.hostPath,
        );
        if (rel == null) return null;
        return 'kelivo://skills/${KelivoLink.encodePath(rel)}';
      case WorkspaceZone.tmp:
        final rel = WorkspacePaths.relativeToHostRoot(
          paths.tmpHostRoot,
          resolved.hostPath,
        );
        return rel == null
            ? null
            : 'kelivo://tmp/${KelivoLink.encodePath(rel)}';
      case WorkspaceZone.external:
        for (final mount in paths.externalMounts) {
          final rel = WorkspacePaths.relativeToHostRoot(
            mount.host,
            resolved.hostPath,
          );
          if (rel != null && mount.externalId != null) {
            return 'kelivo://mounts/${Uri.encodeComponent(mount.externalId!)}${rel.isEmpty ? '' : '/${KelivoLink.encodePath(rel)}'}';
          }
        }
        return null;
      case WorkspaceZone.outside:
        return null;
    }
  }

  static WorkspaceToolFile _fileFor(
    WorkspaceToolContext ctx,
    ResolvedPath resolved, {
    WorkspaceFileRole role = WorkspaceFileRole.referenced,
    bool isDirectory = false,
  }) => WorkspaceToolFile(
    path: resolved.modelPath,
    link: linkFor(resolved, paths: ctx.paths),
    isDirectory: isDirectory,
    role: role,
    temporary: resolved.zone == WorkspaceZone.tmp,
  );

  static Future<List<WorkspaceToolFile>> _referencedFiles(
    WorkspaceToolContext ctx,
    Iterable<String> paths,
  ) async {
    final files = <WorkspaceToolFile>[];
    final seen = <String>{};
    for (final path in paths.toSet()) {
      try {
        final resolved = await ctx.paths.resolveReal(path, cwd: ctx.cwd);
        final file = _fileFor(
          ctx,
          resolved,
          isDirectory: await FileSystemEntity.isDirectory(resolved.hostPath),
        );
        if (seen.add(file.identity)) files.add(file);
      } on PathResolutionException {
        files.add(WorkspaceToolFile(path: path));
      } on FileSystemException {
        files.add(WorkspaceToolFile(path: path));
      }
    }
    return files;
  }

  Future<Object?> _handleShell(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args, {
    required String toolCallId,
    ToolApprovalService? approvalService,
    String? conversationId,
    required Map<String, String> environment,
    required WorkspaceFileAccess access,
  }) async {
    const tool = 'shell';
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    var command = _stringArg(args, 'command');
    if (command.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'command is required',
      );
    }

    final runtime = runtimeProvider.runtimeFor(
      ctx.workspace,
      chatScope: ctx.chatScope,
    );
    RuntimeStatus? status = ctx.runtimeStatus;
    if (runtime != null && status == null) {
      try {
        status = await runtime.status();
      } catch (_) {}
    }
    if (runtime == null || status == null || !status.ready) {
      return _errorResult(
        tool: tool,
        error: 'environment_not_ready',
        message: status?.reason ?? 'Sandbox environment is not ready',
        instruction: status?.engine == 'process'
            ? 'tell the user to check Environment → Default shell'
            : 'tell the user to install/enable the sandbox environment in Settings → Workspace',
        meta: const WorkspaceToolMetadata(
          tool: tool,
          status: 'error',
          code: 'environment_not_ready',
        ),
      );
    }

    final sandboxed = ctx.workspace.isRemote || status.sandboxed;
    final needsApproval = ctx.workspace.shellNeedsApproval || !sandboxed;
    await Directory(ctx.paths.tmpHostRoot).create(recursive: true);
    if (ctx.workspace.isRemote) {
      try {
        await _syncSessionChatToRemote(ctx);
      } catch (error) {
        debugPrint('Remote attachment sync failed: $error');
      }
    }
    // Nothing asynchronous may come between this and the dispatch below: a
    // grant revoked in such a gap would still start the command.
    await access.permission.authorize(needed: needsApproval, arguments: args);

    final timeoutSeconds = (_intArg(args, 'timeout_seconds') ?? 900).clamp(
      1,
      3600,
    );
    final requestedCwd = _stringArg(args, 'cwd', fallback: ctx.cwd);
    final cwd = ctx.workspace.isRemote
        ? _remoteModelPath(ctx, requestedCwd)
        : ctx.paths.normalizeCwd(requestedCwd);
    final env = <String, String>{
      if (!sandboxed) ...Platform.environment,
      'NO_COLOR': '1',
      'CI': 'true',
      'PAGER': 'cat',
      'TERM': 'dumb',
      'LANG': 'C.UTF-8',
      'HOME': sandboxed ? '/root' : (Platform.environment['HOME'] ?? ''),
      for (final name in ['TMPDIR', 'TMP', 'TEMP'])
        name: sandboxed ? '/tmp' : ctx.paths.tmpHostRoot,
      ...environment,
    };

    if (runtime.supportsRtkRewrite) {
      // Approval covered the command the model wrote. The rewrite runs after
      // it and only maps that command to its RTK-filtered form.
      cancellation?.throwIfCancelled();
      if (runtime case final RtkProvisioningRuntime provisioner) {
        try {
          await provisioner.prepareRtkRewrite();
        } catch (_) {
          // An install problem must not block the command.
        }
      }
      cancellation?.throwIfCancelled();
      command = await rewriteWithRtk(
        runtime: runtime,
        command: command,
        cwd: cwd,
        env: env,
        shell: ctx.runtimeStatus?.shell,
        isCancelled: cancellation?.isCancelled,
      );
      cancellation?.throwIfCancelled();
    }

    final runtimeRunId = const Uuid().v4();
    final run = registry.start(
      toolCallId,
      tool,
      command: command,
      conversationId: conversationId ?? ctx.conversationId,
      runtimeRunId: runtimeRunId,
    );

    CommandExited? exited;
    Object? executionError;
    void Function()? unregisterCancellation;
    try {
      cancellation?.throwIfCancelled();
      unregisterCancellation = cancellation?.onCancel(() {
        unawaited(runtime.cancel(runtimeRunId));
      });
      await for (final event in runtime.run(
        CommandRequest(
          runId: runtimeRunId,
          isCancelled: cancellation?.isCancelled,
          command: command,
          shell: ctx.runtimeStatus?.shell,
          cwd: cwd,
          timeout: Duration(seconds: timeoutSeconds),
          env: env,
          mounts: ctx.paths.mounts,
        ),
      )) {
        switch (event) {
          case CommandStarted():
            break;
          case CommandOutput(:final kind, :final bytes):
            if (kind == OutputStreamKind.stdout) {
              run.appendStdout(bytes);
            } else {
              run.appendStderr(bytes);
            }
          case CommandExited():
            exited = event;
        }
      }
    } catch (e) {
      executionError = e;
    } finally {
      unregisterCancellation?.call();
      // A failed or cancelled command may still have changed skills.
      await _refreshSkills();
    }

    final runStatus = executionError != null || exited == null
        ? ToolRunStatus.failed
        : exited.cancelled
        ? ToolRunStatus.cancelled
        : exited.timedOut
        ? ToolRunStatus.timedOut
        : exited.exitCode == 0
        ? ToolRunStatus.succeeded
        : ToolRunStatus.failed;
    run.complete(
      status: runStatus,
      exitCode: exited?.exitCode,
      retainUntilHandoff: true,
    );
    try {
      final stdout = run.stdoutSoFar;
      final stderr = run.stderrSoFar;

      if (executionError != null || exited == null) {
        return _errorResult(
          tool: tool,
          error: 'shell_failed',
          message:
              executionError?.toString() ??
              'Command ended without an exit event',
          meta: WorkspaceToolMetadata(
            tool: tool,
            status: 'error',
            code: 'shell_failed',
            command: command,
            stdoutPreview: stdout,
            stderrPreview: stderr,
          ),
        );
      }

      if (ctx.workspace.isRemote) {
        try {
          await _syncRemoteChatOutputsToLocal(ctx);
        } catch (error) {
          debugPrint('Remote output sync failed: $error');
        }
      }
      final offload = await ToolOutputOffloader.maybeOffload(
        runId: runtimeRunId,
        stdout: stdout,
        stderr: stderr,
        outputsDir: ctx.outputsDir,
      );
      final payload = _shellPayload(offload.modelText);
      payload['exit_code'] = exited.exitCode;
      payload['duration_ms'] = exited.duration.inMilliseconds;
      payload['timed_out'] = exited.timedOut;
      payload['cancelled'] = exited.cancelled;
      payload['interrupted'] = exited.interrupted;
      if (run.stdoutTruncated || run.stderrTruncated) {
        payload['truncated'] = true;
      }
      final files = <WorkspaceToolFile>[];
      if (offload.offloadHostPath != null) {
        final outputFile = ctx.paths.toModelPath(offload.offloadHostPath!);
        payload['output_file'] = outputFile;
        payload['truncated'] = true;
        final resolved = await ctx.paths.resolveReal(outputFile, cwd: cwd);
        files.add(_fileFor(ctx, resolved, role: WorkspaceFileRole.log));
      }

      final metaStatus = exited.timedOut
          ? 'timeout'
          : exited.cancelled
          ? 'cancelled'
          : 'ok';
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: metaStatus,
        command: command,
        exitCode: exited.exitCode,
        durationMs: exited.duration.inMilliseconds,
        timedOut: exited.timedOut,
        cancelled: exited.cancelled,
        interrupted: exited.interrupted,
        stdoutPreview: utf16SafeCut(stdout, _previewLimit, keepTail: true),
        stderrPreview: utf16SafeCut(stderr, _previewLimit, keepTail: true),
        files: files,
        truncated: payload['truncated'] == true,
      );
      await _markToolsUsed(
        ctx,
        conversationId: conversationId,
        status: metaStatus,
      );
      return ClientToolResult(jsonEncode(payload), metadata: meta.toJson());
    } finally {
      // Model output and metadata now own immutable strings (or the offloaded
      // file). Only now may the registry evict this completed execution.
      run.finishHandoff();
    }
  }

  Future<String> _snapshotImage(ToolImage image) async {
    ToolCallCancellation.current?.throwIfCancelled();
    final imagesDir = await AppDirectories.getImagesDirectory();
    await imagesDir.create(recursive: true);
    final extension = image.mime == 'image/png' ? 'png' : 'jpg';
    final snapshot = File(
      p.join(imagesDir.path, 'view_image_${const Uuid().v4()}.$extension'),
    );
    await snapshot.writeAsBytes(image.bytes);
    return SandboxPathResolver.canonicalize(snapshot.path);
  }

  Future<Object?> _handleViewImage(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args,
    WorkspaceFileAccess access,
  ) async {
    const tool = 'view_image';
    final path = args['path'];
    if (path is! String || path.trim().isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'path must be a non-empty string',
      );
    }
    try {
      final url = Uri.tryParse(path.trim());
      ResolvedPath? resolved;
      final ToolImage image;
      if (url != null &&
          url.hasAuthority &&
          (url.isScheme('http') || url.isScheme('https'))) {
        final bytes = await downloadWorkspaceImage(
          url,
          checkAccess: access.permission.check,
        );
        image = await ToolImage.fromNetworkBytes(bytes);
        access.permission.check();
      } else {
        resolved = await access.resolve(path, ctx.cwd);
        ToolCallCancellation.current?.throwIfCancelled();
        if (ctx.paths.sandboxed && resolved.zone == WorkspaceZone.outside) {
          throw const PathResolutionException('Path is outside sandbox zones');
        }
        image = await ToolImage.read(resolved.hostPath);
      }
      ToolCallCancellation.current?.throwIfCancelled();
      final uri = await _snapshotImage(image);
      await _markToolsUsed(
        ctx,
        conversationId: ctx.conversationId,
        status: 'ok',
      );
      return ClientToolResult(
        'Image (${image.width} x ${image.height}).\n![](${encodeMarkdownImageDestination(uri)})',
        metadata: {
          ...WorkspaceToolMetadata(
            tool: tool,
            status: 'ok',
            path: resolved?.modelPath ?? path.trim(),
            files: [if (resolved != null) _fileFor(ctx, resolved)],
          ).toJson(),
          kMcpResultMetadataKey: mcpResultMetadata([uri]),
        },
      );
    } on ToolImageException catch (e) {
      return _errorResult(
        tool: tool,
        error: 'view_image_failed',
        message: e.message,
      );
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    }
  }

  Future<Object?> _handleReadFile(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args,
    WorkspaceFileAccess access,
  ) async {
    const tool = 'read_file';
    final path = _stringArg(args, 'path');
    if (path.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'path is required',
      );
    }
    try {
      final resolved = await access.resolve(path, ctx.cwd);
      if (ctx.skillsOnly && resolved.zone != WorkspaceZone.skills) {
        return _errorResult(
          tool: tool,
          error: 'path_outside_skills',
          message: 'read_file is limited to /skills in skills-only mode',
        );
      }
      final result = await HostFileTools(ctx.paths, access: access).readFile(
        path,
        offset: _intArg(args, 'offset'),
        limit: _intArg(args, 'limit'),
        cwd: ctx.cwd,
      );
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        path: resolved.modelPath,
        files: [_fileFor(ctx, resolved)],
      );
      if (result.imageBytes != null) {
        final uri = await _snapshotImage(
          await ToolImage.fromBytes(result.imageBytes!),
        );
        await _maybeNoteSkillRead(ctx, resolved);
        await _markToolsUsed(
          ctx,
          conversationId: ctx.conversationId,
          status: 'ok',
        );
        return ClientToolResult(
          '![](${encodeMarkdownImageDestination(uri)})',
          metadata: <String, dynamic>{
            ...meta.toJson(),
            kMcpResultMetadataKey: mcpResultMetadata([uri]),
          },
        );
      }
      if (result.binary) {
        await _maybeNoteSkillRead(ctx, resolved);
        await _markToolsUsed(
          ctx,
          conversationId: ctx.conversationId,
          status: 'ok',
        );
        return ClientToolResult(
          jsonEncode(<String, Object?>{
            'binary': true,
            'hex_preview': result.hexPreview ?? '',
          }),
          metadata: meta.toJson(),
        );
      }
      final text = result.text ?? '';
      final content = result.nextOffset == null
          ? text
          : '$text(more lines: use offset=${result.nextOffset})';
      await _maybeNoteSkillRead(ctx, resolved);
      await _markToolsUsed(
        ctx,
        conversationId: ctx.conversationId,
        status: 'ok',
      );
      return ClientToolResult(content, metadata: meta.toJson());
    } on HostFileException catch (e) {
      return _errorResult(tool: tool, error: 'read_failed', message: e.message);
    } on PathResolutionException catch (e) {
      if (ctx.skillsOnly) {
        return _errorResult(
          tool: tool,
          error: 'path_outside_skills',
          message: e.message,
        );
      }
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    }
  }

  Future<Object?> _handleWriteFile(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args, {
    required WorkspaceFileAccess access,
    required String toolCallId,
    ToolApprovalService? approvalService,
    String? conversationId,
  }) async {
    const tool = 'write_file';
    final path = _stringArg(args, 'path');
    if (path.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'path is required',
      );
    }
    final content = args.containsKey('content')
        ? args['content']?.toString() ?? ''
        : null;
    if (content == null) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'content is required',
      );
    }
    late final ResolvedPath resolved;
    try {
      resolved = await access.resolve(path, ctx.cwd, write: true);
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    }

    try {
      final changesSkillEntrypoint = _writesSkillEntrypoint(
        ctx,
        path,
        resolved,
      );
      final result = await HostFileTools(
        ctx.paths,
        access: access,
        checkCancelled: ToolCallCancellation.current?.throwIfCancelled,
      ).writeFile(path, content, cwd: ctx.cwd);
      await _refreshSkillsAfterWrite(resolved, changesSkillEntrypoint);
      final link = linkFor(resolved, paths: ctx.paths);
      final body = <String, Object?>{
        'ok': true,
        'path': resolved.modelPath,
        'bytes': result.bytes,
        'created': result.created,
        if (link != null) 'link': link,
      };
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        path: resolved.modelPath,
        files: [
          _fileFor(
            ctx,
            resolved,
            role: result.created
                ? WorkspaceFileRole.created
                : WorkspaceFileRole.modified,
          ),
        ],
        created: result.created,
        bytes: result.bytes,
      );
      await _markToolsUsed(ctx, conversationId: conversationId, status: 'ok');
      return ClientToolResult(jsonEncode(body), metadata: meta.toJson());
    } on HostFileException catch (e) {
      return _hostFileFailure(
        tool: tool,
        error: 'write_failed',
        message: e.message,
      );
    }
  }

  Future<Object?> _handleEditFile(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args, {
    required WorkspaceFileAccess access,
    required String toolCallId,
    ToolApprovalService? approvalService,
    String? conversationId,
  }) async {
    const tool = 'edit_file';
    final path = _stringArg(args, 'path');
    if (path.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'path is required',
      );
    }
    if (!args.containsKey('old_string') || !args.containsKey('new_string')) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'old_string and new_string are required',
      );
    }
    late final ResolvedPath resolved;
    try {
      resolved = await access.resolve(path, ctx.cwd, write: true);
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    }

    try {
      final changesSkillEntrypoint = _writesSkillEntrypoint(
        ctx,
        path,
        resolved,
      );
      final result =
          await HostFileTools(
            ctx.paths,
            access: access,
            checkCancelled: ToolCallCancellation.current?.throwIfCancelled,
          ).editFile(
            path,
            args['old_string']?.toString() ?? '',
            args['new_string']?.toString() ?? '',
            replaceAll: _boolArg(args, 'replace_all'),
            cwd: ctx.cwd,
          );
      if (result.changed) {
        await _refreshSkillsAfterWrite(resolved, changesSkillEntrypoint);
      }
      final link = linkFor(resolved, paths: ctx.paths);
      final body = <String, Object?>{
        'ok': true,
        'path': resolved.modelPath,
        'replacements': result.replacements,
        'strategy': result.strategy,
        'added': result.diff.added,
        'removed': result.diff.removed,
        if (link != null) 'link': link,
      };
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        path: resolved.modelPath,
        files: [
          _fileFor(
            ctx,
            resolved,
            role: result.changed
                ? WorkspaceFileRole.modified
                : WorkspaceFileRole.referenced,
          ),
        ],
        diff: result.diff.text,
        added: result.diff.added,
        removed: result.diff.removed,
        diffTruncated: result.diff.truncated,
        strategy: result.strategy,
      );
      await _markToolsUsed(ctx, conversationId: conversationId, status: 'ok');
      return ClientToolResult(jsonEncode(body), metadata: meta.toJson());
    } on HostFileException catch (e) {
      return _hostFileFailure(
        tool: tool,
        error: 'edit_failed',
        message: e.message,
      );
    }
  }

  Future<Object?> _handleListDir(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args,
    WorkspaceFileAccess access,
  ) async {
    const tool = 'list_dir';
    final path = _stringArg(args, 'path', fallback: ctx.cwd);
    try {
      final result = await HostFileTools(
        ctx.paths,
        access: access,
      ).listDir(path, depth: _intArg(args, 'depth') ?? 1, cwd: ctx.cwd);
      final lines = <String>[
        for (final entry in result.entries)
          entry.isDirectory ? '${entry.path}/' : '${entry.path}  ${entry.size}',
      ];
      if (result.truncated) lines.add('... truncated');
      ResolvedPath? resolved;
      try {
        resolved = await access.resolve(path, ctx.cwd);
      } catch (_) {}
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        path: resolved?.modelPath,
        files: await _referencedFiles(ctx, [
          if (resolved != null) resolved.modelPath,
          for (final entry in result.entries) entry.path,
        ]),
        filesTruncated: result.truncated,
        count: result.entries.length,
        truncated: result.truncated,
      );
      await _markToolsUsed(
        ctx,
        conversationId: ctx.conversationId,
        status: 'ok',
      );
      return ClientToolResult(lines.join('\n'), metadata: meta.toJson());
    } on HostFileException catch (e) {
      return _errorResult(tool: tool, error: 'list_failed', message: e.message);
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    }
  }

  Future<Object?> _handleGlob(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args,
    WorkspaceFileAccess access,
  ) async {
    const tool = 'glob';
    final pattern = _stringArg(args, 'pattern');
    if (pattern.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'pattern is required',
      );
    }
    try {
      final result = await HostFileTools(
        ctx.paths,
        access: access,
      ).glob(pattern, path: _optionalString(args, 'path'), cwd: ctx.cwd);
      final lines = List<String>.from(result.paths);
      if (result.truncated) lines.add('... truncated');
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        files: await _referencedFiles(ctx, result.paths),
        filesTruncated: result.truncated,
        count: result.paths.length,
        truncated: result.truncated,
      );
      await _markToolsUsed(
        ctx,
        conversationId: ctx.conversationId,
        status: 'ok',
      );
      return ClientToolResult(lines.join('\n'), metadata: meta.toJson());
    } on HostFileException catch (e) {
      return _errorResult(tool: tool, error: 'glob_failed', message: e.message);
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    }
  }

  Future<Object?> _handleGrep(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args,
    WorkspaceFileAccess access,
  ) async {
    const tool = 'grep';
    final pattern = _stringArg(args, 'pattern');
    if (pattern.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'pattern is required',
      );
    }
    try {
      final result = await HostFileTools(ctx.paths, access: access).grep(
        pattern,
        path: _optionalString(args, 'path'),
        cwd: ctx.cwd,
        ignoreCase: _boolArg(args, 'ignore_case'),
        limit: _intArg(args, 'limit') ?? HostFileTools.defaultGrepLimit,
      );
      final lines = [for (final match in result.matches) match.display];
      if (result.truncated) lines.add('... truncated');
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        files: await _referencedFiles(
          ctx,
          result.matches.map((match) => match.path),
        ),
        filesTruncated: result.truncated,
        count: result.matches.length,
        truncated: result.truncated,
      );
      await _markToolsUsed(
        ctx,
        conversationId: ctx.conversationId,
        status: 'ok',
      );
      return ClientToolResult(lines.join('\n'), metadata: meta.toJson());
    } on HostFileException catch (e) {
      return _errorResult(tool: tool, error: 'grep_failed', message: e.message);
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    }
  }

  Future<void> _markToolsUsed(
    WorkspaceToolContext ctx, {
    String? conversationId,
    required String status,
  }) async {
    if (ctx.skillsOnly) return;
    if (status != 'ok') return;
    if (ctx.binding.toolsUsed) return;
    final id = conversationId ?? ctx.conversationId;
    if (id == null || id.isEmpty) return;
    try {
      await updateConversationExtras?.call(id, (extras) {
        final current = WorkspaceBinding.fromExtras(extras);
        if (current.workspaceId != ctx.binding.workspaceId) return extras;
        return WorkspaceBinding(
          workspaceId: current.workspaceId,
          cwd: current.cwd,
          toolsUsed: true,
        ).applyTo(extras);
      });
      await touchLastUsed?.call(ctx.workspace.id);
    } catch (e) {
      debugPrint('Failed to mark workspace tools used: $e');
    }
  }

  static ClientToolResult _errorResult({
    required String tool,
    required String error,
    required String message,
    String? instruction,
    WorkspaceToolMetadata? meta,
  }) {
    return ClientToolResult(
      jsonEncode(<String, Object?>{
        'type': 'tool_error',
        'error': error,
        'message': message,
        'tool': tool,
        if (instruction != null) 'instruction': instruction,
      }),
      metadata:
          (meta ??
                  WorkspaceToolMetadata(
                    tool: tool,
                    status: 'error',
                    code: error,
                  ))
              .toJson(),
    );
  }

  static ClientToolResult _deniedResult({
    required String tool,
    required String error,
    required String message,
    String? path,
  }) {
    return ClientToolResult(
      jsonEncode(<String, Object?>{
        'type': 'tool_error',
        'error': error,
        'message': message,
        'tool': tool,
      }),
      metadata: WorkspaceToolMetadata(
        tool: tool,
        status: 'denied',
        code: error,
        path: path,
      ).toJson(),
    );
  }

  static ClientToolResult _hostFileFailure({
    required String tool,
    required String error,
    required String message,
  }) {
    return ClientToolResult(
      jsonEncode(<String, Object?>{'error': error, 'message': message}),
      metadata: WorkspaceToolMetadata(
        tool: tool,
        status: 'error',
        code: error,
      ).toJson(),
    );
  }

  static Map<String, dynamic> _fn(
    String name,
    List<String> description,
    Map<String, dynamic> properties,
    List<String> required,
  ) {
    return <String, dynamic>{
      'type': 'function',
      'function': <String, dynamic>{
        'name': name,
        if (name == 'view_image') 'strict': false,
        'description': description.join(' '),
        'parameters': <String, dynamic>{
          'type': 'object',
          'properties': properties,
          if (name == 'view_image') 'additionalProperties': false,
          if (required.isNotEmpty) 'required': required,
        },
      },
    };
  }

  static List<String> _pathVocab(WorkspacePaths paths) {
    if (paths.sandboxed) {
      return [
        WorkspacePaths.guestWorkspace,
        WorkspacePaths.guestChat,
        WorkspacePaths.guestSkills,
        WorkspacePaths.guestTmp,
        ExternalMount.root,
      ];
    }
    return [
      paths.workspaceHostRoot,
      paths.sessionHostDir,
      paths.skillsHostDir,
      paths.tmpHostRoot,
    ];
  }

  static String _engineLine(WorkspaceToolContext ctx) {
    final status = ctx.runtimeStatus;
    if (!ctx.runtimeRegistered || status == null || !status.ready) {
      if (status?.engine == 'process') {
        return 'Native shell unavailable — ask the user to check Environment > Default shell.';
      }
      return 'Sandbox environment not installed — `shell` will fail until the user installs it';
    }
    switch (status.engine) {
      case 'proot':
        return 'Engine: Linux (PRoot); check /etc/os-release for distro';
      case 'ish':
        return 'Engine: Alpine (iSH)';
      case 'microvm':
        return 'Engine: Linux (MicroVM); files and shell use the remote workspace';
      case 'process':
      case 'fake':
        return 'Engine: native shell';
      default:
        return 'Engine: ${status.engine}';
    }
  }

  static Map<String, dynamic> _shellPayload(String modelText) {
    final jsonLine = modelText.split('\n').first;
    try {
      final decoded = jsonDecode(jsonLine);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return <String, dynamic>{'stdout': modelText, 'stderr': ''};
  }

  bool _writesSkillEntrypoint(
    WorkspaceToolContext ctx,
    String path,
    ResolvedPath resolved,
  ) {
    if (refreshSkills == null) return false;
    bool isEntrypoint(String hostPath) {
      if (p.basename(hostPath).toLowerCase() != 'skill.md') return false;
      final relative = WorkspacePaths.relativeToHostRoot(
        ctx.paths.skillsHostDir,
        hostPath,
      );
      return relative != null && p.split(relative).length == 2;
    }

    return isEntrypoint(resolved.hostPath) ||
        (p.basename(path).toLowerCase() == 'skill.md' &&
            isEntrypoint(ctx.paths.resolve(path, cwd: ctx.cwd).hostPath));
  }

  Future<void> _refreshSkillsAfterWrite(
    ResolvedPath resolved,
    bool changesSkillEntrypoint,
  ) async {
    // A shell may have changed a linked entrypoint while the write was queued.
    if (changesSkillEntrypoint ||
        (isLinkedSkillEntrypoint?.call(resolved.hostPath) ?? false)) {
      await _refreshSkills();
    }
  }

  Future<void> _refreshSkills() async {
    try {
      await refreshSkills?.call();
    } catch (error) {
      debugPrint('Workspace skill refresh failed: $error');
    }
  }

  Future<void> _maybeNoteSkillRead(
    WorkspaceToolContext ctx,
    ResolvedPath resolved,
  ) async {
    if (onSkillRead == null) return;
    if (resolved.zone != WorkspaceZone.skills) return;
    final base = p.basename(resolved.hostPath.replaceAll('\\', '/'));
    final modelBase = p.posix.basename(
      resolved.modelPath.replaceAll('\\', '/'),
    );
    // Windows path canonicalization lowercases SKILL.md along with its parents.
    if (base.toLowerCase() != 'skill.md' &&
        modelBase.toLowerCase() != 'skill.md') {
      return;
    }
    final skillId = _skillIdUnderSkillsRoot(ctx, resolved);
    if (skillId == null || skillId.isEmpty) return;
    try {
      await onSkillRead!(skillId);
    } catch (e) {
      debugPrint('onSkillRead failed: $e');
    }
  }

  static String? _skillIdUnderSkillsRoot(
    WorkspaceToolContext ctx,
    ResolvedPath resolved,
  ) {
    final model = resolved.modelPath.replaceAll('\\', '/');
    const prefix = '${WorkspacePaths.guestSkills}/';
    if (model.startsWith(prefix)) {
      final rel = model.substring(prefix.length);
      if (rel.isEmpty) return null;
      return rel.split('/').first;
    }
    final rel = WorkspacePaths.relativeToHostRoot(
      ctx.paths.skillsHostDir,
      resolved.hostPath,
    );
    if (rel != null && rel.isNotEmpty) {
      return rel.replaceAll('\\', '/').split('/').first;
    }
    try {
      final root = p.canonicalize(
        Directory(ctx.paths.skillsHostDir).resolveSymbolicLinksSync(),
      );
      final host = p.canonicalize(
        File(resolved.hostPath).resolveSymbolicLinksSync(),
      );
      if (p.isWithin(root, host)) {
        return p
            .relative(host, from: root)
            .replaceAll('\\', '/')
            .split('/')
            .first;
      }
    } catch (_) {}
    return null;
  }

  static bool _useRemoteFileTool(
    WorkspaceToolContext ctx,
    Object? rawPath, {
    bool allowUrl = false,
  }) {
    if (!ctx.workspace.isRemote) return false;
    if (rawPath is! String || rawPath.trim().isEmpty) return true;
    final trimmed = rawPath.trim();
    if (allowUrl &&
        (trimmed.startsWith('http://') || trimmed.startsWith('https://'))) {
      return false;
    }
    final normalized = _lexicalModelPath(ctx, trimmed);
    if (normalized == '/skills' || normalized.startsWith('/skills/')) {
      return false;
    }
    if (normalized == ExternalMount.root ||
        normalized.startsWith('${ExternalMount.root}/')) {
      return false;
    }
    return true;
  }

  static String _lexicalModelPath(WorkspaceToolContext ctx, String raw) {
    final base = ctx.cwd.startsWith('/') ? ctx.cwd : '/workspace';
    return p.posix.normalize(
      raw.startsWith('/') ? raw : p.posix.join(base, raw),
    );
  }

  static String _remoteModelPath(
    WorkspaceToolContext ctx,
    String raw, {
    bool allowEmpty = false,
  }) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      if (allowEmpty) return _remoteModelPath(ctx, ctx.cwd);
      throw const PathResolutionException('path must not be empty');
    }
    final normalized = _lexicalModelPath(ctx, trimmed);
    final allowed =
        normalized == '/workspace' ||
        normalized.startsWith('/workspace/') ||
        normalized == '/chat' ||
        normalized.startsWith('/chat/') ||
        normalized == '/tmp' ||
        normalized.startsWith('/tmp/');
    if (!allowed) {
      throw const PathResolutionException(
        'Path is outside the remote workspace sandbox',
      );
    }
    return normalized;
  }

  Future<MicroVmWorkspaceClient> _remoteClient(WorkspaceToolContext ctx) async {
    final provider = remoteWorkspaces;
    if (provider == null) {
      throw const RemoteWorkspaceException(
        code: 'not_configured',
        message: 'Remote workspace support is not registered in the app.',
      );
    }
    final remoteId = ctx.workspace.remoteWorkspaceId?.trim();
    if (remoteId == null || remoteId.isEmpty) {
      throw const RemoteWorkspaceException(
        code: 'not_configured',
        message: 'This workspace has no MicroVM workspace identifier.',
      );
    }
    return provider.clientFor(remoteId, chatScope: ctx.chatScope);
  }

  static String? _remoteLinkFor(String modelPath) {
    if (modelPath == '/workspace') return 'kelivo://workspace/';
    if (modelPath.startsWith('/workspace/')) {
      return Uri(
        scheme: 'kelivo',
        host: 'workspace',
        path: '/${modelPath.substring('/workspace/'.length)}',
      ).toString();
    }
    if (modelPath == '/chat') return 'kelivo://chat/';
    if (modelPath.startsWith('/chat/')) {
      return Uri(
        scheme: 'kelivo',
        host: 'chat',
        path: '/${modelPath.substring('/chat/'.length)}',
      ).toString();
    }
    return null;
  }

  static WorkspaceToolFile _remoteFile(
    String modelPath, {
    bool isDirectory = false,
    WorkspaceFileRole role = WorkspaceFileRole.referenced,
  }) {
    return WorkspaceToolFile(
      path: modelPath,
      link: _remoteLinkFor(modelPath),
      isDirectory: isDirectory,
      role: role,
    );
  }

  static List<WorkspaceToolFile> _remoteReferencedFiles(
    Iterable<String> paths, {
    bool directories = false,
  }) {
    final seen = <String>{};
    final files = <WorkspaceToolFile>[];
    for (final path in paths) {
      if (!seen.add(path)) continue;
      files.add(_remoteFile(path, isDirectory: directories));
    }
    return files;
  }

  Future<void> _ensureRemoteChatUpload(
    WorkspaceToolContext ctx,
    MicroVmWorkspaceClient client,
    String modelPath,
  ) async {
    if (!modelPath.startsWith('/chat/')) return;
    final relative = modelPath.substring('/chat/'.length);
    if (relative.isEmpty || relative.startsWith('outputs/')) return;
    final local = File(
      p.join(ctx.paths.sessionHostDir, p.joinAll(relative.split('/'))),
    );
    if (!await local.exists()) return;
    final stat = await client.stat(modelPath);
    if (stat.exists) return;
    await client.writeFileFromPath(modelPath, local);
  }

  Future<void> _syncRemoteChatOutputsToLocal(WorkspaceToolContext ctx) async {
    final client = await _remoteClient(ctx);
    final localRoot = ctx.paths.sessionHostDir;
    var downloaded = 0;
    Future<void> walk(String remoteDir, String relativeDir) async {
      if (downloaded >= 200) return;
      final listing = await client.list(remoteDir);
      for (final entry in listing.items) {
        if (downloaded >= 200) return;
        if (entry.name.endsWith('.part') || entry.name.startsWith('.')) {
          continue;
        }
        final childRemote = '$remoteDir/${entry.name}';
        final childRelative = relativeDir.isEmpty
            ? entry.name
            : '$relativeDir/${entry.name}';
        if (entry.isDir) {
          await walk(childRemote, childRelative);
          continue;
        }
        final local = File(p.joinAll([localRoot, ...childRelative.split('/')]));
        final stat = await local.stat();
        final remoteTime = entry.modTime;
        final localTime = stat.type == FileSystemEntityType.notFound
            ? null
            : stat.modified;
        if (localTime != null &&
            stat.size == entry.size &&
            (remoteTime == null || !localTime.isBefore(remoteTime))) {
          continue;
        }
        await local.parent.create(recursive: true);
        await client.downloadFile(childRemote, local);
        downloaded++;
      }
    }

    try {
      await walk('/chat/outputs', 'outputs');
    } on RemoteWorkspaceException catch (error) {
      if (!error.isNotFound) rethrow;
    }
  }

  Future<void> _syncSessionChatToRemote(WorkspaceToolContext ctx) async {
    if (!ctx.workspace.isRemote) return;
    final provider = remoteWorkspaces;
    if (provider == null) return;
    final root = Directory(ctx.paths.sessionHostDir);
    if (!await root.exists()) return;
    final client = await _remoteClient(ctx);
    var uploaded = 0;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relative = p
          .relative(entity.path, from: root.path)
          .replaceAll('\\', '/');
      if (relative.startsWith('outputs/') || relative.endsWith('.part')) {
        continue;
      }
      if (uploaded >= 200) break;
      final modelPath = '/chat/$relative';
      final localStat = await entity.stat();
      final remoteStat = await client.stat(modelPath);
      if (remoteStat.exists &&
          remoteStat.size == localStat.size &&
          remoteStat.modTime != null &&
          !remoteStat.modTime!.isBefore(localStat.modified.toUtc())) {
        continue;
      }
      await client.writeFileFromPath(modelPath, entity);
      uploaded++;
    }
  }

  Future<Object?> _handleRemoteReadFile(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args,
    WorkspaceFileAccess access,
  ) async {
    const tool = 'read_file';
    final rawPath = _stringArg(args, 'path');
    if (rawPath.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'path is required',
      );
    }
    try {
      await access.permission.authorize(needed: false, arguments: args);
      final path = _remoteModelPath(ctx, rawPath);
      final client = await _remoteClient(ctx);
      await _ensureRemoteChatUpload(ctx, client, path);
      final stat = await client.stat(path);
      if (!stat.exists) {
        return _errorResult(
          tool: tool,
          error: 'read_failed',
          message: 'file not found: $path',
        );
      }
      if (stat.isDir) {
        return _errorResult(
          tool: tool,
          error: 'read_failed',
          message: 'not a file: $path',
        );
      }
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        path: path,
        files: [_remoteFile(path)],
      );
      final lower = path.toLowerCase();
      final image =
          lower.endsWith('.png') ||
          lower.endsWith('.jpg') ||
          lower.endsWith('.jpeg') ||
          lower.endsWith('.gif') ||
          lower.endsWith('.webp') ||
          lower.endsWith('.bmp');
      if (image) {
        final bytes = await client.readFile(path);
        ToolCallCancellation.current?.throwIfCancelled();
        final toolImage = await ToolImage.fromBytes(bytes);
        final uri = await _snapshotImage(toolImage);
        await _markToolsUsed(
          ctx,
          conversationId: ctx.conversationId,
          status: 'ok',
        );
        return ClientToolResult(
          '![](${encodeMarkdownImageDestination(uri)})',
          metadata: <String, dynamic>{
            ...meta.toJson(),
            kMcpResultMetadataKey: mcpResultMetadata([uri]),
          },
        );
      }
      final probe = await client.readFile(
        path,
        limit: HostFileTools.binaryProbeBytes,
      );
      ToolCallCancellation.current?.throwIfCancelled();
      if (probe.contains(0)) {
        final shown = probe.length > 64 ? probe.sublist(0, 64) : probe;
        final hex = shown
            .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
            .join();
        await _markToolsUsed(
          ctx,
          conversationId: ctx.conversationId,
          status: 'ok',
        );
        return ClientToolResult(
          jsonEncode(<String, Object?>{'binary': true, 'hex_preview': hex}),
          metadata: meta.toJson(),
        );
      }
      final start = (_intArg(args, 'offset') ?? 1) < 1
          ? 1
          : (_intArg(args, 'offset') ?? 1);
      final pageLimitRaw = _intArg(args, 'limit');
      final pageLimit = pageLimitRaw == null
          ? null
          : (pageLimitRaw < 1 ? 1 : pageLimitRaw);
      // Read only enough leading bytes to satisfy the requested line page.
      // This avoids downloading large text files for small reads.
      const scanCapBytes = 8 << 20;
      const chunkBytes = 256 << 10;
      final targetLines = start + (pageLimit ?? 400) + 2;
      final builder = BytesBuilder(copy: false);
      var readOffset = 0;
      while (readOffset < stat.size && readOffset < scanCapBytes) {
        final remainingCap = scanCapBytes - readOffset;
        final wanted = remainingCap < chunkBytes ? remainingCap : chunkBytes;
        final chunk = await client.readFile(
          path,
          offset: readOffset,
          limit: wanted,
        );
        if (chunk.isEmpty) break;
        builder.add(chunk);
        readOffset += chunk.length;
        if ('\n'
                .allMatches(
                  utf8.decode(builder.toBytes(), allowMalformed: true),
                )
                .length >=
            targetLines) {
          break;
        }
        if (chunk.length < wanted) break;
      }
      final bytes = builder.takeBytes();
      ToolCallCancellation.current?.throwIfCancelled();
      final text = utf8.decode(bytes, allowMalformed: true);
      final lines = text
          .replaceAll('\r\n', '\n')
          .replaceAll('\r', '\n')
          .split('\n');
      if (text.endsWith('\n') && lines.isNotEmpty) lines.removeLast();
      final buffer = StringBuffer();
      var encodedBytes = 0;
      var included = 0;
      int? nextOffset;
      for (var lineNumber = start; lineNumber <= lines.length; lineNumber++) {
        if (pageLimit != null && included >= pageLimit) {
          nextOffset = lineNumber;
          break;
        }
        final rawLine = lines[lineNumber - 1];
        final prefix = '${lineNumber.toString().padLeft(6)}|';
        final lineBytes = utf8.encode(rawLine);
        final size = prefix.length + lineBytes.length + 1;
        if (encodedBytes + size > HostFileTools.readCapBytes && included > 0) {
          nextOffset = lineNumber;
          break;
        }
        const marker = ' [line truncated]';
        final truncated = size > HostFileTools.readCapBytes;
        final maxContent =
            HostFileTools.readCapBytes -
            prefix.length -
            1 -
            (truncated ? marker.length : 0);
        var end = lineBytes.length.clamp(0, maxContent < 0 ? 0 : maxContent);
        if (end < lineBytes.length) {
          while (end > 0 && (lineBytes[end] & 0xc0) == 0x80) {
            end--;
          }
        }
        final lineText = utf8.decode(lineBytes.sublist(0, end));
        final formatted = '$prefix$lineText${truncated ? marker : ''}\n';
        buffer.write(formatted);
        encodedBytes += utf8.encode(formatted).length;
        included++;
      }
      // A trailing newline creates a final empty split element. Match the
      // host reader by not showing an artificial last line for it.
      final content = nextOffset == null
          ? buffer.toString()
          : '${buffer.toString()}(more lines: use offset=$nextOffset)';
      await _markToolsUsed(
        ctx,
        conversationId: ctx.conversationId,
        status: 'ok',
      );
      return ClientToolResult(content, metadata: meta.toJson());
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    } on RemoteWorkspaceException catch (e) {
      return _errorResult(
        tool: tool,
        error: e.code == 'not_found' ? 'read_failed' : 'remote_error',
        message: e.message,
      );
    }
  }

  Future<Object?> _handleRemoteViewImage(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args,
    WorkspaceFileAccess access,
  ) async {
    const tool = 'view_image';
    final rawPath = _stringArg(args, 'path');
    if (rawPath.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'path must be a non-empty string',
      );
    }
    try {
      await access.permission.authorize(needed: false, arguments: args);
      final path = _remoteModelPath(ctx, rawPath);
      final client = await _remoteClient(ctx);
      await _ensureRemoteChatUpload(ctx, client, path);
      final stat = await client.stat(path);
      if (!stat.exists || stat.isDir) {
        return _errorResult(
          tool: tool,
          error: 'view_image_failed',
          message: stat.isDir ? 'path is a directory' : 'file not found',
        );
      }
      final bytes = await client.readFile(path);
      final image = await ToolImage.fromBytes(bytes);
      final uri = await _snapshotImage(image);
      await _markToolsUsed(
        ctx,
        conversationId: ctx.conversationId,
        status: 'ok',
      );
      return ClientToolResult(
        'Image (${image.width} x ${image.height}).\n![](${encodeMarkdownImageDestination(uri)})',
        metadata: {
          ...WorkspaceToolMetadata(
            tool: tool,
            status: 'ok',
            path: path,
            files: [_remoteFile(path)],
          ).toJson(),
          kMcpResultMetadataKey: mcpResultMetadata([uri]),
        },
      );
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    } on ToolImageException catch (e) {
      return _errorResult(
        tool: tool,
        error: 'view_image_failed',
        message: e.message,
      );
    } on RemoteWorkspaceException catch (e) {
      return _errorResult(
        tool: tool,
        error: 'view_image_failed',
        message: e.message,
      );
    }
  }

  Future<Object?> _handleRemoteWriteFile(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args, {
    required WorkspaceFileAccess access,
    String? conversationId,
  }) async {
    const tool = 'write_file';
    final rawPath = _stringArg(args, 'path');
    if (rawPath.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'path is required',
      );
    }
    if (!args.containsKey('content')) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'content is required',
      );
    }
    final content = args['content']?.toString() ?? '';
    try {
      await access.permission.authorize(needed: false, arguments: args);
      final path = _remoteModelPath(ctx, rawPath);
      final client = await _remoteClient(ctx);
      final before = await client.stat(path);
      if (before.exists && before.isDir) {
        return _errorResult(
          tool: tool,
          error: 'write_failed',
          message: 'path is a directory: $path',
        );
      }
      final bytes = utf8.encode(content);
      await client.writeFile(path, Uint8List.fromList(bytes));
      final link = _remoteLinkFor(path);
      final body = <String, Object?>{
        'ok': true,
        'path': path,
        'bytes': bytes.length,
        'created': !before.exists,
        if (link != null) 'link': link,
      };
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        path: path,
        files: [
          _remoteFile(
            path,
            role: before.exists
                ? WorkspaceFileRole.modified
                : WorkspaceFileRole.created,
          ),
        ],
        created: !before.exists,
        bytes: bytes.length,
      );
      await _markToolsUsed(ctx, conversationId: conversationId, status: 'ok');
      return ClientToolResult(jsonEncode(body), metadata: meta.toJson());
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    } on RemoteWorkspaceException catch (e) {
      return _errorResult(
        tool: tool,
        error: 'write_failed',
        message: e.message,
      );
    }
  }

  Future<Object?> _handleRemoteEditFile(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args, {
    required WorkspaceFileAccess access,
    String? conversationId,
  }) async {
    const tool = 'edit_file';
    final rawPath = _stringArg(args, 'path');
    if (rawPath.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'path is required',
      );
    }
    if (!args.containsKey('old_string') || !args.containsKey('new_string')) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'old_string and new_string are required',
      );
    }
    try {
      await access.permission.authorize(needed: false, arguments: args);
      final path = _remoteModelPath(ctx, rawPath);
      final client = await _remoteClient(ctx);
      final before = await client.stat(path);
      if (!before.exists || before.isDir) {
        return _errorResult(
          tool: tool,
          error: 'edit_failed',
          message: before.isDir
              ? 'path is a directory'
              : 'file not found: $path',
        );
      }
      String original;
      try {
        original = utf8.decode(await client.readFile(path));
      } on FormatException {
        return _errorResult(
          tool: tool,
          error: 'edit_failed',
          message: 'file is not valid UTF-8 text',
        );
      }
      final outcome = applyEdit(
        original: original,
        oldText: args['old_string']?.toString() ?? '',
        newText: args['new_string']?.toString() ?? '',
        replaceAll: _boolArg(args, 'replace_all'),
      );
      if (outcome is EditFailed) {
        return _errorResult(
          tool: tool,
          error: 'edit_failed',
          message: outcome.message,
        );
      }
      final applied = outcome as EditApplied;
      final diff = UnifiedDiff.compute(original, applied.updated, path: path);
      if (applied.replacements > 0 && applied.updated != original) {
        await client.writeFile(
          path,
          Uint8List.fromList(utf8.encode(applied.updated)),
        );
      }
      final link = _remoteLinkFor(path);
      final body = <String, Object?>{
        'ok': true,
        'path': path,
        'replacements': applied.replacements,
        'strategy': applied.strategy.id,
        'added': diff.added,
        'removed': diff.removed,
        if (link != null) 'link': link,
      };
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        path: path,
        files: [
          _remoteFile(
            path,
            role: applied.updated != original
                ? WorkspaceFileRole.modified
                : WorkspaceFileRole.referenced,
          ),
        ],
        diff: diff.text,
        added: diff.added,
        removed: diff.removed,
        diffTruncated: diff.truncated,
        strategy: applied.strategy.id,
      );
      await _markToolsUsed(ctx, conversationId: conversationId, status: 'ok');
      return ClientToolResult(jsonEncode(body), metadata: meta.toJson());
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    } on RemoteWorkspaceException catch (e) {
      return _errorResult(tool: tool, error: 'edit_failed', message: e.message);
    }
  }

  Future<Object?> _handleRemoteListDir(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args,
    WorkspaceFileAccess access,
  ) async {
    const tool = 'list_dir';
    final rawPath = _stringArg(args, 'path', fallback: ctx.cwd);
    try {
      await access.permission.authorize(needed: false, arguments: args);
      final path = _remoteModelPath(ctx, rawPath);
      final client = await _remoteClient(ctx);
      final depth = (_intArg(args, 'depth') ?? 1).clamp(1, 6);
      final result = await _remoteWalkDirectory(client, path, depth);
      final lines = <String>[
        for (final entry in result.entries)
          entry.isDirectory ? '${entry.path}/' : '${entry.path}  ${entry.size}',
      ];
      if (result.truncated) lines.add('... truncated');
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        path: path,
        files: _remoteReferencedFiles([
          path,
          for (final entry in result.entries) entry.path,
        ]),
        filesTruncated: result.truncated,
        count: result.entries.length,
        truncated: result.truncated,
      );
      await _markToolsUsed(
        ctx,
        conversationId: ctx.conversationId,
        status: 'ok',
      );
      return ClientToolResult(lines.join('\n'), metadata: meta.toJson());
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    } on RemoteWorkspaceException catch (e) {
      return _errorResult(tool: tool, error: 'list_failed', message: e.message);
    }
  }

  Future<({List<_RemoteListEntry> entries, bool truncated})>
  _remoteWalkDirectory(
    MicroVmWorkspaceClient client,
    String root,
    int depth,
  ) async {
    final entries = <_RemoteListEntry>[];
    final truncated = await _remoteWalkInto(client, root, root, depth, entries);
    return (entries: entries, truncated: truncated);
  }

  Future<bool> _remoteWalkInto(
    MicroVmWorkspaceClient client,
    String root,
    String directory,
    int remainingDepth,
    List<_RemoteListEntry> out,
  ) async {
    const listCap = 400;
    final listing = await client.list(directory);
    final items = listing.items.where((item) => !item.isSymlink).toList();
    items.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    var truncated = false;
    for (final item in items) {
      if (out.length >= listCap) return true;
      if (item.name.startsWith('.') && item.isDir) {
        // Hidden directories are still shown; recursion skips them below.
      }
      final modelPath = p.posix.join(directory, item.name);
      out.add(
        _RemoteListEntry(
          path: modelPath,
          isDirectory: item.isDir,
          size: item.size,
        ),
      );
      if (item.isDir && remainingDepth > 1 && !item.name.startsWith('.')) {
        truncated =
            await _remoteWalkInto(
              client,
              root,
              modelPath,
              remainingDepth - 1,
              out,
            ) ||
            truncated;
      }
    }
    return truncated || out.length >= listCap;
  }

  Future<Object?> _handleRemoteGlob(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args,
    WorkspaceFileAccess access,
  ) async {
    const tool = 'glob';
    final pattern = _stringArg(args, 'pattern');
    if (pattern.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'pattern is required',
      );
    }
    try {
      await access.permission.authorize(needed: false, arguments: args);
      var base = _remoteModelPath(
        ctx,
        _optionalString(args, 'path') ?? ctx.cwd,
        allowEmpty: true,
      );
      var patternForAgent = pattern;
      if (pattern.startsWith('/')) {
        final normalized = p.posix.normalize(pattern);
        if (normalized.startsWith('/workspace/') ||
            normalized == '/workspace' ||
            normalized.startsWith('/chat/') ||
            normalized == '/chat' ||
            normalized.startsWith('/tmp/') ||
            normalized == '/tmp') {
          base = normalized.split('/').take(2).join('/');
          patternForAgent = normalized.length <= base.length
              ? '**/*'
              : normalized.substring(base.length + 1);
        } else {
          throw const PathResolutionException(
            'Glob pattern is outside the remote workspace sandbox',
          );
        }
      }
      final client = await _remoteClient(ctx);
      final result = await client.glob(patternForAgent, path: base);
      final lines = List<String>.from(result.matches);
      if (result.truncated) lines.add('... truncated');
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        files: _remoteReferencedFiles(result.matches),
        filesTruncated: result.truncated,
        count: result.matches.length,
        truncated: result.truncated,
      );
      await _markToolsUsed(
        ctx,
        conversationId: ctx.conversationId,
        status: 'ok',
      );
      return ClientToolResult(lines.join('\n'), metadata: meta.toJson());
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    } on RemoteWorkspaceException catch (e) {
      return _errorResult(tool: tool, error: 'glob_failed', message: e.message);
    }
  }

  Future<Object?> _handleRemoteGrep(
    WorkspaceToolContext ctx,
    Map<String, dynamic> args,
    WorkspaceFileAccess access,
  ) async {
    const tool = 'grep';
    final pattern = _stringArg(args, 'pattern');
    if (pattern.isEmpty) {
      return _errorResult(
        tool: tool,
        error: 'invalid_arguments',
        message: 'pattern is required',
      );
    }
    try {
      await access.permission.authorize(needed: false, arguments: args);
      final path = _remoteModelPath(
        ctx,
        _optionalString(args, 'path') ?? ctx.cwd,
        allowEmpty: true,
      );
      final client = await _remoteClient(ctx);
      final limit = _intArg(args, 'limit') ?? HostFileTools.defaultGrepLimit;
      final result = await client.grep(
        pattern,
        path: path,
        caseInsensitive: _boolArg(args, 'ignore_case'),
        maxResults: limit < 1 ? 1 : limit,
      );
      final paths = <String>[];
      final seen = <String>{};
      final lines = <String>[];
      for (final match in result.matches) {
        lines.add('${match.path}:${match.lineNumber}: ${match.line}');
        if (seen.add(match.path)) paths.add(match.path);
      }
      if (result.truncated) lines.add('... truncated');
      if (result.skippedLongLines > 0) {
        lines.add('... skipped ${result.skippedLongLines} line(s) over 1 MiB');
      }
      if (result.skippedFiles > 0) {
        lines.add('... skipped ${result.skippedFiles} file(s) over 8 MiB');
      }
      final meta = WorkspaceToolMetadata(
        tool: tool,
        status: 'ok',
        files: _remoteReferencedFiles(paths),
        filesTruncated: result.truncated,
        count: result.matches.length,
        truncated: result.truncated,
      );
      await _markToolsUsed(
        ctx,
        conversationId: ctx.conversationId,
        status: 'ok',
      );
      return ClientToolResult(lines.join('\n'), metadata: meta.toJson());
    } on PathResolutionException catch (e) {
      return _errorResult(tool: tool, error: 'path_error', message: e.message);
    } on RemoteWorkspaceException catch (e) {
      return _errorResult(tool: tool, error: 'grep_failed', message: e.message);
    }
  }

  static String _stringArg(
    Map<String, dynamic> args,
    String key, {
    String fallback = '',
  }) {
    final value = args[key];
    if (value == null) return fallback;
    return value.toString();
  }

  static String? _optionalString(Map<String, dynamic> args, String key) {
    final value = args[key];
    if (value == null) return null;
    final text = value.toString();
    return text.isEmpty ? null : text;
  }

  static int? _intArg(Map<String, dynamic> args, String key) {
    final value = args[key];
    if (value == null) return null;
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value.toString());
  }

  static bool _boolArg(Map<String, dynamic> args, String key) {
    final value = args[key];
    if (value is bool) return value;
    if (value is String) return value.toLowerCase() == 'true';
    return false;
  }
}

class _RemoteListEntry {
  const _RemoteListEntry({
    required this.path,
    required this.isDirectory,
    required this.size,
  });

  final String path;
  final bool isDirectory;
  final int size;
}
