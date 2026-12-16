import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import '../audio_models.dart';

const int _waveMapper = 0xFFFFFFFF;
const int _waveFormatQuery = 0x00000001;
const int _callbackEvent = 0x00050000;
const int _whdrDone = 0x00000001;
const int _heapZeroMemory = 0x00000008;
const int _waitTimeout = 0x00000102;
const int _waitFailed = 0xFFFFFFFF;

const int _mmSysErrBadDeviceId = 2;
const int _mmSysErrAllocated = 4;
const int _mmSysErrNoDriver = 6;
const int _waveErrBadFormat = 32;

const int _waveInCapsSize = 80;
const int _waveOutCapsSize = 84;
// HKEY_CURRENT_USER in Win64 must be sign-extended 0xFFFFFFFF80000001.
const int _hkeyCurrentUser = -2147483647;
const int _keyRead = 0x00020019;

final class _WaveFormatEx extends Struct {
  @Uint16()
  external int wFormatTag;
  @Uint16()
  external int nChannels;
  @Uint32()
  external int nSamplesPerSec;
  @Uint32()
  external int nAvgBytesPerSec;
  @Uint16()
  external int nBlockAlign;
  @Uint16()
  external int wBitsPerSample;
  @Uint16()
  external int cbSize;
}

final class _WaveHdr extends Struct {
  external Pointer<Uint8> lpData;
  @Uint32()
  external int dwBufferLength;
  @Uint32()
  external int dwBytesRecorded;
  @IntPtr()
  external int dwUser;
  @Uint32()
  external int dwFlags;
  @Uint32()
  external int dwLoops;
  external Pointer<_WaveHdr> lpNext;
  @IntPtr()
  external int reserved;
}

abstract interface class WindowsCaptureTransportHandle {
  Stream<Float32List> get chunks;
  Future<void> get done;
  Future<void> stop();
}

/// Abstract low-level OS transport used by [WindowsWinmmAudioService] so tests
/// can verify concurrency, permissions, validation, and metrics deterministically.
abstract interface class WindowsAudioTransport {
  Future<List<AudioDeviceInfo>> listInputDevices(AudioFormat format);
  Future<List<AudioDeviceInfo>> listOutputDevices(AudioFormat format);
  Future<bool> hasMicrophonePermission();
  Future<Float32List> recordSamples({
    required AudioFormat format,
    required int sampleCount,
    int? deviceIndex,
  });
  Future<WindowsCaptureTransportHandle> startContinuousCapture({
    required AudioFormat format,
    int? deviceIndex,
    int chunkFrames = 2048,
  });
  Future<void> playSamples({
    required AudioFormat format,
    required Float32List samples,
    int? deviceIndex,
  });
}

/// Pure Win32 `winmm.dll` FFI audio backend executing blocking audio loops on
/// background OS isolates via [Isolate.run].
class WinmmAudioTransport implements WindowsAudioTransport {
  const WinmmAudioTransport();

  @override
  Future<List<AudioDeviceInfo>> listInputDevices(AudioFormat format) {
    return Isolate.run(() => _WinmmNative.listDevices(format, isInput: true));
  }

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices(AudioFormat format) {
    return Isolate.run(() => _WinmmNative.listDevices(format, isInput: false));
  }

  @override
  Future<bool> hasMicrophonePermission() {
    return Isolate.run(_WinmmNative.hasMicrophonePermission);
  }

  @override
  Future<Float32List> recordSamples({
    required AudioFormat format,
    required int sampleCount,
    int? deviceIndex,
  }) {
    return Isolate.run(
      () => _WinmmNative.recordBlocking(
        format: format,
        sampleCount: sampleCount,
        deviceIndex: deviceIndex,
      ),
    );
  }

  @override
  Future<WindowsCaptureTransportHandle> startContinuousCapture({
    required AudioFormat format,
    int? deviceIndex,
    int chunkFrames = 2048,
  }) {
    return _WinmmContinuousCaptureHandle.start(
      format: format,
      deviceIndex: deviceIndex,
      chunkFrames: chunkFrames,
    );
  }

  @override
  Future<void> playSamples({
    required AudioFormat format,
    required Float32List samples,
    int? deviceIndex,
  }) {
    final copy = Float32List.fromList(samples);
    return Isolate.run(
      () => _WinmmNative.playBlocking(
        format: format,
        samples: copy,
        deviceIndex: deviceIndex,
      ),
    );
  }
}

class _WinmmContinuousCaptureHandle implements WindowsCaptureTransportHandle {
  _WinmmContinuousCaptureHandle._({
    required this.controller,
    required this.doneCompleter,
    required this._stopCallback,
  });

  final StreamController<Float32List> controller;
  final Completer<void> doneCompleter;
  final Future<void> Function() _stopCallback;

  @override
  Stream<Float32List> get chunks => controller.stream;

  @override
  Future<void> get done => doneCompleter.future;

  @override
  Future<void> stop() => _stopCallback();

