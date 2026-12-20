import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kReleaseMode;
import 'package:speech_to_text/speech_recognition_result.dart' show ResultType;
import 'package:speech_to_text/speech_to_text.dart';

/// How a system recognition result relates to the listening session.
///
/// Google's recognizer on Android 13+ can keep one session open across pauses.
/// It marks each finished phrase with [intermediate] and then restarts partial
/// results for the next phrase. [SystemAsrResultType.finalResult] ends the session.
enum SystemAsrResultType { partial, intermediate, finalResult }

typedef SystemAsrTranscriptCallback =
    void Function(String transcript, SystemAsrResultType type);
typedef SystemAsrSoundLevelCallback = void Function(double level);
typedef SystemAsrErrorCallback = void Function(SystemAsrError error);

/// macOS debug/profile builds are excluded from the plugin authorization path.
///
/// Flutter currently starts desktop debug apps by executing the bundle binary
/// directly. macOS TCC can then attribute speech authorization to the parent
/// IDE instead of this app and terminates the process before Dart can handle
/// the failure. Normal release bundles are launched through LaunchServices and
/// keep native macOS system recognition available.
bool canInitializeSystemAsrOnPlatform(
  TargetPlatform platform, {
  bool isReleaseMode = kReleaseMode,
}) => platform != TargetPlatform.macOS || isReleaseMode;

enum SystemAsrState {
  uninitialized,
  initializing,
  ready,
  listening,
  stopping,
  unavailable,
  disposed,
}

class SystemAsrLocale {
  const SystemAsrLocale({required this.id, required this.name});

  final String id;
  final String name;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SystemAsrLocale && other.id == id && other.name == name;

  @override
  int get hashCode => Object.hash(id, name);
}

class SystemAsrError {
  const SystemAsrError({required this.message, required this.isPermanent});

  final String message;
  final bool isPermanent;
}

/// Small boundary around [SpeechToText] so the service can be tested without
/// platform channels.
abstract interface class SystemAsrBackend {
  Future<bool> initialize({
    required SystemAsrErrorCallback onError,
    required void Function(String status) onStatus,
  });

  Future<List<SystemAsrLocale>> locales();

  Future<SystemAsrLocale?> systemLocale();

  Future<void> listen({
    required String? localeId,
    required Duration listenFor,
    required Duration pauseFor,
    required SystemAsrTranscriptCallback onTranscript,
    required SystemAsrSoundLevelCallback onSoundLevel,
  });

  Future<void> stop();

  Future<void> cancel();
}

class SpeechToTextSystemAsrBackend implements SystemAsrBackend {
  SpeechToTextSystemAsrBackend({SpeechToText? speechToText})
    : _speechToText = speechToText ?? SpeechToText();

  final SpeechToText _speechToText;

  @override
  Future<bool> initialize({
    required SystemAsrErrorCallback onError,
    required void Function(String status) onStatus,
  }) {
    if (!canInitializeSystemAsrOnPlatform(defaultTargetPlatform)) {
      return Future<bool>.value(false);
    }
    return _speechToText.initialize(
      onError: (error) => onError(
        SystemAsrError(message: error.errorMsg, isPermanent: error.permanent),
      ),
      onStatus: onStatus,
      options: <SpeechConfigOption>[SpeechToText.androidIntentLookup],
    );
  }

  @override
  Future<List<SystemAsrLocale>> locales() async {
    final values = await _speechToText.locales();
    return values
        .map(
          (locale) => SystemAsrLocale(id: locale.localeId, name: locale.name),
        )
        .toList(growable: false);
  }

  @override
  Future<SystemAsrLocale?> systemLocale() async {
    final locale = await _speechToText.systemLocale();
    if (locale == null) return null;
    return SystemAsrLocale(id: locale.localeId, name: locale.name);
  }

  @override
  Future<void> listen({
    required String? localeId,
    required Duration listenFor,
    required Duration pauseFor,
    required SystemAsrTranscriptCallback onTranscript,
    required SystemAsrSoundLevelCallback onSoundLevel,
  }) async {
    await _speechToText.listen(
      onResult: (result) {
        final type = switch (result.resultTypeValue) {
          ResultType.finalResult => SystemAsrResultType.finalResult,
          ResultType.intermediate => SystemAsrResultType.intermediate,
          ResultType.partial => SystemAsrResultType.partial,
        };
        onTranscript(result.recognizedWords, type);
      },
      onSoundLevelChange: onSoundLevel,
      listenOptions: SpeechListenOptions(
        localeId: localeId,
        listenFor: listenFor,
        pauseFor: pauseFor,
        listenMode: ListenMode.dictation,
        partialResults: true,
        cancelOnError: true,
      ),
    );
  }

