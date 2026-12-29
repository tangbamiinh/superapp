import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/services/remote_workspace/microvm_control_client.dart';
import 'package:Kelivo/core/services/remote_workspace/microvm_workspace_client.dart';

Map<String, String> _liveConfig() {
  final statePath = Platform.environment['LIVE_STATE_FILE'];
  if (statePath != null && statePath.isNotEmpty) {
    final file = File(statePath);
    if (file.existsSync()) {
      final state = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      return {
        'url': (state['function_url'] ?? state['control_url']) as String,
        'token': state['control_token'] as String,
      };
    }
  }
  final url = Platform.environment['CONTROL_URL'];
  final token = Platform.environment['CONTROL_TOKEN'];
  if (url != null && token != null) return {'url': url, 'token': token};
  return const {};
}

void main() {
  final config = _liveConfig();
  final skip = config.isEmpty ? 'Set LIVE_STATE_FILE or CONTROL_URL/CONTROL_TOKEN' : null;

  test('Dart client works against a live MicroVM deployment', () async {
    final workspaceId = Platform.environment['REMOTE_WORKSPACE_ID'] ?? 'dart-live-e2e';
    final control = MicroVmControlClient(
      baseUrl: config['url']!,
      token: config['token']!,
    );
    final client = MicroVmWorkspaceClient(
      workspaceId: workspaceId,
      control: control,
    );
    try {
      final health = await client.health();
      expect(health['version'], '2.0.0');

      final marker = 'dart-live-${DateTime.now().microsecondsSinceEpoch}';
      final path = '/workspace/dart-live.txt';
      await client.writeFile(path, Uint8List.fromList(utf8.encode(marker)));
      expect(utf8.decode(await client.readFile(path)), marker);

      final ranged = await client.readFile(path, offset: 0, limit: 4);
      expect(utf8.decode(ranged), 'dart');
      final stat = await client.stat(path);
      expect(stat.exists && !stat.isDir, isTrue);
      final listing = await client.list('/workspace');
      expect(listing.items.any((item) => item.name == 'dart-live.txt'), isTrue);
      final glob = await client.glob('dart-live*', path: '/workspace');
      expect(glob.matches, contains('/workspace/dart-live.txt'));
      final grep = await client.grep('dart-live-', path: '/workspace');
      expect(
        grep.matches.any((match) => match.path == '/workspace/dart-live.txt'),
        isTrue,
      );

      final socket = await client.openExecSocket();
      final frames = <Map<String, dynamic>>[];
      final done = Completer<void>();
      socket.listen(
        (raw) {
          final frame =
              jsonDecode(raw is String ? raw : utf8.decode(raw as List<int>))
                  as Map<String, dynamic>;
          frames.add(frame);
          if (frame['type'] == 'exit' || frame['type'] == 'error') {
            if (!done.isCompleted) done.complete();
          }
        },
        onError: (Object error) {
          if (!done.isCompleted) done.completeError(error);
        },
      );
      socket.add(
        jsonEncode({
          'type': 'start',
          'command': "printf DART_OK; exit 3",
          'cwd': '/workspace',
        }),
      );
      await done.future.timeout(const Duration(seconds: 60));
      await socket.close();
      final exitFrame = frames.lastWhere((f) => f['type'] == 'exit');
      expect(exitFrame['exit_code'], 3);
      final output = frames
          .where((f) => f['type'] == 'output' && f['stream'] == 'stdout')
          .map(
            (f) => utf8.decode(base64Decode(f['data'] as String)),
          )
          .join();
      expect(output, 'DART_OK');

      final pty = await client.openPtySocket(
        cwd: '/workspace',
        cols: 80,
        rows: 24,
      );
      final ptyOut = StringBuffer();
      final ptyDone = Completer<void>();
      pty.listen(
        (raw) {
          if (raw is String) {
            ptyOut.write(raw);
          } else if (raw is List<int>) {
            ptyOut.write(utf8.decode(raw, allowMalformed: true));
          }
          if (ptyOut.toString().contains('DART_PTY')) {
            if (!ptyDone.isCompleted) ptyDone.complete();
          }
        },
      );
      pty.add(utf8.encode('echo DART_PTY\n'));
      await ptyDone.future.timeout(const Duration(seconds: 30));
      await pty.close();

      await client.delete(path);
      expect((await client.stat(path)).exists, isFalse);
    } finally {
      await client.close();
      try {
        await control.stopSession(workspaceId);
      } catch (_) {
        // A failure already may have stopped the session.
      }
      control.close();
    }
  }, skip: skip);
}