  static Future<WindowsCaptureTransportHandle> start({
    required AudioFormat format,
    int? deviceIndex,
    required int chunkFrames,
  }) async {
    final rxPort = ReceivePort();
    final exitPort = ReceivePort();
    final errorPort = ReceivePort();
    final controller = StreamController<Float32List>.broadcast();
    final readyCompleter = Completer<void>();
    final doneCompleter = Completer<void>();

    Isolate? worker;
    SendPort? stopPort;
    Timer? killTimer;
    StreamSubscription<dynamic>? rxSub;
    StreamSubscription<dynamic>? exitSub;
    StreamSubscription<dynamic>? errSub;

    Object? pendingWorkerError;
    var cleanedUp = false;
    var stopRequested = false;

    void cleanup({Object? error}) {
      if (cleanedUp) return;
      cleanedUp = true;
      killTimer?.cancel();
      rxSub?.cancel();
      exitSub?.cancel();
      errSub?.cancel();
      rxPort.close();
      exitPort.close();
      errorPort.close();

      final effectiveError = error ?? pendingWorkerError;
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError(
          effectiveError ??
              const AudioDeviceException(
                'Audio capture isolate terminated before starting.',
              ),
        );
      } else if (effectiveError != null && !controller.isClosed) {
        controller.addError(effectiveError);
      }

      if (!controller.isClosed) {
        controller.close();
      }
      if (!doneCompleter.isCompleted) {
        doneCompleter.complete();
      }
    }

    rxSub = rxPort.listen((dynamic message) {
      if (message is! Map) return;
      final type = message['type'];
      if (type == 'ready') {
        stopPort = message['stopPort'] as SendPort?;
        if (stopRequested) {
          stopPort?.send('stop');
        }
        if (!readyCompleter.isCompleted) {
          readyCompleter.complete();
        }
      } else if (type == 'chunk') {
        if (cleanedUp || stopRequested || controller.isClosed) return;
        final transfer = message['data'] as TransferableTypedData?;
        if (transfer != null) {
          controller.add(transfer.materialize().asFloat32List());
        }
      } else if (type == 'error') {
        final kind = message['kind'] as String?;
        final text = (message['message'] as String?) ?? 'Audio capture failed.';
        pendingWorkerError = kind == 'permission'
            ? AudioPermissionException(text)
            : AudioDeviceException(text);
      }
    });

    errSub = errorPort.listen((dynamic message) {
      final desc = message is List && message.isNotEmpty
          ? message.first.toString()
          : message.toString();
      cleanup(
        error: AudioDeviceException('Audio capture isolate error: $desc'),
      );
    });

    exitSub = exitPort.listen((_) {
      cleanup();
    });

    try {
      worker = await Isolate.spawn(
        _WinmmNative.continuousCaptureIsolateMain,
        <String, Object?>{
          'sendPort': rxPort.sendPort,
          'sampleRate': format.sampleRate,
          'channels': format.channels,
          'encodingIndex': format.encoding.index,
          'deviceIndex': deviceIndex,
          'chunkFrames': chunkFrames,
        },
        onExit: exitPort.sendPort,
        onError: errorPort.sendPort,
      );
    } catch (e) {
      cleanup(
        error: AudioDeviceException('Failed to spawn audio capture isolate.', e),
      );
      rethrow;
    }

    try {
      await readyCompleter.future;
    } catch (_) {
      // Ensure isolate teardown finishes even if startup failed early.
      await doneCompleter.future;
      rethrow;
    }

    Future<void> stopFn() {
      if (cleanedUp) {
        return doneCompleter.future;
      }
      if (!stopRequested) {
        stopRequested = true;
        stopPort?.send('stop');
        killTimer = Timer(const Duration(seconds: 3), () {
          if (!cleanedUp) {
            worker?.kill(priority: Isolate.immediate);
            cleanup();
          }
        });
      }
      return doneCompleter.future;
    }

    return _WinmmContinuousCaptureHandle._(
      controller: controller,
      doneCompleter: doneCompleter,
      stopCallback: stopFn,
    );
  }
}

final class _WinmmNative {
  static final DynamicLibrary _k32 = DynamicLibrary.open('kernel32.dll');
  static final DynamicLibrary _winmm = DynamicLibrary.open('winmm.dll');
  static final DynamicLibrary _advapi = DynamicLibrary.open('advapi32.dll');

  static final _getProcessHeap = _k32.lookupFunction<
    Pointer<Void> Function(),
    Pointer<Void> Function()
  >('GetProcessHeap');
  static final _heapAlloc = _k32.lookupFunction<
    Pointer<Void> Function(Pointer<Void>, Uint32, IntPtr),
    Pointer<Void> Function(Pointer<Void>, int, int)
  >('HeapAlloc');
  static final _heapFree = _k32.lookupFunction<
    Int32 Function(Pointer<Void>, Uint32, Pointer<Void>),
    int Function(Pointer<Void>, int, Pointer<Void>)
  >('HeapFree');
  static final _createEventW = _k32.lookupFunction<
    IntPtr Function(Pointer<Void>, Int32, Int32, Pointer<Uint16>),
    int Function(Pointer<Void>, int, int, Pointer<Uint16>)
  >('CreateEventW');
  static final _closeHandle = _k32.lookupFunction<
    Int32 Function(IntPtr),
    int Function(int)
  >('CloseHandle');
  static final _waitForSingleObject = _k32.lookupFunction<
    Uint32 Function(IntPtr, Uint32),
    int Function(int, int)
  >('WaitForSingleObject');

