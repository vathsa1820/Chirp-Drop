import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../audio_models.dart';
import '../audio_service.dart';
import '../chat/reaction_codec.dart';
import '../profile/contact_exchange_codec.dart';
import '../profile/user_profile_service.dart';
import '../security/chirp_crypto.dart';
import '../security/encrypted_packet_codec.dart';
import '../security/offline_pairing_service.dart';
import 'ggwave_native.dart';
import 'ggwave_service.dart';
import 'text_chunking_codec.dart';

/// Lifecycle states for the GGWave live listener.
enum AcousticTextListenState {
  idle,
  starting,
  listening,
  error,
}

/// Decoded UTF-8 message emitted by [AcousticTextController].
class AcousticReceivedTextEvent {
  const AcousticReceivedTextEvent({
    required this.text,
    required this.receivedAt,
    required this.utf8ByteLength,
    this.keyEpoch,
    this.senderDirection,
    this.messageCounter,
    this.protocolMessageKey,
  });

  final String text;
  final DateTime receivedAt;
  final int utf8ByteLength;
  final int? keyEpoch;
  final int? senderDirection;
  final int? messageCounter;
  final String? protocolMessageKey;
}

/// Validated contact card received exclusively over a verified encrypted peer
/// session. Does not automatically save contacts or confer device trust.
class AcousticReceivedContactCardEvent {
  const AcousticReceivedContactCardEvent({
    required this.contactCard,
    required this.receivedAt,
    required this.utf8ByteLength,
    required this.pairId,
    this.keyEpoch,
    this.senderDirection,
    this.messageCounter,
    this.protocolMessageKey,
  });

  final ContactCardPayload contactCard;
  final DateTime receivedAt;
  final int utf8ByteLength;
  final int pairId;
  final int? keyEpoch;
  final int? senderDirection;
  final int? messageCounter;
  final String? protocolMessageKey;
}

/// Validated message reaction received exclusively over a verified encrypted
/// peer session (`CDR1|1|...`). Never emitted as an ordinary chat message.
class AcousticReceivedReactionEvent {
  const AcousticReceivedReactionEvent({
    required this.reaction,
    required this.receivedAt,
    required this.utf8ByteLength,
    required this.pairId,
    this.keyEpoch,
    this.senderDirection,
    this.messageCounter,
  });

  final MessageReactionPayload reaction;
  final DateTime receivedAt;
  final int utf8ByteLength;
  final int pairId;
  final int? keyEpoch;
  final int? senderDirection;
  final int? messageCounter;

  String get targetProtocolMessageKey => reaction.protocolMessageKey;
  String? get emoji => reaction.emoji;
  bool get isRemoval => reaction.isRemoval;
}

/// Outcome returned by [AcousticTextController.sendText].
class AcousticTextSendResult {
  const AcousticTextSendResult({
    required this.succeeded,
    required this.text,
    this.utf8ByteLength = 0,
    this.durationSeconds = 0.0,
    this.errorMessage,
    this.keyEpoch,
    this.senderDirection,
    this.messageCounter,
    this.protocolMessageKey,
  });

  final bool succeeded;
  final String text;
  final int utf8ByteLength;
  final double durationSeconds;
  final String? errorMessage;
  final int? keyEpoch;
  final int? senderDirection;
  final int? messageCounter;
  final String? protocolMessageKey;
}

/// Coordinates real GGWave 48 kHz mono float32 acoustic text encoding,
/// non-overlapping speaker playback, and continuous microphone listening.
class AcousticTextController extends ChangeNotifier {
  AcousticTextController({
    GgwaveCodec? codec,
    AudioIoService Function()? audioServiceFactory,
    this.isExternalTxBusy,
    this.isExternalRxBusy,
    this.protocolId = GgwaveConfig.defaultProtocolId,
    this.volume = GgwaveConfig.defaultVolume,
    this.preSilenceSeconds = 0.50,
    this.postSilenceSeconds = 0.35,
    this.captureChunkFrames = 2048,
    this.inputDeviceId,
    this.outputDeviceId,
    this.securitySession,
    this.requireEncryption = false,
    this.onContactCardReceived,
    this.onReactionReceived,
    TextChunkReassembler? reassembler,
  }) : _codec = codec ?? NativeGgwaveCodec(),
       _reassembler = reassembler ?? TextChunkReassembler(),
       _audioServiceFactory =
           audioServiceFactory ??
           (() => createPlatformAudioService(format: AudioFormat.ofdmDefault)) {
    if (volume < 1 || volume > 100) {
      throw ArgumentError.value(volume, 'volume', 'Must be in 1..100.');
    }
    if (preSilenceSeconds < 0.0 || postSilenceSeconds < 0.0) {
      throw ArgumentError('Silence durations must be non-negative.');
    }
    if (captureChunkFrames <= 0) {
      throw ArgumentError.value(
        captureChunkFrames,
        'captureChunkFrames',
        'Must be positive.',
      );
    }
  }

