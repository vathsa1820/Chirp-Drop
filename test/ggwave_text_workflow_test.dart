import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/models/home_models.dart';
import 'package:chirpdrop/screens/chat_screen.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/chat/chat_history_store.dart';
import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/profile/profile.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeCaptureSession implements AudioCaptureSession {
  _FakeCaptureSession({this.device, this.onStopped});

  final VoidCallback? onStopped;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;
  int stopCalls = 0;

  @override
  final AudioDeviceInfo? device;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  Stream<Float32List> get stream => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  void emitChunk(Float32List samples) {
    if (!_closed && !_controller.isClosed) {
      _controller.add(samples);
    }
  }

  void emitError(Object error) {
    if (!_closed && !_controller.isClosed) {
      _controller.addError(error);
    }
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    if (_closed) return;
    _closed = true;
    await _controller.close();
    onStopped?.call();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

class _FakeAudioService implements AudioIoService {
  _FakeAudioService({
    this.gatePlay = false,
    this.playError,
    this.startCaptureError,
    List<Float32List>? sharedPlayedBuffers,
  }) : playedBuffers = sharedPlayedBuffers ?? <Float32List>[],
       captureDevice = const AudioDeviceInfo(
         id: '1',
         name: 'Mock Microphone (48 kHz)',
         isInput: true,
         isOutput: false,
         maxChannels: 1,
         supportsTargetFormat: true,
         isDefault: true,
       );

  final bool gatePlay;
  final Object? playError;
  final Object? startCaptureError;
  final AudioDeviceInfo captureDevice;

  final List<Float32List> playedBuffers;
  final List<Completer<void>> playGates = <Completer<void>>[];
  final List<_FakeCaptureSession> captureSessions = <_FakeCaptureSession>[];

  bool _isPlaying = false;
  bool _isCapturing = false;
  bool _isDisposed = false;
  bool disposedWhileBusy = false;
  int disposeCalls = 0;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => _isCapturing;

  @override
  bool get isPlaying => _isPlaying;

  @override
  bool get isDisposed => _isDisposed;

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    if (_isDisposed) {
      throw const AudioDisposedException('Audio service is disposed.');
    }
    if (playError != null) {
      throw playError!;
    }
    if (_isPlaying) {
      throw const AudioStreamBusyException('Overlapping play() detected.');
    }
    _isPlaying = true;
    try {
      playedBuffers.add(Float32List.fromList(samples));
      if (gatePlay) {
        final gate = Completer<void>();
        playGates.add(gate);
        await gate.future;
      }
      return AudioPlaybackResult(
        samplesPlayed: samples.length,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: Duration(
          microseconds: (samples.length * 1e6 / format.sampleRate).round(),
        ),
      );
    } finally {
      _isPlaying = false;
    }
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    if (_isDisposed) {
      throw const AudioDisposedException('Audio service is disposed.');
    }
    if (startCaptureError != null) {
      throw startCaptureError!;
    }
    if (_isCapturing) {
      throw const AudioStreamBusyException('Capture already running.');
    }
    _isCapturing = true;
    final session = _FakeCaptureSession(
      device: captureDevice,
      onStopped: () => _isCapturing = false,
    );
    captureSessions.add(session);
    return session;
  }

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async {
    if (_isPlaying || _isCapturing) {
      disposedWhileBusy = true;
      throw const AudioStreamBusyException(
        'Cannot dispose while playback or capture is active.',
      );
    }
    disposeCalls++;
    _isDisposed = true;
  }

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => [captureDevice];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];
}

class _InvalidUtf8InjectingCodec implements GgwaveCodec {
  _InvalidUtf8InjectingCodec(this._delegate);

  final GgwaveCodec _delegate;

  @override
  Float32List encodeText(
    String text, {
    int protocolId = GgwaveConfig.defaultProtocolId,
    int volume = GgwaveConfig.defaultVolume,
  }) => _delegate.encodeText(text, protocolId: protocolId, volume: volume);

  @override
  GgwaveReceiverSession createReceiver() =>
      _ThrowOnceOnMagicSession(_delegate.createReceiver());
}

class _ThrowOnceOnMagicSession implements GgwaveReceiverSession {
  _ThrowOnceOnMagicSession(this._inner);