  static final _waveInGetNumDevs = _winmm.lookupFunction<
    Uint32 Function(),
    int Function()
  >('waveInGetNumDevs');
  static final _waveOutGetNumDevs = _winmm.lookupFunction<
    Uint32 Function(),
    int Function()
  >('waveOutGetNumDevs');
  static final _waveInGetDevCapsW = _winmm.lookupFunction<
    Uint32 Function(IntPtr, Pointer<Uint8>, Uint32),
    int Function(int, Pointer<Uint8>, int)
  >('waveInGetDevCapsW');
  static final _waveOutGetDevCapsW = _winmm.lookupFunction<
    Uint32 Function(IntPtr, Pointer<Uint8>, Uint32),
    int Function(int, Pointer<Uint8>, int)
  >('waveOutGetDevCapsW');
  static final _waveInOpen = _winmm.lookupFunction<
    Uint32 Function(
      Pointer<IntPtr>,
      Uint32,
      Pointer<_WaveFormatEx>,
      IntPtr,
      IntPtr,
      Uint32,
    ),
    int Function(
      Pointer<IntPtr>,
      int,
      Pointer<_WaveFormatEx>,
      int,
      int,
      int,
    )
  >('waveInOpen');
  static final _waveInClose = _winmm.lookupFunction<
    Uint32 Function(IntPtr),
    int Function(int)
  >('waveInClose');
  static final _waveInPrepareHeader = _winmm.lookupFunction<
    Uint32 Function(IntPtr, Pointer<_WaveHdr>, Uint32),
    int Function(int, Pointer<_WaveHdr>, int)
  >('waveInPrepareHeader');
  static final _waveInUnprepareHeader = _winmm.lookupFunction<
    Uint32 Function(IntPtr, Pointer<_WaveHdr>, Uint32),
    int Function(int, Pointer<_WaveHdr>, int)
  >('waveInUnprepareHeader');
  static final _waveInAddBuffer = _winmm.lookupFunction<
    Uint32 Function(IntPtr, Pointer<_WaveHdr>, Uint32),
    int Function(int, Pointer<_WaveHdr>, int)
  >('waveInAddBuffer');
  static final _waveInStart = _winmm.lookupFunction<
    Uint32 Function(IntPtr),
    int Function(int)
  >('waveInStart');
  static final _waveInStop = _winmm.lookupFunction<
    Uint32 Function(IntPtr),
    int Function(int)
  >('waveInStop');
  static final _waveInReset = _winmm.lookupFunction<
    Uint32 Function(IntPtr),
    int Function(int)
  >('waveInReset');
  static final _waveInGetErrorTextW = _winmm.lookupFunction<
    Uint32 Function(Uint32, Pointer<Uint16>, Uint32),
    int Function(int, Pointer<Uint16>, int)
  >('waveInGetErrorTextW');

  static final _waveOutOpen = _winmm.lookupFunction<
    Uint32 Function(
      Pointer<IntPtr>,
      Uint32,
      Pointer<_WaveFormatEx>,
      IntPtr,
      IntPtr,
      Uint32,
    ),
    int Function(
      Pointer<IntPtr>,
      int,
      Pointer<_WaveFormatEx>,
      int,
      int,
      int,
    )
  >('waveOutOpen');
  static final _waveOutClose = _winmm.lookupFunction<
    Uint32 Function(IntPtr),
    int Function(int)
  >('waveOutClose');
  static final _waveOutPrepareHeader = _winmm.lookupFunction<
    Uint32 Function(IntPtr, Pointer<_WaveHdr>, Uint32),
    int Function(int, Pointer<_WaveHdr>, int)
  >('waveOutPrepareHeader');
  static final _waveOutUnprepareHeader = _winmm.lookupFunction<
    Uint32 Function(IntPtr, Pointer<_WaveHdr>, Uint32),
    int Function(int, Pointer<_WaveHdr>, int)
  >('waveOutUnprepareHeader');
  static final _waveOutWrite = _winmm.lookupFunction<
    Uint32 Function(IntPtr, Pointer<_WaveHdr>, Uint32),
    int Function(int, Pointer<_WaveHdr>, int)
  >('waveOutWrite');
  static final _waveOutReset = _winmm.lookupFunction<
    Uint32 Function(IntPtr),
    int Function(int)
  >('waveOutReset');
  static final _waveOutGetErrorTextW = _winmm.lookupFunction<
    Uint32 Function(Uint32, Pointer<Uint16>, Uint32),
    int Function(int, Pointer<Uint16>, int)
  >('waveOutGetErrorTextW');