  final GgwaveCodec _codec;
  final TextChunkReassembler _reassembler;
  final AudioIoService Function() _audioServiceFactory;
  final bool Function()? isExternalTxBusy;
  final bool Function()? isExternalRxBusy;

  final int protocolId;
  final int volume;
  final double preSilenceSeconds;
  final double postSilenceSeconds;
  final int captureChunkFrames;
  String? inputDeviceId;
  String? outputDeviceId;
  bool requireEncryption;
  PeerSecuritySession? securitySession;
  ValueChanged<AcousticReceivedContactCardEvent>? onContactCardReceived;
  ValueChanged<AcousticReceivedReactionEvent>? onReactionReceived;

  bool get isEncrypted => securitySession != null || requireEncryption;
  int get maxAllowedTextBytes => isEncrypted
      ? EncryptedPacketCodec.ggwaveMaxPlaintextUtf8Bytes
      : GgwaveConfig.maxTextBytes;

  Future<void>? _rxDecryptChain;
  final Map<String, ({int keyEpoch, int senderDirection, int chunk0Counter})>
  _chunk0MetaByBufferKey =
      <String, ({int keyEpoch, int senderDirection, int chunk0Counter})>{};
  int _unauthenticatedMessageCount = 0;
  int get unauthenticatedMessageCount => _unauthenticatedMessageCount;

  final StreamController<AcousticReceivedTextEvent> _receivedController =
      StreamController<AcousticReceivedTextEvent>.broadcast();
  final StreamController<AcousticReceivedContactCardEvent>
      _contactCardController =
      StreamController<AcousticReceivedContactCardEvent>.broadcast();
  final StreamController<AcousticReceivedReactionEvent> _reactionController =
      StreamController<AcousticReceivedReactionEvent>.broadcast();

  bool _isSending = false;
  AcousticTextListenState _listenState = AcousticTextListenState.idle;
  String _statusMessage = 'GGWave ready';
  String? _inputDeviceName;
  String? _lastErrorMessage;
  int _sentCount = 0;
  int _receivedCount = 0;
  int _receivedContactCardCount = 0;
  int _receivedReactionCount = 0;
  int _corruptedFrameCount = 0;

  AudioIoService? _txAudioService;
  Future<void>? _activeTxPlayFuture;
  bool _txCancelled = false;

  AudioIoService? _rxAudioService;
  AudioCaptureSession? _rxCaptureSession;
  StreamSubscription<Float32List>? _rxSubscription;
  GgwaveReceiverSession? _rxSession;
  Future<void>? _activeRxCleanup;
  int _listenGeneration = 0;
  bool _disposed = false;

  /// Broadcast stream of decoded UTF-8 messages heard from the microphone.
  Stream<AcousticReceivedTextEvent> get receivedMessages =>
      _receivedController.stream;

  /// Broadcast stream of validated contact cards received over a verified
  /// encrypted session (`CDC1|1|...`).
  Stream<AcousticReceivedContactCardEvent> get receivedContactCards =>
      _contactCardController.stream;

  /// Broadcast stream of validated emoji reactions (`CDR1|1|...`) received
  /// exclusively over a verified encrypted session.
  Stream<AcousticReceivedReactionEvent> get receivedReactions =>
      _reactionController.stream;

  bool get isSending => _isSending;
  AcousticTextListenState get listenState => _listenState;
  bool get isListening =>
      _listenState == AcousticTextListenState.starting ||
      _listenState == AcousticTextListenState.listening;
  String get statusMessage => _statusMessage;
  String? get inputDeviceName => _inputDeviceName;
  String? get lastErrorMessage => _lastErrorMessage;
  int get sentCount => _sentCount;
  int get receivedCount => _receivedCount;
  int get receivedContactCardCount => _receivedContactCardCount;
  int get receivedReactionCount => _receivedReactionCount;
  int get corruptedFrameCount => _corruptedFrameCount;

  /// Sends validated local [profile] metadata strictly over an active
  /// authenticated [securitySession]. Refuses to transmit to untrusted peers.
  Future<AcousticTextSendResult> sendProfileUpdate(UserProfileRecord profile) {
    final session = securitySession;
    if (session == null || !session.record.isVerified) {
      return Future<AcousticTextSendResult>.value(
        const AcousticTextSendResult(
          succeeded: false,
          text: '',
          errorMessage:
              'Profile sharing requires an active verified encrypted session.',
        ),
      );
    }
    final frame = ProfileShareCodec.encode(profile);
    return sendText(frame);
  }

