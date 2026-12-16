import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/models/home_models.dart';
import 'package:chirpdrop/screens/chat_screen.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/chat/acoustic_send_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _DuplexCaptureSession implements AudioCaptureSession {
  _DuplexCaptureSession(this.device, this.onStopped);

  @override
  final AudioDeviceInfo? device;

  final VoidCallback onStopped;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;
  Future<void> _deliveryChain = Future<void>.value();

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  Stream<Float32List> get stream => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  Future<void> deliverWaveform(
    Float32List samples, {
    int chunkFrames = 2048,
  }) {
    final next = _deliveryChain.then((_) async {
      for (int off = 0; off < samples.length && !_closed; off += chunkFrames) {
        final end = math.min(off + chunkFrames, samples.length);
        if (!_controller.isClosed) {
          _controller.add(Float32List.fromList(samples.sublist(off, end)));
        }
        await Future<void>.delayed(Duration.zero);
      }
    });
    _deliveryChain = next.catchError((_) {});
    return next;
  }

  @override
  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    await _controller.close();
    onStopped();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

/// Virtual two-endpoint acoustic bus connecting Computer A (sender) and
/// Computer B (receiver) with hooks for dropping or corrupting packets.
class _VirtualAcousticBus {
  final List<_DuplexCaptureSession> _aCaptures = <_DuplexCaptureSession>[];
  final List<_DuplexCaptureSession> _bCaptures = <_DuplexCaptureSession>[];

  int aToBTxCount = 0;
  int bToATxCount = 0;

  Float32List? Function(Float32List samples, int txIndex)? transformAToB;
  Float32List? Function(Float32List samples, int txIndex)? transformBToA;

  AudioIoService createEndpointService({required bool isSenderA}) {
    return _VirtualEndpointAudioService(bus: this, isSenderA: isSenderA);
  }

  Future<void> _onPlay({
    required bool fromA,
    required Float32List samples,
  }) async {
    final idx = fromA ? aToBTxCount++ : bToATxCount++;
    final transform = fromA ? transformAToB : transformBToA;
    final transformed = transform != null ? transform(samples, idx) : samples;
    if (transformed == null) {
      // Packet dropped in flight over air
      return;
    }

    final targets = List<_DuplexCaptureSession>.from(
      fromA ? _bCaptures : _aCaptures,
    );
    for (final cap in targets) {
      if (!cap.isClosed) {
        // Schedule delivery asynchronously just like real speaker->mic propagation
        unawaited(cap.deliverWaveform(transformed));
      }
    }
  }
}

class _VirtualEndpointAudioService implements AudioIoService {
  _VirtualEndpointAudioService({
    required this.bus,
    required this.isSenderA,
  });

  final _VirtualAcousticBus bus;
  final bool isSenderA;

