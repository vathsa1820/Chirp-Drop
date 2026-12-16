import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'ggwave_native.dart';

/// Shared GGWave acoustic parameters matching ChirpDrop 1.0 (`modem/ggwave_text.py`).
abstract final class GgwaveConfig {
  static const int sampleRate = 48000;
  static const double sampleRateHz = 48000.0;
  static const int sampleFormatFloat32 = 5; // GGWAVE_SAMPLE_FORMAT_F32
  static const int samplesPerFrame = 1024;
  static const int bytesPerSample = 4;
  static const int frameBytes = samplesPerFrame * bytesPerSample; // 4096 bytes
  static const int defaultProtocolId = 1; // GGWAVE_PROTOCOL_AUDIBLE_FAST
  static const int defaultVolume = 50;
  static const int maxTextBytes = 140; // GGWave variable-length protocol limit
  static const int maxDataSize = 256; // GGWave::kMaxDataSize

  static const int operatingModeRx = 1 << 1;
  static const int operatingModeTx = 1 << 2;
  static const int operatingModeRxAndTx = operatingModeRx | operatingModeTx;
}

/// Stateful GGWave text receiver session that buffers partial audio chunks
/// into exact 1024-sample (`4096`-byte) float32 frames before decoding.
abstract interface class GgwaveReceiverSession {
  /// Whether this receiver has already been closed and freed.
  bool get isClosed;

  /// Feeds float32 mono 48 kHz samples, buffering partial frames and returning
  /// any decoded UTF-8 messages completed by this chunk in arrival order.
  List<String> feedFloat32(Float32List samples);

  /// Feeds raw little-endian float32 PCM bytes, returning the next decoded
  /// UTF-8 message once complete or `null` if more audio is needed.
  /// Any trailing buffered audio stays queued for future calls.
  String? decodePcmBytes(Uint8List pcmBytes);

  /// Releases underlying native GGWave resources (safe to call multiple times).
  void close();
}

/// Codec abstraction for encoding UTF-8 strings into 48 kHz mono float32 GGWave
/// waveforms and creating persistent streaming GGWave receivers.
abstract interface class GgwaveCodec {
  /// Encodes [text] (UTF-8, `1..140` bytes) into 48 kHz mono float32 PCM samples.
  Float32List encodeText(
    String text, {
    int protocolId = GgwaveConfig.defaultProtocolId,
    int volume = GgwaveConfig.defaultVolume,
  });

  /// Creates an isolated persistent receiver configured for 48 kHz float32 PCM.
  GgwaveReceiverSession createReceiver();
}

/// Native FFI implementation of [GgwaveCodec] backed by upstream `ggwave`.
class NativeGgwaveCodec implements GgwaveCodec {
  NativeGgwaveCodec({this.libraryPath});

  final String? libraryPath;

  GgwaveNativeBindings get _bindings =>
      GgwaveNativeBindings.open(libraryPath: libraryPath);

  Pointer<Uint8> _allocateParametersStruct({required int operatingMode}) {
    final bindings = _bindings;
    final defaults = bindings.getDefaultParameters();
    final ptr = bindings.allocateZeroed(sizeOf<NativeGgwaveParameters>());
    final p = ptr.cast<NativeGgwaveParameters>().ref;
    p.payloadLength = defaults.payloadLength;
    p.sampleRateInp = GgwaveConfig.sampleRateHz;
    p.sampleRateOut = GgwaveConfig.sampleRateHz;
    p.sampleRate = GgwaveConfig.sampleRateHz;
    p.samplesPerFrame = GgwaveConfig.samplesPerFrame;
    p.soundMarkerThreshold = defaults.soundMarkerThreshold;
    p.sampleFormatInp = GgwaveConfig.sampleFormatFloat32;
    p.sampleFormatOut = GgwaveConfig.sampleFormatFloat32;
    p.operatingMode = operatingMode;
    return ptr;
  }

