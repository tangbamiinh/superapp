import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../workspace/desktop_shell.dart';
import '../workspace/workspace_runtime.dart';
import 'microvm_workspace_client.dart';

const _remoteShell = DesktopShell('/bin/bash', DesktopShellKind.posix);

/// Workspace runtime backed by the MicroVM agent.
class MicroVmRuntime implements WorkspaceStdioRuntime {
  MicroVmRuntime({required this.clientFactory});

  final Future<MicroVmWorkspaceClient> Function() clientFactory;
  final Map<String, _ActiveRun> _runs = {};
  RuntimeStatus? _lastStatus;

  Future<MicroVmWorkspaceClient> get client => clientFactory();

  @override
  bool get supportsPty => true;

  @override
  bool get supportsSystemTerminal => false;

  @override
  bool get supportsFileManager => false;

  @override
  bool get supportsRtkRewrite => false;

  @override
  Future<RuntimeStatus> status() async {
    try {
      final workspace = await clientFactory();
      final session = await workspace.control.status(workspace.workspaceId);
      final activeState =
          session.active &&
          (session.state == 'RUNNING' ||
              session.state == 'SUSPENDED' ||
              session.state == 'STARTING' ||
              session.state == 'SUSPENDING' ||
              session.state == 'RESUMING');
      final reason = activeState
          ? (session.state == 'SUSPENDED'
                ? 'MicroVM suspended; it wakes on use'
                : null)
          : (session.stateReason ??
                'No active MicroVM session; starts on demand');
      final result = RuntimeStatus(
        // A configured workspace runtime is usable: the first operation
        // starts or resumes the MicroVM. A control-plane failure still returns
        // ready=false from the catch below.
        ready: true,
        reason: reason,
        engine: 'microvm',
        sandboxed: true,
        shell: _remoteShell,
      );
      _lastStatus = result;
      return result;
    } catch (error) {
      final result = RuntimeStatus(
        ready: false,
        reason: error is Exception ? error.toString() : 'MicroVM unavailable',
        engine: 'microvm',
        sandboxed: true,
        shell: _remoteShell,
      );
      _lastStatus = result;
      return result;
    }
  }

  RuntimeStatus? get lastStatus => _lastStatus;

  @override
  Stream<CommandEvent> run(CommandRequest request) {
    late StreamController<CommandEvent> controller;
    final active = _ActiveRun(request);
    controller = StreamController<CommandEvent>(
      onListen: () {
        _runs[request.runId] = active;
        active.start(controller, clientFactory, () {
          if (identical(_runs[request.runId], active)) {
            _runs.remove(request.runId);
          }
        });
      },
      onCancel: () async {
        await active.cancel();
      },
    );
    return controller.stream;
  }

  @override
  Future<void> cancel(String runId) async {
    final active = _runs[runId];
    if (active == null) return;
    await active.cancel();
  }

  @override
  Future<void> writeStdin(String runId, Uint8List data) async {
    final active = _runs[runId];
    if (active == null) {
      throw StateError('No active remote command for run $runId');
    }
    await active.writeStdin(data);
  }

  @override
  Future<PtySession> openPty({
    required List<Mount> mounts,
    required String cwd,
    required Map<String, String> env,
    required int cols,
    required int rows,
  }) async {
    final workspace = await clientFactory();
    final socket = await workspace.openPtySocket(
      cwd: cwd,
      cols: cols,
      rows: rows,
      env: env,
    );
    return _MicroVmPtySession(socket);
  }

  @override
  Future<void> openInSystemTerminal(
    String hostPath, {
    bool runAsAdmin = false,
  }) async {
    throw UnsupportedError('Remote workspaces cannot open a system terminal.');
  }

  @override
  Future<void> revealInFileManager(String hostPath) async {
    throw UnsupportedError('Remote workspaces have no system file manager.');
  }
}

class _ActiveRun {
  _ActiveRun(this.request);

  final CommandRequest request;
  StreamController<CommandEvent>? _controller;
  WebSocket? _socket;
  Timer? _cancelPoll;
  Timer? _cancelFallback;
  final List<Uint8List> _pendingStdin = [];
  DateTime _startedAt = DateTime.now();
  bool _completed = false;
  bool _cancelling = false;
  bool _started = false;
  void Function()? _onFinished;

