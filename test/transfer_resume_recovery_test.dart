import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/acoustic_receive_card.dart';
import 'package:chirpdrop/widgets/chat/acoustic_send_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _ResumeCaptureSession implements AudioCaptureSession {
  _ResumeCaptureSession(this.device, this.onStopped);

  @override
  final AudioDeviceInfo? device;

  final VoidCallback onStopped;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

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
  }) async {
    for (int off = 0; off < samples.length && !_closed; off += chunkFrames) {
      final end = math.min(off + chunkFrames, samples.length);
      if (!_controller.isClosed) {
        _controller.add(Float32List.fromList(samples.sublist(off, end)));
      }
      await Future<void>.delayed(Duration.zero);
    }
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

class _ResumeDuplexBus {
  final List<_ResumeCaptureSession> _aCaps = <_ResumeCaptureSession>[];
  final List<_ResumeCaptureSession> _bCaps = <_ResumeCaptureSession>[];
  int aTxCount = 0;
  int bTxCount = 0;
  Float32List? Function(Float32List samples, int txIndex)? transformAToB;
  Float32List? Function(Float32List samples, int txIndex)? transformBToA;

  AudioIoService createEndpoint({required bool isA}) =>
      _ResumeEndpointAudio(bus: this, isA: isA);

  Future<void> dispatch({
    required bool fromA,
    required Float32List samples,
  }) async {
    final idx = fromA ? aTxCount++ : bTxCount++;
    final fn = fromA ? transformAToB : transformBToA;
    final out = fn != null ? fn(samples, idx) : samples;
    if (out == null) return;
    final targets = List<_ResumeCaptureSession>.from(fromA ? _bCaps : _aCaps);
    for (final cap in targets) {
      if (!cap.isClosed) {
        unawaited(cap.deliverWaveform(out));
      }
    }
  }
}

class _ResumeEndpointAudio implements AudioIoService {
  _ResumeEndpointAudio({required this.bus, required this.isA});

  final _ResumeDuplexBus bus;
  final bool isA;
  bool _capturing = false;
  bool _playing = false;
  bool _disposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => _capturing;

  @override
  bool get isPlaying => _playing;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => [
    AudioDeviceInfo(
      id: '0',
      name: isA ? 'PC-A Mic' : 'PC-B Mic',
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
      name: isA ? 'PC-A Speaker' : 'PC-B Speaker',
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
    if (_disposed) throw const AudioDisposedException('Disposed');
    _playing = true;
    try {
      await bus.dispatch(fromA: isA, samples: samples);
      return AudioPlaybackResult(
        samplesPlayed: samples.length,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: Duration(
          microseconds: (samples.length * 1e6 / format.sampleRate).round(),
        ),
      );
    } finally {
      _playing = false;
    }
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    if (_disposed) throw const AudioDisposedException('Disposed');
    _capturing = true;
    final dev = (await listInputDevices()).first;
    late final _ResumeCaptureSession cap;
    cap = _ResumeCaptureSession(dev, () {
      _capturing = false;
      (isA ? bus._aCaps : bus._bCaps).remove(cap);
    });
    (isA ? bus._aCaps : bus._bCaps).add(cap);
    return cap;
  }

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) {
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
  }
}

void main() {
  final modem = OfdmIntegratedModem();

  group('Versioned Resume Protocol & Store Unit Verification', () {
    test('encodes/decodes resumeAck bitmap and rejects unsupported resume versions safely', () {
      final ack = TransferAck(
        fileId: 9001,
        kind: AckKind.resumeAck,
        highestContiguousSeq: 1,
        missingSequences: const [2, 4],
        resumeProtocolVersion: TransferProtocolConstants.resumeProtocolVersion,
        totalChunkCount: 5,
        recoveredChunkBitmap: TransferAck.buildChunkBitmap(5, const [0, 1, 3]),
      );
      final wire = FileTransferCodec.encodeAckWirePacket(ack);
      final decoded = FileTransferCodec.decodeTransferWirePacket(wire);
      expect(decoded, isA<AckTransferPdu>());
      final out = (decoded as AckTransferPdu).ack;
      expect(out.kind, AckKind.resumeAck);
      expect(out.resumeProtocolVersion, 1);
      expect(out.totalChunkCount, 5);
      expect(out.hasRecoveredChunk(0), isTrue);
      expect(out.hasRecoveredChunk(1), isTrue);
      expect(out.hasRecoveredChunk(2), isFalse);
      expect(out.hasRecoveredChunk(3), isTrue);
      expect(out.hasRecoveredChunk(4), isFalse);
      expect(out.resolveMissingSequences(), [2, 4]);

      // Tamper version byte inside inner payload and re-wrap with valid CRC ->
      // UnsupportedResumeVersionException thrown cleanly.
      final outer = decodePacket(wire);
      final badPayload = Uint8List.fromList(outer.payload);
      final trailerIdx = 12 + out.missingSequences.length * 4;
      badPayload[trailerIdx] = 99; // unsupported future version
      final badWire = encodePacket(badPayload, packetId: outer.packetId);
      expect(
        () => FileTransferCodec.decodeTransferWirePacket(badWire),
        throwsA(isA<UnsupportedResumeVersionException>()),
      );
    });

    test('TransferResumeStore persists chunks, detects corrupted chunk on disk, and rejects mismatched metadata', () {
      final resumeDir = Directory.systemTemp.createTempSync('chirpdrop_rstore_');
      addTearDown(() {
        if (resumeDir.existsSync()) resumeDir.deleteSync(recursive: true);
      });
      final store = TransferResumeStore(directory: resumeDir);

      final payload = Uint8List.fromList(
        List<int>.generate(120, (i) => (i * 43 + 9) & 0xFF), // 4 chunks @ 32 B
      );
      final prepared = FileTransferCodec.prepareTransfer(
        fileName: 'resume_unit.bin',
        fileBytes: payload,
        chunkSize: 32,
      );

      store.saveMetadata(prepared.metadata);
      store.saveVerifiedChunk(prepared.metadata, prepared.chunks[0]);
      store.saveVerifiedChunk(prepared.metadata, prepared.chunks[1]);
      store.saveVerifiedChunk(prepared.metadata, prepared.chunks[2]);

      // Corrupt chunk 1 on disk intentionally
      final ckptDir = store.checkpointDirectoryFor(prepared.metadata);
      final chunk1File = File(
        '${ckptDir.path}${Platform.pathSeparator}chunk_000001.bin',
      );
      final corruptedBytes = Uint8List.fromList(chunk1File.readAsBytesSync());
      corruptedBytes[0] ^= 0xFF;
      chunk1File.writeAsBytesSync(corruptedBytes, flush: true);

      // Recovery keeps 0 and 2, excludes corrupted chunk 1 cleanly
      final matched = store.loadForIncomingMeta(prepared.metadata);
      expect(matched.status, ResumeLookupStatus.matched);
      expect(matched.verifiedChunks.keys.toList()..sort(), [0, 2]);
      expect(matched.corruptedSequences, [1]);

      // Rejects mismatched SHA-256 or size sharing the same fileId
      final wrongHash = Uint8List.fromList(prepared.metadata.sha256Digest);
      wrongHash[0] ^= 0xAA;
      final mismatchMeta = FileTransferMetadata(
        fileId: prepared.metadata.fileId,
        fileName: prepared.metadata.fileName,
        totalSize: prepared.metadata.totalSize,
        chunkSize: prepared.metadata.chunkSize,
        chunkCount: prepared.metadata.chunkCount,
        sha256Digest: wrongHash,
      );
      final rejected = store.loadForIncomingMeta(mismatchMeta);
      expect(rejected.status, ResumeLookupStatus.incompatible);

      final mismatchSize = FileTransferMetadata(
        fileId: prepared.metadata.fileId,
        fileName: prepared.metadata.fileName,
        totalSize: prepared.metadata.totalSize + 1,
        chunkSize: prepared.metadata.chunkSize,
        chunkCount: prepared.metadata.chunkCount,
        sha256Digest: prepared.metadata.sha256Digest,
      );
      expect(
        store.loadForIncomingMeta(mismatchSize).status,
        ResumeLookupStatus.incompatible,
      );

      // Rejects corrupted manifest cleanly
      final manifestFile = File(
        '${ckptDir.path}${Platform.pathSeparator}manifest.json',
      );
      manifestFile.writeAsStringSync('{not valid json', flush: true);
      expect(
        store.loadForIncomingMeta(prepared.metadata).status,
        ResumeLookupStatus.corrupted,
      );
      expect(
        () => store.listRecoverableSummaries(),
        throwsA(isA<FileTransferProtocolException>()),
      );
    });

    test('FileTransferSession handles duplicate chunks and non-resume fallback cleanly during resume', () {
      final payload = Uint8List.fromList(
        List<int>.generate(140, (i) => (i * 29 + 3) & 0xFF), // 5 chunks @ 32 B
      );
      final sender = FileTransferSenderSession.fromFileBytes(
        fileName: 'dup_resume.bin',
        fileBytes: payload,
        chunkSize: 32,
      );
      final rx = FileTransferReceiverSession();

      // Simulate recovery of chunks 0, 1, 3
      final chunks = FileTransferCodec.splitFileIntoChunks(
        payload,
        fileId: sender.metadata.fileId,
        chunkSize: 32,
      );
      rx.restoreCheckpoint(
        metadata: sender.metadata,
        verifiedChunks: <int, Uint8List>{
          0: chunks[0].data,
          1: chunks[1].data,
          3: chunks[3].data,
        },
      );
      expect(rx.isResumedSession, isTrue);
      expect(rx.remainingChunkCount, 2);

      final ack = rx.buildAck();
      expect(ack.kind, AckKind.resumeAck);
      expect(ack.resolveMissingSequences(), [2, 4]);

      // Re-deliver duplicate already-recovered chunk 1 -> must NOT corrupt
      final dup = rx.ingestWirePacket(
        FileTransferCodec.encodeChunkWirePacket(chunks[1]),
      );
      expect(dup.status, PacketIngestStatus.duplicate);

      // Deliver missing chunks via sender driven by resumeAck
      sender.nextOutgoingWirePacket(); // META
      sender.ingestAckWirePacket(rx.buildAckWirePacket());
      expect(sender.isResuming, isTrue);
      expect(sender.remainingChunkCount, 2);
      final remainingPackets = sender.drainOutgoingWirePackets();
      expect(remainingPackets.length, 2); // Only chunks 2 and 4

      rx.ingestWirePacket(remainingPackets[0]);
      final finalIngest = rx.ingestWirePacket(remainingPackets[1]);
      expect(finalIngest.isCompleteAndVerified, isTrue);
      expect(rx.completedTransfer!.bytes, equals(payload));
      expect(rx.completedTransfer!.verifiedSha256, isTrue);

      // Wrong fileId rejected cleanly
      final wrongId = FileTransferCodec.prepareTransfer(
        fileName: 'other.bin',
        fileBytes: Uint8List.fromList([1, 2, 3]),
        fileId: sender.metadata.fileId + 1,
      );
      expect(
        rx.ingestWirePacket(FileTransferCodec.encodeMetaWirePacket(wrongId.metadata)).status,
        PacketIngestStatus.wrongFileId,
      );
    });
  });

  group('Persistent Acoustic Recovery & Resume End-to-End', () {
    test('recovers partial chunks after interruption/restart and resumes ONLY missing chunks with SHA-256 completion', () async {
      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_res_save_');
      final resumeDir = Directory.systemTemp.createTempSync('chirpdrop_res_ckpt_');
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
        if (resumeDir.existsSync()) resumeDir.deleteSync(recursive: true);
      });

      final payload = Uint8List.fromList(
        List<int>.generate(140, (i) => (i * 31 + 17) & 0xFF), // 5 chunks @ 32 B
      );

      // SESSION 1: Transfer META + chunks 0, 1, then interrupt (crash/cancel)!
      final bus1 = _ResumeDuplexBus();
      final rx1 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus1.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        resumeStore: TransferResumeStore(directory: resumeDir),
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      final tx1 = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus1.createEndpoint(isA: true),
        chunkSize: 32,
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );

      await rx1.startListening();
      final sendFut1 = tx1.sendBytes(
        fileName: 'resume_demo.bin',
        bytes: payload,
      );

      // Wait until receiver persists META + at least 2 chunks, then interrupt!
      for (int i = 0; i < 120 && rx1.receivedChunks < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(rx1.receivedChunks, greaterThanOrEqualTo(2));
      final savedBeforeCrash = rx1.receivedChunks;

      await tx1.cancel();
      await sendFut1;
      await rx1.stopListening();
      expect(rx1.phase, AcousticReceivePhase.interrupted);
      expect(saveDir.listSync(), isEmpty); // Must NOT save incomplete file to Downloads!
      tx1.dispose();
      rx1.dispose();

      // SESSION 2 (App Restart): Brand-new controllers recover partial data & resume!
      final bus2 = _ResumeDuplexBus();
      final rx2 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus2.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        resumeStore: TransferResumeStore(directory: resumeDir),
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx2.dispose);

      await rx2.checkForResumableTransfer();
      expect(rx2.phase, AcousticReceivePhase.interrupted);
      expect(rx2.incomingFileName, 'resume_demo.bin');
      expect(rx2.receivedChunks, savedBeforeCrash);
      expect(rx2.remainingChunksCount, 5 - savedBeforeCrash);

      final tx2 = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus2.createEndpoint(isA: true),
        chunkSize: 32,
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      addTearDown(tx2.dispose);

      final sawTxResuming = <AcousticSendPhase>[];
      tx2.addListener(() => sawTxResuming.add(tx2.phase));

      await rx2.startListening();
      final resumedOk = await tx2.sendBytes(
        fileName: 'resume_demo.bin',
        bytes: payload,
      );
      expect(resumedOk, isTrue, reason: tx2.errorMessage);
      expect(tx2.isResuming, isTrue);
      expect(sawTxResuming, contains(AcousticSendPhase.resuming));
      // Crucial proof: sender sent ONLY remaining chunks, not all 5!
      expect(tx2.sentChunks, 5 - savedBeforeCrash);
      expect(tx2.bytesTransmitted, lessThan(payload.length));
      expect(tx2.bytesConfirmed, payload.length);
      expect(tx2.receiverSha256Confirmed, isTrue);

      for (int i = 0; i < 60 && rx2.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rx2.phase, AcousticReceivePhase.completed);
      expect(rx2.isCompletedFromResume, isTrue);
      expect(rx2.verifiedSha256Hex, computeSha256Hex(payload));
      final savedFile = File(rx2.savedFilePath!);
      expect(savedFile.existsSync(), isTrue);
      expect(savedFile.readAsBytesSync(), equals(payload));
      // Temporary checkpoint deleted automatically after SHA-256 verification & save
      expect(TransferResumeStore(directory: resumeDir).listRecoverableSummaries(), isEmpty);
    });

    test('rejects incompatible resume attempt when sender retries same fileId with different file hash', () async {
      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_incomp_save_');
      final resumeDir = Directory.systemTemp.createTempSync('chirpdrop_incomp_ckpt_');
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
        if (resumeDir.existsSync()) resumeDir.deleteSync(recursive: true);
      });

      final store = TransferResumeStore(directory: resumeDir);
      final originalPayload = Uint8List.fromList(
        List<int>.generate(80, (i) => i & 0xFF),
      );
      final prep = FileTransferCodec.prepareTransfer(
        fileName: 'conflict.bin',
        fileBytes: originalPayload,
        fileId: 8888,
        chunkSize: 32,
      );
      store.saveMetadata(prep.metadata);
      store.saveVerifiedChunk(prep.metadata, prep.chunks[0]);

      final bus = _ResumeDuplexBus();
      final rx = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        resumeStore: store,
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx.dispose);

      final tx = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        chunkSize: 32,
        requireAck: true,
        maxRetries: 0,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      addTearDown(tx.dispose);

      await rx.startListening();
      final differentPayload = Uint8List.fromList(
        List<int>.generate(80, (i) => (i ^ 0x5A) & 0xFF),
      );
      final ok = await tx.sendBytes(
        fileName: 'conflict.bin',
        bytes: differentPayload,
        fileId: 8888, // Same ID, incompatible SHA-256!
      );
      expect(ok, isFalse);
      expect(tx.phase, AcousticSendPhase.error);

      for (int i = 0; i < 40 && rx.phase != AcousticReceivePhase.recoveryFailed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rx.phase, AcousticReceivePhase.recoveryFailed);
      expect(rx.lastErrorMessage, contains('Incompatible resume metadata'));
      expect(saveDir.listSync(), isEmpty);
    });

    test('interrupted META exchange (0 chunks saved) allows clean retry afterward', () async {
      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_meta_int_save_');
      final resumeDir = Directory.systemTemp.createTempSync('chirpdrop_meta_int_ckpt_');
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
        if (resumeDir.existsSync()) resumeDir.deleteSync(recursive: true);
      });

      final bus = _ResumeDuplexBus();
      // Drop first META ACK
      bool droppedFirstAck = false;
      bus.transformBToA = (samples, txIdx) {
        if (!droppedFirstAck && txIdx == 0) {
          droppedFirstAck = true;
          return null;
        }
        return samples;
      };

      final rx = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        resumeStore: TransferResumeStore(directory: resumeDir),
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx.dispose);

      final tx = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        chunkSize: 32,
        requireAck: true,
        maxRetries: 2,
        ackTimeout: const Duration(milliseconds: 1200),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      addTearDown(tx.dispose);

      await rx.startListening();
      final payload = Uint8List.fromList(List<int>.generate(40, (i) => i));
      final ok = await tx.sendBytes(
        fileName: 'meta_retry.bin',
        bytes: payload,
      );
      expect(ok, isTrue, reason: tx.errorMessage);
      expect(droppedFirstAck, isTrue);
      expect(tx.retransmissionCount, greaterThanOrEqualTo(1));
      for (int i = 0; i < 40 && rx.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rx.phase, AcousticReceivePhase.completed);
      expect(File(rx.savedFilePath!).readAsBytesSync(), equals(payload));
    });
  });

  group('Resume UI States & Discard Workflow', () {
    testWidgets('shows Interrupted, Remaining chunks, Discard deletion, Recovery failed, Resuming & Completed states', (
      tester,
    ) async {
      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_ui_res_save_');
      final resumeDir = Directory.systemTemp.createTempSync('chirpdrop_ui_res_ckpt_');
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
        if (resumeDir.existsSync()) resumeDir.deleteSync(recursive: true);
      });

      final store = TransferResumeStore(directory: resumeDir);
      final payload = Uint8List.fromList(List<int>.generate(96, (i) => i)); // 3 chunks
      final prep = FileTransferCodec.prepareTransfer(
        fileName: 'ui_partial.bin',
        fileBytes: payload,
        chunkSize: 32,
      );
      store.saveMetadata(prep.metadata);
      store.saveVerifiedChunk(prep.metadata, prep.chunks[0]);

      final bus = _ResumeDuplexBus();
      final rx = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        resumeStore: store,
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 480,
                child: AcousticReceiveCard(controller: rx),
              ),
            ),
          ),
        ),
      );

      // 1. Recovering -> Interrupted + Remaining chunks
      await tester.runAsync(() => rx.checkForResumableTransfer());
      await tester.pumpAndSettle();
      expect(find.text('Interrupted'), findsOneWidget);
      expect(find.textContaining('Remaining chunks: 2'), findsOneWidget);
      expect(find.text('Discard'), findsOneWidget);

      // 2. Discard deletes temporary data cleanly
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(rx.phase, AcousticReceivePhase.idle);
      expect(store.listRecoverableSummaries(), isEmpty);
      expect(find.text('Discard'), findsNothing);

      // 3. Corrupt checkpoint triggers Recovery failed UI state + Discard cleanup
      store.saveMetadata(prep.metadata);
      final ckptDir = store.checkpointDirectoryFor(prep.metadata);
      File('${ckptDir.path}${Platform.pathSeparator}manifest.json')
          .writeAsStringSync('{corrupt', flush: true);

      await tester.runAsync(() => rx.checkForResumableTransfer());
      await tester.pumpAndSettle();
      expect(rx.phase, AcousticReceivePhase.recoveryFailed);
      expect(find.text('Recovery failed'), findsOneWidget);
      expect(find.text('Discard'), findsOneWidget);

      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(rx.phase, AcousticReceivePhase.idle);

      // 4. Full UI Resuming -> Completed state across card pair
      store.saveMetadata(prep.metadata);
      store.saveVerifiedChunk(prep.metadata, prep.chunks[0]);
      final tx = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        chunkSize: 32,
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      addTearDown(tx.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 480,
                child: Column(
                  children: [
                    AcousticSendCard(controller: tx),
                    AcousticReceiveCard(controller: rx),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      final rxPhases = <AcousticReceivePhase>[];
      rx.addListener(() => rxPhases.add(rx.phase));

      await tester.runAsync(() async {
        await rx.startListening();
        final ok = await tx.sendBytes(
          fileName: 'ui_partial.bin',
          bytes: payload,
        );
        expect(ok, isTrue, reason: tx.errorMessage);
        for (int i = 0; i < 40 && rx.phase != AcousticReceivePhase.completed; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();

      expect(rxPhases, contains(AcousticReceivePhase.recovering));
      expect(rxPhases, contains(AcousticReceivePhase.resuming));
      expect(find.text('Verified'), findsOneWidget);
      expect(find.text('Completed'), findsOneWidget);

      await tester.runAsync(() => rx.stopListening());
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('Stable Identity Across Restarts & Multi-Transfer Resume', () {
    test('sender application restart preserves fileId & adaptive chunkSize for same file and skips verified chunks', () async {
      final srcDir = Directory.systemTemp.createTempSync('chirpdrop_tx_src_');
      final senderStoreDir = Directory.systemTemp.createTempSync('chirpdrop_tx_id_');
      final rxSaveDir = Directory.systemTemp.createTempSync('chirpdrop_rx_sav_');
      final rxCkptDir = Directory.systemTemp.createTempSync('chirpdrop_rx_ck_');
      addTearDown(() {
        for (final d in [srcDir, senderStoreDir, rxSaveDir, rxCkptDir]) {
          if (d.existsSync()) d.deleteSync(recursive: true);
        }
      });

      final fileBytes = Uint8List.fromList(
        List<int>.generate(260, (i) => (i * 59 + 3) & 0xFF), // 5 chunks @ 64 B
      );
      final srcFile = File(
        '${srcDir.path}${Platform.pathSeparator}adaptive_doc.bin',
      )..writeAsBytesSync(fileBytes, flush: true);

      // Sender 1 had adapted to 64 B chunks before interruption
      final bus1 = _ResumeDuplexBus();
      final selector1 = AdaptiveChunkSelector(
        minChunkSize: 32,
        maxChunkSize: 256,
        initialChunkSize: 64,
      );
      final rx1 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus1.createEndpoint(isA: false),
        saveDirectoryResolver: () async => rxSaveDir,
        resumeStore: TransferResumeStore(directory: rxCkptDir),
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      final tx1 = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus1.createEndpoint(isA: true),
        chunkSelector: selector1,
        useAdaptiveChunkSize: true,
        senderResumeStore: SenderResumeStore(directory: senderStoreDir),
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );

      await rx1.startListening();
      final sendFut1 = tx1.sendFile(srcFile);
      for (int i = 0; i < 120 && rx1.receivedChunks < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(rx1.receivedChunks, greaterThanOrEqualTo(2));
      final firstFileId = tx1.activeFileId!;
      final savedChunksCount = rx1.receivedChunks;

      await tx1.cancel();
      await sendFut1;
      await rx1.stopListening();
      tx1.dispose();
      rx1.dispose();

      // Simulate full restart of BOTH sender & receiver applications!
      // Notice restarted tx2 starts with default adaptive initialChunkSize=32,
      // yet SenderResumeStore restores exact fileId + original 64 B chunkSize!
      final bus2 = _ResumeDuplexBus();
      final rx2 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus2.createEndpoint(isA: false),
        saveDirectoryResolver: () async => rxSaveDir,
        resumeStore: TransferResumeStore(directory: rxCkptDir),
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx2.dispose);
      await rx2.checkForResumableTransfer();
      expect(rx2.phase, AcousticReceivePhase.interrupted);

      final tx2 = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus2.createEndpoint(isA: true),
        useAdaptiveChunkSize: true,
        senderResumeStore: SenderResumeStore(directory: senderStoreDir),
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      addTearDown(tx2.dispose);

      await rx2.startListening();
      final ok = await tx2.sendFile(srcFile);
      expect(ok, isTrue, reason: tx2.errorMessage);
      expect(tx2.activeFileId, firstFileId);
      expect(tx2.selectedChunkSize, 64);
      expect(tx2.isResuming, isTrue);
      expect(tx2.sentChunks, 5 - savedChunksCount);
      expect(tx2.bytesConfirmed, fileBytes.length);

      for (int i = 0; i < 50 && rx2.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rx2.phase, AcousticReceivePhase.completed);
      expect(File(rx2.savedFilePath!).readAsBytesSync(), equals(fileBytes));
      // Persisted sender record deleted after SHA-256 verification ACK
      expect(
        SenderResumeStore(directory: senderStoreDir).findMatchingRecord(
          fileName: 'adaptive_doc.bin',
          fileBytes: fileBytes,
        ),
        isNull,
      );
    });

    test('different files with identical filename get distinct identities and never collide on resume', () async {
      final dirA = Directory.systemTemp.createTempSync('chirpdrop_samename_a_');
      final dirB = Directory.systemTemp.createTempSync('chirpdrop_samename_b_');
      final senderStoreDir = Directory.systemTemp.createTempSync('chirpdrop_sn_tx_');
      final rxSaveDir = Directory.systemTemp.createTempSync('chirpdrop_sn_sav_');
      final rxCkptDir = Directory.systemTemp.createTempSync('chirpdrop_sn_ck_');
      addTearDown(() {
        for (final d in [dirA, dirB, senderStoreDir, rxSaveDir, rxCkptDir]) {
          if (d.existsSync()) d.deleteSync(recursive: true);
        }
      });

      final bytesA = Uint8List.fromList(List<int>.generate(90, (i) => i & 0xFF));
      final bytesB = Uint8List.fromList(
        List<int>.generate(90, (i) => (i * 11 + 5) & 0xFF),
      );
      final fileA = File('${dirA.path}${Platform.pathSeparator}report.bin')
        ..writeAsBytesSync(bytesA, flush: true);
      final fileB = File('${dirB.path}${Platform.pathSeparator}report.bin')
        ..writeAsBytesSync(bytesB, flush: true);

      // Interrupt file A ('report.bin') after >= 1 chunk
      final bus1 = _ResumeDuplexBus();
      final rx1 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus1.createEndpoint(isA: false),
        saveDirectoryResolver: () async => rxSaveDir,
        resumeStore: TransferResumeStore(directory: rxCkptDir),
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      final tx1 = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus1.createEndpoint(isA: true),
        senderResumeStore: SenderResumeStore(directory: senderStoreDir),
        chunkSize: 32,
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      await rx1.startListening();
      final futA = tx1.sendFile(fileA);
      for (int i = 0; i < 100 && rx1.receivedChunks < 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      final fileIdA = tx1.activeFileId!;
      await tx1.cancel();
      await futA;
      await rx1.stopListening();
      tx1.dispose();
      rx1.dispose();

      // Send DIFFERENT file B with IDENTICAL filename 'report.bin'
      final bus2 = _ResumeDuplexBus();
      final rx2 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus2.createEndpoint(isA: false),
        saveDirectoryResolver: () async => rxSaveDir,
        resumeStore: TransferResumeStore(directory: rxCkptDir),
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx2.dispose);
      final tx2 = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus2.createEndpoint(isA: true),
        senderResumeStore: SenderResumeStore(directory: senderStoreDir),
        chunkSize: 32,
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      addTearDown(tx2.dispose);

      await rx2.startListening();
      expect(await tx2.sendFile(fileB), isTrue, reason: tx2.errorMessage);
      expect(tx2.activeFileId, isNot(equals(fileIdA)));
      expect(tx2.isResuming, isFalse);
      expect(tx2.sentChunks, 3); // All 3 chunks of file B transmitted

      for (int i = 0; i < 40 && rx2.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rx2.phase, AcousticReceivePhase.completed);
      expect(File(rx2.savedFilePath!).readAsBytesSync(), equals(bytesB));
      // File A checkpoint MUST still exist untouched on disk!
      expect(
        TransferResumeStore(directory: rxCkptDir).listRecoverableSummaries().length,
        1,
      );
    });

    test('receiver discovers multiple interrupted transfers cleanly and resumes each independently without mixing', () async {
      final rxSaveDir = Directory.systemTemp.createTempSync('chirpdrop_multi_sav_');
      final rxCkptDir = Directory.systemTemp.createTempSync('chirpdrop_multi_ck_');
      addTearDown(() {
        if (rxSaveDir.existsSync()) rxSaveDir.deleteSync(recursive: true);
        if (rxCkptDir.existsSync()) rxCkptDir.deleteSync(recursive: true);
      });

      final store = TransferResumeStore(directory: rxCkptDir);
      final payloadA = Uint8List.fromList(List<int>.generate(96, (i) => i + 1)); // 3 chunks
      final payloadB = Uint8List.fromList(List<int>.generate(96, (i) => 200 - i)); // 3 chunks
      final prepA = FileTransferCodec.prepareTransfer(
        fileName: 'alpha.bin',
        fileBytes: payloadA,
        chunkSize: 32,
      );
      final prepB = FileTransferCodec.prepareTransfer(
        fileName: 'beta.bin',
        fileBytes: payloadB,
        chunkSize: 32,
      );

      // Persist both interrupted transfers cleanly on receiver disk
      store.saveMetadata(prepA.metadata);
      store.saveVerifiedChunk(prepA.metadata, prepA.chunks[0]); // missing 1, 2
      await Future<void>.delayed(const Duration(milliseconds: 15));
      store.saveMetadata(prepB.metadata);
      store.saveVerifiedChunk(prepB.metadata, prepB.chunks[0]);
      store.saveVerifiedChunk(prepB.metadata, prepB.chunks[1]); // missing 2

      final bus = _ResumeDuplexBus();
      final rx = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => rxSaveDir,
        resumeStore: store,
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx.dispose);

      // Receiver discovers BOTH interrupted transfers
      await rx.checkForResumableTransfer();
      expect(rx.phase, AcousticReceivePhase.interrupted);
      expect(rx.recoverableTransfers.length, 2);

      // Sender resumes ALPHA first (2 remaining chunks: 1, 2) even though BETA was newest!
      final txA = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        chunkSize: 32,
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      addTearDown(txA.dispose);

      await rx.startListening();
      expect(
        await txA.sendBytes(fileName: 'alpha.bin', bytes: payloadA),
        isTrue,
        reason: txA.errorMessage,
      );
      expect(txA.isResuming, isTrue);
      expect(txA.sentChunks, 2); // Only chunks 1 and 2 of alpha.bin

      for (int i = 0; i < 40 && rx.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rx.phase, AcousticReceivePhase.completed);
      expect(File(rx.savedFilePath!).readAsBytesSync(), equals(payloadA));
      // BETA remains preserved cleanly!
      expect(rx.recoverableTransfers.length, 1);
      expect(rx.recoverableTransfers.single.metadata.fileName, 'beta.bin');

      // Now checkForResumableTransfer surfaces BETA cleanly, then resume BETA (1 remaining chunk: 2)
      await rx.checkForResumableTransfer();
      expect(rx.phase, AcousticReceivePhase.interrupted);
      expect(rx.incomingFileName, 'beta.bin');
      expect(rx.remainingChunksCount, 1);

      final txB = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        chunkSize: 32,
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      addTearDown(txB.dispose);

      await rx.startListening();
      expect(
        await txB.sendBytes(fileName: 'beta.bin', bytes: payloadB),
        isTrue,
        reason: txB.errorMessage,
      );
      expect(txB.isResuming, isTrue);
      expect(txB.sentChunks, 1); // Only chunk 2 of beta.bin

      for (int i = 0; i < 40 && rx.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rx.phase, AcousticReceivePhase.completed);
      expect(File(rx.savedFilePath!).readAsBytesSync(), equals(payloadB));
      expect(store.listRecoverableSummaries(), isEmpty);
    });

    test('rejects incompatible pinned chunkSize safely during resume', () async {
      final rxSaveDir = Directory.systemTemp.createTempSync('chirpdrop_csz_sav_');
      final rxCkptDir = Directory.systemTemp.createTempSync('chirpdrop_csz_ck_');
      addTearDown(() {
        if (rxSaveDir.existsSync()) rxSaveDir.deleteSync(recursive: true);
        if (rxCkptDir.existsSync()) rxCkptDir.deleteSync(recursive: true);
      });

      final payload = Uint8List.fromList(List<int>.generate(120, (i) => i));
      final store = TransferResumeStore(directory: rxCkptDir);
      final prep32 = FileTransferCodec.prepareTransfer(
        fileName: 'geom.bin',
        fileBytes: payload,
        chunkSize: 32,
      );
      store.saveMetadata(prep32.metadata);
      store.saveVerifiedChunk(prep32.metadata, prep32.chunks[0]);

      final bus = _ResumeDuplexBus();
      final rx = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => rxSaveDir,
        resumeStore: store,
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx.dispose);

      final tx64 = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        chunkSize: 64, // Incompatible with persisted 32 B checkpoint!
        requireAck: true,
        maxRetries: 0,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      addTearDown(tx64.dispose);

      await rx.startListening();
      final ok = await tx64.sendBytes(fileName: 'geom.bin', bytes: payload);
      expect(ok, isFalse);
      expect(tx64.phase, AcousticSendPhase.error);
      for (int i = 0; i < 40 && rx.phase != AcousticReceivePhase.recoveryFailed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rx.phase, AcousticReceivePhase.recoveryFailed);
      expect(rx.lastErrorMessage, contains('chunkSize 64 B != saved 32 B'));
    });
  });
}
