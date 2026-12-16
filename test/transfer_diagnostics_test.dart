import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/diagnostics/diagnostics.dart';
import 'package:chirpdrop/services/release/safe_logger.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:flutter_test/flutter_test.dart';

class _InMemoryLoopbackHub {
  final Queue<Float32List> toReceiver = Queue<Float32List>();
  final Queue<Float32List> toSender = Queue<Float32List>();
  void Function(Float32List)? receiverListener;
  void Function(Float32List)? senderListener;
  bool dropNextReceiverFrame = false;

  void sendToReceiver(Float32List chunk) {
    if (dropNextReceiverFrame) {
      dropNextReceiverFrame = false;
      return;
    }
    final listener = receiverListener;
    if (listener != null) {
      Future<void>.microtask(() => listener(chunk));
    } else {
      toReceiver.addLast(chunk);
    }
  }

  void sendToSender(Float32List chunk) {
    final listener = senderListener;
    if (listener != null) {
      Future<void>.microtask(() => listener(chunk));
    } else {
      toSender.addLast(chunk);
    }
  }
}

class _EndpointCaptureSession implements AudioCaptureSession {
  _EndpointCaptureSession(this.hub, {required this.isReceiverEndpoint}) {
    final controller = StreamController<Float32List>(sync: false);
    _controller = controller;
    if (isReceiverEndpoint) {
      hub.receiverListener = (chunk) {
        if (!_closed && !_controller.isClosed) _controller.add(chunk);
      };
      while (hub.toReceiver.isNotEmpty) {
        _controller.add(hub.toReceiver.removeFirst());
      }
    } else {
      hub.senderListener = (chunk) {
        if (!_closed && !_controller.isClosed) _controller.add(chunk);
      };
      while (hub.toSender.isNotEmpty) {
        _controller.add(hub.toSender.removeFirst());
      }
    }
  }

  final _InMemoryLoopbackHub hub;
  final bool isReceiverEndpoint;
  late final StreamController<Float32List> _controller;
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  AudioDeviceInfo? get device => const AudioDeviceInfo(
    id: 'sim',
    name: 'Loopback Endpoint',
    isInput: true,
    isOutput: true,
    maxChannels: 1,
    supportsTargetFormat: true,
    isDefault: true,
  );

  @override
  Stream<Float32List> get stream => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    if (isReceiverEndpoint) {
      hub.receiverListener = null;
    } else {
      hub.senderListener = null;
    }
    await _controller.close();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

class _LoopbackAudioService implements AudioIoService {
  _LoopbackAudioService(this.hub, {required this.isReceiverEndpoint});

  final _InMemoryLoopbackHub hub;
  final bool isReceiverEndpoint;
  bool _disposed = false;
  bool _capturing = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => _capturing;

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<void> dispose() async {
    _disposed = true;
    _capturing = false;
  }

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    final copy = Float32List.fromList(samples);
    final rng = math.Random(copy.length);
    for (int i = 0; i < copy.length; i++) {
      copy[i] += (rng.nextDouble() - 0.5) * 2e-4;
    }
    if (isReceiverEndpoint) {
      hub.sendToSender(copy);
    } else {
      hub.sendToReceiver(copy);
    }
    return AudioPlaybackResult(
      samplesPlayed: samples.length,
      sampleRate: 48000,
      channels: 1,
      duration: Duration(microseconds: (samples.length * 1e6 / 48000).round()),
    );
  }

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) {
    throw UnimplementedError();
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    _capturing = true;
    return _EndpointCaptureSession(hub, isReceiverEndpoint: isReceiverEndpoint);
  }
}