  /// Sends a validated [contactCard] strictly over an active verified
  /// encrypted [securitySession], reusing `CD2:` encryption and automatic
  /// `CDT1` chunking when the encoded card exceeds 71 UTF-8 bytes.
  Future<AcousticTextSendResult> sendContactCard(
    ContactCardPayload contactCard,
  ) {
    final session = securitySession;
    if (session == null || !session.record.isVerified) {
      const msg =
          'Contact exchange requires an active verified encrypted session.';
      _lastErrorMessage = msg;
      _statusMessage = msg;
      _notifySafely();
      return Future<AcousticTextSendResult>.value(
        const AcousticTextSendResult(
          succeeded: false,
          text: '',
          errorMessage: msg,
        ),
      );
    }
    final String frame;
    try {
      frame = ContactCardCodec.encode(contactCard);
    } on FormatException catch (e) {
      _lastErrorMessage = e.message;
      _statusMessage = e.message;
      _notifySafely();
      return Future<AcousticTextSendResult>.value(
        AcousticTextSendResult(
          succeeded: false,
          text: '',
          errorMessage: e.message,
        ),
      );
    }
    return sendText(frame);
  }

  /// Sends a validated emoji reaction (or removal when [emoji] is `null`/`'-'`)
  /// targeting [protocolMessageKey] strictly over an active verified
  /// encrypted [securitySession].
  Future<AcousticTextSendResult> sendReaction({
    required String protocolMessageKey,
    String? emoji,
  }) {
    final session = securitySession;
    if (session == null || !session.record.isVerified) {
      const msg =
          'Message reactions require an active verified encrypted session.';
      _lastErrorMessage = msg;
      _statusMessage = msg;
      _notifySafely();
      return Future<AcousticTextSendResult>.value(
        const AcousticTextSendResult(
          succeeded: false,
          text: '',
          errorMessage: msg,
        ),
      );
    }
    final String frame;
    try {
      frame = MessageReactionCodec.encodeReaction(
        protocolMessageKey: protocolMessageKey,
        emoji: emoji,
      );
    } on FormatException catch (e) {
      _lastErrorMessage = e.message;
      _statusMessage = e.message;
      _notifySafely();
      return Future<AcousticTextSendResult>.value(
        AcousticTextSendResult(
          succeeded: false,
          text: '',
          errorMessage: e.message,
        ),
      );
    }
    return sendText(frame);
  }

