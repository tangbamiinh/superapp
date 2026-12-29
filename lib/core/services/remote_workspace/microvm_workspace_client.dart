import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'microvm_control_client.dart';
import 'microvm_errors.dart';
import 'microvm_models.dart';

/// Authenticated data-plane client for one remote workspace.
///
/// The client owns the MicroVM session pointer. It refreshes the short-lived
/// proxy token through [control] before it expires and retries idempotent
/// requests after a suspended MicroVM wakes or the proxy rejects a stale token.
class MicroVmWorkspaceClient {
  MicroVmWorkspaceClient({
    required this.workspaceId,
    required this.control,
    this.chatScope,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client(),
       _ownsHttp = httpClient == null;

  final String workspaceId;
  final MicroVmControlClient control;
  final String? chatScope;
  final http.Client _http;
  final bool _ownsHttp;

  MicroVmSession? _session;
  DateTime? _tokenMintedAt;
  Future<MicroVmSession>? _sessionRequest;
  bool _closed = false;

  static const _tokenRefreshWindow = Duration(minutes: 45);

  MicroVmSession? get cachedSession => _session;

  Map<String, String> _headersFor(MicroVmSession session) {
    final scope = chatScope?.trim();
    return {
      session.header: session.authToken,
      if (scope != null && scope.isNotEmpty) 'X-Kelivo-Chat-Scope': scope,
    };
  }

  Future<MicroVmSession> ensureSession({bool forceRefresh = false}) {
    if (_closed) {
      return Future.error(
        const RemoteWorkspaceException(
          code: 'disposed',
          message: 'The remote workspace client was closed.',
        ),
      );
    }
    final current = _session;
    if (!forceRefresh &&
        current != null &&
        current.authToken.isNotEmpty &&
        _tokenMintedAt != null &&
        DateTime.now().difference(_tokenMintedAt!) < _tokenRefreshWindow) {
      return Future.value(current);
    }
    final pending = _sessionRequest;
    if (pending != null) return pending;
    final request = _openSession();
    _sessionRequest = request;
    return request.whenComplete(() {
      if (identical(_sessionRequest, request)) _sessionRequest = null;
    });
  }

  Future<MicroVmSession> _openSession() async {
    RemoteWorkspaceException? lastError;
    for (var attempt = 0; attempt < 15; attempt++) {
      try {
        final session = await control.startSession(workspaceId: workspaceId);
        if (session.endpoint.isEmpty) {
          throw const RemoteWorkspaceException(
            code: 'invalid_session',
            message: 'The control plane returned no MicroVM endpoint.',
          );
        }
        _session = session;
        _tokenMintedAt = session.tokenMintedAt;
        return session;
      } on RemoteWorkspaceException catch (error) {
        lastError = error;
        final starting =
            error.isConflict && error.code == 'session_start_in_progress';
        if (!starting && attempt >= 2) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 700 + attempt * 350));
      }
    }
    throw lastError ??
        const RemoteWorkspaceException(
          code: 'start_failed',
          message: 'Could not start the remote workspace session.',
        );
  }