  void start(
    StreamController<CommandEvent> controller,
    Future<MicroVmWorkspaceClient> Function() clientFactory,
    void Function() onFinished,
  ) {
    _controller = controller;
    _onFinished = onFinished;
    _startedAt = DateTime.now();
    unawaited(_connect(clientFactory));
  }

  Future<void> _connect(
    Future<MicroVmWorkspaceClient> Function() clientFactory,
  ) async {
    if (request.isCancelled?.call() == true || _cancelling) {
      _finish(
        exitCode: -1,
        timedOut: false,
        cancelled: true,
        interrupted: false,
        duration: Duration.zero,
        terminationConfirmed: true,
      );
      return;
    }
    try {
      final workspace = await clientFactory();
      final socket = await workspace.openExecSocket();
      _socket = socket;
      if (_completed) {
        await socket.close();
        return;
      }
      if (request.isCancelled?.call() == true) {
        _cancelling = true;
      }
      socket.listen(
        _handleMessage,
        onDone: () {
          if (!_completed) {
            _finish(
              exitCode: -1,
              timedOut: false,
              cancelled: _cancelling,
              interrupted: !_cancelling,
              duration: DateTime.now().difference(_startedAt),
              terminationConfirmed: false,
            );
          }
        },
        onError: (Object error) {
          if (!_completed) {
            _emitOutput(
              OutputStreamKind.stderr,
              utf8.encode('Remote command stream failed: $error\n'),
            );
            _finish(
              exitCode: -1,
              timedOut: false,
              cancelled: _cancelling,
              interrupted: true,
              duration: DateTime.now().difference(_startedAt),
              terminationConfirmed: false,
            );
          }
        },
      );
      socket.add(jsonEncode(_startFrame()));
      if (_cancelling) {
        socket.add(jsonEncode({'type': 'cancel'}));
      }
      if (_pendingStdin.isNotEmpty) {
        for (final bytes in _pendingStdin) {
          await _sendStdinBytes(bytes);
        }
        _pendingStdin.clear();
      }
      _cancelPoll?.cancel();
      _cancelPoll = Timer.periodic(const Duration(milliseconds: 300), (_) {
        if (request.isCancelled?.call() == true && !_cancelling) {
          unawaited(cancel());
        }
      });
    } catch (error) {
      if (!_completed) {
        _emitOutput(
          OutputStreamKind.stderr,
          utf8.encode('Remote command could not start: $error\n'),
        );
        _finish(
          exitCode: -1,
          timedOut: false,
          cancelled: _cancelling,
          interrupted: true,
          duration: DateTime.now().difference(_startedAt),
          terminationConfirmed: true,
        );
      }
    }
  }

  Map<String, dynamic> _startFrame() {
    final timeoutSeconds = request.timeout == Duration.zero
        ? 0
        : request.timeout.inMilliseconds / 1000.0;
    return {
      'type': 'start',
      'command': request.command,
      'cwd': request.cwd,
      'env': request.env,
      'timeout_seconds': timeoutSeconds,
      'keep_stdin_open': request.keepStdinOpen,
    };
  }

