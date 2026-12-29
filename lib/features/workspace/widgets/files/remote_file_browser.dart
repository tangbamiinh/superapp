import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../../../core/providers/remote_workspace_provider.dart';
import '../../../../core/services/remote_workspace/microvm_errors.dart';
import '../../../../core/services/remote_workspace/microvm_models.dart';
import '../../../../core/services/remote_workspace/microvm_workspace_client.dart';
import '../../../../icons/lucide_adapter.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/snackbar.dart';
import '../../../../utils/app_directories.dart';
import '../preview/file_preview.dart';
import 'package:Kelivo/features/chat/widgets/workspace_tool_ui.dart'
    show workspaceFileTypeIcon;

/// File browser for a workspace stored in a remote MicroVM.
///
/// Paths are relative to the remote `/workspace` root. All mutations go to the
/// agent; the local disk is used only as a read-only preview/download cache.
class RemoteFileBrowser extends StatefulWidget {
  const RemoteFileBrowser({
    super.key,
    required this.workspaceId,
    required this.remoteWorkspaceId,
    this.initialRelativePath = '',
  });

  final String workspaceId;
  final String remoteWorkspaceId;
  final String initialRelativePath;

  @override
  State<RemoteFileBrowser> createState() => _RemoteFileBrowserState();
}