  /// Encodes [text] into 48 kHz mono float32 GGWave PCM and plays it cleanly
  /// through the configured audio output service.
  Future<AcousticTextSendResult> sendText(String text) async {
    if (_disposed) {
      return AcousticTextSendResult(
        succeeded: false,
        text: text,
        errorMessage: 'Text controller is disposed.',
      );
    }

    final normalized = text.trim();
    if (normalized.isEmpty) {
      const msg = 'Cannot send an empty message.';
      _lastErrorMessage = msg;
      _statusMessage = msg;
      _notifySafely();
      return AcousticTextSendResult(
        succeeded: false,
        text: normalized,
        errorMessage: msg,
      );
    }

    final utf8Bytes = utf8.encode(normalized);
    final limitBytes = maxAllowedTextBytes;

    if (requireEncryption && securitySession == null) {
      const msg =
          'Pair and verify a peer device before sending encrypted text.';
      _lastErrorMessage = msg;
      _statusMessage = msg;
      _notifySafely();
      return AcousticTextSendResult(
        succeeded: false,
        text: normalized,
        utf8ByteLength: utf8Bytes.length,
        errorMessage: msg,
      );
    }

    if (_isSending || (isExternalTxBusy?.call() ?? false)) {
      const msg = 'Wait for the active acoustic transmission to finish.';
      _lastErrorMessage = msg;
      _statusMessage = msg;
      _notifySafely();
      return AcousticTextSendResult(
        succeeded: false,
        text: normalized,
        utf8ByteLength: utf8Bytes.length,
        errorMessage: msg,
      );
    }

    final EncodedTextMessage encodedMessage;
    try {
      encodedMessage = TextChunkingCodec.encodeMessage(
        normalized,
        maxChunkBytes: limitBytes,
      );
    } on GgwaveException catch (e) {
      _lastErrorMessage = e.message;
      _statusMessage = e.message;
      _notifySafely();
      return AcousticTextSendResult(
        succeeded: false,
        text: normalized,
        utf8ByteLength: utf8Bytes.length,
        errorMessage: e.message,
      );
    } on FormatException catch (e) {
      _lastErrorMessage = e.message;
      _statusMessage = e.message;
      _notifySafely();
      return AcousticTextSendResult(
        succeeded: false,
        text: normalized,
        utf8ByteLength: utf8Bytes.length,
        errorMessage: e.message,
      );
    }

    final framesToSend = encodedMessage.frames;

    _isSending = true;
    _txCancelled = false;
    _lastErrorMessage = null;
    _statusMessage = encodedMessage.isChunked
        ? (isEncrypted
              ? 'Encrypting & sending ${framesToSend.length} GGWave chunks (${utf8Bytes.length} B)...'
              : 'Sending ${framesToSend.length} GGWave chunks (${utf8Bytes.length} B)...')
        : (isEncrypted
              ? 'Encrypting & encoding GGWave (${utf8Bytes.length} B)...'
              : 'Encoding GGWave audio (${utf8Bytes.length} B)...');
    _notifySafely();

    AudioIoService? txAudio;
    double totalDurationSec = 0.0;
    int? txKeyEpoch;
    int? txSenderDirection;
    int? txFirstCounter;
    try {
      final activeSecurity = securitySession;
      final leadSamples =
          (preSilenceSeconds * GgwaveConfig.sampleRate).round();
      final tailSamples =
          (postSilenceSeconds * GgwaveConfig.sampleRate).round();

      for (int i = 0; i < framesToSend.length; i++) {
        if (_disposed || _txCancelled) {
          return AcousticTextSendResult(
            succeeded: false,
            text: normalized,
            utf8ByteLength: utf8Bytes.length,
            errorMessage: 'Transmission cancelled.',
          );
        }

        final frameText = framesToSend[i];
        final String wireText;
        if (activeSecurity != null) {
          final sealed = await activeSecurity.sealGgwaveTextWithMetadata(
            frameText,
          );
          wireText = sealed.wireText;
          if (i == 0) {
            txKeyEpoch = sealed.keyEpoch;
            txSenderDirection = sealed.senderDirection;
            txFirstCounter = sealed.messageCounter;
          }
        } else {
          wireText = frameText;
        }
        final rawPcm = _codec.encodeText(
          wireText,
          protocolId: protocolId,
          volume: volume,
        );
        if (_disposed || _txCancelled) {
          return AcousticTextSendResult(
            succeeded: false,
            text: normalized,
            utf8ByteLength: utf8Bytes.length,
            errorMessage: 'Transmission cancelled.',
          );
        }

        final playbackBuffer = _buildSafePlaybackBuffer(
          rawPcm,
          leadingSilenceSamples: leadSamples,
          trailingSilenceSamples: tailSamples,
        );

        txAudio = _audioServiceFactory();
        _txAudioService = txAudio;
        _statusMessage = encodedMessage.isChunked
            ? 'Playing GGWave chunk ${i + 1}/${framesToSend.length}...'
            : 'Playing GGWave message...';
        _notifySafely();

        final playFuture = txAudio.play(
          playbackBuffer,
          outputDeviceId: outputDeviceId,
        );
        _activeTxPlayFuture = playFuture.then<void>((_) {}, onError: (_) {});
        final playResult = await playFuture;
        _activeTxPlayFuture = null;

        final playedAudio = txAudio;
        txAudio = null;
        _txAudioService = null;
        if (!playedAudio.isDisposed) {
          try {
            await playedAudio.dispose();
          } catch (_) {}
        }

        if (_disposed || _txCancelled) {
          return AcousticTextSendResult(
            succeeded: false,
            text: normalized,
            utf8ByteLength: utf8Bytes.length,
            errorMessage: 'Transmission cancelled.',
          );
        }

        totalDurationSec +=
            playResult.duration.inMilliseconds / Duration.millisecondsPerSecond;
      }

      _sentCount++;
      _statusMessage = encodedMessage.isChunked
          ? 'Sent ${framesToSend.length} chunks over GGWave (${totalDurationSec.toStringAsFixed(1)} s)'
          : 'Sent over GGWave (${totalDurationSec.toStringAsFixed(1)} s)';
      _notifySafely();

      final String? protocolMessageKey =
          (txKeyEpoch != null &&
                  txSenderDirection != null &&
                  txFirstCounter != null)
              ? ProtocolMessageKey.ggwave(
                keyEpoch: txKeyEpoch,
                senderDirection: txSenderDirection,
                messageCounter: txFirstCounter,
              )
              : null;

      return AcousticTextSendResult(
        succeeded: true,
        text: normalized,
        utf8ByteLength: utf8Bytes.length,
        durationSeconds: totalDurationSec,
        keyEpoch: txKeyEpoch,
        senderDirection: txSenderDirection,
        messageCounter: txFirstCounter,
        protocolMessageKey: protocolMessageKey,
      );
    } catch (e) {
      final msg = switch (e) {
        AudioException() => e.message,
        GgwaveException() => e.message,
        _ => e.toString(),
      };
      if (!_disposed && !_txCancelled) {
        _lastErrorMessage = msg;
        _statusMessage = 'GGWave send failed: $msg';
        _notifySafely();
      }
      return AcousticTextSendResult(
        succeeded: false,
        text: normalized,
        utf8ByteLength: utf8Bytes.length,
        errorMessage: msg,
      );
    } finally {
      _activeTxPlayFuture = null;
      _isSending = false;
      final audioToDispose = txAudio ?? _txAudioService;
      _txAudioService = null;
      if (audioToDispose != null && !audioToDispose.isDisposed) {
        try {
          await audioToDispose.dispose();
        } catch (_) {}
      }
      _notifySafely();
    }
  }

