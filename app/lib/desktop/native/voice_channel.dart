// Native Windows `dsh/voice` bridge: captures 16 kHz mono PCM16 audio via the
// C++ WinMM runner (`dsh/windows_audio`) and transcribes offline with
// SenseVoice through `sherpa_onnx` in a persistent background isolate so the
// Flutter UI stays responsive while live partial words stream into the draft.

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import '../channels.dart';

class WindowsAudioDevice {
  const WindowsAudioDevice({required this.id, required this.name});

  final int id;
  final String name;
}

class _SenseVoiceModelPaths {
  const _SenseVoiceModelPaths({required this.model, required this.tokens});

  final String model;
  final String tokens;
}

Future<Object?> handleWindowsVoiceChannel(String method, Object? arguments) =>
    WindowsVoiceService.instance.handleMethod(method, arguments);

/// Coordinates native Windows audio capture, live partial SenseVoice previews,
/// and final offline transcription for `dsh/voice` and `dsh/voice/events`.
class WindowsVoiceService {
  WindowsVoiceService._();

  static final WindowsVoiceService instance = WindowsVoiceService._();

  static const _audioChannel = MethodChannel('dsh/windows_audio');
  static const _devicePrefKey = 'windows_voice_device_name';
  static const _pcmChunkFrameBytes = 640; // 20 ms @ 16 kHz mono PCM16
  static final _senseVoiceTagPattern = RegExp(r'<\|.*?\|>');

  void Function(Object? event)? _eventSink;
  bool _audioHandlerInstalled = false;

  int _sessionId = 0;
  bool _active = false;
  bool _recognizerMode = false;
  bool _stopping = false;
  int _pcmSession = 0;

  final _pcmBuffer = BytesBuilder(copy: false);
  final _pcmFrameTail = BytesBuilder(copy: false);
  int _totalPcmBytes = 0;
  int _lastVoiceBytes = 0;
  int _nextPreviewBytes = 16000; // ~0.5 s before first preview
  bool _previewInFlight = false;
  bool _heardVoice = false;

  _SenseVoiceWorker? _worker;
  Future<_SenseVoiceWorker>? _workerStarting;
  _SenseVoiceModelPaths? _cachedModel;

  /// Called by [DesktopMessenger] when `EventChannel('dsh/voice/events')`
  /// attaches or detaches its listener.
  void attachEventSink(void Function(Object? event)? sink) {
    _eventSink = sink;
  }

  void _emit(Map<String, Object?> event) {
    final sink = _eventSink;
    if (sink != null) sink(event);
  }

  void _ensureAudioHandler() {
    if (_audioHandlerInstalled) return;
    _audioHandlerInstalled = true;
    _audioChannel.setMethodCallHandler(_handleAudioCallback);
  }

  Future<Object?> _handleAudioCallback(MethodCall call) async {
    final args = call.arguments;
    if (args is! Map) return null;
    final sid = (args['sessionId'] as num?)?.toInt() ?? 0;
    if (!_active || sid != _sessionId) return null;

    switch (call.method) {
      case 'onChunk':
        final level = ((args['level'] as num?) ?? 0).toDouble().clamp(0.0, 1.0);
        final pcm = args['pcm'];
        _emit({'sessionId': sid, 'type': 'level', 'value': level});
        if (pcm is Uint8List && pcm.isNotEmpty) {
          _onPcmChunk(sid, level, pcm);
        }
      case 'onLimit':
        if (_recognizerMode) {
          unawaited(_finishRecognizer(sid));
        } else {
          _emit({'sessionId': sid, 'type': 'limit'});
        }
      case 'onError':
        final code = (args['code'] as num?)?.toInt() ?? 100;
        _resetSession();
        _emit({'sessionId': sid, 'type': 'error', 'code': code});
        _emit({'sessionId': sid, 'type': 'end'});
    }
    return null;
  }