  void _handleMessage(dynamic raw) {
    if (_completed) return;
    if (raw is! String) return;
    Map<String, dynamic> frame;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      frame = decoded.cast<String, dynamic>();
    } on FormatException {
      return;
    }
    switch (frame['type']) {
      case 'started':
        _started = true;
        final pid = (frame['pid'] as num?)?.toInt();
        _controller?.add(CommandStarted(pid: pid));
      case 'output':
        final stream = frame['stream'] == 'stderr'
            ? OutputStreamKind.stderr
            : OutputStreamKind.stdout;
        final data = frame['data'];
        if (data is String) {
          try {
            _emitOutput(stream, base64Decode(data));
          } on FormatException {
            // Ignore malformed agent output; the exit event still completes.
          }
        }
      case 'error':
        final message = (frame['error'] as String?) ?? 'Remote command failed';
        _emitOutput(OutputStreamKind.stderr, utf8.encode('$message\n'));
        _finish(
          exitCode: -1,
          timedOut: false,
          cancelled: _cancelling,
          interrupted: false,
          duration: DateTime.now().difference(_startedAt),
          terminationConfirmed: true,
        );
      case 'exit':
        _finish(
          exitCode: (frame['exit_code'] as num?)?.toInt() ?? 0,
          timedOut: frame['timed_out'] == true,
          cancelled: frame['cancelled'] == true || _cancelling,
          interrupted: false,
          duration: (frame['duration_ms'] as num?) == null
              ? DateTime.now().difference(_startedAt)
              : Duration(milliseconds: (frame['duration_ms'] as num).toInt()),
          terminationConfirmed: true,
        );
    }
  }

  void _emitOutput(OutputStreamKind kind, List<int> bytes) {
    if (_completed || bytes.isEmpty) return;
    _controller?.add(CommandOutput(kind, Uint8List.fromList(bytes)));
  }

  void _finish({
    required int exitCode,
    required bool timedOut,
    required bool cancelled,
    required bool interrupted,
    required Duration duration,
    required bool terminationConfirmed,
  }) {
    if (_completed) return;
    _completed = true;
    _cancelPoll?.cancel();
    _cancelFallback?.cancel();
    _controller?.add(
      CommandExited(
        exitCode: exitCode,
        timedOut: timedOut,
        cancelled: cancelled,
        interrupted: interrupted,
        duration: duration,
        terminationConfirmed: terminationConfirmed,
      ),
    );
    final controller = _controller;
    if (controller != null && !controller.isClosed) {
      unawaited(controller.close());
    }
    final socket = _socket;
    _socket = null;
    if (socket != null) {
      unawaited(socket.close());
    }
    _onFinished?.call();
  }

  Future<void> writeStdin(Uint8List data) async {
    if (_socket == null) {
      if (!_started) {
        _pendingStdin.add(data);
        return;
      }
      throw StateError('Remote command socket is not open');
    }
    await _sendStdinBytes(data);
  }

  Future<void> _sendStdinBytes(Uint8List data) async {
    final socket = _socket;
    if (socket == null) return;
    socket.add(jsonEncode({'type': 'stdin', 'data': base64Encode(data)}));
  }

  Future<void> cancel() async {
    if (_completed) return;
    if (_cancelling) return;
    _cancelling = true;
    final socket = _socket;
    if (socket == null) {
      _finish(
        exitCode: -1,
        timedOut: false,
        cancelled: true,
        interrupted: false,
        duration: DateTime.now().difference(_startedAt),
        terminationConfirmed: true,
      );
      return;
    }
    try {
      socket.add(jsonEncode({'type': 'cancel'}));
    } catch (_) {
      // Closing below confirms the stream ended.
    }
    _cancelFallback?.cancel();
    _cancelFallback = Timer(const Duration(seconds: 3), () {
      if (!_completed) {
        _finish(
          exitCode: -1,
          timedOut: false,
          cancelled: true,
          interrupted: false,
          duration: DateTime.now().difference(_startedAt),
          terminationConfirmed: false,
        );
      }
    });
  }
}

class _MicroVmPtySession implements PtySession {
  _MicroVmPtySession(this._socket) {
    _socket.listen(
      (data) {
        if (data is List<int>) {
          if (!_output.isClosed) {
            _output.add(Uint8List.fromList(data));
          }
        } else if (data is String && data.startsWith('ERR:')) {
          if (!_output.isClosed) {
            _output.add(Uint8List.fromList(utf8.encode('$data\r\n')));
          }
        }
      },
      onDone: () => _completeExit(-1),
      onError: (_) => _completeExit(-1),
      cancelOnError: true,
    );
  }

  final WebSocket _socket;
  final StreamController<Uint8List> _output = StreamController<Uint8List>();
  final Completer<int> _exitCode = Completer<int>();
  bool _closed = false;

  void _completeExit(int code) {
    if (!_exitCode.isCompleted) _exitCode.complete(code);
    if (!_output.isClosed) unawaited(_output.close());
  }

  @override
  Stream<Uint8List> get output => _output.stream;

  @override
  Future<void> write(Uint8List data) async {
    if (_closed) return;
    _socket.add(data);
  }

  @override
  Future<void> resize(int cols, int rows) async {
    if (_closed) return;
    _socket.add(jsonEncode({'type': 'resize', 'cols': cols, 'rows': rows}));
  }

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _socket.close();
    } catch (_) {}
    _completeExit(-1);
  }
}
