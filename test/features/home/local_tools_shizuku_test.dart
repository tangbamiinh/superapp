import 'dart:convert';

import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/features/home/services/local_tools_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('app.shizuku_bridge');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const androidAssistant = Assistant(
    id: 'a',
    name: 'A',
    localToolIds: [LocalToolNames.deviceShell, LocalToolNames.shizukuStatus],
  );

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    LocalToolsService.resetDeviceRtk();
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  String statusJson({bool running = true, String permission = 'granted'}) =>
      jsonEncode({
        'supported': true,
        'installed': true,
        'running': running,
        'uid': 2000,
        'version': 135,
        'permission': permission,
        'rationale': false,
        'serviceConnected': false,
      });

  String shellJson({int exitCode = 0, String stdout = ''}) => jsonEncode({
    'exitCode': exitCode,
    'stdout': stdout,
    'stderr': '',
    'timedOut': false,
    'truncated': false,
    'durationMs': 1,
  });

  /// Answers the RTK probe and rewrite calls that device_shell makes first.
  /// Returns the JSON reply, or null when [command] is the real command.
  String? rtkReply(String command, {String? rewrite}) {
    if (command.startsWith('test -x /data/local/tmp/rtk')) {
      return shellJson();
    }
    if (command.contains('.kelivo-rtk-')) return shellJson();
    if (command.contains('rtk rewrite -- ')) {
      return shellJson(
        exitCode: rewrite == null ? 1 : 3,
        stdout: rewrite ?? '',
      );
    }
    return null;
  }

  test('Shizuku tools are registered, Android-only and approval-gated', () {
    expect(LocalToolNames.all, contains(LocalToolNames.deviceShell));
    expect(LocalToolNames.all, contains(LocalToolNames.shizukuStatus));
    expect(
      LocalToolNames.requiresUserApproval,
      contains(LocalToolNames.deviceShell),
    );
    expect(
      LocalToolNames.requiresUserApproval,
      isNot(contains(LocalToolNames.shizukuStatus)),
    );

    final shell = LocalToolsService.definitionFor(LocalToolNames.deviceShell);
    final function = shell['function'] as Map<String, dynamic>;
    expect(function['name'], LocalToolNames.deviceShell);
    final parameters = function['parameters'] as Map<String, dynamic>;
    expect(parameters['required'], ['command']);

    final status = LocalToolsService.definitionFor(
      LocalToolNames.shizukuStatus,
    );
    expect(
      (status['function'] as Map<String, dynamic>)['name'],
      LocalToolNames.shizukuStatus,
    );

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(
      LocalToolsService.isAvailableOnThisPlatform(LocalToolNames.deviceShell),
      isTrue,
    );

    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(
      LocalToolsService.isAvailableOnThisPlatform(LocalToolNames.deviceShell),
      isFalse,
    );
    expect(
      LocalToolsService.isAvailableOnThisPlatform(LocalToolNames.shizukuStatus),
      isFalse,
    );
  });

  test('device_shell runs a command when Shizuku is ready', () async {
    final calls = <String>[];
    final commands = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'status') return statusJson();
      expect(call.method, 'exec');
      final args = jsonDecode(call.arguments as String) as Map;
      final command = args['command'] as String;
      commands.add(command);
      final rtk = rtkReply(command);
      if (rtk != null) return rtk;
      expect(command, 'id');
      expect(args['timeoutMs'], 5000);
      return shellJson(stdout: 'uid=2000(shell) gid=2000(shell)');
    });

    final raw = await LocalToolsService.tryHandleToolCall(
      LocalToolNames.deviceShell,
      {'command': 'id', 'timeout_ms': 5000},
      androidAssistant,
    );

    expect(raw, isNotNull);
    final result = jsonDecode(raw!) as Map<String, dynamic>;
    expect(result['exitCode'], 0);
    expect(result['stdout'], contains('uid=2000(shell)'));
    expect(result['timedOut'], isFalse);
    expect(result.containsKey('command'), isFalse);
    expect(commands.last, 'id');
    expect(calls.first, 'status');
  });

  test('device_shell runs the rewritten command and reports it', () async {
    final commands = <String>[];
    var rewriteReply = 'rtk ls -l /sdcard/Download';
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'status') return statusJson();
      final command =
          (jsonDecode(call.arguments as String) as Map)['command'] as String;
      commands.add(command);
      final rtk = rtkReply(command, rewrite: rewriteReply);
      if (rtk != null) return rtk;
      return shellJson(stdout: 'rewritten-output');
    });

    final raw = await LocalToolsService.tryHandleToolCall(
      LocalToolNames.deviceShell,
      {'command': 'ls -l /sdcard/Download'},
      androidAssistant,
    );

    final result = jsonDecode(raw!) as Map<String, dynamic>;
    expect(result['command'], '/data/local/tmp/rtk ls -l /sdcard/Download');
    expect(result['stdout'], 'rewritten-output');
    expect(commands.last, '/data/local/tmp/rtk ls -l /sdcard/Download');
  });

  test('device_shell keeps the command when rtk has no filter', () async {
    final commands = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'status') return statusJson();
      final command =
          (jsonDecode(call.arguments as String) as Map)['command'] as String;
      commands.add(command);
      // rtkReply with no rewrite answers exit 1, so nothing changes.
      return rtkReply(command) ?? shellJson(stdout: 'uid=2000(shell)');
    });

    final raw = await LocalToolsService.tryHandleToolCall(
      LocalToolNames.deviceShell,
      {'command': 'pm list packages'},
      androidAssistant,
    );

    final result = jsonDecode(raw!) as Map<String, dynamic>;
    expect(result.containsKey('command'), isFalse);
    expect(commands.last, 'pm list packages');
  });

  test('device_shell caps large output to a head and tail preview', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'status') return statusJson();
      final command =
          (jsonDecode(call.arguments as String) as Map)['command'] as String;
      final rtk = rtkReply(command);
      if (rtk != null) return rtk;
      return shellJson(stdout: '${'H' * 40000}${'T' * 40000}');
    });

    final raw = await LocalToolsService.tryHandleToolCall(
      LocalToolNames.deviceShell,
      {'command': 'logcat -d'},
      androidAssistant,
    );

    final result = jsonDecode(raw!) as Map<String, dynamic>;
    final stdout = result['stdout'] as String;
    expect(result['truncated'], isTrue);
    expect(result['note'], contains('16 KB head and tail'));
    expect(utf8.encode(stdout).length, lessThanOrEqualTo(16 * 1024));
    expect(stdout, startsWith('H'));
    expect(stdout, endsWith('T'));
    expect(stdout, contains('...[truncated]...'));
  });

  test('device_shell asks for permission once when it is denied', () async {
    var granted = false;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'status':
          return statusJson(permission: granted ? 'granted' : 'denied');
        case 'requestPermission':
          granted = true;
          return jsonEncode({'granted': true});
        case 'exec':
          final command =
              (jsonDecode(call.arguments as String) as Map)['command']
                  as String;
          return rtkReply(command) ?? shellJson(stdout: 'ok');
      }
      fail('unexpected call ${call.method}');
    });

    final raw = await LocalToolsService.tryHandleToolCall(
      LocalToolNames.deviceShell,
      {'command': 'echo ok'},
      androidAssistant,
    );

    final result = jsonDecode(raw!) as Map<String, dynamic>;
    expect(result['stdout'], 'ok');
    expect(calls.take(3), ['status', 'requestPermission', 'status']);
    expect(calls.where((c) => c == 'requestPermission').length, 1);
    expect(calls.last, 'exec');
  });

  test(
    'denied permission and stopped Shizuku return model-readable errors',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'status') return statusJson(permission: 'denied');
        if (call.method == 'requestPermission') {
          return jsonEncode({'granted': false, 'error': 'permission_timeout'});
        }
        fail('exec must not run without permission');
      });

      final denied =
          jsonDecode(
                (await LocalToolsService.tryHandleToolCall(
                  LocalToolNames.deviceShell,
                  {'command': 'id'},
                  androidAssistant,
                ))!,
              )
              as Map<String, dynamic>;
      expect(denied['error'], 'shizuku_permission_denied');
      expect(denied['detail'], 'permission_timeout');

      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'status') return statusJson(running: false);
        fail('no other call is valid when Shizuku is stopped');
      });

      final stopped =
          jsonDecode(
                (await LocalToolsService.tryHandleToolCall(
                  LocalToolNames.deviceShell,
                  {'command': 'id'},
                  androidAssistant,
                ))!,
              )
              as Map<String, dynamic>;
      expect(stopped['error'], 'shizuku_not_running');

      final missing =
          jsonDecode(
                (await LocalToolsService.tryHandleToolCall(
                  LocalToolNames.deviceShell,
                  {'command': '   '},
                  androidAssistant,
                ))!,
              )
              as Map<String, dynamic>;
      expect(missing['error'], 'invalid_arguments');
    },
  );

  test('shizuku_status reports the bridge state', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'status');
      return statusJson();
    });

    final result =
        jsonDecode(
              (await LocalToolsService.tryHandleToolCall(
                LocalToolNames.shizukuStatus,
                const {},
                androidAssistant,
              ))!,
            )
            as Map<String, dynamic>;

    expect(result['installed'], isTrue);
    expect(result['running'], isTrue);
    expect(result['ready'], isTrue);
    expect(result['permission'], 'granted');
    expect(result['uid'], 2000);
  });

  test('disabled tool is never executed', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      fail('a disabled tool must not reach the bridge');
    });
    const disabled = Assistant(id: 'b', name: 'B');

    final result = await LocalToolsService.tryHandleToolCall(
      LocalToolNames.deviceShell,
      {'command': 'id'},
      disabled,
    );
    expect(result, isNull);
  });
}
