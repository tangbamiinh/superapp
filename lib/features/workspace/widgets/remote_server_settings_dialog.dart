import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/remote_workspace_provider.dart';
import '../../../core/services/remote_workspace/microvm_errors.dart';
import '../../../core/services/remote_workspace/microvm_models.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/snackbar.dart';

Future<void> showRemoteServerSettingsDialog(
  BuildContext context, {
  String? remoteWorkspaceId,
}) async {
  if (context.read<RemoteWorkspaceProvider?>() == null) return;
  await showDialog<void>(
    context: context,
    builder: (_) =>
        _RemoteServerSettingsDialog(remoteWorkspaceId: remoteWorkspaceId),
  );
}

class _RemoteServerSettingsDialog extends StatefulWidget {
  const _RemoteServerSettingsDialog({this.remoteWorkspaceId});

  final String? remoteWorkspaceId;

  @override
  State<_RemoteServerSettingsDialog> createState() =>
      _RemoteServerSettingsDialogState();
}

class _RemoteServerSettingsDialogState
    extends State<_RemoteServerSettingsDialog> {
  late final TextEditingController _urlController;
  late final TextEditingController _tokenController;
  MicroVmSessionStatus? _status;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final provider = context.read<RemoteWorkspaceProvider>();
    _urlController = TextEditingController(text: provider.controlUrl);
    _tokenController = TextEditingController(text: provider.controlToken);
    _refreshStatus();
  }

  @override
  void dispose() {
    _urlController.dispose();
    _tokenController.dispose();
    super.dispose();
  }

  Future<void> _refreshStatus() async {
    final id = widget.remoteWorkspaceId?.trim() ?? '';
    final provider = context.read<RemoteWorkspaceProvider>();
    if (id.isEmpty) {
      setState(() {
        _status = null;
        _error = null;
      });
      return;
    }
    try {
      final status = await provider.status(id);
      if (!mounted) return;
      setState(() {
        _status = status;
        _error = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _status = null;
        _error = error is RemoteWorkspaceException
            ? error.message
            : error.toString();
      });
    }
  }

  Future<void> _saveConnection() async {
    final l10n = AppLocalizations.of(context)!;
    setState(() => _busy = true);
    try {
      await context.read<RemoteWorkspaceProvider>().updateServer(
        url: _urlController.text,
        token: _tokenController.text,
      );
      if (!mounted) return;
      showAppSnackBar(
        context,
        message: l10n.workspaceRemoteSaved,
        type: NotificationType.success,
      );
      await _refreshStatus();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error is RemoteWorkspaceException
            ? error.message
            : error.toString();
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runSessionAction(bool start) async {
    final id = widget.remoteWorkspaceId?.trim() ?? '';
    if (id.isEmpty) return;
    final provider = context.read<RemoteWorkspaceProvider>();
    if (!provider.configured) {
      final l10n = AppLocalizations.of(context)!;
      setState(() => _error = l10n.workspaceRemoteNotConfigured);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (start) {
        await provider.startSession(id);
      } else {
        await provider.stopSession(id);
      }
      if (!mounted) return;
      await _refreshStatus();
    } catch (error) {
      if (!mounted) return;
      setState(
        () => _error = error is RemoteWorkspaceException
            ? error.message
            : error.toString(),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final provider = context.watch<RemoteWorkspaceProvider>();
    final status = _status;
    final expires = status?.expiresAt;
    return AlertDialog(
      title: Text(l10n.workspaceRemoteServerSettings),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _urlController,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: l10n.workspaceRemoteServerUrl,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _tokenController,
                obscureText: true,
                decoration: InputDecoration(
                  labelText: l10n.workspaceRemoteServerToken,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _busy ? null : _saveConnection,
                child: Text(l10n.workspaceRemoteSave),
              ),
              const Divider(height: 24),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      status == null
                          ? l10n.workspaceRemoteNoSession
                          : '${l10n.workspaceRemoteSession}: ${status.state}'
                                '${expires == null ? '' : ' · ${l10n.workspaceRemoteExpires(expires.toLocal().toString().substring(0, 16))}'}',
                    ),
                  ),
                  IconButton(
                    tooltip: l10n.workspaceRemoteRefresh,
                    onPressed: _busy ? null : _refreshStatus,
                    icon: const Icon(Lucide.RefreshCw),
                  ),
                ],
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _busy || !provider.configured
                          ? null
                          : () => _runSessionAction(true),
                      child: Text(l10n.workspaceRemoteStart),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _busy || !provider.configured
                          ? null
                          : () => _runSessionAction(false),
                      child: Text(l10n.workspaceRemoteStop),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.workspaceFilesClose),
        ),
      ],
    );
  }
}