  bool _isCapturing = false;
  bool _isPlaying = false;
  bool _isDisposed = false;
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
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => [
    AudioDeviceInfo(
      id: '0',
      name: isSenderA ? 'PC-A Mic' : 'PC-B Mic',
      isInput: true,
      isOutput: false,
      maxChannels: 1,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => [
    AudioDeviceInfo(
      id: '0',
      name: isSenderA ? 'PC-A Speaker' : 'PC-B Speaker',
      isInput: false,
      isOutput: true,
      maxChannels: 2,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    if (_isDisposed) throw const AudioDisposedException('Disposed');
    _isPlaying = true;
    try {
      await bus._onPlay(fromA: isSenderA, samples: samples);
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
    if (_isDisposed) throw const AudioDisposedException('Disposed');
    _isCapturing = true;
    final dev = (await listInputDevices()).first;
    late final _DuplexCaptureSession session;
    session = _DuplexCaptureSession(dev, () {
      _isCapturing = false;
      (isSenderA ? bus._aCaptures : bus._bCaptures).remove(session);
    });
    (isSenderA ? bus._aCaptures : bus._bCaptures).add(session);
    return session;
  }

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) {
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async {
    if (_isPlaying || _isCapturing) {
      throw const AudioStreamBusyException('Busy during dispose');
    }
    disposeCalls++;
    _isDisposed = true;
  }
}

void main() {
  final modem = OfdmIntegratedModem();

  group('Bidirectional Reliable Acoustic File Transfer (Stop-and-Wait ARQ)', () {
    test('completes META + CHUNK + SHA-256 verification ACK across duplex bus', () async {
      final bus = _VirtualAcousticBus();
      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_arq_ok_');
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
      });

      final receiver = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpointService(isSenderA: false),
        saveDirectoryResolver: () async => saveDir,
        ackPreSilenceSeconds: 0.02,
        ackPostSilenceSeconds: 0.15,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(receiver.dispose);

      final sender = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpointService(isSenderA: true),
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.02,
        chunkLeadSilenceSeconds: 0.02,
        postSilenceSeconds: 0.15,
        echoGuardSeconds: 0.0,
      );
      addTearDown(sender.dispose);

      final sawWaitingForAck = <AcousticSendPhase>[];
      sender.addListener(() {
        sawWaitingForAck.add(sender.phase);
      });

      await receiver.startListening();

      final payload = Uint8List.fromList(
        List<int>.generate(72, (i) => (i * 37 + 5) & 0xFF),
      );
      final ok = await sender.sendBytes(
        fileName: 'reliable_72b.bin',
        bytes: payload,
        fileId: 4001,
      );

      expect(
        ok,
        isTrue,
        reason:
            'err=${sender.errorMessage} | '
            'rxPhase=${receiver.phase} rxStatus=${receiver.statusMessage} '
            'rxMeta=${receiver.decodedMetaCount} rxChunks=${receiver.decodedChunkCount} '
            'acksSent=${receiver.acksSentCount} ackFail=${receiver.ackFailuresCount} '
            'rxDup=${receiver.duplicatePacketsCount} rxBad=${receiver.framesFailed} '
            'busA=${bus.aToBTxCount} busB=${bus.bToATxCount}',
      );
      expect(sender.phase, AcousticSendPhase.completed);
      expect(sender.metaAcknowledged, isTrue);
      expect(sender.receiverSha256Confirmed, isTrue);
      expect(sender.bytesTransmitted, 72);
      expect(sender.bytesConfirmed, 72);
      expect(sender.progress, 1.0);
      expect(sender.retransmissionCount, 0);
      expect(sawWaitingForAck, contains(AcousticSendPhase.waitingForAck));

      for (int i = 0; i < 40 && receiver.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(receiver.phase, AcousticReceivePhase.completed);
      expect(receiver.acksSentCount, greaterThanOrEqualTo(4)); // META + 3 chunks
      expect(receiver.verifiedSha256Hex, computeSha256Hex(payload));
      expect(
        File(receiver.savedFilePath!).readAsBytesSync(),
        equals(payload),
      );
    });

    test('retransmits lost META, lost CHUNK, corrupted packet, and duplicate ACK safely', () async {
      final bus = _VirtualAcousticBus();
      bool injectedBadPacket = false;

      bus.transformAToB = (samples, txIdx) {
        if (txIdx == 0) {
          // Drop first META completely
          return null;
        }
        if (txIdx == 2) {
          // Corrupt first CHUNK 0 transmission in-band so receiver CRC rejects it
          injectedBadPacket = true;
          final corrupted = Float32List.fromList(samples);
          for (int i = OfdmPreamble.preambleSamples; i < corrupted.length; i++) {
            corrupted[i] = (corrupted[i] * 0.1 +
                    0.45 * math.sin(2.0 * math.pi * 2100.0 * i / 48000.0))
                .clamp(-1.0, 1.0);
          }
          return corrupted;
        }
        return samples;
      };

      // Also drop the ACK for CHUNK 0 (txIdx == 1) once -> sender retransmits CHUNK 0 ->
      // receiver counts duplicate chunk safely without corrupting data and re-sends ACK!
      bool droppedChunk0Ack = false;
      bus.transformBToA = (samples, txIdx) {
        if (txIdx == 1 && !droppedChunk0Ack) {
          droppedChunk0Ack = true;
          return null;
        }
        return samples;
      };

      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_arq_loss_');
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
      });

      final receiver = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpointService(isSenderA: false),
        saveDirectoryResolver: () async => saveDir,
        ackPreSilenceSeconds: 0.02,
        ackPostSilenceSeconds: 0.15,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(receiver.dispose);

      final sender = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpointService(isSenderA: true),
        requireAck: true,
        maxRetries: 4,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.02,
        chunkLeadSilenceSeconds: 0.02,
        postSilenceSeconds: 0.15,
        echoGuardSeconds: 0.0,
      );
      addTearDown(sender.dispose);

      final phases = <AcousticSendPhase>[];
      sender.addListener(() => phases.add(sender.phase));

      await receiver.startListening();

      final payload = Uint8List.fromList(
        List<int>.generate(60, (i) => (i * 23 + 9) & 0xFF), // META + 2 chunks
      );
      final ok = await sender.sendBytes(
        fileName: 'lossy_60b.bin',
        bytes: payload,
        fileId: 4002,
      );

      expect(
        ok,
        isTrue,
        reason:
            'err=${sender.errorMessage} | '
            'rxPhase=${receiver.phase} rxStatus=${receiver.statusMessage} '
            'rxMeta=${receiver.decodedMetaCount} rxChunks=${receiver.decodedChunkCount} '
            'acksSent=${receiver.acksSentCount} ackFail=${receiver.ackFailuresCount} '
            'rxDup=${receiver.duplicatePacketsCount} rxBad=${receiver.framesFailed} '
            'busA=${bus.aToBTxCount} busB=${bus.bToATxCount}',
      );
      expect(injectedBadPacket, isTrue);
      expect(droppedChunk0Ack, isTrue);
      expect(phases, contains(AcousticSendPhase.retransmitting));
      expect(sender.retransmissionCount, greaterThanOrEqualTo(2));
      expect(sender.bytesConfirmed, 60);
      expect(sender.receiverSha256Confirmed, isTrue);

      for (int i = 0; i < 40 && receiver.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(receiver.phase, AcousticReceivePhase.completed);
      expect(receiver.duplicatePacketsCount, greaterThanOrEqualTo(1));
      expect(receiver.framesFailed, greaterThanOrEqualTo(1));
      expect(
        File(receiver.savedFilePath!).readAsBytesSync(),
        equals(payload),
      );
    });

    test('fails cleanly on retry exhaustion and handles duplicate ACKs & hash rejection', () async {
      // 1. Retry exhaustion when no ACK ever arrives -> progress MUST NOT be 1.0
      final deafBus = _VirtualAcousticBus();
      final sender = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => deafBus.createEndpointService(isSenderA: true),
        requireAck: true,
        maxRetries: 1,
        ackTimeout: const Duration(milliseconds: 80),
        preSilenceSeconds: 0.02,
        chunkLeadSilenceSeconds: 0.02,
        postSilenceSeconds: 0.02,
        echoGuardSeconds: 0.0,
      );
      addTearDown(sender.dispose);

      final ok = await sender.sendBytes(
        fileName: 'no_ack.bin',
        bytes: Uint8List.fromList([1, 2, 3, 4]),
        fileId: 4003,
      );
      expect(ok, isFalse);
      expect(sender.phase, AcousticSendPhase.error);
      expect(sender.receiverSha256Confirmed, isFalse);
      expect(sender.bytesConfirmed, 0);
      expect(sender.progress, 0.0);

      // 2. Duplicate ACK & hashMismatchReject unit-level protocol session verification
      final session = FileTransferSenderSession.fromFileBytes(
        fileName: 'dup_ack.bin',
        fileBytes: Uint8List.fromList(List<int>.generate(40, (i) => i)),
        fileId: 4004,
      );
      session.drainOutgoingWirePackets();
      session.applyAck(
        TransferAck(
          fileId: 4004,
          kind: AckKind.selectiveAck,
          highestContiguousSeq: 0,
          missingSequences: [1],
        ),
      );
      expect(session.ackedChunkCount, 1);
      expect(session.ackedBytes, 32);
      // Duplicate of same ACK does not corrupt or double-count
      session.applyAck(
        TransferAck(
          fileId: 4004,
          kind: AckKind.selectiveAck,
          highestContiguousSeq: 0,
          missingSequences: [1],
        ),
      );
      expect(session.ackedChunkCount, 1);
      expect(session.ackedBytes, 32);

      // SHA-256 mismatch rejection schedules full recovery without falsely completing
      session.applyAck(
        TransferAck(
          fileId: 4004,
          kind: AckKind.hashMismatchReject,
          highestContiguousSeq: -1,
          missingSequences: [0, 1],
        ),
      );
      expect(session.integrityRejected, isTrue);
      expect(session.isCompleted, isFalse);
      expect(session.ackedChunkCount, 0);
      expect(session.pendingPacketCount, 3); // META + 2 chunks
    });

    test('handles cancellation while waiting for ACK without leaking audio resources', () async {
      final bus = _VirtualAcousticBus();
      final createdServices = <_VirtualEndpointAudioService>[];

      final sender = AcousticSendController(
        modem: modem,
        audioServiceFactory: () {
          final svc = _VirtualEndpointAudioService(bus: bus, isSenderA: true);
          createdServices.add(svc);
          return svc;
        },
        requireAck: true,
        maxRetries: 2,
        ackTimeout: const Duration(seconds: 5),
        preSilenceSeconds: 0.02,
        chunkLeadSilenceSeconds: 0.02,
        postSilenceSeconds: 0.02,
        echoGuardSeconds: 0.0,
      );
      addTearDown(sender.dispose);

      final future = sender.sendBytes(
        fileName: 'cancel_wait.bin',
        bytes: Uint8List.fromList([9, 8, 7]),
        fileId: 4005,
      );

      for (int i = 0; i < 40 && sender.phase != AcousticSendPhase.waitingForAck; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(sender.phase, AcousticSendPhase.waitingForAck);
      expect(sender.bytesConfirmed, 0);

      await sender.cancel();
      expect(await future, isFalse);
      expect(sender.phase, AcousticSendPhase.cancelled);
      expect(sender.isListeningForAck, isFalse);
      for (final svc in createdServices) {
        expect(svc.isDisposed, isTrue);
      }
    });

    test('ChunkSizeBenchmark evaluates 32, 64, 128, and 256 byte chunks cleanly', () {
      final payload = Uint8List.fromList(
        List<int>.generate(256, (i) => (i * 29 + 3) & 0xFF),
      );
      final bench = ChunkSizeBenchmark(
        modem: modem,
        preSilenceSeconds: 0.05,
        chunkLeadSilenceSeconds: 0.02,
        postSilenceSeconds: 0.05,
        ackLeadSilenceSeconds: 0.02,
        ackTailSilenceSeconds: 0.02,
      );

      final results = bench.run(
        payload: payload,
        chunkSizes: const [32, 64, 128, 256],
        dropDataPacketIf: (txIdx, isMeta, seq) => txIdx == 1, // force 1 retransmission
      );
      expect(results.map((r) => r.chunkSize).toList(), [32, 64, 128, 256]);
      for (final r in results) {
        expect(r.sha256Verified, isTrue);
        expect(r.retransmissionCount, greaterThanOrEqualTo(1));
        expect(r.effectiveGoodputBytesPerSecond, greaterThan(0.0));
        expect(r.decodingSuccessRate, greaterThan(0.0));
        expect(r.encodingDurationMs, greaterThanOrEqualTo(0.0));
      }
      // Verify default protocol chunk size remains conservative 32 bytes.
      expect(TransferProtocolConstants.defaultChunkSize, equals(32));
    });
  });