  @override
  Float32List encodeText(
    String text, {
    int protocolId = GgwaveConfig.defaultProtocolId,
    int volume = GgwaveConfig.defaultVolume,
  }) {
    if (text.isEmpty) {
      throw const GgwaveException('Message text must not be empty.');
    }
    final utf8Bytes = Uint8List.fromList(utf8.encode(text));
    if (utf8Bytes.length > GgwaveConfig.maxTextBytes) {
      throw GgwavePayloadTooLargeException(
        'UTF-8 text is ${utf8Bytes.length} bytes, exceeding GGWave limit '
        'of ${GgwaveConfig.maxTextBytes} bytes.',
      );
    }
    if (volume < 1 || volume > 100) {
      throw ArgumentError.value(volume, 'volume', 'Must be in range 1..100.');
    }
    if (protocolId < 0) {
      throw ArgumentError.value(
        protocolId,
        'protocolId',
        'Must be non-negative.',
      );
    }

    final bindings = _bindings;
    final paramsPtr = _allocateParametersStruct(
      operatingMode: GgwaveConfig.operatingModeTx,
    );
    int instance = -1;
    Pointer<Uint8> payloadPtr = nullptr.cast<Uint8>();
    Pointer<Uint8> waveformPtr = nullptr.cast<Uint8>();

    try {
      instance = bindings.init(paramsPtr.cast<NativeGgwaveParameters>().ref);
      if (instance < 0) {
        throw const GgwaveException(
          'Failed to initialize GGWave TX instance (maximum instance limit reached).',
        );
      }

      payloadPtr = bindings.copyToNative(utf8Bytes);
      final expectedBytes = bindings.encode(
        instance,
        payloadPtr.cast<Void>(),
        utf8Bytes.length,
        protocolId,
        volume,
        nullptr,
        1, // query == 1 returns byte count
      );
      if (expectedBytes <= 0 ||
          expectedBytes % Float32List.bytesPerElement != 0) {
        throw GgwaveException(
          'GGWave returned invalid waveform byte size: $expectedBytes.',
        );
      }

      waveformPtr = bindings.allocateZeroed(expectedBytes);
      final encodedBytes = bindings.encode(
        instance,
        payloadPtr.cast<Void>(),
        utf8Bytes.length,
        protocolId,
        volume,
        waveformPtr.cast<Void>(),
        0,
      );
      if (encodedBytes <= 0 ||
          encodedBytes > expectedBytes ||
          encodedBytes % Float32List.bytesPerElement != 0) {
        throw GgwaveException(
          'GGWave failed to generate PCM waveform (encodedBytes=$encodedBytes).',
        );
      }

      final sampleCount = encodedBytes ~/ Float32List.bytesPerElement;
      final out = Float32List(sampleCount);
      out.setAll(0, waveformPtr.cast<Float>().asTypedList(sampleCount));
      for (var i = 0; i < out.length; i++) {
        if (!out[i].isFinite) {
          throw GgwaveException(
            'GGWave encoded waveform contains non-finite sample at $i.',
          );
        }
      }
      return out;
    } finally {
      if (waveformPtr != nullptr) {
        bindings.freeMemory(waveformPtr.cast<Void>());
      }
      if (payloadPtr != nullptr) {
        bindings.freeMemory(payloadPtr.cast<Void>());
      }
      if (instance >= 0) {
        bindings.free(instance);
      }
      bindings.freeMemory(paramsPtr.cast<Void>());
    }
  }

  /// Convenience wrapper encoding [text] into raw float32 little-endian bytes.
  Uint8List encodeTextBytes(
    String text, {
    int protocolId = GgwaveConfig.defaultProtocolId,
    int volume = GgwaveConfig.defaultVolume,
  }) {
    final samples = encodeText(text, protocolId: protocolId, volume: volume);
    return Uint8List.fromList(
      samples.buffer.asUint8List(samples.offsetInBytes, samples.lengthInBytes),
    );
  }