  /// Starts continuous 48 kHz mono float32 capture and GGWave text decoding.
  Future<bool> startListening() async {
    if (_disposed) return false;
    if (isListening) return true;

    if (isExternalRxBusy?.call() ?? false) {
      const msg = 'Microphone is currently busy with file reception.';
      _listenState = AcousticTextListenState.error;
      _lastErrorMessage = msg;
      _statusMessage = msg;
      _notifySafely();
      return false;
    }

    final gen = ++_listenGeneration;
    if (_activeRxCleanup != null) {
      await _activeRxCleanup;
      if (_disposed || gen != _listenGeneration) return false;
    }
    _listenState = AcousticTextListenState.starting;
    _lastErrorMessage = null;
    _statusMessage = 'Starting GGWave microphone listener...';
    _notifySafely();

    AudioIoService? audio;
    GgwaveReceiverSession? rxSession;
    AudioCaptureSession? capture;

    try {
      rxSession = _codec.createReceiver();
      audio = _audioServiceFactory();
      capture = await audio.startCapture(
        inputDeviceId: inputDeviceId,
        chunkFrames: captureChunkFrames,
      );

      if (_disposed || gen != _listenGeneration) {
        await capture.stop();
        rxSession.close();
        if (!audio.isDisposed) {
          try {
            await audio.dispose();
          } catch (_) {}
        }
        return false;
      }

      _rxSession = rxSession;
      _rxAudioService = audio;
      _rxCaptureSession = capture;
      _inputDeviceName = capture.device?.name;

      _rxSubscription = capture.stream.listen(
        (chunk) => _onAudioChunk(chunk, gen),
        onError: (Object error, StackTrace stackTrace) {
          if (_disposed || gen != _listenGeneration) return;
          final msg = error is AudioException ? error.message : error.toString();
          _lastErrorMessage = msg;
          _listenState = AcousticTextListenState.error;
          _statusMessage = 'GGWave listener error: $msg';
          _notifySafely();
          unawaited(_cleanupRx(gen));
        },
        onDone: () {
          if (_disposed || gen != _listenGeneration) return;
          if (_listenState == AcousticTextListenState.listening) {
            _listenState = AcousticTextListenState.idle;
            _statusMessage = 'GGWave listener stopped';
            _notifySafely();
            unawaited(_cleanupRx(gen));
          }
        },
        cancelOnError: false,
      );

      _listenState = AcousticTextListenState.listening;
      final devLabel = _inputDeviceName;
      _statusMessage = devLabel == null
          ? 'Listening for GGWave text (48 kHz)...'
          : 'Listening on $devLabel';
      _notifySafely();
      return true;
    } catch (e) {
      if (capture != null) {
        try {
          await capture.stop();
        } catch (_) {}
      }
      rxSession?.close();
      if (audio != null && !audio.isDisposed) {
        try {
          await audio.dispose();
        } catch (_) {}
      }
      if (_disposed || gen != _listenGeneration) return false;
      final msg = switch (e) {
        AudioException() => e.message,
        GgwaveException() => e.message,
        _ => e.toString(),
      };
      _listenState = AcousticTextListenState.error;
      _lastErrorMessage = msg;
      _statusMessage = 'Could not start GGWave listener: $msg';
      _notifySafely();
      return false;
    }
  }

  /// Stops active GGWave microphone listening cleanly and frees native state.
  Future<void> stopListening() async {
    final gen = ++_listenGeneration;
    if (!_disposed && _listenState != AcousticTextListenState.error) {
      _listenState = AcousticTextListenState.idle;
      _statusMessage = 'GGWave listener paused';
      _notifySafely();
    }
    final cleanup = _cleanupRx(gen);
    _activeRxCleanup = cleanup;
    try {
      await cleanup;
    } finally {
      if (identical(_activeRxCleanup, cleanup)) {
        _activeRxCleanup = null;
      }
    }
  }