  static final _regOpenKeyExW = _advapi.lookupFunction<
    Uint32 Function(IntPtr, Pointer<Uint16>, Uint32, Uint32, Pointer<IntPtr>),
    int Function(int, Pointer<Uint16>, int, int, Pointer<IntPtr>)
  >('RegOpenKeyExW');
  static final _regQueryValueExW = _advapi.lookupFunction<
    Uint32 Function(
      IntPtr,
      Pointer<Uint16>,
      Pointer<Uint32>,
      Pointer<Uint32>,
      Pointer<Uint8>,
      Pointer<Uint32>,
    ),
    int Function(
      int,
      Pointer<Uint16>,
      Pointer<Uint32>,
      Pointer<Uint32>,
      Pointer<Uint8>,
      Pointer<Uint32>,
    )
  >('RegQueryValueExW');
  static final _regCloseKey = _advapi.lookupFunction<
    Uint32 Function(IntPtr),
    int Function(int)
  >('RegCloseKey');

  static Pointer<Uint8> _allocBytes(Pointer<Void> heap, int size) {
    final p = _heapAlloc(heap, _heapZeroMemory, size);
    if (p == nullptr) {
      throw const AudioDeviceException('Out of native heap memory.');
    }
    return p.cast<Uint8>();
  }

  static void _freePtr(Pointer<Void> heap, Pointer<NativeType> ptr) {
    if (ptr != nullptr) {
      _heapFree(heap, 0, ptr.cast());
    }
  }

  static Pointer<Uint16> _toUtf16(Pointer<Void> heap, String s) {
    final buf = _allocBytes(heap, (s.length + 1) * 2).cast<Uint16>();
    for (var i = 0; i < s.length; i++) {
      buf[i] = s.codeUnitAt(i);
    }
    buf[s.length] = 0;
    return buf;
  }

  static String _readUtf16Z(Pointer<Uint16> ptr, int maxChars) {
    final codes = <int>[];
    for (var i = 0; i < maxChars; i++) {
      final c = ptr[i];
      if (c == 0) break;
      codes.add(c);
    }
    return String.fromCharCodes(codes);
  }

  static void _populateFormat(Pointer<_WaveFormatEx> fmt, AudioFormat f) {
    fmt.ref
      ..wFormatTag = switch (f.encoding) {
        AudioSampleEncoding.float32 => 3, // WAVE_FORMAT_IEEE_FLOAT
        AudioSampleEncoding.int16 => 1, // WAVE_FORMAT_PCM
      }
      ..nChannels = f.channels
      ..nSamplesPerSec = f.sampleRate
      ..wBitsPerSample = f.bitsPerSample
      ..nBlockAlign = f.blockAlign
      ..nAvgBytesPerSec = f.avgBytesPerSec
      ..cbSize = 0;
  }

  static String _errorText(Pointer<Void> heap, int code, {required bool isInput}) {
    const maxLen = 256;
    final buf = _allocBytes(heap, maxLen * 2).cast<Uint16>();
    try {
      final rc = isInput
          ? _waveInGetErrorTextW(code, buf, maxLen)
          : _waveOutGetErrorTextW(code, buf, maxLen);
      if (rc == 0) {
        final msg = _readUtf16Z(buf, maxLen).trim();
        if (msg.isNotEmpty) return msg;
      }
      return 'WinMM error code $code';
    } finally {
      _freePtr(heap, buf);
    }
  }

  static Never _throwWinmmError(
    Pointer<Void> heap,
    String operation,
    int code, {
    required bool isInput,
  }) {
    final desc = _errorText(heap, code, isInput: isInput);
    if (isInput && !hasMicrophonePermission()) {
      throw AudioPermissionException(
        '$operation failed because Windows microphone permission is disabled '
        'or denied ($desc, code=$code).',
      );
    }
    final detail = switch (code) {
      _mmSysErrBadDeviceId => 'Invalid audio device ID',
      _mmSysErrAllocated => 'Audio device is already allocated/busy',
      _mmSysErrNoDriver => 'No active audio driver found',
      _waveErrBadFormat => 'Unsupported PCM format',
      _ => 'Audio hardware operation failed',
    };
    throw AudioDeviceException('$operation: $detail ($desc, code=$code).');
  }

  static String? _readRegistryConsentValue(String subKey) {
    final heap = _getProcessHeap();
    final keyPtr = _toUtf16(heap, subKey);
    final valNamePtr = _toUtf16(heap, 'Value');
    final hKeyPtr = _allocBytes(heap, sizeOf<IntPtr>()).cast<IntPtr>();
    final sizePtr = _allocBytes(heap, 4).cast<Uint32>();
    final typePtr = _allocBytes(heap, 4).cast<Uint32>();
    final dataPtr = _allocBytes(heap, 128);
    try {
      final openRc = _regOpenKeyExW(_hkeyCurrentUser, keyPtr, 0, _keyRead, hKeyPtr);
      if (openRc != 0) return null;
      final hKey = hKeyPtr.value;
      try {
        sizePtr.value = 128;
        final qRc = _regQueryValueExW(
          hKey,
          valNamePtr,
          nullptr,
          typePtr,
          dataPtr,
          sizePtr,
        );
        if (qRc != 0) return null;
        return _readUtf16Z(dataPtr.cast<Uint16>(), sizePtr.value ~/ 2).trim();
      } finally {
        _regCloseKey(hKey);
      }
    } finally {
      _freePtr(heap, keyPtr);
      _freePtr(heap, valNamePtr);
      _freePtr(heap, hKeyPtr);
      _freePtr(heap, sizePtr);
      _freePtr(heap, typePtr);
      _freePtr(heap, dataPtr);
    }
  }