  final GgwaveReceiverSession _inner;
  bool _threwBadUtf8 = false;

  @override
  bool get isClosed => _inner.isClosed;

  @override
  List<String> feedFloat32(Float32List samples) {
    if (!_threwBadUtf8 && samples.isNotEmpty && samples[0] == -0.125) {
      _threwBadUtf8 = true;
      throw const GgwaveInvalidUtf8Exception('Simulated invalid UTF-8 frame');
    }
    return _inner.feedFloat32(samples);
  }

  @override
  String? decodePcmBytes(Uint8List pcmBytes) => _inner.decodePcmBytes(pcmBytes);

  @override
  void close() => _inner.close();
}

Float32List _concatSamples(List<Float32List> parts) {
  final total = parts.fold<int>(0, (sum, p) => sum + p.length);
  final out = Float32List(total);
  var offset = 0;
  for (final p in parts) {
    out.setAll(offset, p);
    offset += p.length;
  }
  return out;
}

void main() {
  group('NativeGgwaveCodec (48 kHz mono float32)', () {
    final codec = NativeGgwaveCodec();

    test('validates empty, oversized, and out-of-range parameters', () {
      expect(() => codec.encodeText(''), throwsA(isA<GgwaveException>()));
      expect(
        () => codec.encodeText('A' * (GgwaveConfig.maxTextBytes + 1)),
        throwsA(isA<GgwavePayloadTooLargeException>()),
      );
      // 36 4-byte emojis = 144 UTF-8 bytes (> 140) despite Dart String.length < 140.
      expect(
        () => codec.encodeText('🚀' * 36),
        throwsA(isA<GgwavePayloadTooLargeException>()),
      );
      expect(() => codec.encodeText('ok', volume: 0), throwsArgumentError);
      expect(() => codec.encodeText('ok', volume: 101), throwsArgumentError);
      expect(
        () => codec.encodeText('ok', protocolId: -1),
        throwsArgumentError,
      );
    });

    test('round-trips ASCII, long (140-byte), and UTF-8/non-English text', () {
      final messages = <String>[
        'Hello ChirpDrop 2.0!',
        'Hello 🚀 こんにちは नमस्ते Café Δ',
        'X' * GgwaveConfig.maxTextBytes,
      ];

      for (final msg in messages) {
        final pcm = codec.encodeText(msg);
        expect(pcm.isNotEmpty, isTrue);
        expect(pcm.every((v) => v.isFinite && v >= -1.0 && v <= 1.0), isTrue);

        final rx = codec.createReceiver();
        try {
          final trailingSilence = Float32List(GgwaveConfig.samplesPerFrame * 6);
          final decoded = rx.feedFloat32(_concatSamples([pcm, trailingSilence]));
          expect(decoded, equals([msg]));
        } finally {
          rx.close();
        }
      }
    });

    test('buffers arbitrary partial PCM chunks cleanly (byte and sample APIs)', () {
      const msg = 'Partial framing 🚀';
      final bytes = codec.encodeTextBytes(msg);
      final paddedBytes = Uint8List(
        bytes.length + GgwaveConfig.frameBytes * 4,
      )..setAll(0, bytes);

      final rx = codec.createReceiver();
      try {
        String? decoded;
        const step = 333; // intentionally not a divisor of 4096-byte frames
        for (var off = 0; off < paddedBytes.length; off += step) {
          final end = math.min(off + step, paddedBytes.length);
          decoded = rx.decodePcmBytes(paddedBytes.sublist(off, end));
          if (decoded != null) break;
        }
        expect(decoded, equals(msg));
      } finally {
        rx.close();
      }
    });

    test('handles truncated waveforms, noise, and decodes consecutive messages', () {
      final m1 = codec.encodeText('First message');
      final m2 = codec.encodeText('Second 🚀 message');
      final truncated = m1.sublist(0, m1.length ~/ 2);
      final noise = Float32List.fromList(
        List<double>.generate(
          48000,
          (i) => 0.02 * math.sin(i * 0.37) - 0.015 * math.cos(i * 0.91),
        ),
      );
      final gap = Float32List(GgwaveConfig.samplesPerFrame * 6);

      // 1. Truncated/incomplete transmission and background noise produce no output cleanly.
      final rxTruncated = codec.createReceiver();
      try {
        final none = rxTruncated.feedFloat32(
          _concatSamples([truncated, gap]),
        );
        expect(none, isEmpty);
      } finally {
        rxTruncated.close();
      }

      // 2. Noise before and gap between two consecutive messages recover both accurately.
      final combined = _concatSamples([
        noise,
        m1,
        gap,
        m2,
        gap,
      ]);

      final rx = codec.createReceiver();
      try {
        final decoded = <String>[];
        for (var off = 0; off < combined.length; off += 1777) {
          final end = math.min(off + 1777, combined.length);
          decoded.addAll(rx.feedFloat32(combined.sublist(off, end)));
        }
        expect(decoded, equals(['First message', 'Second 🚀 message']));
      } finally {
        rx.close();
      }
    });

    test('frees native instances properly across repeated open/close cycles', () {
      for (var i = 0; i < 12; i++) {
        final rx = codec.createReceiver();
        expect(rx.isClosed, isFalse);
        rx.close();
        rx.close(); // idempotent
        expect(rx.isClosed, isTrue);
        expect(
          () => rx.feedFloat32(Float32List(1024)),
          throwsA(isA<GgwaveException>()),
        );
      }
    });
  });

  group('AcousticTextController', () {
    final codec = NativeGgwaveCodec();

    test('encodes, pads, plays cleanly, and blocks overlapping TX', () async {
      final fakeTxAudio = _FakeAudioService(gatePlay: true);
      final controller = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => fakeTxAudio,
        preSilenceSeconds: 0.25,
        postSilenceSeconds: 0.25,
      );
      addTearDown(controller.dispose);

      final firstFuture = controller.sendText('Offline ping! 🚀');
      await Future<void>.delayed(Duration.zero);

      expect(controller.isSending, isTrue);
      expect(fakeTxAudio.playedBuffers.length, equals(1));

      // Attempt overlapping second send while first is still playing.
      final overlapResult = await controller.sendText('Overlap blocked');
      expect(overlapResult.succeeded, isFalse);
      expect(fakeTxAudio.playedBuffers.length, equals(1));

      fakeTxAudio.playGates.single.complete();
      final firstResult = await firstFuture;
      expect(firstResult.succeeded, isTrue);
      expect(controller.sentCount, equals(1));
      expect(fakeTxAudio.disposedWhileBusy, isFalse);
      expect(fakeTxAudio.isDisposed, isTrue);

      // Verify silence padding and sample bounds.
      final played = fakeTxAudio.playedBuffers.single;
      expect(played.first, equals(0.0));
      expect(played.last, equals(0.0));
      expect(played.every((s) => s.isFinite && s >= -1.0 && s <= 1.0), isTrue);
    });

    test('blocks TX cleanly when external OFDM file send is busy', () async {
      final controller = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => _FakeAudioService(),
        isExternalTxBusy: () => true,
      );
      addTearDown(controller.dispose);

      final res = await controller.sendText('Blocked by file TX');
      expect(res.succeeded, isFalse);
      expect(controller.sentCount, equals(0));
    });

    test('handles playback failure and capture errors cleanly without crashing', () async {
      final txErrController = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => _FakeAudioService(
          playError: const AudioDeviceException('Speaker disconnected'),
        ),
      );
      addTearDown(txErrController.dispose);

      final failTx = await txErrController.sendText('Hello');
      expect(failTx.succeeded, isFalse);
      expect(failTx.errorMessage, contains('Speaker disconnected'));

      final rxErrController = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => _FakeAudioService(
          startCaptureError: const AudioPermissionException('Mic denied'),
        ),
      );
      addTearDown(rxErrController.dispose);

      final started = await rxErrController.startListening();
      expect(started, isFalse);
      expect(rxErrController.listenState, AcousticTextListenState.error);
      expect(rxErrController.lastErrorMessage, contains('Mic denied'));
    });

    test('streams continuous RX, ignores bad UTF-8 frames, and stops cleanly', () async {
      final fakeRxAudio = _FakeAudioService();
      final controller = AcousticTextController(
        codec: _InvalidUtf8InjectingCodec(codec),
        audioServiceFactory: () => fakeRxAudio,
      );
      addTearDown(controller.dispose);

      final received = <AcousticReceivedTextEvent>[];
      final sub = controller.receivedMessages.listen(received.add);
      addTearDown(sub.cancel);

      final started = await controller.startListening();
      expect(started, isTrue);
      expect(controller.isListening, isTrue);

      final capture = fakeRxAudio.captureSessions.single;
      // Inject simulated invalid UTF-8 marker frame first.
      capture.emitChunk(Float32List(1024)..[0] = -0.125);
      await Future<void>.delayed(Duration.zero);
      expect(controller.corruptedFrameCount, equals(1));
      expect(controller.isListening, isTrue);

      // Now stream two valid UTF-8 GGWave messages sliced across chunks.
      final pcm1 = codec.encodeText('Hello RX 1');
      final pcm2 = codec.encodeText('Hello RX 2 🎧');
      final silence = Float32List(GgwaveConfig.samplesPerFrame * 6);
      final streamAudio = _concatSamples([pcm1, silence, pcm2, silence]);
      for (var off = 0; off < streamAudio.length; off += 2048) {
        final end = math.min(off + 2048, streamAudio.length);
        capture.emitChunk(streamAudio.sublist(off, end));
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(received.map((e) => e.text).toList(), [
        'Hello RX 1',
        'Hello RX 2 🎧',
      ]);
      expect(controller.receivedCount, equals(2));

      await controller.stopListening();
      expect(controller.isListening, isFalse);
      expect(capture.isClosed, isTrue);
      expect(fakeRxAudio.isDisposed, isTrue);
    });

    test('dispose during active playback awaits audio completion before disposing', () async {
      final fakeTxAudio = _FakeAudioService(gatePlay: true);
      final controller = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => fakeTxAudio,
      );

      final sendFuture = controller.sendText('In-flight');
      await Future<void>.delayed(Duration.zero);
      controller.dispose();

      // Still playing until gate completes; audio must NOT be disposed early.
      expect(fakeTxAudio.disposedWhileBusy, isFalse);
      expect(fakeTxAudio.isDisposed, isFalse);

      fakeTxAudio.playGates.single.complete();
      final result = await sendFuture;
      await Future<void>.delayed(Duration.zero);

      expect(result.succeeded, isFalse);
      expect(fakeTxAudio.disposedWhileBusy, isFalse);
      expect(fakeTxAudio.isDisposed, isTrue);
    });
  });

  group('ChatScreen GGWave UI Integration', () {
    final codec = NativeGgwaveCodec();

    testWidgets('sends GGWave text message and receives incoming GGWave text bubble', (
      tester,
    ) async {
      final fakeAudio = _FakeAudioService();
      final textController = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => fakeAudio,
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.0,
      );
      final sendController = AcousticSendController(
        audioServiceFactory: () => _FakeAudioService(),
        filePicker: () async => null,
      );

      const conversation = ConversationPreview(
        id: 'test_ggwave_peer',
        senderName: 'Test Peer',
        deviceName: 'Offline Acoustic',
        initials: 'TP',
        timeLabel: 'Now',
        lastMessage: '',
        isOutgoing: false,
        unreadCount: 0,
        isOnline: true,
        deviceKind: DeviceKind.laptop,
        gradientColors: [Color(0xFF7FA6DC), Color(0xFF4F66A3)],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: ChatScreen(
            conversation: conversation,
            onBack: () {},
            sendController: sendController,
            textController: textController,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Start listening via UI button.
      await tester.tap(find.byKey(const ValueKey('ggwave_listen_toggle_button')));
      await tester.pumpAndSettle();
      expect(textController.isListening, isTrue);
      expect(find.text('Stop'), findsOneWidget);

      // 2. Emit encoded incoming acoustic text over fake mic stream.
      final rxSession = fakeAudio.captureSessions.single;
      final incomingAudio = _concatSamples([
        codec.encodeText('Acoustic reply! ✨'),
        Float32List(GgwaveConfig.samplesPerFrame * 6),
      ]);
      for (var off = 0; off < incomingAudio.length; off += 2048) {
        final end = math.min(off + 2048, incomingAudio.length);
        rxSession.emitChunk(incomingAudio.sublist(off, end));
      }
      await tester.pumpAndSettle();
      expect(find.text('Acoustic reply! ✨'), findsOneWidget);

      // 3. Stop listening before sending (or keep independent audio factory in prod).
      await tester.tap(find.byKey(const ValueKey('ggwave_listen_toggle_button')));
      await tester.pumpAndSettle();
      expect(textController.isListening, isFalse);

      // 4. Send a real GGWave UTF-8 message from ChatScreen composer.
      await tester.enterText(find.byType(TextField), 'Outbound acoustic 🔊');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pumpAndSettle();

      expect(find.text('Outbound acoustic 🔊'), findsOneWidget);
      expect(textController.sentCount, equals(1));
      expect(fakeAudio.playedBuffers.length, equals(1));

      await tester.pumpWidget(const SizedBox.shrink());
      textController.dispose();
      sendController.dispose();
    });

    testWidgets(
      'encrypts and reassembles multi-chunk ChirpText (>71 B) in ChatScreen while keeping short messages & profile sharing intact',
      (tester) async {
        late OfflinePairingManager aliceMgr;
        late OfflinePairingManager bobMgr;
        late PeerSecuritySession aliceSess;
        late PeerSecuritySession bobSess;
        late UserProfileStore profileStore;
        late ChatHistoryStore historyStore;
        late ConversationPreview peerConv;
        await tester.runAsync(() async {
          aliceMgr = OfflinePairingManager(
            storage: MemorySecureKeyStorage(),
            localDeviceName: 'AlicePC',
          );
          bobMgr = OfflinePairingManager(
            storage: MemorySecureKeyStorage(),
            localDeviceName: 'BobPhone',
          );
          await aliceMgr.initialize();
          await bobMgr.initialize();

          final offer = await aliceMgr.createPairingOffer();
          final accepted = await bobMgr.acceptPairingOffer(
            PairingBundle.fromShareableCode(offer.toShareableCode()),
          );
          final completed = await aliceMgr.completePairingWithResponse(
            localOffer: offer,
            remoteResponse: PairingBundle.fromShareableCode(
              accepted.responseBundle.toShareableCode(),
            ),
          );
          await aliceMgr.confirmPeerTrust(completed.peer.pairId);
          await bobMgr.confirmPeerTrust(accepted.peer.pairId);

          aliceSess = await aliceMgr.openVerifiedSession(completed.peer.pairId);
          bobSess = await bobMgr.openVerifiedSession(accepted.peer.pairId);

          profileStore = UserProfileStore(inMemoryOnly: true);
          await profileStore.initialize();
          historyStore = ChatHistoryStore(inMemoryOnly: true);
          await historyStore.initialize();
          peerConv = await historyStore.upsertTrustedPeer(
            bobSess.record,
            isOnline: true,
          );
        });

        final senderPlayedBuffers = <Float32List>[];
        final receiverAudio = _FakeAudioService();
        final senderText = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => _FakeAudioService(
            sharedPlayedBuffers: senderPlayedBuffers,
          ),
          securitySession: aliceSess,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.15,
        );
        final receiverText = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => receiverAudio,
          securitySession: bobSess,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.15,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              conversation: peerConv,
              onBack: () {},
              securitySession: bobSess,
              textController: receiverText,
              historyStore: historyStore,
              userProfileStore: profileStore,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Start listening on receiver ChatScreen.
        await tester.tap(find.byKey(const ValueKey('ggwave_listen_toggle_button')));
        await tester.pumpAndSettle();
        expect(receiverText.isListening, isTrue);
        final rxCapture = receiverAudio.captureSessions.single;

        Future<void> playWaveToReceiver(Float32List samples) async {
          final padded = _concatSamples([
            samples,
            Float32List(GgwaveConfig.samplesPerFrame * 6),
          ]);
          await tester.runAsync(() async {
            for (var off = 0; off < padded.length; off += 2048) {
              final end = math.min(off + 2048, padded.length);
              rxCapture.emitChunk(padded.sublist(off, end));
            }
            await Future<void>.delayed(const Duration(milliseconds: 40));
          });
          await tester.pumpAndSettle();
        }

        // 1. Short encrypted message (<= 71 B) uses single-frame path untouched.
        const shortText = 'Short encrypted ping 🔐';
        late AcousticTextSendResult shortRes;
        await tester.runAsync(() async {
          shortRes = await senderText.sendText(shortText);
        });
        expect(shortRes.succeeded, isTrue);
        expect(senderPlayedBuffers.length, 1);
        expect(aliceSess.record.txTextCounter, 1);

        await playWaveToReceiver(senderPlayedBuffers.single);
        expect(find.text(shortText), findsOneWidget);
        expect(receiverText.receivedCount, 1);

        // 2. Large encrypted message (> 71 B) with emojis & '|' splits into multiple
        //    independently encrypted CD2 chunks transmitted sequentially, and renders
        //    EXACTLY ONE complete message bubble only after the last chunk arrives.
        senderPlayedBuffers.clear();
        const longText =
            'Long encrypted ChirpText 🚀👨‍👩‍👧‍👦 | supports >71 UTF-8 bytes cleanly across multiple GGWave frames! '
            'Second sentence verifies SHA-256 & ordering. ✨';
        late AcousticTextSendResult longRes;
        await tester.runAsync(() async {
          longRes = await senderText.sendText(longText);
        });
        expect(longRes.succeeded, isTrue);
        expect(senderText.sentCount, 2);
        final chunkCount = senderPlayedBuffers.length;
        expect(chunkCount, greaterThanOrEqualTo(3));
        expect(aliceSess.record.txTextCounter, 1 + chunkCount);

        // Deliver chunks 0 .. chunkCount - 2 first -> zero partial bubbles!
        for (int i = 0; i < chunkCount - 1; i++) {
          await playWaveToReceiver(senderPlayedBuffers[i]);
          expect(receiverText.receivedCount, 1);
          expect(find.textContaining('CDT1|'), findsNothing);
        }

        // Deliver final chunk -> single complete bubble rendered & persisted!
        await playWaveToReceiver(senderPlayedBuffers.last);
        expect(receiverText.receivedCount, 2);
        expect(find.text(longText), findsOneWidget);
        final persisted = historyStore.messagesFor(peerConv.id);
        expect(persisted.map((m) => m.text).toList(), equals([shortText, longText]));

        // 3. Replaying an encrypted chunk must be rejected cleanly by anti-replay.
        final beforeUnauth = receiverText.unauthenticatedMessageCount;
        await playWaveToReceiver(senderPlayedBuffers.first);
        expect(receiverText.unauthenticatedMessageCount, beforeUnauth + 1);
        expect(receiverText.receivedCount, 2);

        // 4. Profile-sharing (CDUP) still uses 1 frame and works cleanly afterward.
        senderPlayedBuffers.clear();
        final senderProfile = UserProfileRecord(
          chirpDropId: 'CD-CAFE-1234',
          displayName: 'Alice Updated',
          about: 'Online via Sound',
          updatedAtUtc: DateTime.utc(2026, 12, 17),
        );
        late AcousticTextSendResult profileRes;
        await tester.runAsync(() async {
          profileRes = await senderText.sendProfileUpdate(senderProfile);
        });
        expect(profileRes.succeeded, isTrue);
        expect(senderPlayedBuffers.length, 1);
        await playWaveToReceiver(senderPlayedBuffers.single);
        expect(find.text('Alice Updated'), findsWidgets);

        // 5. Missing-chunk incomplete transmission never displays partial text.
        senderPlayedBuffers.clear();
        await tester.runAsync(() async {
          await senderText.sendText(
            'Incomplete encrypted burst missing tail chunk over airwaves! ' * 2,
          );
        });
        expect(senderPlayedBuffers.length, greaterThanOrEqualTo(2));
        expect(receiverText.receivedCount, 3);
        await playWaveToReceiver(senderPlayedBuffers.first);
        expect(receiverText.receivedCount, 3);
        expect(find.textContaining('Incomplete encrypted burst'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        senderText.dispose();
        receiverText.dispose();
      },
    );
  });
}