  @override
  GgwaveReceiverSession createReceiver() {
    final bindings = _bindings;
    final paramsPtr = _allocateParametersStruct(
      operatingMode: GgwaveConfig.operatingModeRx,
    );
    try {
      final instance =
          bindings.init(paramsPtr.cast<NativeGgwaveParameters>().ref);
      if (instance < 0) {
        throw const GgwaveException(
          'Failed to initialize GGWave RX instance (maximum instance limit reached).',
        );
      }
      return _NativeGgwaveReceiverSession(
        bindings: bindings,
        instance: instance,
      );
    } finally {
      bindings.freeMemory(paramsPtr.cast<Void>());
    }
  }
}

class _NativeGgwaveReceiverSession implements GgwaveReceiverSession {
  _NativeGgwaveReceiverSession({
    required this._bindings,
    required this._instance,
  }) : _frameBytes = _bindings.allocateZeroed(GgwaveConfig.frameBytes),
       _decodeOut = _bindings.allocateZeroed(GgwaveConfig.maxDataSize);

  final GgwaveNativeBindings _bindings;
  int? _instance;
  final Pointer<Uint8> _frameBytes;
  final Pointer<Uint8> _decodeOut;
  final List<int> _pendingBytes = <int>[];
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  void _ensureOpen() {
    if (_closed || _instance == null) {
      throw const GgwaveException('GGWave receiver is already closed.');
    }
  }

  void _appendBytes(Uint8List bytes) {
    if (bytes.isEmpty) return;
    _pendingBytes.addAll(bytes);
  }

  String? _decodeNextFrame() {
    if (_pendingBytes.length < GgwaveConfig.frameBytes) {
      return null;
    }
    final frameView = _frameBytes.asTypedList(GgwaveConfig.frameBytes);
    for (var i = 0; i < GgwaveConfig.frameBytes; i++) {
      frameView[i] = _pendingBytes[i];
    }
    _pendingBytes.removeRange(0, GgwaveConfig.frameBytes);

    final rc = _bindings.ndecode(
      _instance!,
      _frameBytes.cast<Void>(),
      GgwaveConfig.frameBytes,
      _decodeOut.cast<Void>(),
      GgwaveConfig.maxDataSize,
    );

    if (rc <= 0) {
      // rc == 0 (no message completed yet) or rc == -1 (noise/marker mismatch)
      return null;
    }

    final raw = Uint8List.fromList(_decodeOut.asTypedList(rc));
    try {
      return utf8.decode(raw, allowMalformed: false);
    } on FormatException {
      throw const GgwaveInvalidUtf8Exception(
        'Decoded GGWave payload is not valid UTF-8.',
      );
    }
  }

  @override
  List<String> feedFloat32(Float32List samples) {
    _ensureOpen();
    if (samples.isNotEmpty) {
      final rawBytes = samples.buffer.asUint8List(
        samples.offsetInBytes,
        samples.lengthInBytes,
      );
      _appendBytes(rawBytes);
    }

    final messages = <String>[];
    while (_pendingBytes.length >= GgwaveConfig.frameBytes) {
      final msg = _decodeNextFrame();
      if (msg != null) {
        messages.add(msg);
      }
    }
    return messages;
  }

  @override
  String? decodePcmBytes(Uint8List pcmBytes) {
    _ensureOpen();
    _appendBytes(pcmBytes);
    while (_pendingBytes.length >= GgwaveConfig.frameBytes) {
      final msg = _decodeNextFrame();
      if (msg != null) {
        return msg;
      }
    }
    return null;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _pendingBytes.clear();
    final inst = _instance;
    _instance = null;
    if (inst != null) {
      _bindings.free(inst);
    }
    _bindings.freeMemory(_frameBytes.cast<Void>());
    _bindings.freeMemory(_decodeOut.cast<Void>());
  }
}