  static bool hasMicrophonePermission() {
    final globalConsent = _readRegistryConsentValue(
      r'Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone',
    );
    if (globalConsent != null && globalConsent.toLowerCase() == 'deny') {
      return false;
    }
    final desktopConsent = _readRegistryConsentValue(
      r'Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone\NonPackaged',
    );
    if (desktopConsent != null && desktopConsent.toLowerCase() == 'deny') {
      return false;
    }
    return _waveInGetNumDevs() > 0;
  }

  static List<AudioDeviceInfo> listDevices(AudioFormat format, {required bool isInput}) {
    final count = isInput ? _waveInGetNumDevs() : _waveOutGetNumDevs();
    final heap = _getProcessHeap();
    final capsBuf = _allocBytes(heap, 128);
    final fmt = _allocBytes(heap, sizeOf<_WaveFormatEx>()).cast<_WaveFormatEx>();
    final ph = _allocBytes(heap, sizeOf<IntPtr>()).cast<IntPtr>();
    _populateFormat(fmt, format);

    final out = <AudioDeviceInfo>[];
    try {
      for (var id = 0; id < count; id++) {
        capsBuf.asTypedList(128).fillRange(0, 128, 0);
        final rc = isInput
            ? _waveInGetDevCapsW(id, capsBuf, _waveInCapsSize)
            : _waveOutGetDevCapsW(id, capsBuf, _waveOutCapsSize);
        if (rc != 0) continue;

        final name = _readUtf16Z((capsBuf + 8).cast<Uint16>(), 32).trim();
        final channels = (capsBuf + 76).cast<Uint16>().value;
        final queryRc = isInput
            ? _waveInOpen(ph, id, fmt, 0, 0, _waveFormatQuery)
            : _waveOutOpen(ph, id, fmt, 0, 0, _waveFormatQuery);

        out.add(
          AudioDeviceInfo(
            id: '$id',
            name: name.isEmpty ? 'Windows Audio Device $id' : name,
            isInput: isInput,
            isOutput: !isInput,
            maxChannels: channels,
            supportsTargetFormat: queryRc == 0,
            isDefault: id == 0,
          ),
        );
      }
      return out;
    } finally {
      _freePtr(heap, capsBuf);
      _freePtr(heap, fmt);
      _freePtr(heap, ph);
    }
  }