  void _onPcmChunk(int sid, double level, Uint8List pcm) {
    if (_pcmSession != 0) {
      _forwardStreamingPcm(pcm);
    }
    if (!_recognizerMode || _stopping) return;

    _pcmBuffer.add(pcm);
    _totalPcmBytes += pcm.length;

    if (level >= 0.04) {
      _lastVoiceBytes = _totalPcmBytes;
      if (_totalPcmBytes >= 6400) _heardVoice = true;
    }

    if (_previewInFlight || !_heardVoice) return;
    if (_totalPcmBytes < _nextPreviewBytes) return;
    // Skip re-decoding after 2 seconds of silence until speech resumes.
    if (_totalPcmBytes - _lastVoiceBytes > 64000) return;

    _nextPreviewBytes = _totalPcmBytes + 15360; // ~480 ms cadence
    final full = _pcmBuffer.toBytes();
    // Decode up to the latest 14 seconds for responsive live previews;
    // final transcription on stop always decodes the complete recording.
    const maxPreviewBytes = 14 * 32000;
    final Uint8List slice = full.length > maxPreviewBytes
        ? Uint8List.sublistView(full, full.length - maxPreviewBytes)
        : full;
    _previewInFlight = true;
    unawaited(_runPreview(sid, slice));
  }

  void _forwardStreamingPcm(Uint8List pcm) {
    final pcmSid = _pcmSession;
    if (pcmSid == 0) return;
    _pcmFrameTail.add(pcm);
    final pending = _pcmFrameTail.takeBytes();
    var offset = 0;
    while (offset + _pcmChunkFrameBytes <= pending.length) {
      final frame = Uint8List.fromList(
        Uint8List.sublistView(pending, offset, offset + _pcmChunkFrameBytes),
      );
      _emit({
        'pcmSession': pcmSid,
        'type': 'pcm',
        'rate': 16000,
        'bytes': frame,
      });
      offset += _pcmChunkFrameBytes;
    }
    if (offset < pending.length) {
      _pcmFrameTail.add(Uint8List.sublistView(pending, offset));
    }
  }

  Future<void> _runPreview(int sid, Uint8List pcmBytes) async {
    try {
      final worker = await _ensureWorker();
      if (worker == null || !_active || _stopping || _sessionId != sid) return;
      final text = await worker.decode(pcmBytes);
      if (!_active || _stopping || _sessionId != sid) return;
      if (text.isNotEmpty) {
        _emit({'sessionId': sid, 'type': 'partial', 'text': text});
      }
    } catch (_) {
      // Live preview is best-effort; final stop pass still decodes full audio.
    } finally {
      _previewInFlight = false;
    }
  }