  @override
  Future<void> stop() => _speechToText.stop();

  @override
  Future<void> cancel() => _speechToText.cancel();
}

class SystemAsrService {
  SystemAsrService({SystemAsrBackend? backend})
    : _backend = backend ?? SpeechToTextSystemAsrBackend();

  static const Duration defaultListenFor = Duration(minutes: 1);
  static const Duration defaultPauseFor = Duration(seconds: 4);

  final SystemAsrBackend _backend;

  SystemAsrState _state = SystemAsrState.uninitialized;
  Future<bool>? _initializeFuture;
  String _committedTranscript = '';
  String _currentTranscript = '';
  bool _available = false;
  bool _sessionActive = false;
  int _sessionGeneration = 0;
  SystemAsrTranscriptCallback? _onTranscript;
  SystemAsrSoundLevelCallback? _onSoundLevel;
  SystemAsrErrorCallback? _onError;
  void Function()? _onDone;

  SystemAsrState get state => _state;
  bool get isAvailable => _available;
  bool get isListening => _state == SystemAsrState.listening;

  Future<bool> initialize() {
    _ensureNotDisposed();
    return _initializeFuture ??= _initializeOnce();
  }

  Future<bool> _initializeOnce() async {
    _state = SystemAsrState.initializing;
    try {
      _available = await _backend.initialize(
        onError: _handleError,
        onStatus: _handleStatus,
      );
    } catch (_) {
      if (_state != SystemAsrState.disposed) {
        _state = SystemAsrState.unavailable;
      }
      rethrow;
    }
    if (_state != SystemAsrState.disposed) {
      _state = _available ? SystemAsrState.ready : SystemAsrState.unavailable;
    }
    return _available;
  }

  Future<List<SystemAsrLocale>> get locales async {
    _ensureNotDisposed();
    if (!await initialize()) return const <SystemAsrLocale>[];
    return _backend.locales();
  }

  Future<SystemAsrLocale?> get systemLocale async {
    _ensureNotDisposed();
    if (!await initialize()) return null;
    return _backend.systemLocale();
  }

  /// Starts a recognition session. Returns false when the platform service is
  /// unavailable; an already active session is a programming error.
  Future<bool> start({
    String? localeId,
    required SystemAsrTranscriptCallback onTranscript,
    required SystemAsrSoundLevelCallback onSoundLevel,
    required SystemAsrErrorCallback onError,
    void Function()? onDone,
  }) async {
    _ensureNotDisposed();
    if (_sessionActive) {
      throw StateError('A system ASR session is already active.');
    }

    final sessionGeneration = ++_sessionGeneration;
    _sessionActive = true;
    _committedTranscript = '';
    _currentTranscript = '';
    _onTranscript = onTranscript;
    _onSoundLevel = onSoundLevel;
    _onError = onError;
    _onDone = onDone;

    try {
      final available = await initialize();
      if (!_sessionActive || _sessionGeneration != sessionGeneration) {
        return false;
      }
      if (!available) {
        _sessionActive = false;
        _clearSessionCallbacks();
        return false;
      }
      _ensureNotDisposed();

      _state = SystemAsrState.listening;
      await _backend.listen(
        localeId: localeId,
        listenFor: defaultListenFor,
        pauseFor: defaultPauseFor,
        onTranscript: _handleTranscript,
        onSoundLevel: _handleSoundLevel,
      );
    } catch (_) {
      if (_sessionGeneration == sessionGeneration) {
        _sessionActive = false;
        if (_state != SystemAsrState.disposed) {
          _state = _available
              ? SystemAsrState.ready
              : SystemAsrState.unavailable;
        }
        _clearSessionCallbacks();
      }
      rethrow;
    }
    return true;
  }

  Future<void> stop() async {
    if (!_sessionActive || _state == SystemAsrState.stopping) return;
    _state = SystemAsrState.stopping;
    try {
      await _backend.stop();
    } finally {
      if (_state != SystemAsrState.disposed && _state != SystemAsrState.ready) {
        _state = SystemAsrState.stopping;
      }
    }
  }

