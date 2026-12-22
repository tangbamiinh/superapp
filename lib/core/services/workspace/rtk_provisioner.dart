import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'package:Kelivo/core/services/logging/flutter_logger.dart';

/// RTK release that the sandbox rewrite uses.
const String kRtkVersion = '1.4.0';

/// Guest-relative path of the RTK binary.
const String kRtkGuestBinary = 'usr/local/bin/rtk';

/// Guest-relative path of the marker that records a finished install.
const String kRtkGuestMarker = 'usr/local/bin/.kelivo-rtk-$kRtkVersion';

/// Pinned release asset for one guest architecture.
class RtkRelease {
  const RtkRelease({
    required this.asset,
    required this.sha256,
    required this.bytes,
  });

  final String asset;
  final String sha256;
  final int bytes;
}

/// Release assets, keyed by the rootfs architecture value.
///
/// `armhf` has no upstream musl build, so it is missing and stays unchanged.
const Map<String, RtkRelease> kRtkReleases = {
  'arm64': RtkRelease(
    asset: 'rtk-$kRtkVersion-aarch64-unknown-linux-musl.tar.gz',
    sha256: 'ecea6d948997175637c118f5a083353276cd7f5e9e83b14bf687083121473167',
    bytes: 6800115,
  ),
  'amd64': RtkRelease(
    asset: 'rtk-$kRtkVersion-x86_64-unknown-linux-musl.tar.gz',
    sha256: 'de84bd34266d0bcf78b7a33c94e603611ad29df3eacf8cc24cec411466d141c9',
    bytes: 7622285,
  ),
};

/// Self-hosted mirror, reachable from mainland China.
const String kRtkMirrorBase = 'https://inference.zhiheng.app/rtk';

/// Public proxy that fetches the upstream GitHub asset.
const String kRtkUpstreamProxy = 'https://gh-proxy.com/';

/// Upstream GitHub release, used as the last candidate.
const String kRtkUpstreamBase =
    'https://github.com/rtk-ai/rtk/releases/download/v$kRtkVersion';

/// Download candidates for [arch], in the order they are tried.
List<Uri> rtkDownloadUrls(String arch) {
  final release = kRtkReleases[arch];
  if (release == null) return const <Uri>[];
  final upstream = '$kRtkUpstreamBase/${release.asset}';
  return <Uri>[
    Uri.parse('$kRtkMirrorBase/${release.asset}'),
    Uri.parse('$kRtkUpstreamProxy$upstream'),
    Uri.parse(upstream),
  ];
}

/// Returns the first tar entry named [name], or null when it is absent.
///
/// Only regular files are read. Headers that the release tarball does not
/// use, such as GNU long names, are skipped.
Uint8List? extractTarEntry(Uint8List tar, String name) {
  var offset = 0;
  while (offset + 512 <= tar.length) {
    final header = tar.sublist(offset, offset + 512);
    if (_isZeroBlock(header)) break;
    final entryName = _cString(header, 0, 100);
    final prefix = _cString(header, 345, 155);
    final fullName = prefix.isEmpty ? entryName : '$prefix/$entryName';
    final size = _octal(header, 124, 12);
    final type = header[156];
    final dataStart = offset + 512;
    if (size == null) return null;
    final dataEnd = dataStart + size;
    if (dataEnd > tar.length) return null;
    if ((type == 0 || type == 0x30) && fullName == name) {
      return Uint8List.fromList(tar.sublist(dataStart, dataEnd));
    }
    offset = dataStart + ((size + 511) ~/ 512) * 512;
  }
  return null;
}

bool _isZeroBlock(List<int> block) {
  for (final byte in block) {
    if (byte != 0) return false;
  }
  return true;
}

String _cString(List<int> bytes, int start, int length) {
  final end = bytes.indexOf(0, start);
  final limit = start + length;
  final stop = end < 0 || end > limit ? limit : end;
  return utf8.decode(bytes.sublist(start, stop), allowMalformed: true);
}

int? _octal(List<int> bytes, int start, int length) {
  final text = _cString(bytes, start, length).trim();
  if (text.isEmpty) return 0;
  return int.tryParse(text, radix: 8);
}

/// Runtime that can install the guest `rtk` binary on its own.
abstract interface class RtkProvisioningRuntime {
  /// Installs `rtk` when needed. The call is bounded; a slow download
  /// continues in the background and the next shell command can rewrite.
  Future<void> prepareRtkRewrite();
}