Future<({PeerSecuritySession sender, PeerSecuritySession receiver})>
_createPairedSessions({
  required Directory root,
  ChirpCipherSuite cipher = ChirpCipherSuite.chaCha20Poly1305,
}) async {
  final aliceMgr = OfflinePairingManager(
    storage: MemorySecureKeyStorage(),
    localDeviceName: 'AlicePC',
  );
  final bobMgr = OfflinePairingManager(
    storage: MemorySecureKeyStorage(),
    localDeviceName: 'BobPhone',
  );
  await aliceMgr.initialize();
  await bobMgr.initialize();

  final offer = await aliceMgr.createPairingOffer(cipherSuite: cipher);
  final bobAccepted = await bobMgr.acceptPairingOffer(offer);
  final aliceDone = await aliceMgr.completePairingWithResponse(
    localOffer: offer,
    remoteResponse: bobAccepted.responseBundle,
  );
  await aliceMgr.confirmPeerTrust(aliceDone.peer.pairId);
  await bobMgr.confirmPeerTrust(bobAccepted.peer.pairId);
  return (
    sender: await aliceMgr.openVerifiedSession(aliceDone.peer.pairId),
    receiver: await bobMgr.openVerifiedSession(bobAccepted.peer.pairId),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Task 2: Structured Transfer Diagnostics & JSON/CSV Export', () {
    test('collects all metrics, handles missing signal fields cleanly, and sanitizes secrets', () {
      var now = DateTime.utc(2026, 12, 15, 10, 0, 0);
      final collector = TransferDiagnosticsCollector(clock: () => now);

      collector.beginSession(
        direction: TransferDirection.send,
        transferId: 777,
        expectedTotalBytes: 256,
        selectedModulation: 'qpsk',
        chunkSize: 64,
        ackWindow: 4,
        transferMode: 'selectiveRepeat',
        isEncrypted: true,
      );
      now = now.add(const Duration(seconds: 2));
      collector.recordPacketSent();
      collector.recordPacketSent(isRetransmission: true);
      collector.recordPacketReceived(acceptedPayloadBytes: 128);
      collector.recordPacketLoss();
      collector.recordDecodeFailure(isCrcFailure: true);
      // Verify NaN/Infinity inputs are safely ignored and null fields remain nullable.
      collector.recordSignalMetrics(
        estimatedSnrDb: double.nan,
        evmDb: double.infinity,
        cfoHz: null,
      );
      collector.markFailed(
        reason: 'sessionKey=0123456789abcdef0123456789abcdef timeout CDP2:secretBundle123',
      );

      final snap = collector.currentSession!;
      expect(snap.transferId, 777);
      expect(snap.direction, TransferDirection.send);
      expect(snap.durationMs, 2000);
      expect(snap.totalBytesTransferred, 128);
      expect(snap.effectiveThroughputBytesPerSecond, closeTo(64.0, 0.01));
      expect(snap.packetsSent, 2);
      expect(snap.packetsReceived, 1);
      expect(snap.packetLossCount, 1);
      expect(snap.packetLossRate, closeTo(0.5, 1e-6));
      expect(snap.decodeFailureCount, 1);
      expect(snap.retransmissionCount, 1);
      expect(snap.crcFailureCount, 1);
      expect(snap.selectedModulation, 'qpsk');
      expect(snap.chunkSize, 64);
      expect(snap.ackWindow, 4);
      expect(snap.transferMode, 'selectiveRepeat');
      expect(snap.estimatedSnrDb, isNull);
      expect(snap.evmDb, isNull);
      expect(snap.lastCfoHz, isNull);
      expect(snap.avgCfoHz, isNull);
      expect(snap.isEncrypted, isTrue);
      expect(snap.outcome, TransferOutcome.failed);
      expect(snap.failureReason, isNot(contains('0123456789abcdef')));
      expect(snap.failureReason, isNot(contains('secretBundle123')));

      final jsonMap = jsonDecode(snap.toJson()) as Map<String, dynamic>;
      expect(jsonMap['transfer_id'], 777);
      expect(jsonMap['estimated_snr_db'], isNull);
      expect(jsonMap['evm_db'], isNull);
      expect(jsonMap['last_cfo_hz'], isNull);
      expect(jsonMap['crc_failure_count'], 1);

      final csvLines = snap.toCsv().split('\n');
      expect(csvLines.length, 2);
      expect(
        csvLines[0].split(','),
        equals(TransferDiagnosticsSession.csvColumns),
      );
      expect(csvLines[1], contains('selectiveRepeat'));
      expect(ChirpLogSanitizer.containsPotentialSecret(csvLines[1]), isFalse);
    });

    test('archives interrupted sessions & exports multi-session batch CSV/JSON cleanly', () {
      var now = DateTime.utc(2026, 12, 15, 11, 0, 0);
      final collector = TransferDiagnosticsCollector(clock: () => now);

      collector.beginSession(
        direction: TransferDirection.receive,
        transferId: 10,
        chunkSize: 32,
        selectedModulation: 'bpsk',
        ackWindow: 1,
        transferMode: 'stopAndWait',
      );
      now = now.add(const Duration(milliseconds: 500));
      collector.recordSignalMetrics(
        estimatedSnrDb: 18.5,
        evmDb: -16.2,
        cfoHz: 1.25,
      );
      collector.recordSignalMetrics(cfoHz: 1.75);
      collector.markInterrupted(reason: 'App stopped mid-transfer');

      collector.beginSession(
        direction: TransferDirection.send,
        transferId: 11,
        chunkSize: 128,
        selectedModulation: 'qpsk',
        ackWindow: 1,
        transferMode: 'stopAndWait',
        isEncrypted: true,
      );
      now = now.add(const Duration(seconds: 1));
      collector.markCancelled(reason: 'Cancelled, user pressed stop');

      final all = collector.allSessions;
      expect(all.length, 2);
      expect(all[0].avgCfoHz, closeTo(1.5, 1e-6));
      expect(all[0].lastCfoHz, closeTo(1.75, 1e-6));
      expect(all[0].outcome, TransferOutcome.interrupted);
      expect(all[1].outcome, TransferOutcome.cancelled);

      final batchCsv = TransferDiagnosticsExporter.exportSessionsCsv(all);
      final rows = batchCsv.split('\n');
      expect(rows.length, 3);
      expect(rows[2], contains('"Cancelled, user pressed stop"'));

      final batchJson = TransferDiagnosticsExporter.exportSessionsJson(all);
      final decodedList = jsonDecode(batchJson) as List<dynamic>;
      expect(decodedList.length, 2);
    });
  });

  group('Task 2: End-to-End Controller Diagnostics (Encrypted, Unencrypted, Retries & Cancel)', () {
    late Directory tempRoot;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('chirpdrop_diag_e2e_');
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('collects full TX and RX telemetry with SNR/EVM/CFO, retries & JSON/CSV export (unencrypted + encrypted)', () async {
      // 1. Unencrypted transfer with injected packet loss -> triggers retry + loss telemetry
      final hubPlain = _InMemoryLoopbackHub();
      final saveDirPlain = Directory('${tempRoot.path}${Platform.pathSeparator}plain_rx')
        ..createSync();
      final rxPlain = AcousticReceiveController(
        audioServiceFactory: () =>
            _LoopbackAudioService(hubPlain, isReceiverEndpoint: true),
        saveDirectoryResolver: () async => saveDirPlain,
        ackPreSilenceSeconds: 0.02,
        ackPostSilenceSeconds: 0.02,
        ackEchoGuardSeconds: 0.0,
      );
      final txPlain = AcousticSendController(
        audioServiceFactory: () =>
            _LoopbackAudioService(hubPlain, isReceiverEndpoint: false),
        chunkSize: 32,
        ackTimeout: const Duration(milliseconds: 500),
        maxRetries: 3,
        preSilenceSeconds: 0.02,
        chunkLeadSilenceSeconds: 0.02,
        interFrameSilenceSeconds: 0.02,
        postSilenceSeconds: 0.02,
        echoGuardSeconds: 0.0,
      );

      await rxPlain.startListening();
      hubPlain.dropNextReceiverFrame = true; // Force 1 lost META frame -> retry!
      final secretPlainContent = 'DIAGNOSTIC-SECRET-CHECK-DO-NOT-EXPORT-PAYLOAD-TEXT';
      final plainBytes = Uint8List.fromList(utf8.encode(secretPlainContent));
      final okPlain = await txPlain.sendBytes(
        fileName: 'plain_telemetry.txt',
        bytes: plainBytes,
      );
      expect(okPlain, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 80));
      final txDiagPlain = txPlain.sessionDiagnostics!;
      final rxDiagPlain = rxPlain.sessionDiagnostics!;
      expect(txDiagPlain.outcome, TransferOutcome.completed);
      expect(txDiagPlain.isEncrypted, isFalse);
      expect(txDiagPlain.chunkSize, 32);
      expect(txDiagPlain.selectedModulation, 'qpsk');
      expect(txDiagPlain.ackWindow, 1);
      expect(txDiagPlain.transferMode, 'stopAndWait');
      expect(txDiagPlain.retransmissionCount, greaterThanOrEqualTo(1));
      expect(txDiagPlain.packetLossCount, greaterThanOrEqualTo(1));
      expect(txDiagPlain.totalBytesTransferred, plainBytes.length);
      expect(txDiagPlain.estimatedSnrDb, isNotNull);
      expect(txDiagPlain.evmDb, isNotNull);
      expect(txDiagPlain.lastCfoHz, isNotNull);

      expect(rxDiagPlain.outcome, TransferOutcome.completed);
      expect(rxDiagPlain.totalBytesTransferred, plainBytes.length);
      expect(rxDiagPlain.estimatedSnrDb, isNotNull);
      expect(rxDiagPlain.evmDb, isNotNull);
      expect(rxDiagPlain.lastCfoHz, isNotNull);

      final exportedTxJson = txPlain.exportDiagnosticsJson()!;
      final exportedRxCsv = rxPlain.exportDiagnosticsCsv()!;
      expect(exportedTxJson, isNot(contains(secretPlainContent)));
      expect(exportedRxCsv, isNot(contains(secretPlainContent)));

      await rxPlain.stopListening();
      rxPlain.dispose();
      txPlain.dispose();

      // 2. Encrypted paired transfer (ChaCha20-Poly1305)
      final paired = await _createPairedSessions(root: tempRoot);
      final hubEnc = _InMemoryLoopbackHub();
      final saveDirEnc = Directory('${tempRoot.path}${Platform.pathSeparator}enc_rx')
        ..createSync();
      final rxEnc = AcousticReceiveController(
        audioServiceFactory: () =>
            _LoopbackAudioService(hubEnc, isReceiverEndpoint: true),
        saveDirectoryResolver: () async => saveDirEnc,
        securitySession: paired.receiver,
        requireEncryption: true,
        ackPreSilenceSeconds: 0.02,
        ackPostSilenceSeconds: 0.02,
        ackEchoGuardSeconds: 0.0,
      );
      final txEnc = AcousticSendController(
        audioServiceFactory: () =>
            _LoopbackAudioService(hubEnc, isReceiverEndpoint: false),
        securitySession: paired.sender,
        requireEncryption: true,
        chunkSize: 32,
        ackTimeout: const Duration(milliseconds: 500),
        preSilenceSeconds: 0.02,
        chunkLeadSilenceSeconds: 0.02,
        interFrameSilenceSeconds: 0.02,
        postSilenceSeconds: 0.02,
        echoGuardSeconds: 0.0,
      );

      await rxEnc.startListening();
      final encBytes = Uint8List.fromList(utf8.encode('ENCRYPTED_BODY_NEVER_LOGGED'));
      final okEnc = await txEnc.sendBytes(
        fileName: 'secret.bin',
        bytes: encBytes,
      );
      expect(okEnc, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(txEnc.sessionDiagnostics!.outcome, TransferOutcome.completed);
      expect(txEnc.sessionDiagnostics!.isEncrypted, isTrue);
      expect(rxEnc.sessionDiagnostics!.outcome, TransferOutcome.completed);
      expect(rxEnc.sessionDiagnostics!.isEncrypted, isTrue);
      expect(txEnc.exportDiagnosticsJson(), isNot(contains('ENCRYPTED_BODY_NEVER_LOGGED')));
      expect(rxEnc.exportDiagnosticsCsv(), isNot(contains('ENCRYPTED_BODY_NEVER_LOGGED')));

      rxEnc.dispose();
      txEnc.dispose();
    });

    test('records cancelled send and interrupted receive diagnostics accurately', () async {
      final hub = _InMemoryLoopbackHub();
      final rxDir = Directory('${tempRoot.path}${Platform.pathSeparator}int_rx')
        ..createSync();
      final ckptDir = Directory('${tempRoot.path}${Platform.pathSeparator}int_ckpt')
        ..createSync();
      final rx = AcousticReceiveController(
        audioServiceFactory: () =>
            _LoopbackAudioService(hub, isReceiverEndpoint: true),
        saveDirectoryResolver: () async => rxDir,
        resumeStore: TransferResumeStore(
          directory: ckptDir,
          secureKeyStorage: MemorySecureKeyStorage(),
        ),
        sendAcks: false,
      );
      await rx.startListening();

      // Deliver META + chunk 0 ONLY (out of 2 chunks), then stop listening -> interrupted
      final prep = FileTransferCodec.prepareTransfer(
        fileName: 'interrupted_diag.bin',
        fileBytes: Uint8List.fromList(List<int>.generate(64, (i) => i)),
        chunkSize: 32,
      );
      for (final pdu in [
        FileTransferCodec.encodeMetaWirePacket(prep.metadata),
        FileTransferCodec.encodeChunkWirePacket(prep.chunks[0]),
      ]) {
        final frame = FileTransferCodec.encodeWirePacketToOfdmFrame(pdu);
        final buf = Float32List(2400 + frame.waveform.length + 24000)
          ..setAll(2400, frame.waveform);
        hub.sendToReceiver(buf);
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await rx.stopListening();

      final rxDiag = rx.sessionDiagnostics!;
      expect(rxDiag.outcome, TransferOutcome.interrupted);
      expect(rxDiag.transferId, prep.metadata.fileId);
      expect(rxDiag.failureReason, contains('remaining chunks'));
      rx.dispose();

      // Cancelled send session
      final tx = AcousticSendController(
        audioServiceFactory: () => _LoopbackAudioService(
          _InMemoryLoopbackHub(),
          isReceiverEndpoint: false,
        ),
        chunkSize: 32,
        ackTimeout: const Duration(seconds: 2),
      );
      final sendFuture = tx.sendBytes(
        fileName: 'cancel_me.bin',
        bytes: Uint8List(64),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await tx.cancel();
      expect(await sendFuture, isFalse);
      final txDiag = tx.sessionDiagnostics!;
      expect(txDiag.outcome, TransferOutcome.cancelled);
      expect(txDiag.cancellationReason, isNotNull);
      tx.dispose();
    });
  });
}
