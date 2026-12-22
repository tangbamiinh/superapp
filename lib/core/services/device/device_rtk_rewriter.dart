import 'dart:convert';
import 'dart:ffi';

import 'package:Kelivo/core/services/device/shizuku_bridge.dart';
import 'package:Kelivo/core/services/logging/flutter_logger.dart';
import 'package:Kelivo/core/services/workspace/rtk_provisioner.dart';

/// Device path of the RTK binary used by the device shell.
///
/// `/data/local/tmp` is the one place uid 2000 can write and execute.
const String kDeviceRtkBinary = '/data/local/tmp/rtk';

/// Device path of the marker that records a finished install.
const String kDeviceRtkMarker = '/data/local/tmp/.kelivo-rtk-$kRtkVersion';

/// Device path of the temporary release archive.
const String kDeviceRtkArchive = '/data/local/tmp/.rtk-$kRtkVersion.tgz';

/// Runs one shell command on the device through Shizuku.
typedef ShizukuExec =
    Future<ShizukuShellResult> Function(String command, {int timeoutMs});

/// Rewrites device shell commands through an RTK binary on the device.
///
/// It mirrors the workspace rewriter: the model command travels in a
/// base64 payload, `rtk rewrite` prints the filtered command and exits 0 or
/// 3, and every other outcome keeps the original command.
class DeviceRtkRewriter {
  DeviceRtkRewriter({
    required this.exec,
    String? arch,
    this.mirrors = rtkDownloadUrls,
    this.rewriteTimeout = const Duration(seconds: 3),
    this.downloadTimeout = const Duration(seconds: 60),
    this.retryCooldown = const Duration(minutes: 30),
  }) : _arch = arch ?? deviceRtkArch();

  final ShizukuExec exec;
  final String? _arch;
  final List<Uri> Function(String arch) mirrors;
  final Duration rewriteTimeout;
  final Duration downloadTimeout;
  final Duration retryCooldown;

  bool _ready = false;
  DateTime? _failedAt;

  /// Installs RTK when the binary is missing. Failures stay quiet.
  Future<void> prepare() async {
    if (_ready) return;
    final failedAt = _failedAt;
    if (failedAt != null &&
        DateTime.now().difference(failedAt) < retryCooldown) {
      return;
    }
    try {
      final probe = await exec('test -x $kDeviceRtkBinary');
      if (probe.exitCode == 0) {
        // A user-managed binary takes precedence over the pinned release.
        await exec(
          'test -f $kDeviceRtkMarker || '
          "printf '$kRtkVersion\\n' > $kDeviceRtkMarker",
        );
        _ready = true;
        return;
      }
      final release = kRtkReleases[_arch];
      if (release == null) return;
      for (final uri in mirrors(_arch!)) {
        if (await _install(uri, release)) {
          _ready = true;
          return;
        }
      }
      _failedAt = DateTime.now();
      FlutterLogger.log(
        'Device RTK install failed for every mirror',
        tag: 'RTK',
      );
    } catch (error) {
      _failedAt = DateTime.now();
      FlutterLogger.log('Device RTK preparation failed: $error', tag: 'RTK');
    }
  }

  /// Returns the filtered command, or [command] when RTK cannot help.
  Future<String> rewrite(String command) async {
    if (!_ready) return command;
    final trimmed = command.trimLeft();
    if (trimmed.startsWith('$kDeviceRtkBinary ') ||
        trimmed.startsWith('rtk ')) {
      return command;
    }
    final encoded = base64Encode(utf8.encode(command));
    final line =
        '$kDeviceRtkBinary rewrite -- '
        '"\$(printf %s \'$encoded\' | base64 -d)"';
    try {
      final result = await exec(line, timeoutMs: rewriteTimeout.inMilliseconds);
      if (result.exitCode != 0 && result.exitCode != 3) return command;
      final rewritten = result.stdout.trim();
      if (rewritten.isEmpty || rewritten == command) return command;
      return _localize(rewritten);
    } catch (_) {
      return command;
    }
  }

  /// Replaces the bare `rtk` at each command start with the absolute path.
  ///
  /// Android PATH has no `/data/local/tmp`, so `rtk ls` fails with exit 127.
  /// RTK prints `rtk` at the start of a chain or after `&&`, `||`, `;` or `|`.
  String _localize(String command) {
    return command.replaceAllMapped(
      RegExp(r'(^|(?:&&|\|\||;|\|)\s*)rtk(?=\s|$)'),
      (match) => '${match.group(1)}$kDeviceRtkBinary',
    );
  }

  Future<bool> _install(Uri uri, RtkRelease release) async {
    final download = await exec(
      "curl -fsSL -o $kDeviceRtkArchive '$uri'",
      timeoutMs: downloadTimeout.inMilliseconds,
    );
    if (download.exitCode != 0) {
      FlutterLogger.log('Device RTK download $uri failed', tag: 'RTK');
      return false;
    }
    final sum = await exec('sha256sum $kDeviceRtkArchive');
    final digest = sum.stdout.trim().split(RegExp(r'\s+')).first.toLowerCase();
    if (digest != release.sha256) {
      FlutterLogger.log(
        'Device RTK download $uri checksum mismatch',
        tag: 'RTK',
      );
      return false;
    }
    final install = await exec(
      'tar xzf $kDeviceRtkArchive -C /data/local/tmp rtk && '
      'chmod 755 $kDeviceRtkBinary && '
      "printf '$kRtkVersion\\n' > $kDeviceRtkMarker && "
      'rm -f $kDeviceRtkArchive',
    );
    if (install.exitCode != 0) {
      FlutterLogger.log('Device RTK extract failed', tag: 'RTK');
      return false;
    }
    FlutterLogger.log(
      'Installed device RTK $kRtkVersion from $uri',
      tag: 'RTK',
    );
    return true;
  }
}

/// Maps the running engine ABI to the release architecture key.
String? deviceRtkArch() {
  final abi = Abi.current();
  if (abi == Abi.androidArm64 || abi == Abi.linuxArm64) return 'arm64';
  if (abi == Abi.androidX64 || abi == Abi.linuxX64) return 'amd64';
  return null;
}