  Future<List<WindowsAudioDevice>> listDevices() async {
    if (!Platform.isWindows) return const [];
    _ensureAudioHandler();
    try {
      final raw = await _audioChannel.invokeListMethod<Object?>('listDevices');
      if (raw == null) return const [];
      final devices = <WindowsAudioDevice>[];
      for (final item in raw) {
        if (item is Map) {
          final id = (item['id'] as num?)?.toInt();
          final name = item['name'];
          if (id != null && name is String && name.trim().isNotEmpty) {
            devices.add(WindowsAudioDevice(id: id, name: name.trim()));
          }
        }
      }
      return devices;
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  Future<String?> selectedDeviceName() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_devicePrefKey);
      return saved == null || saved.isEmpty ? null : saved;
    } catch (_) {
      return null;
    }
  }

  Future<void> selectDeviceName(String? name) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (name == null || name.isEmpty) {
        await prefs.remove(_devicePrefKey);
      } else {
        await prefs.setString(_devicePrefKey, name);
      }
    } catch (_) {}
  }

  Future<int> _resolveDeviceId() async {
    final devices = await listDevices();
    if (devices.isEmpty) return -1;
    final preferred = await selectedDeviceName();
    if (preferred != null && preferred.isNotEmpty) {
      for (final dev in devices) {
        if (dev.name == preferred || dev.name.contains(preferred)) return dev.id;
      }
    }
    return -1; // WAVE_MAPPER (Windows default recording device)
  }

  Future<bool> _hasMicrophone() async {
    if (!Platform.isWindows) return false;
    _ensureAudioHandler();
    try {
      return await _audioChannel.invokeMethod<bool>('isAvailable') == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<_SenseVoiceModelPaths?> _findSenseVoiceModel() async {
    final cached = _cachedModel;
    if (cached != null &&
        File(cached.model).existsSync() &&
        File(cached.tokens).existsSync()) {
      return cached;
    }

    final candidates = <Directory>[];
    try {
      final support = await getApplicationSupportDirectory();
      candidates.add(Directory('${support.path}${Platform.pathSeparator}speech${Platform.pathSeparator}sensevoice'));
    } catch (_) {}

    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      candidates.add(Directory('$exeDir${Platform.pathSeparator}data${Platform.pathSeparator}speech${Platform.pathSeparator}sensevoice'));
      candidates.add(Directory('$exeDir${Platform.pathSeparator}speech${Platform.pathSeparator}sensevoice'));
    } catch (_) {}

    final profile = Platform.environment['USERPROFILE'];
    if (profile != null && profile.isNotEmpty) {
      candidates.add(Directory('$profile${Platform.pathSeparator}Projects${Platform.pathSeparator}DshGoMic'));
    }

    for (final dir in candidates) {
      final modelFile = File('${dir.path}${Platform.pathSeparator}model.int8.onnx');
      final tokensFile = File('${dir.path}${Platform.pathSeparator}tokens.txt');
      if (modelFile.existsSync() &&
          tokensFile.existsSync() &&
          modelFile.lengthSync() > 1024 * 1024 &&
          tokensFile.lengthSync() > 100) {
        return _cachedModel = _SenseVoiceModelPaths(
          model: modelFile.path,
          tokens: tokensFile.path,
        );
      }
    }
    return null;
  }

  Future<_SenseVoiceWorker?> _ensureWorker() async {
    final existing = _worker;
    if (existing != null && !existing.closed) return existing;
    final starting = _workerStarting;
    if (starting != null) {
      try {
        return await starting;
      } catch (_) {
        return null;
      }
    }
    final model = await _findSenseVoiceModel();
    if (model == null) return null;
    final future = _SenseVoiceWorker.open(model);
    _workerStarting = future;
    try {
      final worker = await future;
      _worker = worker;
      return worker;
    } catch (_) {
      return null;
    } finally {
      if (identical(_workerStarting, future)) _workerStarting = null;
    }
  }

  Future<Object?> handleMethod(String method, Object? arguments) async {
    if (!Platform.isWindows) return DesktopChannels.notAvailable;
    _ensureAudioHandler();
    final args = arguments is Map ? arguments : const <Object?, Object?>{};

    switch (method) {
      case 'capabilities':
        final hasMic = await _hasMicrophone();
        final model = hasMic ? await _findSenseVoiceModel() : null;
        if (model != null) {
          // Warm up the SenseVoice model off the UI thread so first dictation is instant.
          unawaited(_ensureWorker());
        }
        return <String, Object?>{
          'recognizer': hasMic && model != null,
          'recorder': hasMic,
          'systemUnreliable': false,
        };

      case 'permission':
      case 'requestPermission':
        final hasMic = await _hasMicrophone();
        return hasMic ? 'granted' : 'denied';

      case 'openSettings':
        try {
          await _audioChannel.invokeMethod<bool>('openPrivacySettings');
        } catch (_) {}
        return null;

      case 'streamingPcm':
        final pcmSid = (args['pcmSession'] as num?)?.toInt() ?? 0;
        final source = args['source'];
        if (source is String && source.isNotEmpty) {
          _pcmSession = pcmSid;
          _pcmFrameTail.clear();
        } else if (pcmSid == 0 || pcmSid == _pcmSession) {
          _pcmSession = 0;
          _pcmFrameTail.clear();
        }
        return null;

      case 'startRecognizer':
        final sid = (args['sessionId'] as num?)?.toInt() ?? 0;
        final model = await _findSenseVoiceModel();
        if (model == null) {
          throw PlatformException(
            code: 'recognizer',
            message: 'SenseVoice model not found',
            details: const {'code': 12},
          );
        }
        await _startCapture(sid: sid, maxSeconds: 180, recognizerMode: true);
        unawaited(_ensureWorker());
        return null;

      case 'startRecorder':
        final sid = (args['sessionId'] as num?)?.toInt() ?? 0;
        final maxSeconds = ((args['maxSeconds'] as num?)?.toInt() ?? 60).clamp(1, 600);
        await _startCapture(sid: sid, maxSeconds: maxSeconds, recognizerMode: false);
        return null;

      case 'stop':
        if (!_active) return null;
        final sid = _sessionId;
        if (_recognizerMode) {
          await _finishRecognizer(sid);
          return null;
        }
        _resetSession();
        return await _audioChannel.invokeMethod<Uint8List>('stop');

      case 'cancel':
        _resetSession();
        try {
          await _audioChannel.invokeMethod<void>('cancel');
        } catch (_) {}
        return null;

      case 'checkMicrophone':
        final hasMic = await _hasMicrophone();
        return <String, Object?>{
          'available': hasMic,
          'sampleRate': 16000,
          'silent': false,
        };

      case 'cancelMicrophoneCheck':
        return null;
    }

    return DesktopChannels.notAvailable;
  }

  Future<void> _startCapture({
    required int sid,
    required int maxSeconds,
    required bool recognizerMode,
  }) async {
    _resetSession();
    final deviceId = await _resolveDeviceId();
    _sessionId = sid;
    _active = true;
    _recognizerMode = recognizerMode;
    _stopping = false;
    _pcmBuffer.clear();
    _pcmFrameTail.clear();
    _totalPcmBytes = 0;
    _lastVoiceBytes = 0;
    _nextPreviewBytes = 16000;
    _previewInFlight = false;
    _heardVoice = false;

    try {
      await _audioChannel.invokeMethod<bool>('start', <String, Object?>{
        'sessionId': sid,
        'maxSeconds': maxSeconds,
        'deviceId': deviceId,
      });
    } on PlatformException {
      _resetSession();
      throw PlatformException(
        code: 'audio',
        message: 'Failed to open Windows microphone',
        details: const {'code': 100},
      );
    } on MissingPluginException {
      _resetSession();
      throw PlatformException(
        code: 'audio',
        message: 'Windows audio channel unavailable',
        details: const {'code': 100},
      );
    }
  }

  Future<void> _finishRecognizer(int sid) async {
    if (!_active || _sessionId != sid || _stopping) return;
    _stopping = true;

    Uint8List? wav;
    try {
      wav = await _audioChannel.invokeMethod<Uint8List>('stop');
    } catch (_) {
      wav = null;
    }

    Uint8List pcm;
    if (wav != null && wav.length > 44) {
      pcm = Uint8List.sublistView(wav, 44);
    } else {
      pcm = _pcmBuffer.toBytes();
    }

    if (!_active || _sessionId != sid) return;

    try {
      if (pcm.length < 3200) {
        _resetSession();
        _emit({'sessionId': sid, 'type': 'error', 'code': 7});
        _emit({'sessionId': sid, 'type': 'end'});
        return;
      }
      final worker = await _ensureWorker();
      if (!_active || _sessionId != sid) return;
      if (worker == null) {
        _resetSession();
        _emit({'sessionId': sid, 'type': 'error', 'code': 100});
        _emit({'sessionId': sid, 'type': 'end'});
        return;
      }
      final text = await worker.decode(pcm);
      if (!_active || _sessionId != sid) return;
      _resetSession();
      if (text.isEmpty) {
        _emit({'sessionId': sid, 'type': 'error', 'code': 7});
      } else {
        _emit({'sessionId': sid, 'type': 'final', 'text': text});
      }
      _emit({'sessionId': sid, 'type': 'end'});
    } catch (_) {
      if (_sessionId == sid) {
        _resetSession();
        _emit({'sessionId': sid, 'type': 'error', 'code': 100});
        _emit({'sessionId': sid, 'type': 'end'});
      }
    }
  }

  void _resetSession() {
    _active = false;
    _recognizerMode = false;
    _stopping = false;
    _previewInFlight = false;
    _pcmBuffer.clear();
    _pcmFrameTail.clear();
    _totalPcmBytes = 0;
    _lastVoiceBytes = 0;
    _heardVoice = false;
  }

  @visibleForTesting
  static String cleanSenseVoiceText(String raw) =>
      raw.replaceAll(_senseVoiceTagPattern, '').trim();
}