/// Installs the pinned RTK binary into an Android PRoot rootfs on first use.
///
/// The shell rewrite stays fail-open: when every mirror fails, the original
/// command runs and a later shell call retries after [retryCooldown].
class RtkProvisioner {
  RtkProvisioner({
    required this.rootfsDir,
    http.Client? client,
    List<Uri> Function(String arch)? mirrors,
    this.releases = kRtkReleases,
    this.attemptTimeout = const Duration(seconds: 90),
    this.retryCooldown = const Duration(minutes: 30),
    Future<void> Function(String path)? chmod,
  }) : _client = client ?? http.Client(),
       _mirrors = mirrors ?? rtkDownloadUrls,
       _chmod = chmod ?? _defaultChmod;

  final Directory rootfsDir;
  final http.Client _client;
  final List<Uri> Function(String arch) _mirrors;
  final Map<String, RtkRelease> releases;
  final Duration attemptTimeout;
  final Duration retryCooldown;
  final Future<void> Function(String path) _chmod;

  Future<void>? _running;
  DateTime? _failedAt;

  File get binary => File(p.join(rootfsDir.path, kRtkGuestBinary));
  File get marker => File(p.join(rootfsDir.path, kRtkGuestMarker));

  /// Installs RTK for [arch] when it is not installed yet.
  ///
  /// Concurrent callers share one download. When all mirrors fail, calls
  /// return without an error for [retryCooldown].
  Future<void> ensureInstalled(String? arch) {
    if (arch == null || !releases.containsKey(arch)) return Future.value();
    final running = _running;
    if (running != null) return running;
    final failedAt = _failedAt;
    if (failedAt != null &&
        DateTime.now().difference(failedAt) < retryCooldown) {
      return Future.value();
    }
    final task = _install(arch);
    _running = task;
    return task.whenComplete(() => _running = null);
  }

  Future<void> _install(String arch) async {
    if (await marker.exists() && await binary.exists()) return;
    if (await binary.exists()) {
      // A user-managed rtk takes precedence over the pinned release.
      await _writeMarker();
      return;
    }
    final release = releases[arch]!;
    await Directory(p.dirname(binary.path)).create(recursive: true);
    for (final uri in _mirrors(arch)) {
      try {
        final archive = await _download(uri, release);
        if (archive == null) continue;
        final entry = extractTarEntry(archive, 'rtk');
        if (entry == null) {
          FlutterLogger.log(
            'RTK archive from $uri has no rtk entry',
            tag: 'RTK',
          );
          continue;
        }
        final staged = File('${binary.path}.part');
        await staged.writeAsBytes(entry, flush: true);
        await _chmod(staged.path);
        await staged.rename(binary.path);
        await _writeMarker();
        FlutterLogger.log('Installed RTK $kRtkVersion from $uri', tag: 'RTK');
        return;
      } catch (error) {
        FlutterLogger.log('RTK install from $uri failed: $error', tag: 'RTK');
      }
    }
    _failedAt = DateTime.now();
    FlutterLogger.log('RTK install failed for every mirror', tag: 'RTK');
  }

  Future<Uint8List?> _download(Uri uri, RtkRelease release) async {
    final response = await _client.get(uri).timeout(attemptTimeout);
    if (response.statusCode != 200) {
      FlutterLogger.log(
        'RTK download $uri returned HTTP ${response.statusCode}',
        tag: 'RTK',
      );
      return null;
    }
    final bytes = response.bodyBytes;
    if (bytes.length != release.bytes) {
      FlutterLogger.log(
        'RTK download $uri has ${bytes.length} bytes, expected ${release.bytes}',
        tag: 'RTK',
      );
      return null;
    }
    final digest = sha256.convert(bytes).toString();
    if (digest != release.sha256) {
      FlutterLogger.log('RTK download $uri checksum mismatch', tag: 'RTK');
      return null;
    }
    try {
      return Uint8List.fromList(gzip.decode(bytes));
    } catch (error) {
      FlutterLogger.log(
        'RTK archive from $uri is not gzip: $error',
        tag: 'RTK',
      );
      return null;
    }
  }

  Future<void> _writeMarker() async {
    await marker.writeAsString('$kRtkVersion\n', flush: true);
  }

  static Future<void> _defaultChmod(String path) async {
    final result = await Process.run('chmod', ['755', path]);
    if (result.exitCode != 0) {
      throw FileSystemException('chmod 755 failed: ${result.stderr}', path);
    }
  }
}
