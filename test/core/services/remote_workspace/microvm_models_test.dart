import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/services/remote_workspace/microvm_models.dart';

void main() {
  group('MicroVmSession.fromJson', () {
    test('accepts a plain bearer token', () {
      final session = MicroVmSession.fromJson({
        'workspace_id': 'ws-1',
        'microvm_id': 'vm-1',
        'endpoint': 'https://agent.example',
        'auth_token': 'secret',
        'state': 'RUNNING',
        'reused': true,
        'expires_at': 1767225600,
      });
      expect(session.authToken, 'secret');
      expect(session.header, 'X-aws-proxy-auth');
      expect(session.reused, isTrue);
      expect(session.isRunning, isTrue);
      expect(session.expiresAt, isNotNull);
    });

    test('accepts the proxy header map and selects its key', () {
      final session = MicroVmSession.fromJson({
        'workspace_id': 'ws-1',
        'header': 'X-custom',
        'auth_token': {'X-other-header': 'mapped-secret'},
      });
      expect(session.authToken, 'mapped-secret');
      expect(session.header, 'X-other-header');
    });
  });

  test('RemoteWorkspaceEntry parses directory and timestamp fields', () {
    final entry = RemoteWorkspaceEntry.fromJson({
      'name': 'src',
      'is_dir': true,
      'is_symlink': false,
      'size': 4096,
      'mod_time': '2026-12-28T01:02:03Z',
    });
    expect(entry.name, 'src');
    expect(entry.isDir, isTrue);
    expect(entry.modTime, DateTime.utc(2026, 12, 28, 1, 2, 3));
  });

  test('RemoteWorkspaceStat parses numeric strings', () {
    final stat = RemoteWorkspaceStat.fromJson({
      'path': '/workspace/a.txt',
      'exists': true,
      'is_dir': false,
      'is_symlink': false,
      'size': '12',
    });
    expect(stat.exists, isTrue);
    expect(stat.isDir, isFalse);
    expect(stat.size, 12);
  });

  test('RemoteGrepMatch preserves line information', () {
    final match = RemoteGrepMatch.fromJson({
      'path': '/workspace/a.txt',
      'line_number': 3,
      'line': 'needle',
    });
    expect(match.lineNumber, 3);
    expect(match.line, 'needle');
  });
}