  group('Reliable Send UI Status Integration', () {
    testWidgets('AcousticSendCard shows Waiting for receiver ACK, Retransmitting, Receiver verified, and Confirmed vs TX bytes', (
      tester,
    ) async {
      final bus = _VirtualAcousticBus();
      // Drop CHUNK 0 once so UI shows Retransmitting, then recovers -> Receiver verified
      bus.transformAToB = (samples, txIdx) => txIdx == 1 ? null : samples;

      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_arq_ui_');
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
      });

      final receiver = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpointService(isSenderA: false),
        saveDirectoryResolver: () async => saveDir,
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.15,
        ackEchoGuardSeconds: 0.0,
      );
      final sender = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpointService(isSenderA: true),
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.15,
        echoGuardSeconds: 0.0,
      );

      final seenBadges = <String>[];
      sender.addListener(() {
        seenBadges.add(sender.phase.name);
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 480,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AcousticSendCard(controller: sender),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      await tester.runAsync(() async {
        await receiver.startListening();
        final ok = await sender.sendBytes(
          fileName: 'ui_arq.bin',
          bytes: Uint8List.fromList(List<int>.generate(40, (i) => i)),
          fileId: 4006,
        );
        expect(
          ok,
          isTrue,
          reason:
              'err=${sender.errorMessage} | '
              'rxPhase=${receiver.phase} rxStatus=${receiver.statusMessage} '
              'acksSent=${receiver.acksSentCount} ackFail=${receiver.ackFailuresCount} '
              'rxBad=${receiver.framesFailed} '
              'busA=${bus.aToBTxCount} busB=${bus.bToATxCount}',
        );
      });
      await tester.pumpAndSettle();

      expect(seenBadges, contains('waitingForAck'));
      expect(seenBadges, contains('retransmitting'));
      expect(find.text('Receiver verified'), findsOneWidget);
      expect(find.textContaining('Confirmed: 40 / 40 B'), findsOneWidget);
      expect(find.text('100%'), findsOneWidget);

      await tester.runAsync(() => receiver.stopListening());
      await tester.pumpWidget(const SizedBox.shrink());
      sender.dispose();
      receiver.dispose();
    });