  Future<void> cancel() async {
    if (!_sessionActive) return;
    final canceledGeneration = ++_sessionGeneration;
    _state = SystemAsrState.stopping;
    _sessionActive = false;
    _clearSessionCallbacks();
    try {
      await _backend.cancel();
    } finally {
      if (_state != SystemAsrState.disposed &&
          _sessionGeneration == canceledGeneration) {
        _state = SystemAsrState.ready;
      }
    }
  }

  Future<void> dispose() async {
    if (_state == SystemAsrState.disposed) return;
    final shouldCancel =
        _state == SystemAsrState.listening || _state == SystemAsrState.stopping;
    _sessionGeneration += 1;
    _state = SystemAsrState.disposed;
    _sessionActive = false;
    _clearSessionCallbacks();
    if (shouldCancel) await _backend.cancel();
  }

  void _handleTranscript(String transcript, SystemAsrResultType type) {
    final text = transcript.trim();
    if (text.isEmpty) return;
    switch (type) {
      case SystemAsrResultType.partial:
        // Android reports cumulative partials for the current phrase. After
        // an intermediate phrase some engines prefix the whole session again.
        if (_committedTranscript.isNotEmpty &&
            _startsWithText(text, _committedTranscript)) {
          _currentTranscript = text
              .substring(_committedTranscript.length)
              .trim();
        } else {
          _currentTranscript = text;
        }
        _onTranscript?.call(
          _joinTranscript(_committedTranscript, _currentTranscript),
          type,
        );
        break;
      case SystemAsrResultType.intermediate:
        _committedTranscript = _appendTranscript(_committedTranscript, text);
        _currentTranscript = '';
        _onTranscript?.call(_committedTranscript, type);
        break;
      case SystemAsrResultType.finalResult:
        _committedTranscript = _appendTranscript(_committedTranscript, text);
        _currentTranscript = '';
        _onTranscript?.call(_committedTranscript, type);
        break;
    }
  }

  bool _startsWithText(String text, String prefix) {
    if (!text.startsWith(prefix)) return false;
    if (text.length == prefix.length) return true;
    return RegExp(
      r'[\s,.;:!?，。！？、；：)\]}>》」』】…]',
    ).hasMatch(text.substring(prefix.length, prefix.length + 1));
  }

  String _appendTranscript(String base, String next) {
    if (base.isEmpty) return next;
    if (next.isEmpty) return base;
    if (_startsWithText(next, base)) return next;
    if (_startsWithText(base, next)) return base;
    return _joinTranscript(base, next);
  }

  String _joinTranscript(String base, String next) {
    if (base.isEmpty) return next;
    if (next.isEmpty) return base;
    if (RegExp(r'\s$').hasMatch(base)) return '$base$next';
    final first = next.substring(0, 1);
    final last = base.substring(base.length - 1);
    final punctuation = RegExp(r'^[,.;:!?，。！？、；：)\]}>》」』】…]');
    final cjk = RegExp(r'[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]');
    final separator =
        punctuation.hasMatch(first) || cjk.hasMatch(first) || cjk.hasMatch(last)
        ? ''
        : ' ';
    return '$base$separator$next';
  }

  void _handleSoundLevel(double level) {
    _onSoundLevel?.call(level);
  }

  void _handleError(SystemAsrError error) {
    _onError?.call(error);
    if (error.isPermanent && _state == SystemAsrState.listening) {
      _state = SystemAsrState.stopping;
    }
  }

  void _handleStatus(String status) {
    if (_state == SystemAsrState.disposed) return;
    if (status == SpeechToText.listeningStatus) {
      _state = SystemAsrState.listening;
    } else if (status == SpeechToText.notListeningStatus) {
      if (_sessionActive) _state = SystemAsrState.stopping;
    } else if (status == SpeechToText.doneStatus) {
      final onDone = _onDone;
      _sessionActive = false;
      _state = _available ? SystemAsrState.ready : SystemAsrState.unavailable;
      _clearSessionCallbacks();
      onDone?.call();
    }
  }

  void _clearSessionCallbacks() {
    _onTranscript = null;
    _onSoundLevel = null;
    _onError = null;
    _onDone = null;
  }

  void _ensureNotDisposed() {
    if (_state == SystemAsrState.disposed) {
      throw StateError('SystemAsrService has been disposed.');
    }
  }
}