class _DecodeRequest {
  const _DecodeRequest(this.id, this.pcm);
  final int id;
  final TransferableTypedData pcm;
}

class _DecodeResponse {
  const _DecodeResponse(this.id, this.text, this.error);
  final int id;
  final String? text;
  final String? error;
}

class _SenseVoiceWorker {
  _SenseVoiceWorker._() {
    _receive.listen(_onMessage);
  }

  final _receive = ReceivePort();
  final _ready = Completer<SendPort>();
  late final Isolate _isolate;
  late final SendPort _sendPort;
  final _pending = <int, Completer<String>>{};
  int _nextId = 0;
  bool closed = false;

  static Future<_SenseVoiceWorker> open(_SenseVoiceModelPaths paths) async {
    final worker = _SenseVoiceWorker._();
    try {
      worker._isolate = await Isolate.spawn(
        _workerMain,
        (worker._receive.sendPort, paths.model, paths.tokens),
        debugName: 'dsh-windows-sensevoice',
        onError: worker._receive.sendPort,
        onExit: worker._receive.sendPort,
      );
      worker._sendPort = await worker._ready.future;
      return worker;
    } catch (_) {
      worker.close();
      rethrow;
    }
  }

  Future<String> decode(Uint8List pcmBytes) {
    if (closed) return Future.error(StateError('SenseVoice worker is closed'));
    final id = ++_nextId;
    final completer = Completer<String>();
    _pending[id] = completer;
    _sendPort.send(_DecodeRequest(id, TransferableTypedData.fromList([pcmBytes])));
    return completer.future;
  }