  void _onAudioChunk(Float32List chunk, int generation) {
    if (_disposed || generation != _listenGeneration) return;
    final session = _rxSession;
    if (session == null || session.isClosed) return;

    try {
      final decodedMessages = session.feedFloat32(chunk);
      for (final message in decodedMessages) {
        final trimmed = message.trim();
        if (trimmed.isEmpty || trimmed.startsWith('CDB1|')) continue;
        if (!isEncrypted && !EncryptedPacketCodec.isEncryptedGgwaveText(trimmed)) {
          _ingestDecodedPlaintext(
            trimmed,
            senderKey: 'broadcast',
            isAuthenticatedPeer: false,
          );
        } else {
          final prev = _rxDecryptChain;
          late final Future<void> next;
          next = (prev == null
                  ? _handleDecodedGgwaveMessage(trimmed, generation)
                  : prev.then(
                    (_) => _handleDecodedGgwaveMessage(trimmed, generation),
                  ))
              .whenComplete(() {
                if (identical(_rxDecryptChain, next)) {
                  _rxDecryptChain = null;
                }
              });
          _rxDecryptChain = next;
        }
      }
    } on GgwaveInvalidUtf8Exception {
      _corruptedFrameCount++;
      _statusMessage =
          'Ignored non-UTF-8 acoustic frame ($_corruptedFrameCount)';
      _notifySafely();
    } on FormatException {
      _corruptedFrameCount++;
      _statusMessage =
          'Ignored corrupted UTF-8 acoustic frame ($_corruptedFrameCount)';
      _notifySafely();
    } catch (e) {
      _corruptedFrameCount++;
      _statusMessage = 'GGWave decode warning: $e';
      _notifySafely();
    }
  }

  Future<void> _handleDecodedGgwaveMessage(String trimmed, int generation) async {
    if (_disposed || generation != _listenGeneration) return;
    final activeSecurity = securitySession;
    final String plaintext;
    var wasAuthenticatedPeer = false;
    int? keyEpoch;
    int? senderDirection;
    int? messageCounter;
    if (EncryptedPacketCodec.isEncryptedGgwaveText(trimmed)) {
      if (activeSecurity == null || !activeSecurity.record.isVerified) {
        _corruptedFrameCount++;
        _unauthenticatedMessageCount++;
        _statusMessage =
            'Rejected encrypted GGWave message without verified paired peer';
        _notifySafely();
        return;
      }
      try {
        final opened = await activeSecurity.openGgwaveTextWithMetadata(trimmed);
        plaintext = opened.text;
        keyEpoch = opened.keyEpoch;
        senderDirection = opened.senderDirection;
        messageCounter = opened.messageCounter;
        wasAuthenticatedPeer = activeSecurity.record.isVerified;
      } on ChirpSecurityException catch (e) {
        _corruptedFrameCount++;
        _unauthenticatedMessageCount++;
        _statusMessage =
            'Rejected unauthenticated GGWave message: ${e.message}';
        _notifySafely();
        return;
      }
    } else if (isEncrypted) {
      _corruptedFrameCount++;
      _unauthenticatedMessageCount++;
      _statusMessage =
          'Rejected unauthenticated plaintext GGWave message';
      _notifySafely();
      return;
    } else {
      plaintext = trimmed;
    }

    if (_disposed || generation != _listenGeneration) return;
    final senderKey = activeSecurity != null
        ? 'peer-${activeSecurity.pairId}-e${activeSecurity.record.keyEpoch}'
        : 'broadcast';
    _ingestDecodedPlaintext(
      plaintext,
      senderKey: senderKey,
      isAuthenticatedPeer: wasAuthenticatedPeer,
      verifiedPairId: wasAuthenticatedPeer ? activeSecurity?.pairId : null,
      keyEpoch: wasAuthenticatedPeer ? keyEpoch : null,
      senderDirection: wasAuthenticatedPeer ? senderDirection : null,
      messageCounter: wasAuthenticatedPeer ? messageCounter : null,
    );
  }

