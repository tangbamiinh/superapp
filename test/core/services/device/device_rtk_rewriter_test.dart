import 'dart:convert';

import 'package:Kelivo/core/services/device/device_rtk_rewriter.dart';
import 'package:Kelivo/core/services/device/shizuku_bridge.dart';
import 'package:Kelivo/core/services/workspace/rtk_provisioner.dart';
import 'package:flutter_test/flutter_test.dart';

ShizukuShellResult _result({int exitCode = 0, String stdout = ''}) {
  return ShizukuShellResult(
    exitCode: exitCode,
    stdout: stdout,
    stderr: '',
    timedOut: false,
    truncated: false,
    durationMs: 1,
  );
}

void main() {
  late List<String> commands;

  Future<ShizukuShellResult> Function(String, {int timeoutMs}) fake(
    Future<ShizukuShellResult> Function(String command) handler,
  ) {
    commands = <String>[];
    return (command, {int timeoutMs = 15000}) {
      commands.add(command);
      return handler(command);
    };
  }

  test('rewrite sends the command in base64 and accepts exit 3', () async {
    final rewriter = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async {
        if (command.startsWith('test -x ')) return _result();
        if (command.contains('rtk rewrite -- ')) {
          return _result(exitCode: 3, stdout: 'rtk git status\n');
        }
        return _result();
      }),
    );

    await rewriter.prepare();
    final rewritten = await rewriter.rewrite('git status');

    expect(rewritten, '$kDeviceRtkBinary git status');
    final line = commands.last;
    expect(line, startsWith('$kDeviceRtkBinary rewrite -- '));
    final match = RegExp(
      r"printf %s '([A-Za-z0-9+/=]+)' \| base64 -d",
    ).firstMatch(line)!;
    expect(utf8.decode(base64Decode(match.group(1)!)), 'git status');
  });

  test('rewrite keeps newlines and quotes intact', () async {
    final rewriter = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async {
        if (command.contains('rtk rewrite -- ')) {
          return _result(exitCode: 3, stdout: 'rtk python -c "print(1)"\n');
        }
        return _result();
      }),
    );
    await rewriter.prepare();
    const original = 'python -c "print(1)" &&\nls -l /sdcard';
    await rewriter.rewrite(original);

    final line = commands.last;
    final match = RegExp(
      r"printf %s '([A-Za-z0-9+/=]+)' \| base64 -d",
    ).firstMatch(line)!;
    expect(utf8.decode(base64Decode(match.group(1)!)), original);
  });

  test('rewrite gives every rtk in a chain the absolute path', () async {
    final rewriter = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async {
        if (command.contains('rtk rewrite -- ')) {
          return _result(
            exitCode: 3,
            stdout:
                'cd /sdcard && rtk ls -l Download | head -3; rtk git status',
          );
        }
        return _result();
      }),
    );
    await rewriter.prepare();

    expect(
      await rewriter.rewrite(
        'cd /sdcard && ls -l Download | head -3; git status',
      ),
      'cd /sdcard && $kDeviceRtkBinary ls -l Download | head -3; '
      '$kDeviceRtkBinary git status',
    );
  });

  test('rewrite keeps plain words that contain rtk', () async {
    final rewriter = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async {
        if (command.contains('rtk rewrite -- ')) {
          return _result(exitCode: 3, stdout: 'grep rtk /sdcard/notes.txt');
        }
        return _result();
      }),
    );
    await rewriter.prepare();

    expect(
      await rewriter.rewrite('grep -n rtk /sdcard/notes.txt'),
      'grep rtk /sdcard/notes.txt',
    );
  });

  test('rewrite accepts exit 0 as a rewrite too', () async {
    final rewriter = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async {
        if (command.contains('rtk rewrite -- ')) {
          return _result(exitCode: 0, stdout: 'rtk git status');
        }
        return _result();
      }),
    );
    await rewriter.prepare();
    expect(
      await rewriter.rewrite('git status'),
      '$kDeviceRtkBinary git status',
    );
  });

  test('rewrite returns the command for exit 1, 2 and 127', () async {
    for (final code in [1, 2, 127]) {
      final rewriter = DeviceRtkRewriter(
        arch: 'arm64',
        exec: fake((command) async {
          if (command.contains('rtk rewrite -- ')) {
            return _result(exitCode: code, stdout: 'rtk ls /sdcard');
          }
          return _result();
        }),
      );
      await rewriter.prepare();
      expect(await rewriter.rewrite('ls /sdcard'), 'ls /sdcard');
    }
  });

  test('rewrite returns the command for empty output or a throw', () async {
    final empty = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async {
        if (command.contains('rtk rewrite -- ')) {
          return _result(exitCode: 3, stdout: '  \n');
        }
        return _result();
      }),
    );
    await empty.prepare();
    expect(await empty.rewrite('ls /sdcard'), 'ls /sdcard');

    final throwing = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async {
        if (command.contains('rtk rewrite -- ')) {
          throw StateError('bridge dropped');
        }
        return _result();
      }),
    );
    await throwing.prepare();
    expect(await throwing.rewrite('ls /sdcard'), 'ls /sdcard');
  });

  test('rewrite does nothing before prepare or for rtk commands', () async {
    final rewriter = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async => _result()),
    );
    expect(await rewriter.rewrite('git status'), 'git status');
    expect(commands, isEmpty);

    await rewriter.prepare();
    commands.clear();
    expect(
      await rewriter.rewrite('$kDeviceRtkBinary rewrite -- x'),
      '$kDeviceRtkBinary rewrite -- x',
    );
    expect(commands, isEmpty);
  });

  test('prepare adopts an existing binary and writes the marker', () async {
    final rewriter = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async {
        if (command.startsWith('test -x ')) return _result();
        return _result();
      }),
    );

    await rewriter.prepare();

    expect(commands.first, 'test -x $kDeviceRtkBinary');
    expect(commands[1], contains(kDeviceRtkMarker));
    expect(commands.where((c) => c.contains('curl')), isEmpty);
  });

  test('prepare downloads, verifies and extracts when missing', () async {
    final release = kRtkReleases['arm64']!;
    final rewriter = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async {
        if (command.startsWith('test -x ')) return _result(exitCode: 1);
        if (command.startsWith('curl ')) return _result();
        if (command.startsWith('sha256sum ')) {
          return _result(stdout: '${release.sha256}  $kDeviceRtkArchive\n');
        }
        return _result();
      }),
    );

    await rewriter.prepare();

    final curl = commands.firstWhere((c) => c.startsWith('curl '));
    expect(curl, contains(rtkDownloadUrls('arm64').first.toString()));
    expect(curl, contains(kDeviceRtkArchive));
    final install = commands.firstWhere((c) => c.startsWith('tar xzf '));
    expect(install, contains('chmod 755 $kDeviceRtkBinary'));
    expect(install, contains(kDeviceRtkMarker));
  });

  test('prepare falls back on a bad digest and stops on success', () async {
    final release = kRtkReleases['arm64']!;
    var downloads = 0;
    final rewriter = DeviceRtkRewriter(
      arch: 'arm64',
      exec: fake((command) async {
        if (command.startsWith('test -x ')) return _result(exitCode: 1);
        if (command.startsWith('curl ')) {
          downloads++;
          return _result();
        }
        if (command.startsWith('sha256sum ')) {
          return _result(
            stdout: downloads == 1
                ? 'deadbeef  $kDeviceRtkArchive\n'
                : '${release.sha256}  $kDeviceRtkArchive\n',
          );
        }
        return _result();
      }),
    );

    await rewriter.prepare();

    expect(downloads, 2);
    expect(commands.where((c) => c.contains('gh-proxy.com')), isNotEmpty);
  });

  test(
    'prepare gives up quietly and cools down when every mirror fails',
    () async {
      final rewriter = DeviceRtkRewriter(
        arch: 'arm64',
        exec: fake((command) async {
          if (command.startsWith('test -x ')) return _result(exitCode: 1);
          return _result(exitCode: 22);
        }),
      );

      await rewriter.prepare();
      final firstRun = commands.length;
      expect(firstRun, greaterThan(1));
      expect(await rewriter.rewrite('id'), 'id');

      await rewriter.prepare();
      expect(commands.length, firstRun);
    },
  );

  test('prepare skips architectures without an upstream build', () async {
    final rewriter = DeviceRtkRewriter(
      arch: 'armhf',
      exec: fake((command) async => _result(exitCode: 1)),
    );

    await rewriter.prepare();

    expect(commands, ['test -x $kDeviceRtkBinary']);
  });
}