  void _onMessage(Object? message) {
    switch (message) {
      case SendPort():
        if (!_ready.isCompleted) _ready.complete(message);
      case _DecodeResponse(:final id, :final text, :final error):
        final completer = _pending.remove(id);
        if (completer == null) return;
        if (error != null) {
          completer.completeError(StateError(error));
        } else {
          completer.complete(text ?? '');
        }
      case null:
        _failAll(StateError('SenseVoice isolate exited'));
      case List():
        _failAll(StateError(message.isNotEmpty ? '${message[0]}' : 'SenseVoice isolate error'));
    }
  }

  void _failAll(Object error) {
    closed = true;
    _receive.close();
    if (!_ready.isCompleted) _ready.completeError(error);
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(error);
    }
    _pending.clear();
  }

  void close() {
    closed = true;
    _receive.close();
    _isolate.kill();
  }
}

Future<void> _workerMain((SendPort, String, String) init) async {
  final (replyPort, modelPath, tokensPath) = init;
  final commands = ReceivePort();
  final sherpa.OfflineRecognizer recognizer;
  try {
    sherpa.initBindings();
    recognizer = sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          senseVoice: sherpa.OfflineSenseVoiceModelConfig(
            model: modelPath,
            language: 'auto',
            useInverseTextNormalization: true,
          ),
          tokens: tokensPath,
          numThreads: 4,
          provider: 'cpu',
          debug: false,
        ),
      ),
    );
  } catch (error) {
    replyPort.send(['Failed to load SenseVoice: $error']);
    commands.close();
    return;
  }

  replyPort.send(commands.sendPort);

  final tagPattern = RegExp(r'<\|.*?\|>');
  await for (final msg in commands) {
    if (msg is! _DecodeRequest) continue;
    try {
      final bytes = msg.pcm.materialize().asByteData();
      final count = bytes.lengthInBytes ~/ 2;
      if (count < 3200) {
        replyPort.send(_DecodeResponse(msg.id, '', null));
        continue;
      }
      var peak = 1;
      for (var i = 0; i < count; i++) {
        final v = bytes.getInt16(i * 2, Endian.little).abs();
        if (v > peak) peak = v;
      }
      if (peak < 32) {
        replyPort.send(_DecodeResponse(msg.id, '', null));
        continue;
      }
      // Normalize weak laptop microphone capture (up to 16x gain) and append
      // 0.5 s trailing silence so the final syllable is never clipped.
      final gain = math.min(16.0, 26000.0 / peak) / 32768.0;
      final samples = Float32List(count + 8000);
      for (var i = 0; i < count; i++) {
        samples[i] = bytes.getInt16(i * 2, Endian.little) * gain;
      }
      final stream = recognizer.createStream();
      try {
        stream.acceptWaveform(samples: samples, sampleRate: 16000);
        recognizer.decode(stream);
        final raw = recognizer.getResult(stream).text;
        final cleaned = raw.replaceAll(tagPattern, '').trim();
        replyPort.send(_DecodeResponse(msg.id, cleaned, null));
      } finally {
        stream.free();
      }
    } catch (error) {
      replyPort.send(_DecodeResponse(msg.id, null, '$error'));
    }
  }

  recognizer.free();
}