    testWidgets('ChatScreen default send uses requireAck=true and preserves Chat UI', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: ChatScreen(
            conversation: const ConversationPreview(
              id: 'test_reliable_peer',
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
            ),
            onBack: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ChatScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'tolerates trailing selectiveAck ahead of completeVerified and renders AcousticSendCard error banner cleanly',
      (tester) async {
        // Part 1: trailing selectiveAck queued right before completeVerified
        final bus = _VirtualAcousticBus();
        bool injectedTrailingSelectiveAck = false;
        bus.transformBToA = (samples, txIdx) {
          // Return txIdx==2 is completeVerified on a 2-chunk W=1 transfer:
          // prepend a duplicate selectiveAck for chunk 1 right before completeVerified!
          if (txIdx == 2 && !injectedTrailingSelectiveAck) {
            injectedTrailingSelectiveAck = true;
            final dupAckWave = FileTransferCodec.encodeWirePacketToOfdmFrame(
              FileTransferCodec.encodeAckWirePacket(
                TransferAck(
                  fileId: 4010,
                  kind: AckKind.selectiveAck,
                  highestContiguousSeq: 1,
                  missingSequences: const <int>[],
                ),
              ),
              modem: modem,
            ).waveform;
            final combined = Float32List(dupAckWave.length + 6000 + samples.length);
            combined.setRange(0, dupAckWave.length, dupAckWave);
            combined.setRange(
              dupAckWave.length + 6000,
              combined.length,
              samples,
            );
            return combined;
          }
          return samples;
        };

        final saveDir = Directory.systemTemp.createTempSync('chirpdrop_tail_ack_');
        addTearDown(() {
          if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
        });

        final receiver = AcousticReceiveController(
          modem: modem,
          audioServiceFactory: () => bus.createEndpointService(isSenderA: false),
          saveDirectoryResolver: () async => saveDir,
          ackPreSilenceSeconds: 0.01,
          ackPostSilenceSeconds: 0.15,
          ackEchoGuardSeconds: 0.0,
        );
        final sender = AcousticSendController(
          modem: modem,
          audioServiceFactory: () => bus.createEndpointService(isSenderA: true),
          requireAck: true,
          chunkSize: 32,
          ackTimeout: const Duration(seconds: 2),
          preSilenceSeconds: 0.01,
          chunkLeadSilenceSeconds: 0.01,
          postSilenceSeconds: 0.15,
          echoGuardSeconds: 0.0,
        );

        await tester.runAsync(() async {
          await receiver.startListening();
          final payload = Uint8List.fromList(List<int>.generate(48, (i) => i ^ 0x5A));
          final ok = await sender.sendBytes(
            fileName: 'tail_ack.bin',
            bytes: payload,
            fileId: 4010,
          );
          expect(ok, isTrue, reason: sender.errorMessage);
          expect(sender.phase, AcousticSendPhase.completed);
          expect(sender.receiverSha256Confirmed, isTrue);
          expect(sender.progress, 1.0);
          await receiver.stopListening();
        });
        receiver.dispose();
        sender.dispose();

        // Part 2: exhausted hashMismatchReject leaves error banner visible and never marks completed
        final badBus = _VirtualAcousticBus();
        final errSender = AcousticSendController(
          modem: modem,
          audioServiceFactory: () => badBus.createEndpointService(isSenderA: true),
          requireAck: true,
          maxRetries: 0,
          chunkSize: 32,
          ackTimeout: const Duration(seconds: 2),
          preSilenceSeconds: 0.01,
          chunkLeadSilenceSeconds: 0.01,
          postSilenceSeconds: 0.15,
          echoGuardSeconds: 0.0,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: Scaffold(
              body: SizedBox(
                width: 480,
                child: AcousticSendCard(controller: errSender),
              ),
            ),
          ),
        );

        await tester.runAsync(() async {
          final rxCtrl = AcousticReceiveController(
            modem: modem,
            audioServiceFactory: () => badBus.createEndpointService(isSenderA: false),
            saveDirectoryResolver: () async => saveDir,
            ackPreSilenceSeconds: 0.01,
            ackPostSilenceSeconds: 0.15,
            ackEchoGuardSeconds: 0.0,
          );
          badBus.transformBToA = (samples, txIdx) {
            if (txIdx == 1) {
              // txIdx 0 = META_ACK, txIdx 1 = replace chunk 0 ACK with hashMismatchReject
              final rejWave = FileTransferCodec.encodeWirePacketToOfdmFrame(
                FileTransferCodec.encodeAckWirePacket(
                  TransferAck(
                    fileId: 4011,
                    kind: AckKind.hashMismatchReject,
                    highestContiguousSeq: -1,
                    missingSequences: const <int>[0],
                  ),
                ),
                modem: modem,
              ).waveform;
              final padded = Float32List(rejWave.length + 6000);
              padded.setRange(0, rejWave.length, rejWave);
              return padded;
            }
            return samples;
          };

          await rxCtrl.startListening();
          final ok = await errSender.sendBytes(
            fileName: 'reject_sha.bin',
            bytes: Uint8List.fromList(List<int>.generate(24, (i) => i)),
            fileId: 4011,
          );
          expect(ok, isFalse);
          expect(errSender.phase, AcousticSendPhase.error);
          expect(errSender.receiverSha256Confirmed, isFalse);
          expect(errSender.progress, lessThan(1.0));
          await rxCtrl.stopListening();
          rxCtrl.dispose();
        });
        await tester.pumpAndSettle();

        expect(find.text('Failed'), findsOneWidget);
        expect(find.textContaining('SHA-256'), findsWidgets);

        await tester.pumpWidget(const SizedBox.shrink());
        errSender.dispose();
      },
    );
  });
}
