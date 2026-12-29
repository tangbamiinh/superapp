import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:Kelivo/core/services/remote_workspace/microvm_control_client.dart';

void main() {
  test('stopSession polls status after graceful stop response', () async {
    final requests = <String>[];
    final client = MockClient((request) async {
      requests.add('${request.method} ${request.url.path}');
      if (request.method == 'POST' &&
          request.url.path.endsWith('/session/stop')) {
        return http.Response(
          jsonEncode({
            'active': true,
            'workspace_id': 'ws-1',
            'state': 'STOPPING',
            'stopping': true,
            'stopped': false,
            'stop_after': 1,
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (request.method == 'GET' && request.url.path.endsWith('/session')) {
        return http.Response(
          jsonEncode({
            'active': false,
            'workspace_id': 'ws-1',
            'state': 'STOPPED',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });
    final control = MicroVmControlClient(
      baseUrl: 'https://control.example',
      token: 'test-token',
      httpClient: client,
    );

    await control.stopSession('ws-1');

    expect(requests, ['POST /session/stop', 'GET /session']);
  });
}
