import 'dart:convert';
import 'dart:typed_data';

import 'desktop_shell.dart';
import 'workspace_runtime.dart';

/// Upper bound for the rewritten command text. A larger answer is ignored.
const int _maxRewrittenBytes = 64 * 1024;

/// Environment variable that carries the command to `rtk rewrite`.
const String kRtkCommandVariable = 'RTK_REWRITE_COMMAND';

/// The command line that asks the guest `rtk rewrite` for the filtered form.
///
/// The model command travels in [kRtkCommandVariable], so quotes and
/// newlines never reach the shell parser. `cmd.exe` has no quoting that
/// passes arbitrary text as one argument, so it returns null and callers
/// keep the original command.
String? rtkRewriteCommandLine(DesktopShell? shell) {
  return switch (shell?.kind) {
    DesktopShellKind.cmd => null,
    DesktopShellKind.powerShell =>
      'rtk rewrite -- "\$env:RTK_REWRITE_COMMAND"',
    _ => 'rtk rewrite -- "\$RTK_REWRITE_COMMAND"',
  };
}

/// Rewrites a shell command through the guest `rtk rewrite` binary.
///
/// `rtk rewrite -- "$RTK_REWRITE_COMMAND"` prints the new command and exits
/// 0 or 3. Exit 1 means "no filter" and exit 2 means "denied".
/// Any other outcome, including a missing binary or a timeout, returns
/// [command] unchanged, so RTK filtering never blocks the shell.
Future<String> rewriteWithRtk({
  required WorkspaceRuntime runtime,
  required String command,
  required String cwd,
  required Map<String, String> env,
  DesktopShell? shell,
  Duration timeout = const Duration(seconds: 3),
  bool Function()? isCancelled,
}) async {
  if (isCancelled?.call() ?? false) return command;
  if (command.trimLeft().startsWith('rtk ')) return command;
  if (env['RTK_DISABLED'] == '1') return command;
  final line = rtkRewriteCommandLine(shell);
  if (line == null) return command;

  final stdout = BytesBuilder(copy: false);
  CommandExited? exited;
  try {
    await for (final event in runtime.run(
      CommandRequest(
        runId: 'rtk-rewrite-${DateTime.now().microsecondsSinceEpoch}',
        command: line,
        cwd: cwd,
        timeout: timeout,
        env: {...env, kRtkCommandVariable: command},
        isCancelled: isCancelled,
      ),
    )) {
      if (event is CommandOutput && event.kind == OutputStreamKind.stdout) {
        if (stdout.length < _maxRewrittenBytes) stdout.add(event.bytes);
      } else if (event is CommandExited) {
        exited = event;
      }
    }
  } catch (_) {
    return command;
  }

  final code = exited?.exitCode;
  if (code != 0 && code != 3) return command;
  if (stdout.length >= _maxRewrittenBytes) return command;
  final rewritten = utf8
      .decode(stdout.takeBytes(), allowMalformed: true)
      .trim();
  if (rewritten.isEmpty || rewritten == command) return command;
  return rewritten;
}
