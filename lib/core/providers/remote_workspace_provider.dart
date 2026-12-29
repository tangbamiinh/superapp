import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../database/business_preferences.dart';

import '../services/remote_workspace/microvm_control_client.dart';
import '../services/remote_workspace/microvm_errors.dart';
import '../services/remote_workspace/microvm_models.dart';
import '../services/remote_workspace/microvm_runtime.dart';
import '../services/remote_workspace/microvm_workspace_client.dart';

/// Device-wide MicroVM control configuration plus runtime/client caches.
///
/// Per-workspace opt-in lives on [Workspace.remoteWorkspaceId]. The control URL
/// and device token are shared because one control Lambda owns all workspaces.
class RemoteWorkspaceProvider extends ChangeNotifier {
  RemoteWorkspaceProvider({
    BusinessPreferences? preferences,
    this.secureStorage = const FlutterSecureStorage(),
  }) : _preferences = preferences {
    _controlUrl = preferences?.getString(_urlKey) ?? '';
    _loadFuture = _loadToken();
  }

  static const _urlKey = 'remote_workspace_control_url';
  static const _tokenKey = 'remote_workspace_control_token';

  final BusinessPreferences? _preferences;
  final FlutterSecureStorage secureStorage;

  String _controlUrl = '';
  String _controlToken = '';
  bool _tokenLoaded = false;
  String? loadError;
  Future<void>? _loadFuture;

  MicroVmControlClient? _controlClient;
  final Map<String, MicroVmWorkspaceClient> _clients = {};
  final Map<String, MicroVmRuntime> _runtimes = {};

  String get controlUrl => _controlUrl;
  String get controlToken => _controlToken;
  bool get tokenLoaded => _tokenLoaded;
  bool get configured =>
      _controlUrl.trim().isNotEmpty && _controlToken.trim().isNotEmpty;

  Future<void> ensureLoaded() async {
    await (_loadFuture ??= _loadToken());
  }

  Future<void> _loadToken() async {
    try {
      _controlToken = await secureStorage.read(key: _tokenKey) ?? '';
      loadError = null;
    } catch (error) {
      loadError = 'Could not read the device token from secure storage: $error';
    } finally {
      _tokenLoaded = true;
      notifyListeners();
    }
  }

  Future<void> updateServer({
    required String url,
    required String token,
  }) async {
    final normalizedUrl = url.trim().replaceAll(RegExp(r'/+$'), '');
    final normalizedToken = token.trim();
    if (normalizedUrl.isNotEmpty) {
      final uri = Uri.tryParse(normalizedUrl);
      final localHttp =
          uri != null &&
          uri.scheme == 'http' &&
          (uri.host == 'localhost' ||
              uri.host == '127.0.0.1' ||
              uri.host == '10.0.2.2');
      if (uri == null ||
          uri.host.isEmpty ||
          (uri.scheme != 'https' && !localHttp)) {
        throw const RemoteWorkspaceException(
          code: 'invalid_url',
          message:
              'The control URL must use HTTPS (HTTP is allowed only for localhost).',
        );
      }
    }
    await ensureLoaded();
    await _disposeClients();
    _controlUrl = normalizedUrl;
    _controlToken = normalizedToken;
    await _preferences?.setString(_urlKey, normalizedUrl);
    if (normalizedToken.isEmpty) {
      await secureStorage.delete(key: _tokenKey);
    } else {
      await secureStorage.write(key: _tokenKey, value: normalizedToken);
    }
    notifyListeners();
  }

  MicroVmControlClient _ensureControlClient() {
    if (!configured) {
      throw const RemoteWorkspaceException(
        code: 'not_configured',
        message:
            'Configure the MicroVM control URL and device token in workspace settings first.',
      );
    }
    return _controlClient ??= MicroVmControlClient(
      baseUrl: _controlUrl,
      token: _controlToken,
    );
  }

  String _cacheKey(String remoteWorkspaceId, String? chatScope) {
    final scope = chatScope?.trim();
    return scope == null || scope.isEmpty
        ? remoteWorkspaceId
        : '$remoteWorkspaceId#$scope';
  }

  Future<MicroVmWorkspaceClient> clientFor(
    String remoteWorkspaceId, {
    String? chatScope,
  }) async {
    await ensureLoaded();
    final key = _cacheKey(remoteWorkspaceId, chatScope);
    final existing = _clients[key];
    if (existing != null) return existing;
    final client = MicroVmWorkspaceClient(
      workspaceId: remoteWorkspaceId,
      control: _ensureControlClient(),
      chatScope: chatScope,
    );
    _clients[key] = client;
    return client;
  }

  /// Synchronous so runtime selection works during widget builds and tool
  /// resolution. The client factory inside the runtime awaits configuration.
  MicroVmRuntime runtimeFor(String remoteWorkspaceId, {String? chatScope}) {
    final key = _cacheKey(remoteWorkspaceId, chatScope);
    return _runtimes.putIfAbsent(
      key,
      () => MicroVmRuntime(
        clientFactory: () => clientFor(remoteWorkspaceId, chatScope: chatScope),
      ),
    );
  }

  Iterable<MicroVmWorkspaceClient> _clientsFor(String remoteWorkspaceId) {
    final prefix = '$remoteWorkspaceId#';
    return _clients.entries
        .where(
          (entry) =>
              entry.key == remoteWorkspaceId || entry.key.startsWith(prefix),
        )
        .map((entry) => entry.value);
  }

  Future<MicroVmSessionStatus> status(String remoteWorkspaceId) async {
    await ensureLoaded();
    return _ensureControlClient().status(remoteWorkspaceId);
  }

  Future<MicroVmSession> startSession(
    String remoteWorkspaceId, {
    bool forceNew = false,
    int? maxDurationSeconds,
  }) async {
    await ensureLoaded();
    final session = await _ensureControlClient().startSession(
      workspaceId: remoteWorkspaceId,
      forceNew: forceNew,
      maxDurationSeconds: maxDurationSeconds,
    );
    for (final client in _clientsFor(remoteWorkspaceId)) {
      if (session.authToken.isNotEmpty) {
        // The next request asks the control plane for a token through the
        // normal client path, avoiding a second client-side token copy.
        client.resetSession();
      }
    }
    notifyListeners();
    return session;
  }

  Future<void> stopSession(String remoteWorkspaceId) async {
    await ensureLoaded();
    await _ensureControlClient().stopSession(remoteWorkspaceId);
    for (final client in _clientsFor(remoteWorkspaceId)) {
      client.resetSession();
    }
    notifyListeners();
  }

  Future<void> _disposeClients() async {
    final clients = _clients.values.toList();
    _clients.clear();
    _runtimes.clear();
    _controlClient?.close();
    _controlClient = null;
    for (final client in clients) {
      await client.close();
    }
  }

  @override
  void dispose() {
    unawaited(_disposeClients());
    super.dispose();
  }
}