  Future<T> _withSession<T>(
    Future<T> Function(String baseHttp, Map<String, String> headers) action, {
    int maxAttempts = 4,
  }) async {
    RemoteWorkspaceException? lastError;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      MicroVmSession session;
      try {
        session = await ensureSession(forceRefresh: attempt > 0);
      } on RemoteWorkspaceException catch (error) {
        lastError = error;
        if (attempt + 1 < maxAttempts && _isRetryable(error)) {
          await Future<void>.delayed(
            Duration(milliseconds: 500 + attempt * 700),
          );
          continue;
        }
        rethrow;
      }
      try {
        return await action(_httpBase(session.endpoint), _headersFor(session));
      } on RemoteWorkspaceException catch (error) {
        lastError = error;
        if (attempt + 1 < maxAttempts && _isRetryable(error)) {
          await Future<void>.delayed(
            Duration(milliseconds: 500 + attempt * 700),
          );
          continue;
        }
        rethrow;
      } on TimeoutException catch (error) {
        lastError = RemoteWorkspaceException(
          code: 'timeout',
          message: 'The remote workspace request timed out.',
          cause: error,
        );
        if (attempt + 1 < maxAttempts) {
          await Future<void>.delayed(
            Duration(milliseconds: 500 + attempt * 700),
          );
          continue;
        }
      } on SocketException catch (error) {
        lastError = RemoteWorkspaceException(
          code: 'network_error',
          message: 'Cannot reach the remote workspace: ${error.message}',
          cause: error,
        );
        if (attempt + 1 < maxAttempts) {
          await Future<void>.delayed(
            Duration(milliseconds: 500 + attempt * 700),
          );
          continue;
        }
      } on HttpException catch (error) {
        lastError = RemoteWorkspaceException(
          code: 'network_error',
          message: 'Remote workspace connection failed: ${error.message}',
          cause: error,
        );
        if (attempt + 1 < maxAttempts) {
          await Future<void>.delayed(
            Duration(milliseconds: 500 + attempt * 700),
          );
          continue;
        }
      } on http.ClientException catch (error) {
        lastError = RemoteWorkspaceException(
          code: 'network_error',
          message: 'Remote workspace connection failed: ${error.message}',
          cause: error,
        );
        if (attempt + 1 < maxAttempts) {
          await Future<void>.delayed(
            Duration(milliseconds: 500 + attempt * 700),
          );
          continue;
        }
      }
    }
    throw lastError ??
        const RemoteWorkspaceException(
          code: 'network_error',
          message: 'The remote workspace request failed.',
        );
  }

  bool _isRetryable(RemoteWorkspaceException error) {
    return error.isAuthFailure ||
        error.code == 'network_error' ||
        error.code == 'timeout' ||
        error.code == 'session_start_in_progress' ||
        error.statusCode == 429 ||
        (error.statusCode != null && error.statusCode! >= 500);
  }

  String _httpBase(String endpoint) {
    final trimmed = endpoint.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    return 'https://$trimmed';
  }

  String _wsBase(String endpoint) {
    final httpBase = _httpBase(endpoint);
    if (httpBase.startsWith('https://')) {
      return 'wss://${httpBase.substring('https://'.length)}';
    }
    if (httpBase.startsWith('http://')) {
      return 'ws://${httpBase.substring('http://'.length)}';
    }
    return httpBase;
  }

  Uri _uri(String baseHttp, String path, {Map<String, String>? query}) {
    final uri = Uri.parse('$baseHttp$path');
    if (query == null || query.isEmpty) return uri;
    return uri.replace(queryParameters: query);
  }

  static RemoteWorkspaceException _responseError(
    int statusCode,
    List<int> bodyBytes,
  ) {
    String message = 'Remote workspace request failed ($statusCode).';
    String code = statusCode == 401
        ? 'unauthorized'
        : statusCode == 403
        ? 'forbidden'
        : statusCode == 404
        ? 'not_found'
        : statusCode == 409
        ? 'conflict'
        : statusCode >= 500
        ? 'server_error'
        : 'request_failed';
    if (bodyBytes.isNotEmpty) {
      try {
        final decoded = jsonDecode(utf8.decode(bodyBytes));
        if (decoded is Map) {
          final error = decoded['error'];
          if (error is Map) {
            code = (error['code'] as String?) ?? code;
            message = (error['message'] as String?) ?? message;
          } else if (error is String) {
            code = error;
            if (decoded['message'] is String) {
              message = decoded['message'] as String;
            }
          }
        }
      } on FormatException {
        final text = utf8.decode(bodyBytes, allowMalformed: true).trim();
        if (text.isNotEmpty) message = text;
      }
    }
    return RemoteWorkspaceException(
      statusCode: statusCode,
      code: code,
      message: message,
    );
  }

  Future<Map<String, dynamic>> _jsonRequest(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 45),
    int maxAttempts = 4,
  }) {
    return _withSession(maxAttempts: maxAttempts, (baseHttp, headers) async {
      final request = http.Request(method, _uri(baseHttp, path, query: query));
      request.headers.addAll({
        ...headers,
        'Accept': 'application/json',
        if (body != null) 'Content-Type': 'application/json',
      });
      if (body != null) request.body = jsonEncode(body);
      final streamed = await _http.send(request).timeout(timeout);
      final response = await http.Response.fromStream(
        streamed,
      ).timeout(timeout);
      if (response.statusCode >= 400) {
        throw _responseError(response.statusCode, response.bodyBytes);
      }
      if (response.bodyBytes.isEmpty) return <String, dynamic>{};
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) return decoded.cast<String, dynamic>();
      return <String, dynamic>{};
    });
  }

  Future<Map<String, dynamic>> health() {
    return _jsonRequest('GET', '/health', timeout: const Duration(seconds: 20));
  }

  Future<RemoteWorkspaceStat> stat(String path) async {
    final json = await _jsonRequest(
      'GET',
      '/files/stat',
      query: {'path': path},
    );
    return RemoteWorkspaceStat.fromJson(json);
  }

  Future<RemoteWorkspaceListing> list(String path) async {
    final json = await _jsonRequest(
      'GET',
      '/files/list',
      query: {'path': path},
    );
    final rawItems = json['items'];
    final items = <RemoteWorkspaceEntry>[];
    if (rawItems is List) {
      for (final item in rawItems) {
        if (item is Map) {
          items.add(
            RemoteWorkspaceEntry.fromJson(item.cast<String, dynamic>()),
          );
        }
      }
    }
    return RemoteWorkspaceListing(
      path: (json['path'] as String?) ?? path,
      items: items,
    );
  }

  Future<Uint8List> readFile(
    String path, {
    int? offset,
    int? limit,
    Duration timeout = const Duration(seconds: 120),
  }) {
    return _withSession((baseHttp, headers) async {
      final response = await _http
          .get(
            _uri(
              baseHttp,
              '/files/read',
              query: {
                'path': path,
                if (offset != null) 'offset': '$offset',
                if (limit != null) 'limit': '$limit',
              },
            ),
            headers: headers,
          )
          .timeout(timeout);
      if (response.statusCode >= 400) {
        throw _responseError(response.statusCode, response.bodyBytes);
      }
      return response.bodyBytes;
    });
  }

  Future<void> writeFile(
    String path,
    Uint8List bytes, {
    bool append = false,
    Duration timeout = const Duration(seconds: 180),
  }) {
    return _withSession((baseHttp, headers) async {
      final request = http.Request(
        'POST',
        _uri(
          baseHttp,
          '/files/write',
          query: {'path': path, if (append) 'append': 'true'},
        ),
      );
      request.headers.addAll(headers);
      request.bodyBytes = bytes;
      final streamed = await _http.send(request).timeout(timeout);
      final response = await http.Response.fromStream(
        streamed,
      ).timeout(timeout);
      if (response.statusCode >= 400) {
        throw _responseError(response.statusCode, response.bodyBytes);
      }
    }, maxAttempts: append ? 1 : 4);
  }

  Future<void> writeFileFromPath(
    String path,
    File source, {
    bool append = false,
    Duration timeout = const Duration(minutes: 10),
  }) {
    return _withSession((baseHttp, headers) async {
      final length = await source.length();
      final request = http.StreamedRequest(
        'POST',
        _uri(
          baseHttp,
          '/files/write',
          query: {'path': path, if (append) 'append': 'true'},
        ),
      );
      request.contentLength = length;
      request.headers.addAll(headers);
      final responseFuture = _http.send(request).timeout(timeout);
      await request.sink.addStream(source.openRead());
      await request.sink.close();
      final streamed = await responseFuture;
      final response = await http.Response.fromStream(
        streamed,
      ).timeout(timeout);
      if (response.statusCode >= 400) {
        throw _responseError(response.statusCode, response.bodyBytes);
      }
    }, maxAttempts: append ? 1 : 3);
  }

  Future<void> downloadFile(
    String path,
    File destination, {
    Duration timeout = const Duration(minutes: 10),
  }) {
    return _withSession((baseHttp, headers) async {
      final request = http.Request(
        'GET',
        _uri(baseHttp, '/files/read', query: {'path': path}),
      );
      request.headers.addAll(headers);
      final streamed = await _http.send(request).timeout(timeout);
      if (streamed.statusCode >= 400) {
        final bytes = await streamed.stream.toBytes();
        throw _responseError(streamed.statusCode, bytes);
      }
      await destination.parent.create(recursive: true);
      final partial = File('${destination.path}.part');
      final sink = partial.openWrite();
      try {
        await streamed.stream.pipe(sink).timeout(timeout);
        await sink.close();
        if (await destination.exists()) await destination.delete();
        await partial.rename(destination.path);
      } catch (_) {
        try {
          await sink.close();
        } catch (_) {}
        if (await partial.exists()) await partial.delete();
        rethrow;
      }
    });
  }

  Future<void> mkdir(String path) async {
    await _jsonRequest('POST', '/files/mkdir', body: {'path': path});
  }

  Future<void> rename(String from, String to) async {
    await _jsonRequest(
      'POST',
      '/files/rename',
      body: {'from': from, 'to': to},
      maxAttempts: 1,
    );
  }

  Future<void> delete(String path) async {
    await _jsonRequest(
      'POST',
      '/files/delete',
      body: {'path': path},
      maxAttempts: 2,
    );
  }

  Future<void> copy(String from, String to) async {
    await _jsonRequest(
      'POST',
      '/files/copy',
      body: {'from': from, 'to': to},
      maxAttempts: 1,
    );
  }

  Future<RemoteGlobResult> glob(String pattern, {String? path}) async {
    final json = await _jsonRequest(
      'POST',
      '/files/glob',
      body: {'pattern': pattern, if (path != null) 'path': path},
    );
    final raw = json['matches'];
    final matches = <String>[];
    if (raw is List) {
      for (final value in raw) {
        if (value is String) matches.add(value);
      }
    }
    return RemoteGlobResult(
      matches: matches,
      truncated: json['truncated'] == true,
    );
  }

  Future<RemoteGrepResult> grep(
    String pattern, {
    String? path,
    String? glob,
    bool caseInsensitive = false,
    bool filesWithMatches = false,
    int? maxResults,
  }) async {
    final json = await _jsonRequest(
      'POST',
      '/files/grep',
      body: {
        'pattern': pattern,
        if (path != null) 'path': path,
        if (glob != null && glob.isNotEmpty) 'glob': glob,
        if (caseInsensitive) 'case_insensitive': true,
        if (filesWithMatches) 'files_with_matches': true,
        if (maxResults != null) 'max_results': maxResults,
      },
    );
    final raw = json['matches'];
    final matches = <RemoteGrepMatch>[];
    if (raw is List) {
      for (final value in raw) {
        if (value is Map) {
          matches.add(RemoteGrepMatch.fromJson(value.cast<String, dynamic>()));
        }
      }
    }
    return RemoteGrepResult(
      matches: matches,
      truncated: json['truncated'] == true,
      skippedFiles: (json['skipped_files'] as num?)?.toInt() ?? 0,
      skippedLongLines: (json['skipped_long_lines'] as num?)?.toInt() ?? 0,
    );
  }

  Future<RemoteZipResult> zip(String path, {String? dest}) async {
    final json = await _jsonRequest(
      'POST',
      '/files/zip',
      body: {'path': path, if (dest != null) 'dest': dest},
      timeout: const Duration(minutes: 5),
      maxAttempts: 1,
    );
    return RemoteZipResult(
      path: (json['path'] as String?) ?? '$path.zip',
      bytes: (json['bytes'] as num?)?.toInt() ?? 0,
    );
  }

  Future<WebSocket> openExecSocket() {
    return _openWebSocket('/exec');
  }

  Future<WebSocket> openPtySocket({
    required String cwd,
    required int cols,
    required int rows,
    Map<String, String> env = const {},
  }) {
    final encodedEnv = env.isEmpty
        ? null
        : base64Url.encode(utf8.encode(jsonEncode(env))).replaceAll('=', '');
    return _openWebSocket(
      '/pty',
      query: {
        'cwd': cwd,
        'cols': '$cols',
        'rows': '$rows',
        if (encodedEnv != null) 'env': encodedEnv,
      },
    );
  }

  Future<WebSocket> _openWebSocket(
    String path, {
    Map<String, String>? query,
    int maxAttempts = 4,
  }) async {
    RemoteWorkspaceException? lastError;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final session = await ensureSession(forceRefresh: attempt > 0);
      final uri = Uri.parse(
        '${_wsBase(session.endpoint)}$path',
      ).replace(queryParameters: query);
      try {
        return await WebSocket.connect(
          uri.toString(),
          headers: _headersFor(session),
        ).timeout(const Duration(seconds: 30));
      } on WebSocketException catch (error) {
        lastError = RemoteWorkspaceException(
          code: 'websocket_failed',
          message:
              'Could not open the remote workspace stream: ${error.message}',
          cause: error,
        );
      } on SocketException catch (error) {
        lastError = RemoteWorkspaceException(
          code: 'network_error',
          message: 'Cannot reach the remote workspace: ${error.message}',
          cause: error,
        );
      } on HttpException catch (error) {
        lastError = RemoteWorkspaceException(
          code: 'websocket_failed',
          message:
              'Could not open the remote workspace stream: ${error.message}',
          cause: error,
        );
      } on TimeoutException catch (error) {
        lastError = RemoteWorkspaceException(
          code: 'timeout',
          message: 'Timed out opening the remote workspace stream.',
          cause: error,
        );
      }
      if (attempt + 1 < maxAttempts) {
        await Future<void>.delayed(Duration(milliseconds: 500 + attempt * 700));
      }
    }
    throw lastError ??
        const RemoteWorkspaceException(
          code: 'websocket_failed',
          message: 'Could not open the remote workspace stream.',
        );
  }

  void resetSession() {
    _session = null;
    _tokenMintedAt = null;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _session = null;
    if (_ownsHttp) _http.close();
  }
}
