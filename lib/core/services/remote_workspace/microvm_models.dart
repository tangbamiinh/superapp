import 'dart:convert';

class MicroVmSession {
  const MicroVmSession({
    required this.workspaceId,
    required this.microvmId,
    required this.endpoint,
    required this.authToken,
    required this.header,
    required this.state,
    required this.reused,
    required this.expiresAt,
    required this.startedAt,
    required this.tokenMintedAt,
  });

  final String workspaceId;
  final String microvmId;
  final String endpoint;
  final String authToken;
  final String header;
  final String state;
  final bool reused;
  final DateTime? expiresAt;
  final DateTime? startedAt;
  final DateTime tokenMintedAt;

  bool get isRunning => state == 'RUNNING';
  bool get isSuspended => state == 'SUSPENDED';
  bool get isResumable =>
      state == 'RUNNING' ||
      state == 'SUSPENDED' ||
      state == 'STARTING' ||
      state == 'SUSPENDING' ||
      state == 'RESUMING';

  factory MicroVmSession.fromJson(Map<String, dynamic> json) {
    final workspaceId = (json['workspace_id'] as String?) ?? '';
    final header = (json['header'] as String?) ?? 'X-aws-proxy-auth';
    final tokenValue = json['auth_token'];
    String token = '';
    String resolvedHeader = header;
    if (tokenValue is String) {
      token = tokenValue;
    } else if (tokenValue is Map) {
      final map = tokenValue.cast<String, dynamic>();
      final selected = map[header] ?? map[resolvedHeader];
      if (selected is String) {
        token = selected;
      } else {
        for (final entry in map.entries) {
          if (entry.value is String) {
            resolvedHeader = entry.key;
            token = entry.value as String;
            break;
          }
        }
      }
    }
    return MicroVmSession(
      workspaceId: workspaceId,
      microvmId: (json['microvm_id'] as String?) ?? '',
      endpoint: (json['endpoint'] as String?) ?? '',
      authToken: token,
      header: resolvedHeader,
      state: (json['state'] as String?) ?? 'RUNNING',
      reused: json['reused'] == true,
      expiresAt: _dateFromEpoch(json['expires_at']),
      startedAt: _dateFromEpoch(json['started_at']),
      tokenMintedAt: DateTime.now(),
    );
  }
}

class MicroVmSessionStatus {
  const MicroVmSessionStatus({
    required this.workspaceId,
    required this.active,
    required this.state,
    this.microvmId,
    this.endpoint,
    this.expiresAt,
    this.startedAt,
    this.stateReason,
    this.error,
  });

  final String workspaceId;
  final bool active;
  final String state;
  final String? microvmId;
  final String? endpoint;
  final DateTime? expiresAt;
  final DateTime? startedAt;
  final String? stateReason;
  final String? error;

  bool get isRunning => active && state == 'RUNNING';
  bool get isSuspended => active && state == 'SUSPENDED';

  factory MicroVmSessionStatus.fromJson(Map<String, dynamic> json) {
    return MicroVmSessionStatus(
      workspaceId: (json['workspace_id'] as String?) ?? '',
      active: json['active'] == true,
      state:
          (json['state'] as String?) ??
          (json['active'] == true ? 'UNKNOWN' : 'IDLE'),
      microvmId: json['microvm_id'] as String?,
      endpoint: json['endpoint'] as String?,
      expiresAt: _dateFromEpoch(json['expires_at']),
      startedAt: _dateFromEpoch(json['started_at']),
      stateReason: json['state_reason'] as String?,
      error: json['error'] as String?,
    );
  }
}

class RemoteWorkspaceStat {
  const RemoteWorkspaceStat({
    required this.path,
    required this.exists,
    required this.isDir,
    required this.isFile,
    required this.size,
    required this.modTime,
    this.realPath,
    this.mode,
  });

  final String path;
  final bool exists;
  final bool isDir;
  final bool isFile;
  final int size;
  final DateTime? modTime;
  final String? realPath;
  final String? mode;

  factory RemoteWorkspaceStat.fromJson(Map<String, dynamic> json) {
    return RemoteWorkspaceStat(
      path: (json['path'] as String?) ?? '',
      exists: json['exists'] == true,
      isDir: json['is_dir'] == true,
      isFile: json['is_file'] == true,
      size: _intValue(json['size']),
      modTime: _dateFromJson(json['mod_time']),
      realPath: json['real_path'] as String?,
      mode: json['mode'] as String?,
    );
  }
}

class RemoteWorkspaceEntry {
  const RemoteWorkspaceEntry({
    required this.name,
    required this.isDir,
    required this.isSymlink,
    required this.size,
    required this.modTime,
    this.mode,
  });

  final String name;
  final bool isDir;
  final bool isSymlink;
  final int size;
  final DateTime? modTime;
  final String? mode;

  factory RemoteWorkspaceEntry.fromJson(Map<String, dynamic> json) {
    return RemoteWorkspaceEntry(
      name: (json['name'] as String?) ?? '',
      isDir: json['is_dir'] == true,
      isSymlink: json['is_symlink'] == true,
      size: _intValue(json['size']),
      modTime: _dateFromJson(json['mod_time']),
      mode: json['mode'] as String?,
    );
  }
}

class RemoteWorkspaceListing {
  const RemoteWorkspaceListing({required this.path, required this.items});

  final String path;
  final List<RemoteWorkspaceEntry> items;
}

class RemoteGlobResult {
  const RemoteGlobResult({required this.matches, required this.truncated});

  final List<String> matches;
  final bool truncated;
}

class RemoteGrepMatch {
  const RemoteGrepMatch({
    required this.path,
    required this.lineNumber,
    required this.line,
  });

  final String path;
  final int lineNumber;
  final String line;

  factory RemoteGrepMatch.fromJson(Map<String, dynamic> json) {
    return RemoteGrepMatch(
      path: (json['path'] as String?) ?? '',
      lineNumber: _intValue(json['line_number']),
      line: (json['line'] as String?) ?? '',
    );
  }
}

class RemoteGrepResult {
  const RemoteGrepResult({
    required this.matches,
    required this.truncated,
    this.skippedFiles = 0,
    this.skippedLongLines = 0,
  });

  final List<RemoteGrepMatch> matches;
  final bool truncated;
  final int skippedFiles;
  final int skippedLongLines;
}

class RemoteZipResult {
  const RemoteZipResult({required this.path, required this.bytes});

  final String path;
  final int bytes;
}

int _intValue(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? 0;
  return 0;
}

DateTime? _dateFromEpoch(Object? value) {
  if (value == null) return null;
  final seconds = _intValue(value);
  if (seconds <= 0) return null;
  return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
}

DateTime? _dateFromJson(Object? value) {
  if (value is String && value.isNotEmpty) {
    return DateTime.tryParse(value);
  }
  return null;
}

Map<String, dynamic> decodeJsonObject(Object? raw) {
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) return raw.cast<String, dynamic>();
  if (raw is String && raw.isNotEmpty) {
    final decoded = jsonDecode(raw);
    if (decoded is Map) return decoded.cast<String, dynamic>();
  }
  return <String, dynamic>{};
}