  static Float32List recordBlocking({
    required AudioFormat format,
    required int sampleCount,
    int? deviceIndex,
  }) {
    if (!hasMicrophonePermission()) {
      throw const AudioPermissionException(
        'Windows microphone access is disabled or no input device is available.',
      );
    }
    final devCount = _waveInGetNumDevs();
    if (devCount == 0) {
      throw const AudioDeviceException('No Windows audio input devices detected.');
    }
    if (deviceIndex != null && (deviceIndex < 0 || deviceIndex >= devCount)) {
      throw AudioDeviceException(
        'Input device ID $deviceIndex out of range (0..${devCount - 1}).',
      );
    }

    final heap = _getProcessHeap();
    final winDev = deviceIndex ?? _waveMapper;
    final fmt = _allocBytes(heap, sizeOf<_WaveFormatEx>()).cast<_WaveFormatEx>();
    final hWavePtr = _allocBytes(heap, sizeOf<IntPtr>()).cast<IntPtr>();
    _populateFormat(fmt, format);

    final hEvent = _createEventW(nullptr, 0, 0, nullptr);
    if (hEvent == 0) {
      _freePtr(heap, fmt);
      _freePtr(heap, hWavePtr);
      throw const AudioDeviceException('Failed to create Win32 capture event.');
    }

    const numBuffers = 4;
    const chunkFrames = 2048; // 42.67 ms per buffer @ 48 kHz
    final chunkBytes = chunkFrames * format.blockAlign;
    final hdrs = <Pointer<_WaveHdr>>[];
    final bufs = <Pointer<Uint8>>[];
    var hWaveIn = 0;

    try {
      final openRc = _waveInOpen(hWavePtr, winDev, fmt, hEvent, 0, _callbackEvent);
      if (openRc != 0) {
        _throwWinmmError(heap, 'waveInOpen', openRc, isInput: true);
      }
      hWaveIn = hWavePtr.value;

      for (var i = 0; i < numBuffers; i++) {
        final hdr = _allocBytes(heap, sizeOf<_WaveHdr>()).cast<_WaveHdr>();
        final buf = _allocBytes(heap, chunkBytes);
        hdr.ref
          ..lpData = buf
          ..dwBufferLength = chunkBytes
          ..dwBytesRecorded = 0
          ..dwUser = i
          ..dwFlags = 0
          ..dwLoops = 0;
        hdrs.add(hdr);
        bufs.add(buf);

        final prepRc = _waveInPrepareHeader(hWaveIn, hdr, sizeOf<_WaveHdr>());
        if (prepRc != 0) {
          _throwWinmmError(heap, 'waveInPrepareHeader', prepRc, isInput: true);
        }
        final addRc = _waveInAddBuffer(hWaveIn, hdr, sizeOf<_WaveHdr>());
        if (addRc != 0) {
          _throwWinmmError(heap, 'waveInAddBuffer', addRc, isInput: true);
        }
      }

      final startRc = _waveInStart(hWaveIn);
      if (startRc != 0) {
        _throwWinmmError(heap, 'waveInStart', startRc, isInput: true);
      }

      final out = Float32List(sampleCount);
      var collected = 0;
      var nextBuf = 0;
      final sw = Stopwatch()..start();
      final maxWaitMs =
          math.max(2000, (sampleCount * 1000 ~/ format.sampleRate) + 5000);

      while (collected < sampleCount) {
        var progressed = false;
        while (collected < sampleCount &&
            (hdrs[nextBuf].ref.dwFlags & _whdrDone) != 0) {
          final hdr = hdrs[nextBuf];
          final recordedBytes = hdr.ref.dwBytesRecorded;
          final availableSamples = recordedBytes ~/ format.blockAlign;
          final toCopy = math.min(availableSamples, sampleCount - collected);

          if (format.encoding == AudioSampleEncoding.float32) {
            final src = hdr.ref.lpData.cast<Float>().asTypedList(toCopy);
            out.setRange(collected, collected + toCopy, src);
          } else {
            final src = hdr.ref.lpData.cast<Int16>().asTypedList(toCopy);
            for (var k = 0; k < toCopy; k++) {
              out[collected + k] = src[k] / 32768.0;
            }
          }
          collected += toCopy;
          progressed = true;

          if (collected < sampleCount) {
            final unprepRc = _waveInUnprepareHeader(
              hWaveIn,
              hdr,
              sizeOf<_WaveHdr>(),
            );
            if (unprepRc != 0) {
              _throwWinmmError(
                heap,
                'waveInUnprepareHeader',
                unprepRc,
                isInput: true,
              );
            }
            hdr.ref
              ..dwBytesRecorded = 0
              ..dwFlags = 0;
            final prepRc = _waveInPrepareHeader(
              hWaveIn,
              hdr,
              sizeOf<_WaveHdr>(),
            );
            if (prepRc != 0) {
              _throwWinmmError(
                heap,
                'waveInPrepareHeader',
                prepRc,
                isInput: true,
              );
            }
            final addRc = _waveInAddBuffer(hWaveIn, hdr, sizeOf<_WaveHdr>());
            if (addRc != 0) {
              _throwWinmmError(heap, 'waveInAddBuffer', addRc, isInput: true);
            }
          }
          nextBuf = (nextBuf + 1) % numBuffers;
        }

        if (collected >= sampleCount) break;
        if (!progressed) {
          if (sw.elapsedMilliseconds > maxWaitMs) {
            throw AudioDeviceException(
              'Audio capture timed out after collecting $collected/$sampleCount samples.',
            );
          }
          final waitRc = _waitForSingleObject(hEvent, 200);
          if (waitRc == _waitFailed) {
            throw const AudioDeviceException('WaitForSingleObject failed during capture.');
          }
        }
      }

      return out;
    } finally {
      if (hWaveIn != 0) {
        _waveInStop(hWaveIn);
        _waveInReset(hWaveIn);
        for (final hdr in hdrs) {
          _waveInUnprepareHeader(hWaveIn, hdr, sizeOf<_WaveHdr>());
        }
        _waveInClose(hWaveIn);
      }
      for (final hdr in hdrs) {
        _freePtr(heap, hdr);
      }
      for (final buf in bufs) {
        _freePtr(heap, buf);
      }
      _closeHandle(hEvent);
      _freePtr(heap, fmt);
      _freePtr(heap, hWavePtr);
    }
  }

