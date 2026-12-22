import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

import 'package:Kelivo/core/services/workspace/rtk_provisioner.dart';

Uint8List _octalField(int value, int width) {
  final digits = value.toRadixString(8).padLeft(width - 1, '0');
  return Uint8List.fromList([...ascii.encode(digits), 0]);
}

Uint8List _tarHeader(String name, int size, {int type = 0x30}) {
  final header = Uint8List(512);
  header.setRange(0, name.length, ascii.encode(name));
  header.setRange(100, 107, ascii.encode('0000755'));
  header.setRange(124, 136, _octalField(size, 12));
  header[156] = type;
  header.setRange(257, 262, ascii.encode('ustar'));
  return header;
}

Uint8List _tarGz(Map<String, List<int>> entries) {
  final out = BytesBuilder();
  entries.forEach((name, data) {
    out.add(_tarHeader(name, data.length));
    out.add(data);
    out.add(Uint8List((512 - data.length % 512) % 512));
  });
  out.add(Uint8List(1024));
  return Uint8List.fromList(gzip.encode(out.toBytes()));
}

const _binary = <int>[0x7f, 0x45, 0x4c, 0x46, 1, 2, 3, 4];

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('rtk-prov-');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  RtkRelease releaseFor(List<int> archive, {String? digest}) {
    return RtkRelease(
      asset: 'rtk.tar.gz',
      sha256: digest ?? sha256.convert(archive).toString(),
      bytes: archive.length,
    );
  }

  File binaryFile() => File(p.join(tmp.path, kRtkGuestBinary));
  File markerFile() => File(p.join(tmp.path, kRtkGuestMarker));

  test('extractTarEntry reads the rtk file and skips other entries', () {
    final archive = Uint8List.fromList(
      gzip.decode(
        _tarGz({
          'LICENSE': List<int>.filled(700, 0x41),
          'rtk': _binary,
          'LICENSE-ENGINE': List<int>.filled(10, 0x42),
        }),
      ),
    );
    expect(extractTarEntry(archive, 'rtk'), _binary);
    expect(extractTarEntry(archive, 'missing'), isNull);
  });

  test('installs the binary, chmods it and writes the marker', () async {
    final archive = _tarGz({
      'LICENSE': [1, 2, 3],
      'rtk': _binary,
    });
    final requests = <String>[];
    final chmods = <String>[];
    final mirror = Uri.parse('https://mirror.test/rtk.tar.gz');
    final underTest = RtkProvisioner(
      rootfsDir: tmp,
      client: MockClient((request) async {
        requests.add(request.url.toString());
        return http.Response.bytes(archive, 200);
      }),
      mirrors: (_) => [mirror],
      releases: {'arm64': releaseFor(archive)},
      chmod: (path) async => chmods.add(path),
    );

    await underTest.ensureInstalled('arm64');

    expect(requests, [mirror.toString()]);
    expect(chmods, ['${binaryFile().path}.part']);
    expect(await binaryFile().readAsBytes(), _binary);
    expect(await markerFile().exists(), isTrue);
    expect(
      binaryFile().parent.listSync().map((e) => p.basename(e.path)),
      isNot(contains('rtk.part')),
    );
  });

  test('skips the download when the marker and binary exist', () async {
    final archive = _tarGz({'rtk': _binary});
    final requests = <String>[];
    await binaryFile().create(recursive: true);
    await markerFile().create(recursive: true);
    final underTest = RtkProvisioner(
      rootfsDir: tmp,
      client: MockClient((request) async {
        requests.add(request.url.toString());
        return http.Response.bytes(archive, 200);
      }),
      mirrors: (_) => [Uri.parse('https://mirror.test/rtk.tar.gz')],
      releases: {'arm64': releaseFor(archive)},
      chmod: (_) async {},
    );

    await underTest.ensureInstalled('arm64');

    expect(requests, isEmpty);
  });

  test('adopts a user-installed binary without a download', () async {
    final archive = _tarGz({'rtk': _binary});
    final requests = <String>[];
    await binaryFile().create(recursive: true);
    final underTest = RtkProvisioner(
      rootfsDir: tmp,
      client: MockClient((request) async {
        requests.add(request.url.toString());
        return http.Response.bytes(archive, 200);
      }),
      mirrors: (_) => [Uri.parse('https://mirror.test/rtk.tar.gz')],
      releases: {'arm64': releaseFor(archive)},
      chmod: (_) async {},
    );

    await underTest.ensureInstalled('arm64');

    expect(requests, isEmpty);
    expect(await markerFile().exists(), isTrue);
  });

  test('ignores an architecture without an upstream build', () async {
    final archive = _tarGz({'rtk': _binary});
    final requests = <String>[];
    final underTest = RtkProvisioner(
      rootfsDir: tmp,
      client: MockClient((request) async {
        requests.add(request.url.toString());
        return http.Response.bytes(archive, 200);
      }),
      mirrors: (_) => [Uri.parse('https://mirror.test/rtk.tar.gz')],
      releases: {'arm64': releaseFor(archive)},
      chmod: (_) async {},
    );

    await underTest.ensureInstalled('armhf');
    await underTest.ensureInstalled(null);

    expect(requests, isEmpty);
    expect(await binaryFile().exists(), isFalse);
  });

  test('falls back to the next mirror on a bad digest', () async {
    final archive = _tarGz({'rtk': _binary});
    final requests = <String>[];
    final mirrors = [
      Uri.parse('https://mirror.test/a.tar.gz'),
      Uri.parse('https://mirror.test/b.tar.gz'),
    ];
    final underTest = RtkProvisioner(
      rootfsDir: tmp,
      client: MockClient((request) async {
        requests.add(request.url.toString());
        if (requests.length == 1) {
          return http.Response.bytes(List<int>.filled(archive.length, 1), 200);
        }
        return http.Response.bytes(archive, 200);
      }),
      mirrors: (_) => mirrors,
      releases: {'arm64': releaseFor(archive)},
      chmod: (_) async {},
    );

    await underTest.ensureInstalled('arm64');

    expect(requests, [mirrors[0].toString(), mirrors[1].toString()]);
    expect(await binaryFile().readAsBytes(), _binary);
  });

  test('falls back when the mirror returns HTTP 404', () async {
    final archive = _tarGz({'rtk': _binary});
    final requests = <String>[];
    final underTest = RtkProvisioner(
      rootfsDir: tmp,
      client: MockClient((request) async {
        requests.add(request.url.toString());
        if (requests.length == 1) return http.Response('nope', 404);
        return http.Response.bytes(archive, 200);
      }),
      mirrors: (_) => [
        Uri.parse('https://mirror.test/a.tar.gz'),
        Uri.parse('https://mirror.test/b.tar.gz'),
      ],
      releases: {'arm64': releaseFor(archive)},
      chmod: (_) async {},
    );

    await underTest.ensureInstalled('arm64');

    expect(requests.length, 2);
    expect(await binaryFile().readAsBytes(), _binary);
  });

  test('gives up quietly when every mirror fails and cools down', () async {
    final archive = _tarGz({'rtk': _binary});
    final requests = <String>[];
    final underTest = RtkProvisioner(
      rootfsDir: tmp,
      client: MockClient((request) async {
        requests.add(request.url.toString());
        return http.Response('', 503);
      }),
      mirrors: (_) => [
        Uri.parse('https://mirror.test/a.tar.gz'),
        Uri.parse('https://mirror.test/b.tar.gz'),
      ],
      releases: {'arm64': releaseFor(archive)},
      chmod: (_) async {},
    );

    await underTest.ensureInstalled('arm64');
    expect(requests.length, 2);
    expect(await binaryFile().exists(), isFalse);
    expect(await markerFile().exists(), isFalse);

    await underTest.ensureInstalled('arm64');
    expect(requests.length, 2);
  });

  test('rejects an archive with an entry outside the format', () async {
    final archive = Uint8List.fromList([1, 2, 3, 4]);
    final underTest = RtkProvisioner(
      rootfsDir: tmp,
      client: MockClient((request) async => http.Response.bytes(archive, 200)),
      mirrors: (_) => [Uri.parse('https://mirror.test/a.tar.gz')],
      releases: {'arm64': releaseFor(archive)},
      chmod: (_) async {},
    );

    await underTest.ensureInstalled('arm64');

    expect(await binaryFile().exists(), isFalse);
    expect(await markerFile().exists(), isFalse);
  });

  test('concurrent calls share one download', () async {
    final archive = _tarGz({'rtk': _binary});
    final requests = <String>[];
    final underTest = RtkProvisioner(
      rootfsDir: tmp,
      client: MockClient((request) async {
        requests.add(request.url.toString());
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return http.Response.bytes(archive, 200);
      }),
      mirrors: (_) => [Uri.parse('https://mirror.test/a.tar.gz')],
      releases: {'arm64': releaseFor(archive)},
      chmod: (_) async {},
    );

    await Future.wait([
      underTest.ensureInstalled('arm64'),
      underTest.ensureInstalled('arm64'),
    ]);

    expect(requests.length, 1);
    expect(await binaryFile().readAsBytes(), _binary);
  });

  test('default mirrors reach the self-hosted copy first', () {
    for (final arch in ['arm64', 'amd64']) {
      final urls = rtkDownloadUrls(arch);
      expect(urls, hasLength(3));
      expect(urls.first.toString(), startsWith(kRtkMirrorBase));
      expect(urls[1].toString(), startsWith(kRtkUpstreamProxy));
      expect(
        urls.last.toString(),
        startsWith('https://github.com/rtk-ai/rtk/'),
      );
      expect(urls.first.pathSegments.last, contains(kRtkVersion));
    }
    expect(rtkDownloadUrls('armhf'), isEmpty);
  });
}