  void _ingestDecodedPlaintext(
    String plaintext, {
    required String senderKey,
    required bool isAuthenticatedPeer,
    int? verifiedPairId,
    int? keyEpoch,
    int? senderDirection,
    int? messageCounter,
  }) {
    final res = _reassembler.ingest(plaintext, senderKey: senderKey);
    for (final expired in res.expiredMessages) {
      _chunk0MetaByBufferKey.remove('${expired.senderKey}::${expired.messageId}');
    }
    final compositeKey =
        res.messageId == null ? null : '$senderKey::${res.messageId}';

    switch (res.status) {
      case TextReassemblyStatus.passthrough:
      case TextReassemblyStatus.completed:
        final assembled = res.assembledText!;
        int? resolvedEpoch = keyEpoch;
        int? resolvedDirection = senderDirection;
        int? resolvedCounter = messageCounter;
        if (res.status == TextReassemblyStatus.completed &&
            compositeKey != null) {
          final storedChunk0 = _chunk0MetaByBufferKey.remove(compositeKey);
          if (res.chunkIndex != 0 && storedChunk0 != null) {
            resolvedEpoch = storedChunk0.keyEpoch;
            resolvedDirection = storedChunk0.senderDirection;
            resolvedCounter = storedChunk0.chunk0Counter;
          }
        }
        final String? protocolMessageKey =
            (isAuthenticatedPeer &&
                    resolvedEpoch != null &&
                    resolvedDirection != null &&
                    resolvedCounter != null)
                ? ProtocolMessageKey.ggwave(
                  keyEpoch: resolvedEpoch,
                  senderDirection: resolvedDirection,
                  messageCounter: resolvedCounter,
                )
                : null;
        if (ContactCardCodec.isContactCardFrame(assembled)) {
          _handleDecodedContactCardSync(
            assembled,
            isAuthenticatedPeer: isAuthenticatedPeer,
            verifiedPairId: verifiedPairId,
            keyEpoch: resolvedEpoch,
            senderDirection: resolvedDirection,
            messageCounter: resolvedCounter,
            protocolMessageKey: protocolMessageKey,
          );
          return;
        }
        if (MessageReactionCodec.isReactionFrame(assembled)) {
          _handleDecodedReactionSync(
            assembled,
            isAuthenticatedPeer: isAuthenticatedPeer,
            verifiedPairId: verifiedPairId,
            keyEpoch: resolvedEpoch,
            senderDirection: resolvedDirection,
            messageCounter: resolvedCounter,
          );
          return;
        }
        _emitDecodedTextSync(
          assembled,
          keyEpoch: isAuthenticatedPeer ? resolvedEpoch : null,
          senderDirection: isAuthenticatedPeer ? resolvedDirection : null,
          messageCounter: isAuthenticatedPeer ? resolvedCounter : null,
          protocolMessageKey: protocolMessageKey,
        );
      case TextReassemblyStatus.incomplete:
        if (isAuthenticatedPeer &&
            res.chunkIndex == 0 &&
            compositeKey != null &&
            keyEpoch != null &&
            senderDirection != null &&
            messageCounter != null) {
          _chunk0MetaByBufferKey[compositeKey] = (
            keyEpoch: keyEpoch,
            senderDirection: senderDirection,
            chunk0Counter: messageCounter,
          );
        }
        _statusMessage =
            'Receiving ChirpText (${res.receivedChunks}/${res.totalChunks} chunks)...';
        _notifySafely();
      case TextReassemblyStatus.duplicate:
        // Ignore duplicate chunk frames cleanly without emitting duplicate bubbles.
        break;
      case TextReassemblyStatus.rejected:
        if (compositeKey != null) {
          _chunk0MetaByBufferKey.remove(compositeKey);
        }
        _corruptedFrameCount++;
        _statusMessage =
            'Rejected invalid ChirpText chunk: ${res.errorMessage ?? 'invalid'}';
        _notifySafely();
    }
  }

  void _handleDecodedContactCardSync(
    String wireFrame, {
    required bool isAuthenticatedPeer,
    required int? verifiedPairId,
    int? keyEpoch,
    int? senderDirection,
    int? messageCounter,
    String? protocolMessageKey,
  }) {
    final activeSecurity = securitySession;
    if (!isAuthenticatedPeer ||
        verifiedPairId == null ||
        activeSecurity == null ||
        !activeSecurity.record.isVerified ||
        activeSecurity.pairId != verifiedPairId) {
      _corruptedFrameCount++;
      _unauthenticatedMessageCount++;
      _statusMessage = 'Rejected unauthenticated contact card';
      _notifySafely();
      return;
    }
    final parsed = ContactCardCodec.tryParse(wireFrame);
    if (parsed == null) {
      _corruptedFrameCount++;
      _statusMessage = 'Rejected malformed contact card';
      _notifySafely();
      return;
    }
    _receivedContactCardCount++;
    final event = AcousticReceivedContactCardEvent(
      contactCard: parsed,
      receivedAt: DateTime.now(),
      utf8ByteLength: utf8.encode(wireFrame).length,
      pairId: verifiedPairId,
      keyEpoch: keyEpoch,
      senderDirection: senderDirection,
      messageCounter: messageCounter,
      protocolMessageKey: protocolMessageKey,
    );
    if (!_contactCardController.isClosed) {
      _contactCardController.add(event);
    }
    onContactCardReceived?.call(event);
    _statusMessage = 'Received contact card (${parsed.displayName})';
    _notifySafely();
  }

