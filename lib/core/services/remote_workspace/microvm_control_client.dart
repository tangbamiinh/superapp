import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'microvm_errors.dart';
import 'microvm_models.dart';

/// Talks to the bearer-protected control Lambda Function URL.
class MicroVmControlClient {
  MicroVmControlClient({
    required String baseUrl,
    required String token,
    http.Client? httpClient,
  }) : _baseUrl = baseUrl.trim().replaceAll(RegExp(r'/+$'), ''),
       _token = token.trim(),
       _http = httpClient ?? http.Client(),
       _ownsHttp = httpClient == null;

  final String _baseUrl;
  final String _token;
  final http.Client _http;
  final bool _ownsHttp;

  Uri _uri(String path, {Map<String, String>? query}) {
    final base = Uri.parse('$_baseUrl$path');
    if (query == null || query.isEmpty) return base;
    return base.replace(queryParameters: query);
  }

  Map<String, String> get _headers => {
    'Authorization': 'Bearer $_token',
    'Content-Type': 'application/json',
    'Accept': 'application/json',
  };

  Future<Map<String, dynamic>> _send(
    String method,
    Uri uri, {
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    try {
      final request = http.Request(method, uri);
      request.headers.addAll(_headers);
      if (body != null) request.body = jsonEncode(body);
      final streamed = await _http.send(request).timeout(timeout);
      final response = await http.Response.fromStream(
        streamed,
      ).timeout(timeout);
      final decoded = _decodeBody(response.bodyBytes);
      if (response.statusCode >= 400) {
        final error = decoded['error'];
        final message =
            decoded['message'] ??
            (error is String
                ? error
                : error is Map
                ? error['message']
                : null) ??
            response.body;
        throw RemoteWorkspaceException(
          statusCode: response.statusCode,
          code: _errorCode(response.statusCode, error),
          message: message.toString(),
        );
      }
      return decoded;
    } on RemoteWorkspaceException {
      rethrow;
    } on TimeoutException catch (error) {
      throw RemoteWorkspaceException(
        code: 'control_timeout',
        message: 'The workspace control plane did not respond in time.',
        cause: error,
      );
    } on SocketException catch (error) {
      throw RemoteWorkspaceException(
        code: 'network_error',
        message: 'Cannot reach the workspace control plane: ${error.message}',
        cause: error,
      );
    } on HttpException catch (error) {
      throw RemoteWorkspaceException(
        code: 'network_error',
        message: 'Workspace control connection failed: ${error.message}',
        cause: error,
      );
    } on http.ClientException catch (error) {
      throw RemoteWorkspaceException(
        code: 'network_error',
        message: 'Workspace control connection failed: ${error.message}',
        cause: error,
      );
    }
  }

  static Map<String, dynamic> _decodeBody(List<int> bytes) {
    if (bytes.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map) return decoded.cast<String, dynamic>();
    } on FormatException {
      // Fall through to an empty object; callers surface the HTTP status.
    }
    return <String, dynamic>{};
  }

  static String _errorCode(int status, Object? error) {
    if (error is String) return error;
    if (error is Map && error['code'] is String) {
      return error['code'] as String;
    }
    if (status == 401) return 'unauthorized';
    if (status == 403) return 'forbidden';
    if (status == 404) return 'not_found';
    if (status == 409) return 'conflict';
    return 'control_error';
  }

  Future<MicroVmSession> startSession({
    required String workspaceId,
    bool forceNew = false,
    int? maxDurationSeconds,
  }) async {
    final body = <String, dynamic>{
      'workspace_id': workspaceId,
      'force_new': forceNew,
      if (maxDurationSeconds != null)
        'max_duration_seconds': maxDurationSeconds,
    };
    final response = await _send(
      'POST',
      _uri('/session'),
      body: body,
      timeout: const Duration(seconds: 190),
    );
    return MicroVmSession.fromJson(response);
  }

  Future<MicroVmSessionStatus> status(String workspaceId) async {
    final response = await _send(
      'GET',
      _uri('/session', query: {'workspace_id': workspaceId}),
    );
    return MicroVmSessionStatus.fromJson(response);
  }

  Future<void> stopSession(String workspaceId) async {
    final response = await _send(
      'POST',
      _uri('/session/stop'),
      body: {'workspace_id': workspaceId},
      timeout: const Duration(seconds: 45),
    );
    if (response['stopped'] == true) return;

    final stopAfter = _epochFromJson(response['stop_after']);
    if (stopAfter != null) {
      final wait = stopAfter.difference(DateTime.now().toUtc());
      if (!wait.isNegative) {
        await Future<void>.delayed(wait + const Duration(seconds: 1));
      }
    }

    final deadline = DateTime.now().add(const Duration(seconds: 240));
    while (DateTime.now().isBefore(deadline)) {
      try {
        final status = await this.status(workspaceId);
        if (!status.active) return;
      } on RemoteWorkspaceException catch (error) {
        final transient =
            error.statusCode == 503 ||
            error.code == 'network_error' ||
            error.code == 'control_timeout';
        if (!transient) rethrow;
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    throw const RemoteWorkspaceException(
      code: 'stop_timeout',
      message: 'The remote workspace is still stopping. Try again shortly.',
    );
  }

  void close() {
    if (_ownsHttp) _http.close();
  }
}

DateTime? _epochFromJson(Object? value) {
  if (value is! num) return null;
  final seconds = value.toInt();
  if (seconds <= 0) return null;
  return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
}