  static Future<void> continuousCaptureIsolateMain(
    Map<String, Object?> args,
  ) async {
    final mainSendPort = args['sendPort']! as SendPort;
    final format = AudioFormat(
      sampleRate: args['sampleRate']! as int,
      channels: args['channels']! as int,
      encoding: AudioSampleEncoding.values[args['encodingIndex']! as int],
    );
    final deviceIndex = args['deviceIndex'] as int?;
    final chunkFrames = args['chunkFrames']! as int;

    final cmdPort = ReceivePort();
    var stopRequested = false;
    final cmdSub = cmdPort.listen((dynamic cmd) {
      if (cmd == 'stop') {
        stopRequested = true;
      }
    });

    final heap = _getProcessHeap();
    var hEvent = 0;
    var hWaveIn = 0;
    Pointer<_WaveFormatEx> fmt = nullptr;
    Pointer<IntPtr> hWavePtr = nullptr;
    final hdrs = <Pointer<_WaveHdr>>[];
    final bufs = <Pointer<Uint8>>[];

    try {
      if (!hasMicrophonePermission()) {
        throw const AudioPermissionException(
          'Windows microphone access is disabled or no input device is available.',
        );
      }
      final devCount = _waveInGetNumDevs();
      if (devCount == 0) {
        throw const AudioDeviceException('No Windows audio input devices detected.');
      }
      if (deviceIndex != null && (deviceIndex < 0 || deviceIndex >= devCount)) {
        throw AudioDeviceException(
          'Input device ID $deviceIndex out of range (0..${devCount - 1}).',
        );
      }

      fmt = _allocBytes(heap, sizeOf<_WaveFormatEx>()).cast<_WaveFormatEx>();
      hWavePtr = _allocBytes(heap, sizeOf<IntPtr>()).cast<IntPtr>();
      _populateFormat(fmt, format);

      hEvent = _createEventW(nullptr, 0, 0, nullptr);
      if (hEvent == 0) {
        throw const AudioDeviceException('Failed to create Win32 capture event.');
      }

      const numBuffers = 8;
      final chunkBytes = chunkFrames * format.blockAlign;
      final winDev = deviceIndex ?? _waveMapper;

      final openRc = _waveInOpen(hWavePtr, winDev, fmt, hEvent, 0, _callbackEvent);
      if (openRc != 0) {
        _throwWinmmError(heap, 'waveInOpen', openRc, isInput: true);
      }
      hWaveIn = hWavePtr.value;

      for (var i = 0; i < numBuffers; i++) {
        final hdr = _allocBytes(heap, sizeOf<_WaveHdr>()).cast<_WaveHdr>();
        final buf = _allocBytes(heap, chunkBytes);
        hdr.ref
          ..lpData = buf
          ..dwBufferLength = chunkBytes
          ..dwBytesRecorded = 0
          ..dwUser = i
          ..dwFlags = 0
          ..dwLoops = 0;
        hdrs.add(hdr);
        bufs.add(buf);

        final prepRc = _waveInPrepareHeader(hWaveIn, hdr, sizeOf<_WaveHdr>());
        if (prepRc != 0) {
          _throwWinmmError(heap, 'waveInPrepareHeader', prepRc, isInput: true);
        }
        final addRc = _waveInAddBuffer(hWaveIn, hdr, sizeOf<_WaveHdr>());
        if (addRc != 0) {
          _throwWinmmError(heap, 'waveInAddBuffer', addRc, isInput: true);
        }
      }

      final startRc = _waveInStart(hWaveIn);
      if (startRc != 0) {
        _throwWinmmError(heap, 'waveInStart', startRc, isInput: true);
      }

      mainSendPort.send(<String, Object?>{
        'type': 'ready',
        'stopPort': cmdPort.sendPort,
      });

      var nextBuf = 0;
      while (!stopRequested) {
        var progressed = false;
        while (!stopRequested && (hdrs[nextBuf].ref.dwFlags & _whdrDone) != 0) {
          final hdr = hdrs[nextBuf];
          final recordedBytes = hdr.ref.dwBytesRecorded;
          final availableSamples = recordedBytes ~/ format.blockAlign;

          if (availableSamples > 0) {
            final chunk = Float32List(availableSamples);
            if (format.encoding == AudioSampleEncoding.float32) {
              final src = hdr.ref.lpData
                  .cast<Float>()
                  .asTypedList(availableSamples);
              chunk.setRange(0, availableSamples, src);
            } else {
              final src = hdr.ref.lpData
                  .cast<Int16>()
                  .asTypedList(availableSamples);
              for (var k = 0; k < availableSamples; k++) {
                chunk[k] = src[k] / 32768.0;
              }
            }
            mainSendPort.send(<String, Object?>{
              'type': 'chunk',
              'data': TransferableTypedData.fromList(<TypedData>[chunk]),
            });
          }

          progressed = true;

          final unprepRc = _waveInUnprepareHeader(
            hWaveIn,
            hdr,
            sizeOf<_WaveHdr>(),
          );
          if (unprepRc != 0) {
            _throwWinmmError(
              heap,
              'waveInUnprepareHeader',
              unprepRc,
              isInput: true,
            );
          }
          hdr.ref
            ..dwBytesRecorded = 0
            ..dwFlags = 0;

          if (!stopRequested) {
            final prepRc = _waveInPrepareHeader(
              hWaveIn,
              hdr,
              sizeOf<_WaveHdr>(),
            );
            if (prepRc != 0) {
              _throwWinmmError(
                heap,
                'waveInPrepareHeader',
                prepRc,
                isInput: true,
              );
            }
            final addRc = _waveInAddBuffer(hWaveIn, hdr, sizeOf<_WaveHdr>());
            if (addRc != 0) {
              _throwWinmmError(heap, 'waveInAddBuffer', addRc, isInput: true);
            }
          }
          nextBuf = (nextBuf + 1) % numBuffers;
        }

        if (stopRequested) break;
        if (!progressed) {
          final waitRc = _waitForSingleObject(hEvent, 15);
          if (waitRc == _waitFailed) {
            throw const AudioDeviceException(
              'WaitForSingleObject failed during continuous capture.',
            );
          }
        }
        // Yield briefly to allow the worker isolate ReceivePort to process 'stop'.
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    } on AudioPermissionException catch (e) {
      mainSendPort.send(<String, Object?>{
        'type': 'error',
        'kind': 'permission',
        'message': e.message,
      });
    } on AudioException catch (e) {
      mainSendPort.send(<String, Object?>{
        'type': 'error',
        'kind': 'device',
        'message': e.message,
      });
    } catch (e) {
      mainSendPort.send(<String, Object?>{
        'type': 'error',
        'kind': 'device',
        'message': e.toString(),
      });
    } finally {
      await cmdSub.cancel();
      cmdPort.close();
      if (hWaveIn != 0) {
        _waveInStop(hWaveIn);
        _waveInReset(hWaveIn);
        for (final hdr in hdrs) {
          _waveInUnprepareHeader(hWaveIn, hdr, sizeOf<_WaveHdr>());
        }
        _waveInClose(hWaveIn);
      }
      for (final hdr in hdrs) {
        _freePtr(heap, hdr);
      }
      for (final buf in bufs) {
        _freePtr(heap, buf);
      }
      if (hEvent != 0) {
        _closeHandle(hEvent);
      }
      _freePtr(heap, fmt);
      _freePtr(heap, hWavePtr);
    }
  }

  static void playBlocking({
    required AudioFormat format,
    required Float32List samples,
    int? deviceIndex,
  }) {
    final devCount = _waveOutGetNumDevs();
    if (devCount == 0) {
      throw const AudioDeviceException('No Windows audio output devices detected.');
    }
    if (deviceIndex != null && (deviceIndex < 0 || deviceIndex >= devCount)) {
      throw AudioDeviceException(
        'Output device ID $deviceIndex out of range (0..${devCount - 1}).',
      );
    }

    final heap = _getProcessHeap();
    final winDev = deviceIndex ?? _waveMapper;
    final byteLen = samples.length * format.blockAlign;
    final fmt = _allocBytes(heap, sizeOf<_WaveFormatEx>()).cast<_WaveFormatEx>();
    final hWavePtr = _allocBytes(heap, sizeOf<IntPtr>()).cast<IntPtr>();
    final hdr = _allocBytes(heap, sizeOf<_WaveHdr>()).cast<_WaveHdr>();
    final dataBuf = _allocBytes(heap, byteLen);
    _populateFormat(fmt, format);

    final hEvent = _createEventW(nullptr, 0, 0, nullptr);
    if (hEvent == 0) {
      _freePtr(heap, dataBuf);
      _freePtr(heap, hdr);
      _freePtr(heap, fmt);
      _freePtr(heap, hWavePtr);
      throw const AudioDeviceException('Failed to create Win32 playback event.');
    }

    var hWaveOut = 0;
    try {
      if (format.encoding == AudioSampleEncoding.float32) {
        final dst = dataBuf.cast<Float>().asTypedList(samples.length);
        for (var i = 0; i < samples.length; i++) {
          final v = samples[i];
          dst[i] = v < -1.0 ? -1.0 : (v > 1.0 ? 1.0 : v);
        }
      } else {
        final dst = dataBuf.cast<Int16>().asTypedList(samples.length);
        for (var i = 0; i < samples.length; i++) {
          final v = samples[i] < -1.0
              ? -1.0
              : (samples[i] > 1.0 ? 1.0 : samples[i]);
          dst[i] = (v * 32767.0).round().clamp(-32768, 32767);
        }
      }

      final openRc = _waveOutOpen(hWavePtr, winDev, fmt, hEvent, 0, _callbackEvent);
      if (openRc != 0) {
        _throwWinmmError(heap, 'waveOutOpen', openRc, isInput: false);
      }
      hWaveOut = hWavePtr.value;

      hdr.ref
        ..lpData = dataBuf
        ..dwBufferLength = byteLen
        ..dwFlags = 0
        ..dwLoops = 0;

      final prepRc = _waveOutPrepareHeader(hWaveOut, hdr, sizeOf<_WaveHdr>());
      if (prepRc != 0) {
        _throwWinmmError(heap, 'waveOutPrepareHeader', prepRc, isInput: false);
      }

      final writeRc = _waveOutWrite(hWaveOut, hdr, sizeOf<_WaveHdr>());
      if (writeRc != 0) {
        _throwWinmmError(heap, 'waveOutWrite', writeRc, isInput: false);
      }

      final sw = Stopwatch()..start();
      final maxWaitMs =
          math.max(2000, (samples.length * 1000 ~/ format.sampleRate) + 5000);
      while ((hdr.ref.dwFlags & _whdrDone) == 0) {
        if (sw.elapsedMilliseconds > maxWaitMs) {
          throw const AudioDeviceException('Audio playback timed out waiting for completion.');
        }
        final waitRc = _waitForSingleObject(hEvent, 100);
        if (waitRc == _waitFailed) {
          throw const AudioDeviceException('WaitForSingleObject failed during playback.');
        }
        if (waitRc == _waitTimeout && (hdr.ref.dwFlags & _whdrDone) != 0) {
          break;
        }
      }
    } finally {
      if (hWaveOut != 0) {
        _waveOutReset(hWaveOut);
        _waveOutUnprepareHeader(hWaveOut, hdr, sizeOf<_WaveHdr>());
        _waveOutClose(hWaveOut);
      }
      _closeHandle(hEvent);
      _freePtr(heap, dataBuf);
      _freePtr(heap, hdr);
      _freePtr(heap, fmt);
      _freePtr(heap, hWavePtr);
    }
  }
}