  void _handleDecodedReactionSync(
    String wireFrame, {
    required bool isAuthenticatedPeer,
    required int? verifiedPairId,
    int? keyEpoch,
    int? senderDirection,
    int? messageCounter,
  }) {
    final activeSecurity = securitySession;
    if (!isAuthenticatedPeer ||
        verifiedPairId == null ||
        activeSecurity == null ||
        !activeSecurity.record.isVerified ||
        activeSecurity.pairId != verifiedPairId) {
      _corruptedFrameCount++;
      _unauthenticatedMessageCount++;
      _statusMessage = 'Rejected unauthenticated message reaction';
      _notifySafely();
      return;
    }
    final parsed = MessageReactionCodec.tryParse(wireFrame);
    if (parsed == null) {
      _corruptedFrameCount++;
      _statusMessage = 'Rejected malformed message reaction';
      _notifySafely();
      return;
    }
    _receivedReactionCount++;
    final event = AcousticReceivedReactionEvent(
      reaction: parsed,
      receivedAt: DateTime.now(),
      utf8ByteLength: utf8.encode(wireFrame).length,
      pairId: verifiedPairId,
      keyEpoch: keyEpoch,
      senderDirection: senderDirection,
      messageCounter: messageCounter,
    );
    if (!_reactionController.isClosed) {
      _reactionController.add(event);
    }
    onReactionReceived?.call(event);
    _statusMessage =
        parsed.isRemoval
            ? 'Removed reaction on ${parsed.protocolMessageKey}'
            : 'Received reaction ${parsed.emoji}';
    _notifySafely();
  }

  void _emitDecodedTextSync(
    String plaintext, {
    int? keyEpoch,
    int? senderDirection,
    int? messageCounter,
    String? protocolMessageKey,
  }) {
    _receivedCount++;
    final event = AcousticReceivedTextEvent(
      text: plaintext,
      receivedAt: DateTime.now(),
      utf8ByteLength: utf8.encode(plaintext).length,
      keyEpoch: keyEpoch,
      senderDirection: senderDirection,
      messageCounter: messageCounter,
      protocolMessageKey: protocolMessageKey,
    );
    if (!_receivedController.isClosed) {
      _receivedController.add(event);
    }
    _statusMessage =
        'Received text ($_receivedCount total, ${event.utf8ByteLength} B)';
    _notifySafely();
  }

  Float32List _buildSafePlaybackBuffer(
    Float32List waveform, {
    required int leadingSilenceSamples,
    required int trailingSilenceSamples,
  }) {
    final total = leadingSilenceSamples + waveform.length + trailingSilenceSamples;
    final out = Float32List(total);
    for (var i = 0; i < waveform.length; i++) {
      final v = waveform[i];
      if (!v.isFinite) {
        throw StateError('GGWave sample at $i is non-finite.');
      }
      out[leadingSilenceSamples + i] =
          v < -1.0 ? -1.0 : (v > 1.0 ? 1.0 : v);
    }
    return out;
  }

  Future<void> _cleanupRx(int generation) async {
    final sub = _rxSubscription;
    _rxSubscription = null;
    if (sub != null) {
      await sub.cancel();
    }

    final capture = _rxCaptureSession;
    _rxCaptureSession = null;
    if (capture != null && !capture.isClosed) {
      try {
        await capture.stop();
      } catch (_) {}
    }

    final session = _rxSession;
    _rxSession = null;
    session?.close();

    final audio = _rxAudioService;
    _rxAudioService = null;
    if (audio != null && !audio.isDisposed) {
      try {
        await audio.dispose();
      } catch (_) {}
    }
  }

  Future<void> _cleanupTx() async {
    final playFut = _activeTxPlayFuture;
    if (playFut != null) {
      try {
        await playFut;
      } catch (_) {}
    }
    final txAudio = _txAudioService;
    _txAudioService = null;
    if (txAudio != null && !txAudio.isDisposed) {
      try {
        await txAudio.dispose();
      } catch (_) {}
    }
  }

  void _notifySafely() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _txCancelled = true;
    _reassembler.clear();
    _chunk0MetaByBufferKey.clear();
    final gen = ++_listenGeneration;
    unawaited(_cleanupRx(gen));
    unawaited(_cleanupTx());
    unawaited(_receivedController.close());
    unawaited(_contactCardController.close());
    unawaited(_reactionController.close());
    super.dispose();
  }
}
