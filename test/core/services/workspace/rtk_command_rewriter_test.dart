import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/services/workspace/desktop_shell.dart';
import 'package:Kelivo/core/services/workspace/rtk_command_rewriter.dart';
import 'package:Kelivo/core/services/workspace/workspace_runtime.dart';

/// Answers `rtk rewrite` requests from a table of command to exit code.
class _RewriteRuntime extends WorkspaceRuntime {
  _RewriteRuntime(this.answers);

  final Map<String, (int, String)> answers;
  final List<CommandRequest> requests = [];
  int? failAfter;

  @override
  Future<RuntimeStatus> status() async => const RuntimeStatus(
    ready: true,
    engine: 'proot',
    sandboxed: true,
  );

  @override
  Stream<CommandEvent> run(CommandRequest request) async* {
    requests.add(request);
    if (failAfter != null && requests.length > failAfter!) {
      throw StateError('runtime down');
    }
    if (request.command == 'rtk --version') {
      yield CommandOutput(OutputStreamKind.stdout, utf8.encode('rtk 1.4.0\n'));
      yield _exit(0);
      return;
    }
    final command = request.env[kRtkCommandVariable] ?? '';
    final (code, output) = answers[command] ?? (1, '');
    if (output.isNotEmpty) {
      yield CommandOutput(OutputStreamKind.stdout, utf8.encode(output));
    }
    yield _exit(code);
  }

  CommandExited _exit(int code) => CommandExited(
    exitCode: code,
    timedOut: false,
    cancelled: false,
    interrupted: false,
    duration: Duration.zero,
  );

  @override
  Future<void> cancel(String runId) async {}
}

void main() {
  test('rewrites a command on exit 0 and exit 3', () async {
    final runtime = _RewriteRuntime({
      'git status': (3, 'rtk git status\n'),
      'pytest -q': (0, 'rtk pytest -q\n'),
    });
    final env = {'PATH': '/usr/local/bin:/usr/bin'};

    expect(
      await rewriteWithRtk(
        runtime: runtime,
        command: 'git status',
        cwd: '/workspace',
        env: env,
      ),
      'rtk git status',
    );
    expect(
      await rewriteWithRtk(
        runtime: runtime,
        command: 'pytest -q',
        cwd: '/workspace',
        env: env,
      ),
      'rtk pytest -q',
    );
    final request = runtime.requests.first;
    expect(request.command, r'rtk rewrite -- "$RTK_REWRITE_COMMAND"');
    expect(request.env['RTK_REWRITE_COMMAND'], 'git status');
    expect(request.cwd, '/workspace');
  });

  test('keeps the command when RTK has no filter or denies it', () async {
    final runtime = _RewriteRuntime({
      'rm -rf /': (2, ''),
      'echo hi': (1, ''),
    });
    final env = {'PATH': '/usr/local/bin:/usr/bin'};

    for (final command in ['rm -rf /', 'echo hi']) {
      expect(
        await rewriteWithRtk(
          runtime: runtime,
          command: command,
          cwd: '/workspace',
          env: env,
        ),
        command,
      );
    }
  });

  test('keeps the command when the runtime throws or times out', () async {
    final runtime = _RewriteRuntime({'git status': (3, 'rtk git status\n')})
      ..failAfter = 1;
    expect(
      await rewriteWithRtk(
        runtime: runtime,
        command: 'git status',
        cwd: '/workspace',
        env: const {},
      ),
      'git status',
    );
  });

  test('keeps the command when the answer is empty or huge', () async {
    final runtime = _RewriteRuntime({
      'git status': (3, '   \n'),
      'ls': (3, 'x' * (64 * 1024 + 1)),
    });
    expect(
      await rewriteWithRtk(
        runtime: runtime,
        command: 'git status',
        cwd: '/workspace',
        env: const {},
      ),
      'git status',
    );
    expect(
      await rewriteWithRtk(
        runtime: runtime,
        command: 'ls',
        cwd: '/workspace',
        env: const {},
      ),
      'ls',
    );
  });

  test('skips commands that are already RTK or disabled', () async {
    final runtime = _RewriteRuntime({});
    for (final entry in [
      ('rtk git status', const <String, String>{}),
      ('git status', const {'RTK_DISABLED': '1'}),
    ]) {
      expect(
        await rewriteWithRtk(
          runtime: runtime,
          command: entry.$1,
          cwd: '/workspace',
          env: entry.$2,
        ),
        entry.$1,
      );
    }
    expect(runtime.requests, isEmpty);
  });

  test('passes newlines and quotes through the environment variable', () async {
    const command = "git status && echo 'a b'\npytest -q";
    final runtime = _RewriteRuntime({command: (3, 'rtk git status\n')});
    expect(
      await rewriteWithRtk(
        runtime: runtime,
        command: command,
        cwd: '/workspace',
        env: const {},
      ),
      'rtk git status',
    );
    expect(runtime.requests.single.env['RTK_REWRITE_COMMAND'], command);
  });

  test('does not rewrite through cmd.exe and uses PowerShell syntax', () async {
    final runtime = _RewriteRuntime({'git status': (3, 'rtk git status\n')});
    expect(
      await rewriteWithRtk(
        runtime: runtime,
        command: 'git status',
        cwd: 'C:/work',
        env: const {},
        shell: const DesktopShell('C:\\Windows\\System32\\cmd.exe',
            DesktopShellKind.cmd),
      ),
      'git status',
    );
    expect(runtime.requests, isEmpty);

    expect(
      await rewriteWithRtk(
        runtime: runtime,
        command: 'git status',
        cwd: 'C:/work',
        env: const {},
        shell: const DesktopShell('pwsh', DesktopShellKind.powerShell),
      ),
      'rtk git status',
    );
    expect(
      runtime.requests.single.command,
      r'rtk rewrite -- "$env:RTK_REWRITE_COMMAND"',
    );
  });
}