class _RemoteFileBrowserState extends State<RemoteFileBrowser> {
  List<RemoteWorkspaceEntry> _entries = const [];
  String _relativePath = '';
  bool _loading = true;
  bool _showHidden = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _relativePath = widget.initialRelativePath
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    _load();
  }

  String get _remotePath =>
      _relativePath.isEmpty ? '/workspace' : '/workspace/$_relativePath';

  Future<MicroVmWorkspaceClient> _client() => context
      .read<RemoteWorkspaceProvider>()
      .clientFor(widget.remoteWorkspaceId);

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final client = await _client();
      final listing = await client.list(_remotePath);
      if (!mounted) return;
      setState(() {
        _entries = listing.items;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error is RemoteWorkspaceException
            ? error.message
            : error.toString();
        _loading = false;
      });
    }
  }

  Future<void> _runMutation(Future<void> Function() action) async {
    try {
      await action();
      await _load();
    } catch (error) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context)!;
      final text = error is RemoteWorkspaceException
          ? error.message
          : error.toString();
      showAppSnackBar(
        context,
        message: l10n.workspaceFilesOperationFailed(text),
        type: NotificationType.error,
      );
    }
  }

  void _openDirectory(String relative) {
    setState(() {
      _relativePath = relative;
    });
    _load();
  }

  void _goUp() {
    if (_relativePath.isEmpty) return;
    final parent = p.posix.dirname(_relativePath);
    _openDirectory(parent == '.' ? '' : parent);
  }

  String _childPath(String name) =>
      _relativePath.isEmpty ? name : '$_relativePath/$name';

  String _remoteChild(String name) => '/workspace/${_childPath(name)}';

  Iterable<RemoteWorkspaceEntry> get _visibleEntries sync* {
    final list = _entries.where((e) {
      if (_showHidden) return true;
      return !p.posix.basename(e.name).startsWith('.');
    }).toList();
    list.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    yield* list;
  }

  Future<String?> _askName(
    String title, {
    String initial = '',
    String? confirmLabel,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final controller = TextEditingController(text: initial);
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(hintText: l10n.workspaceFilesNameHint),
          onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l10n.workspaceFilesCancel),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: Text(confirmLabel ?? l10n.workspaceFilesCreate),
          ),
        ],
      ),
    );
    controller.dispose();
    if (result == null || result.isEmpty) return null;
    if (result.contains('/') || result == '.' || result == '..') {
      if (mounted) {
        showAppSnackBar(
          context,
          message: l10n.workspaceFilesInvalidName,
          type: NotificationType.error,
        );
      }
      return null;
    }
    return result;
  }

  Future<void> _newFolder() async {
    final l10n = AppLocalizations.of(context)!;
    final name = await _askName(l10n.workspaceFilesNewFolder);
    if (name == null) return;
    await _runMutation(() async => (await _client()).mkdir(_remoteChild(name)));
  }

  Future<void> _newFile() async {
    final l10n = AppLocalizations.of(context)!;
    final name = await _askName(l10n.workspaceFilesNewFile);
    if (name == null || !mounted) return;
    final controller = TextEditingController();
    final content = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(name),
        content: TextField(
          controller: controller,
          maxLines: 12,
          minLines: 6,
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l10n.workspaceFilesCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: Text(l10n.workspaceFilesCreate),
          ),
        ],
      ),
    );
    controller.dispose();
    if (content == null) return;
    await _runMutation(
      () async => (await _client()).writeFile(
        _remoteChild(name),
        Uint8List.fromList(utf8.encode(content)),
      ),
    );
  }

  Future<void> _upload() async {
    final result = await FilePicker.platform.pickFiles(allowMultiple: true);
    if (result == null || result.files.isEmpty) return;
    await _runMutation(() async {
      final client = await _client();
      for (final file in result.files) {
        final localPath = file.path;
        if (localPath == null) continue;
        final name = p.basename(localPath);
        await client.writeFileFromPath(_remoteChild(name), File(localPath));
      }
    });
  }

  Future<void> _rename(RemoteWorkspaceEntry entry) async {
    final l10n = AppLocalizations.of(context)!;
    final name = await _askName(
      l10n.workspaceFilesRename,
      initial: entry.name,
      confirmLabel: l10n.workspaceFilesRename,
    );
    if (name == null || name == entry.name) return;
    await _runMutation(
      () async => (await _client()).rename(
        _remoteChild(entry.name),
        _remoteChild(name),
      ),
    );
  }

  Future<void> _delete(RemoteWorkspaceEntry entry) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.workspaceFilesDeleteTitle),
        content: Text(
          entry.isDir
              ? l10n.workspaceFilesDeleteFolderMessage(entry.name)
              : l10n.workspaceFilesDeleteMessage(entry.name),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.workspaceFilesCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).colorScheme.error,
            ),
            child: Text(l10n.workspaceFilesDelete),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _runMutation(
      () async => (await _client()).delete(_remoteChild(entry.name)),
    );
  }

  Future<void> _copy(RemoteWorkspaceEntry entry) async {
    final stem = entry.isDir
        ? entry.name
        : p.posix.basenameWithoutExtension(entry.name);
    final ext = entry.isDir ? '' : p.posix.extension(entry.name);
    await _runMutation(
      () async => (await _client()).copy(
        _remoteChild(entry.name),
        _remoteChild('$stem copy$ext'),
      ),
    );
  }

  Future<void> _archive(RemoteWorkspaceEntry entry) async {
    await _runMutation(() async {
      final destination = '${entry.name}.zip';
      await (await _client()).zip(
        _remoteChild(entry.name),
        dest: _remoteChild(destination),
      );
    });
  }

  bool _isExcludedFolder(String candidate, String? excludePath) {
    if (excludePath == null || excludePath.isEmpty) return false;
    return candidate == excludePath || candidate.startsWith('$excludePath/');
  }

  Future<String?> _pickFolder(String title, {String? excludePath}) async {
    final l10n = AppLocalizations.of(context)!;
    var folder = '';
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final remotePath = folder.isEmpty
              ? '/workspace'
              : '/workspace/$folder';
          final selectionExcluded = _isExcludedFolder(folder, excludePath);
          return AlertDialog(
            title: Text(title),
            content: SizedBox(
              width: 420,
              height: 380,
              child: FutureBuilder<RemoteWorkspaceListing>(
                key: ValueKey(folder),
                future: _client().then((client) => client.list(remotePath)),
                builder: (context, snapshot) {
                  if (!snapshot.hasData) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  final folders = snapshot.data!.items.where((e) {
                    if (!e.isDir) return false;
                    final candidate = folder.isEmpty
                        ? e.name
                        : '$folder/${e.name}';
                    return !_isExcludedFolder(candidate, excludePath);
                  }).toList()..sort((a, b) => a.name.compareTo(b.name));
                  final child = folder.isEmpty ? null : p.posix.dirname(folder);
                  return ListView(
                    children: [
                      if (folder.isNotEmpty)
                        ListTile(
                          leading: const Icon(Lucide.Folder),
                          title: Text('..'),
                          onTap: () => setDialogState(
                            () => folder = child == '.' ? '' : child!,
                          ),
                        ),
                      if (folders.isEmpty)
                        Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(l10n.workspaceFilesEmpty),
                        ),
                      for (final item in folders)
                        ListTile(
                          leading: const Icon(Lucide.Folder),
                          title: Text(item.name),
                          onTap: () => setDialogState(
                            () => folder = folder.isEmpty
                                ? item.name
                                : '$folder/${item.name}',
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(l10n.workspaceFilesCancel),
              ),
              FilledButton(
                onPressed: selectionExcluded
                    ? null
                    : () => Navigator.of(dialogContext).pop(folder),
                child: Text(l10n.workspaceFilesSelectDirectory),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _move(RemoteWorkspaceEntry entry) async {
    final l10n = AppLocalizations.of(context)!;
    final target = await _pickFolder(
      l10n.workspaceFilesMoveTitle,
      excludePath: entry.isDir ? _childPath(entry.name) : null,
    );
    if (target == null) return;
    final destination = target == _relativePath
        ? _childPath(entry.name)
        : '$target/${entry.name}';
    if (target == _relativePath) return;
    await _runMutation(
      () async => (await _client()).rename(
        _remoteChild(entry.name),
        '/workspace/$destination',
      ),
    );
  }

  Future<void> _copyTo(RemoteWorkspaceEntry entry) async {
    final l10n = AppLocalizations.of(context)!;
    final target = await _pickFolder(
      l10n.workspaceFilesCopyHere,
      excludePath: entry.isDir ? _childPath(entry.name) : null,
    );
    if (target == null || target == _relativePath) return;
    final destination = target.isEmpty ? entry.name : '$target/${entry.name}';
    await _runMutation(
      () async => (await _client()).copy(
        _remoteChild(entry.name),
        '/workspace/$destination',
      ),
    );
  }

  Future<File> _downloadToCache(RemoteWorkspaceEntry entry) async {
    final cache = await AppDirectories.getCacheDirectory();
    final targetDir = Directory(
      p.join(cache.path, 'remote_workspaces', widget.workspaceId, 'downloads'),
    );
    await targetDir.create(recursive: true);
    final local = File(p.join(targetDir.path, entry.name));
    await (await _client()).downloadFile(_remoteChild(entry.name), local);
    return local;
  }

  Future<void> _preview(RemoteWorkspaceEntry entry) async {
    try {
      final local = await _downloadToCache(entry);
      if (!mounted) return;
      await showFilePreview(context, local, title: entry.name, readOnly: true);
    } catch (error) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context)!;
      final text = error is RemoteWorkspaceException
          ? error.message
          : error.toString();
      showAppSnackBar(
        context,
        message: l10n.workspaceFilesOperationFailed(text),
        type: NotificationType.error,
      );
    }
  }

  Future<void> _search() async {
    final l10n = AppLocalizations.of(context)!;
    final controller = TextEditingController();
    final query = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.workspaceFilesSearch),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(prefixIcon: Icon(Lucide.Search)),
          onSubmitted: (value) => Navigator.of(dialogContext).pop(value.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l10n.workspaceFilesCancel),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: Text(l10n.workspaceFilesConfirm),
          ),
        ],
      ),
    );
    controller.dispose();
    if (query == null || query.isEmpty) return;
    try {
      final result = await (await _client()).glob('**/*$query*');
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(l10n.workspaceFilesSearch),
          content: SizedBox(
            width: 460,
            height: 400,
            child: result.matches.isEmpty
                ? Center(child: Text(l10n.workspaceFilesEmpty))
                : ListView(
                    children: [
                      for (final match in result.matches)
                        ListTile(
                          leading: const Icon(Lucide.File),
                          title: Text(match),
                          onTap: () {
                            Navigator.of(dialogContext).pop();
                            final relative = match.startsWith('/workspace/')
                                ? match.substring('/workspace/'.length)
                                : match;
                            final directory = p.posix.dirname(relative);
                            _openDirectory(directory == '.' ? '' : directory);
                          },
                        ),
                    ],
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(l10n.workspaceFilesClose),
            ),
          ],
        ),
      );
    } catch (error) {
      if (!mounted) return;
      showAppSnackBar(
        context,
        message: l10n.workspaceFilesOperationFailed('$error'),
        type: NotificationType.error,
      );
    }
  }

  Widget _header(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
      child: Row(
        children: [
          IconButton(
            tooltip: l10n.workspaceFilesTabWorkspace,
            onPressed: _relativePath.isEmpty ? null : _goUp,
            icon: const Icon(Lucide.ArrowLeft),
          ),
          Expanded(
            child: Text(
              _relativePath.isEmpty
                  ? l10n.workspaceFilesTabWorkspace
                  : _relativePath,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
          IconButton(
            tooltip: l10n.workspaceFilesNewFolder,
            onPressed: _newFolder,
            icon: const Icon(Lucide.FolderPlus),
          ),
          IconButton(
            tooltip: l10n.workspaceFilesNewFile,
            onPressed: _newFile,
            icon: const Icon(Lucide.FilePlus),
          ),
          IconButton(
            tooltip: l10n.workspaceFilesImport,
            onPressed: _upload,
            icon: const Icon(Lucide.Upload),
          ),
          IconButton(
            tooltip: l10n.workspaceFilesRefresh,
            onPressed: _load,
            icon: const Icon(Lucide.RefreshCw),
          ),
          IconButton(
            tooltip: _showHidden
                ? l10n.workspaceFilesHideHidden
                : l10n.workspaceFilesShowHidden,
            onPressed: () => setState(() => _showHidden = !_showHidden),
            icon: const Icon(Lucide.Eye),
          ),
          IconButton(
            tooltip: l10n.workspaceFilesSearch,
            onPressed: _search,
            icon: const Icon(Lucide.Search),
          ),
        ],
      ),
    );
  }

  Widget _row(BuildContext context, RemoteWorkspaceEntry entry) {
    final l10n = AppLocalizations.of(context)!;
    final modified = entry.modTime == null
        ? ''
        : entry.modTime!.toLocal().toString().substring(0, 16);
    return ListTile(
      dense: true,
      leading: Icon(
        workspaceFileTypeIcon(entry.isDir ? '${entry.name}/' : entry.name),
      ),
      title: Text(entry.name, overflow: TextOverflow.ellipsis),
      subtitle: entry.isDir
          ? null
          : Text(
              '${entry.size} · $modified',
              style: Theme.of(context).textTheme.bodySmall,
            ),
      onTap: () {
        if (entry.isDir) {
          _openDirectory(_childPath(entry.name));
        } else {
          _preview(entry);
        }
      },
      trailing: PopupMenuButton<String>(
        tooltip: l10n.workspaceFilesActions,
        onSelected: (action) {
          switch (action) {
            case 'preview':
              _preview(entry);
            case 'rename':
              _rename(entry);
            case 'move':
              _move(entry);
            case 'copy':
              _copy(entry);
            case 'copyTo':
              _copyTo(entry);
            case 'archive':
              _archive(entry);
            case 'path':
              Clipboard.setData(ClipboardData(text: _remoteChild(entry.name)));
              showAppSnackBar(
                context,
                message: l10n.workspaceFilesPathCopied,
                type: NotificationType.info,
              );
            case 'delete':
              _delete(entry);
          }
        },
        itemBuilder: (context) => [
          if (!entry.isDir)
            PopupMenuItem(
              value: 'preview',
              child: Text(l10n.workspaceFilesPreview),
            ),
          PopupMenuItem(
            value: 'rename',
            child: Text(l10n.workspaceFilesRename),
          ),
          PopupMenuItem(value: 'move', child: Text(l10n.workspaceFilesMove)),
          PopupMenuItem(value: 'copy', child: Text(l10n.workspaceFilesCopy)),
          PopupMenuItem(
            value: 'copyTo',
            child: Text(l10n.workspaceFilesCopyHere),
          ),
          PopupMenuItem(
            value: 'archive',
            child: Text(l10n.workspaceFilesExportItem),
          ),
          PopupMenuItem(
            value: 'path',
            child: Text(l10n.workspaceFilesCopyPath),
          ),
          PopupMenuItem(
            value: 'delete',
            child: Text(l10n.workspaceFilesDelete),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    Widget body;
    if (_loading) {
      body = const Center(child: CircularProgressIndicator());
    } else if (_error != null) {
      body = Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l10n.workspaceFilesError),
            const SizedBox(height: 8),
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _load,
              child: Text(l10n.workspaceFilesRetry),
            ),
          ],
        ),
      );
    } else if (_visibleEntries.isEmpty) {
      body = Center(child: Text(l10n.workspaceFilesEmptyHint));
    } else {
      body = ListView(
        children: [for (final entry in _visibleEntries) _row(context, entry)],
      );
    }
    return Column(
      children: [
        _header(context),
        const Divider(height: 1),
        Expanded(child: body),
      ],
    );
  }
}

class RemoteWorkspaceFilesDesktopLayout extends StatelessWidget {
  const RemoteWorkspaceFilesDesktopLayout({
    super.key,
    required this.workspaceId,
    required this.remoteWorkspaceId,
    this.initialRelativePath = '',
  });

  final String workspaceId;
  final String remoteWorkspaceId;
  final String initialRelativePath;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: RemoteFileBrowser(
        workspaceId: workspaceId,
        remoteWorkspaceId: remoteWorkspaceId,
        initialRelativePath: initialRelativePath,
      ),
    );
  }
}

class RemoteWorkspaceFilesMobileLayout extends StatelessWidget {
  const RemoteWorkspaceFilesMobileLayout({
    super.key,
    required this.workspaceId,
    required this.remoteWorkspaceId,
    this.initialRelativePath = '',
  });

  final String workspaceId;
  final String remoteWorkspaceId;
  final String initialRelativePath;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.workspaceFilesTabWorkspace)),
      body: RemoteFileBrowser(
        workspaceId: workspaceId,
        remoteWorkspaceId: remoteWorkspaceId,
        initialRelativePath: initialRelativePath,
      ),
    );
  }
}
