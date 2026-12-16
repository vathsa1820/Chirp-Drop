import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:flutter_test/flutter_test.dart';

class _DuplexBus {
  final _a2b = _BusEndpoint(isSenderA: true);
  final _b2a = _BusEndpoint(isSenderA: false);
  bool corruptNextSenderPacket = false;
  int senderPlayCount = 0;
  Future<void> Function(int playIndex, Float32List samples)? onSenderPlay;

  void _ensureLinked() {
    _a2b.peer = _b2a;
    _b2a.peer = _a2b;
    _a2b.bus = this;
    _b2a.bus = this;
  }

  AudioIoService createEndpoint({required bool isA}) {
    _ensureLinked();
    return _BusAudioService(isA ? _a2b : _b2a);
  }
}

class _BusEndpoint {
  _BusEndpoint({required this.isSenderA});
  final bool isSenderA;
  late _BusEndpoint peer;
  late _DuplexBus bus;
  _BusCaptureSession? capture;
}

class _BusCaptureSession implements AudioCaptureSession {
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  AudioDeviceInfo? get device => const AudioDeviceInfo(
    id: '0',
    name: 'Virtual Mic',
    isInput: true,
    isOutput: false,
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

  void emit(Float32List samples) {
    if (!_closed && !_controller.isClosed) {
      _controller.add(samples);
    }
  }

  @override
  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    await _controller.close();
    if (!_done.isCompleted) _done.complete();
  }
}

class _BusAudioService implements AudioIoService {
  _BusAudioService(this._ep);
  final _BusEndpoint _ep;
  bool _disposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => _ep.capture != null && !_ep.capture!.isClosed;

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [
    AudioDeviceInfo(
      id: '0',
      name: 'Virtual Mic',
      isInput: true,
      isOutput: false,
      maxChannels: 1,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [
    AudioDeviceInfo(
      id: '0',
      name: 'Virtual Speaker',
      isInput: false,
      isOutput: true,
      maxChannels: 2,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    final s = _BusCaptureSession();
    _ep.capture = s;
    return s;
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    var txBuf = samples;
    if (_ep.isSenderA) {
      final idx = _ep.bus.senderPlayCount++;
      final hook = _ep.bus.onSenderPlay;
      if (hook != null) {
        await hook(idx, samples);
      }
      if (_ep.bus.corruptNextSenderPacket) {
        _ep.bus.corruptNextSenderPacket = false;
        txBuf = Float32List.fromList(samples);
        for (int i = OfdmPreamble.preambleSamples; i < txBuf.length; i++) {
          txBuf[i] = 0.0;
        }
      }
    }
    final peerCap = _ep.peer.capture;
    if (peerCap != null && !peerCap.isClosed) {
      final padded = Float32List(txBuf.length + 5000);
      padded.setRange(0, txBuf.length, txBuf);
      const step = 2048;
      for (int off = 0; off < padded.length; off += step) {
        final end = (off + step <= padded.length) ? off + step : padded.length;
        peerCap.emit(Float32List.sublistView(padded, off, end));
      }
    }
    return AudioPlaybackResult(
      samplesPlayed: samples.length,
      sampleRate: format.sampleRate,
      channels: format.channels,
      duration: Duration(
        microseconds: (samples.length * 1e6 / format.sampleRate).round(),
      ),
    );
  }

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) {
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async => _disposed = true;
}

int _patternByte(int offset) => (offset * 97 + (offset >> 11) * 31 + 0x5C) & 0xFF;

Future<String> _writePatternFile(File file, int totalBytes) async {
  final hasher = IncrementalSha256();
  final raf = await file.open(mode: FileMode.write);
  try {
    const blockBytes = 65536;
    final buf = Uint8List(blockBytes);
    int written = 0;
    while (written < totalBytes) {
      final count = (totalBytes - written < blockBytes)
          ? (totalBytes - written)
          : blockBytes;
      for (int i = 0; i < count; i++) {
        buf[i] = _patternByte(written + i);
      }
      await raf.writeFrom(buf, 0, count);
      hasher.add(buf, 0, count);
      written += count;
    }
    await raf.flush();
  } finally {
    await raf.close();
  }
  return formatDigestHex(hasher.digest());
}

Future<bool> _waitForCondition(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final sw = Stopwatch()..start();
  while (!predicate()) {
    if (sw.elapsed > timeout) return false;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return true;
}

void main() {
  final modem = OfdmIntegratedModem();

  group('Disk-backed FileTransferReceiverSession streaming', () {
    test(
      'receives >4 MiB file chunk-by-chunk onto RandomAccessFile without retaining full bytes in RAM',
      () async {
        final dir = Directory.systemTemp.createTempSync('chirpdrop_rx_large_');
        addTearDown(() {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });

        const totalSize = 4 * 1024 * 1024 + 27; // partial final chunk = 27 B
        const chunkSize = 256;
        final srcFile = File(
          '${dir.path}${Platform.pathSeparator}large_src.bin',
        );
        final stageDir = Directory('${dir.path}${Platform.pathSeparator}stage')
          ..createSync(recursive: true);

        final expectedSha = await _writePatternFile(srcFile, totalSize);
        final sender = await FileTransferSenderSession.fromFile(
          srcFile,
          chunkSize: chunkSize,
        );
        addTearDown(() => sender.close());

        final rx = FileTransferReceiverSession.diskBacked(
          stagingDirectory: stageDir,
        );
        addTearDown(() => rx.discardStaging());

        expect(rx.isDiskBacked, isTrue);

        while (true) {
          final wire = await sender.nextOutgoingWirePacketAsync();
          if (wire == null) break;
          final res = rx.ingestWirePacket(wire);
          expect(res.hasIntegrityError, isFalse);
        }

        expect(rx.hasAllChunks, isTrue);
        expect(rx.isCompleteAndVerified, isTrue);
        expect(rx.verifiedChunksSnapshot, isEmpty);

        final completed = rx.completedTransfer!;
        expect(completed.isDiskBacked, isTrue);
        expect(completed.bytes, isEmpty); // Never assembled full payload in RAM
        expect(completed.totalBytes, totalSize);
        expect(completed.sha256Hex, expectedSha);
        expect(completed.stagingFilePath, isNotNull);

        final stagedFile = File(completed.stagingFilePath!);
        expect(stagedFile.existsSync(), isTrue);
        expect(stagedFile.lengthSync(), totalSize);

        final diskHash = await computeFileSha256Streaming(stagedFile);
        expect(formatDigestHex(diskHash.digest), expectedSha);

        // Atomically rename staged file to final output and confirm no handle lock.
        final finalFile = File(
          '${dir.path}${Platform.pathSeparator}final_4mib.bin',
        );
        stagedFile.renameSync(finalFile.path);
        expect(stagedFile.existsSync(), isFalse);
        expect(finalFile.existsSync(), isTrue);
        expect(finalFile.lengthSync(), totalSize);

        final finalRaf = finalFile.openSync(mode: FileMode.read);
        try {
          expect(finalRaf.readSync(1)[0], _patternByte(0));
          finalRaf.setPositionSync(totalSize - 1);
          expect(finalRaf.readSync(1)[0], _patternByte(totalSize - 1));
        } finally {
          finalRaf.closeSync();
        }
      },
    );

    test(
      'supports out-of-order writes including pre-META chunks, partial tail first, duplicates and corrupted packets',
      () async {
        final dir = Directory.systemTemp.createTempSync('chirpdrop_rx_ooo_');
        addTearDown(() {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });

        final srcBytes = Uint8List.fromList(
          List<int>.generate(
            600,
            (i) => i == 0 ? 0x00 : (i == 599 ? 0xFF : ((i * 53 + 0x96) & 0xFF)),
          ),
        ); // 5 chunks @ 128 B: 4 full + 88-byte tail
        final expectedSha = computeSha256Hex(srcBytes);
        final prepared = FileTransferCodec.prepareTransfer(
          fileName: 'ooo_test.bin',
          fileBytes: srcBytes,
          chunkSize: 128,
        );

        final promotedChunks = <int>[];
        final stageDir = Directory('${dir.path}${Platform.pathSeparator}stage')
          ..createSync(recursive: true);
        final rx = FileTransferReceiverSession.diskBacked(
          stagingDirectory: stageDir,
          onEarlyChunkPromoted: (meta, chunk) {
            promotedChunks.add(chunk.sequenceNumber);
          },
        );
        addTearDown(() => rx.discardStaging());

        // Chunk 3 arrives BEFORE META (early chunk buffering -> promoted on META).
        final earlyRes = rx.ingestWirePacket(
          FileTransferCodec.encodeChunkWirePacket(prepared.chunks[3]),
        );
        expect(earlyRes.status, PacketIngestStatus.accepted);
        expect(rx.isCompleteAndVerified, isFalse);

        // Duplicate early chunk before META.
        final earlyDup = rx.ingestWirePacket(
          FileTransferCodec.encodeChunkWirePacket(prepared.chunks[3]),
        );
        expect(earlyDup.status, PacketIngestStatus.duplicate);

        // Now deliver META -> early chunk 3 must be promoted to RandomAccessFile.
        final metaRes = rx.ingestWirePacket(
          FileTransferCodec.encodeMetaWirePacket(prepared.metadata),
        );
        expect(metaRes.status, PacketIngestStatus.accepted);
        expect(promotedChunks, [3]);
        expect(rx.receivedChunkCount, 1);

        // Out-of-order final partial chunk #4 arrives before 0, 1, 2.
        final c4Res = rx.ingestWirePacket(
          FileTransferCodec.encodeChunkWirePacket(prepared.chunks[4]),
        );
        expect(c4Res.status, PacketIngestStatus.accepted);
        expect(rx.isCompleteAndVerified, isFalse);

        final selAck = rx.buildAck();
        expect(selAck.kind, AckKind.selectiveAck);
        expect(selAck.highestContiguousSeq, -1);
        expect(selAck.missingSequences, [0, 1, 2]);

        // Duplicate chunk 3 after META must NOT corrupt staging file or recount.
        final dup3 = rx.ingestWirePacket(
          FileTransferCodec.encodeChunkWirePacket(prepared.chunks[3]),
        );
        expect(dup3.status, PacketIngestStatus.duplicate);

        // Corrupted CRC wire packet must be rejected safely.
        final badCrcWire = FileTransferCodec.encodeChunkWirePacket(
          prepared.chunks[1],
        );
        badCrcWire[badCrcWire.length - 1] ^= 0xFF;
        final badRes = rx.ingestWirePacket(badCrcWire);
        expect(badRes.status, PacketIngestStatus.corrupted);

        // Out-of-bounds sequence chunk & mismatched fileId rejected safely.
        final oobRes = rx.ingestValidatedPdu(
          ChunkTransferPdu(
            chunk: FileChunk(
              fileId: prepared.metadata.fileId,
              sequenceNumber: 99,
              data: Uint8List(10),
            ),
            transportPacketId: 99,
            crc32: 0,
          ),
        );
        expect(oobRes.status, PacketIngestStatus.corrupted);

        // Deliver remaining chunks out of order: 2, 0, and finally 1.
        expect(
          rx.ingestWirePacket(
            FileTransferCodec.encodeChunkWirePacket(prepared.chunks[2]),
          ).isCompleteAndVerified,
          isFalse,
        );
        expect(
          rx.ingestWirePacket(
            FileTransferCodec.encodeChunkWirePacket(prepared.chunks[0]),
          ).isCompleteAndVerified,
          isFalse,
        );
        final finalRes = rx.ingestWirePacket(
          FileTransferCodec.encodeChunkWirePacket(prepared.chunks[1]),
        );

        expect(finalRes.status, PacketIngestStatus.accepted);
        expect(finalRes.isCompleteAndVerified, isTrue);
        expect(rx.duplicatePacketsCount, 2);
        expect(rx.corruptedPacketsCount, 2);
        expect(rx.buildAck().kind, AckKind.completeVerified);

        final staged = File(rx.completedTransfer!.stagingFilePath!);
        expect(staged.readAsBytesSync(), orderedEquals(srcBytes));
        expect(rx.completedTransfer!.sha256Hex, expectedSha);
      },
    );

    test(
      'rejects final SHA-256 mismatch from disk and deletes invalid staging file cleanly',
      () {
        final dir = Directory.systemTemp.createTempSync('chirpdrop_rx_sha_');
        addTearDown(() {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });

        final srcBytes = Uint8List.fromList(
          List<int>.generate(260, (i) => (i * 19 + 5) & 0xFF),
        );
        final prepared = FileTransferCodec.prepareTransfer(
          fileName: 'bad_hash.bin',
          fileBytes: srcBytes,
          chunkSize: 128,
        );

        final wrongDigest = Uint8List.fromList(prepared.metadata.sha256Digest);
        wrongDigest[0] ^= 0xFF;
        final tamperedMeta = FileTransferMetadata(
          fileId: prepared.metadata.fileId,
          fileName: prepared.metadata.fileName,
          totalSize: prepared.metadata.totalSize,
          chunkSize: prepared.metadata.chunkSize,
          chunkCount: prepared.metadata.chunkCount,
          sha256Digest: wrongDigest,
        );

        final stageDir = Directory('${dir.path}${Platform.pathSeparator}stage')
          ..createSync(recursive: true);
        final rx = FileTransferReceiverSession.diskBacked(
          stagingDirectory: stageDir,
        );
        addTearDown(() => rx.discardStaging());

        rx.ingestWirePacket(FileTransferCodec.encodeMetaWirePacket(tamperedMeta));
        rx.ingestWirePacket(
          FileTransferCodec.encodeChunkWirePacket(prepared.chunks[0]),
        );
        rx.ingestWirePacket(
          FileTransferCodec.encodeChunkWirePacket(prepared.chunks[1]),
        );
        final finalRes = rx.ingestWirePacket(
          FileTransferCodec.encodeChunkWirePacket(prepared.chunks[2]),
        );

        expect(finalRes.status, PacketIngestStatus.integrityFailed);
        expect(finalRes.isCompleteAndVerified, isFalse);
        expect(finalRes.hasIntegrityError, isTrue);
        expect(rx.isCompleteAndVerified, isFalse);
        expect(rx.hashVerificationFailed, isTrue);
        expect(rx.receivedChunkCount, 0);
        expect(rx.buildAck().kind, AckKind.hashMismatchReject);
        // Corrupted staging file was deleted cleanly.
        expect(File(rx.stagingFilePath!).existsSync(), isFalse);
      },
    );

    test(
      'handles empty 0-byte file in disk-backed session cleanly',
      () async {
        final dir = Directory.systemTemp.createTempSync('chirpdrop_rx_empty_');
        addTearDown(() {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });

        final prepared = FileTransferCodec.prepareTransfer(
          fileName: 'zero.bin',
          fileBytes: Uint8List(0),
          chunkSize: 128,
        );

        final stageDir = Directory('${dir.path}${Platform.pathSeparator}stage')
          ..createSync(recursive: true);
        final rx = FileTransferReceiverSession.diskBacked(
          stagingDirectory: stageDir,
          autoFinalizeOnLastChunk: false,
        );
        addTearDown(() => rx.discardStaging());

        final res = rx.ingestWirePacket(
          FileTransferCodec.encodeMetaWirePacket(prepared.metadata),
        );
        expect(res.status, PacketIngestStatus.accepted);
        expect(rx.hasAllChunks, isTrue);
        // Must NOT be marked complete until async SHA-256 verification succeeds!
        expect(rx.isCompleteAndVerified, isFalse);

        final fin = await rx.finalizeDiskTransferAsync();
        expect(fin.isCompleteAndVerified, isTrue);
        expect(rx.isCompleteAndVerified, isTrue);
        expect(rx.completedTransfer!.totalBytes, 0);
        expect(File(rx.completedTransfer!.stagingFilePath!).lengthSync(), 0);
      },
    );
  });

  group('AcousticReceiveController disk staging, resume and cleanup', () {
    test(
      'persists chunks directly to payload.part + chunks.log, detects corrupted staged slice, resumes, and atomically moves final file',
      () async {
        final dir = Directory.systemTemp.createTempSync('chirpdrop_rx_res_');
        addTearDown(() {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });

        final srcDir = Directory('${dir.path}${Platform.pathSeparator}src')
          ..createSync(recursive: true);
        final saveDir = Directory('${dir.path}${Platform.pathSeparator}save');
        final resumeDir = Directory('${dir.path}${Platform.pathSeparator}resume');
        final txResumeDir = Directory('${dir.path}${Platform.pathSeparator}txres');

        // Pre-populate saveDir with same filename to also verify collision-safe atomic move.
        saveDir.createSync(recursive: true);
        File('${saveDir.path}${Platform.pathSeparator}disk_resume.bin')
            .writeAsStringSync('existing file');

        final srcBytes = Uint8List.fromList(
          List<int>.generate(490, (i) => (i * 61 + 0x96) & 0xFF),
        ); // 4 chunks @ 128 B
        final expectedSha = computeSha256Hex(srcBytes);
        final srcFile = File(
          '${srcDir.path}${Platform.pathSeparator}disk_resume.bin',
        )..writeAsBytesSync(srcBytes);

        final rxStore = TransferResumeStore(directory: resumeDir);
        final txStore = SenderResumeStore(directory: txResumeDir);

        // Phase 1: Receive partial chunks directly to payload.part + chunks.log, then stop.
        final bus1 = _DuplexBus();
        final rx1 = AcousticReceiveController(
          modem: modem,
          audioServiceFactory: () => bus1.createEndpoint(isA: false),
          saveDirectoryResolver: () async => saveDir,
          resumeStore: rxStore,
          sendAcks: true,
          finalAckTransmissions: 1,
          ackPreSilenceSeconds: 0.01,
          ackPostSilenceSeconds: 0.14,
          ackEchoGuardSeconds: 0.0,
        );
        await rx1.startListening();

        final tx1 = AcousticSendController(
          modem: modem,
          audioServiceFactory: () => bus1.createEndpoint(isA: true),
          senderResumeStore: txStore,
          requireAck: true,
          chunkSize: 128,
          useAdaptiveChunkSize: false,
          preSilenceSeconds: 0.01,
          postSilenceSeconds: 0.14,
          chunkLeadSilenceSeconds: 0.01,
          echoGuardSeconds: 0.0,
          ackTimeout: const Duration(seconds: 5),
        );

        final f1 = tx1.sendFile(srcFile);
        final got2 = await _waitForCondition(() => rx1.receivedChunks >= 2);
        expect(got2, isTrue);
        await tx1.cancel();
        await f1;
        await rx1.stopListening();

        expect(rx1.phase, AcousticReceivePhase.interrupted);
        expect(rx1.recoverableTransfers.length, 1);

        // Confirm staging used payload.part + chunks.log (NOT per-chunk bin files).
        final ckptDir = rx1.recoverableTransfers.single.checkpointDir;
        final partFile = File(
          '${ckptDir.path}${Platform.pathSeparator}${TransferResumeStore.stagingPayloadFileName}',
        );
        final logFile = File('${ckptDir.path}${Platform.pathSeparator}chunks.log');
        expect(partFile.existsSync(), isTrue);
        expect(logFile.existsSync(), isTrue);

        // Intentionally corrupt chunk 1 inside payload.part!
        final partBytes = Uint8List.fromList(partFile.readAsBytesSync());
        final chunk1Offset = rxStore.stagingByteOffsetForChunk(
          chunkSize: 128,
          sequenceNumber: 1,
        );
        partBytes[chunk1Offset + 5] ^= 0xFF;
        partFile.writeAsBytesSync(partBytes, flush: true);

        tx1.dispose();
        rx1.dispose();

        // Phase 2: Recover via checkForResumableTransfer (detects 1 valid + 1 corrupt), then resume.
        final bus2 = _DuplexBus();
        final rx2 = AcousticReceiveController(
          modem: modem,
          audioServiceFactory: () => bus2.createEndpoint(isA: false),
          saveDirectoryResolver: () async => saveDir,
          resumeStore: rxStore,
          sendAcks: true,
          finalAckTransmissions: 1,
          ackPreSilenceSeconds: 0.01,
          ackPostSilenceSeconds: 0.14,
          ackEchoGuardSeconds: 0.0,
        );
        addTearDown(rx2.dispose);

        await rx2.checkForResumableTransfer();
        expect(rx2.phase, AcousticReceivePhase.interrupted);
        expect(rx2.receivedChunks, 1); // Chunk 0 verified; chunk 1 excluded!

        await rx2.startListening();
        final tx2 = AcousticSendController(
          modem: modem,
          audioServiceFactory: () => bus2.createEndpoint(isA: true),
          senderResumeStore: txStore,
          requireAck: true,
          chunkSize: 128,
          useAdaptiveChunkSize: true,
          preSilenceSeconds: 0.01,
          postSilenceSeconds: 0.14,
          chunkLeadSilenceSeconds: 0.01,
          echoGuardSeconds: 0.0,
          ackTimeout: const Duration(seconds: 5),
        );
        addTearDown(tx2.dispose);

        final ok = await tx2.sendFile(srcFile);
        expect(ok, isTrue, reason: tx2.errorMessage);
        expect(tx2.isResuming, isTrue);

        final done = await _waitForCondition(
          () => rx2.phase == AcousticReceivePhase.completed,
        );
        expect(done, isTrue);
        expect(rx2.isCompletedFromResume, isTrue);
        expect(rx2.verifiedSha256Hex, expectedSha);
        expect(rx2.savedFilePath, isNotNull);
        final finalOut = File(rx2.savedFilePath!);
        expect(finalOut.readAsBytesSync(), orderedEquals(srcBytes));

        // Checkpoint staging directory must be completely removed on completion.
        expect(ckptDir.existsSync(), isFalse);
      },
    );

    test(
      'cleans up invalid/abandoned staging files and releases file handles on stopListening, discardPartialTransfer, and dispose',
      () async {
        final dir = Directory.systemTemp.createTempSync('chirpdrop_rx_cleanup_');
        addTearDown(() {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });

        final srcDir = Directory('${dir.path}${Platform.pathSeparator}src')
          ..createSync(recursive: true);
        final saveDir = Directory('${dir.path}${Platform.pathSeparator}save');
        final resumeDir = Directory('${dir.path}${Platform.pathSeparator}resume');

        final srcFile = File(
          '${srcDir.path}${Platform.pathSeparator}abort_me.bin',
        )..writeAsBytesSync(
            Uint8List.fromList(List<int>.generate(400, (i) => i & 0xFF)),
          );

        // Case A: Ephemeral (resumeStore == null) -> stopListening mid-transfer cleans up temp stage & unlocks.
        final busA = _DuplexBus();
        final rxA = AcousticReceiveController(
          modem: modem,
          audioServiceFactory: () => busA.createEndpoint(isA: false),
          saveDirectoryResolver: () async => saveDir,
          sendAcks: true,
          ackPreSilenceSeconds: 0.01,
          ackPostSilenceSeconds: 0.14,
          ackEchoGuardSeconds: 0.0,
        );
        addTearDown(rxA.dispose);
        await rxA.startListening();

        final txA = AcousticSendController(
          modem: modem,
          audioServiceFactory: () => busA.createEndpoint(isA: true),
          requireAck: true,
          chunkSize: 128,
          useAdaptiveChunkSize: false,
          preSilenceSeconds: 0.01,
          postSilenceSeconds: 0.14,
          chunkLeadSilenceSeconds: 0.01,
          echoGuardSeconds: 0.0,
          ackTimeout: const Duration(seconds: 5),
        );
        addTearDown(txA.dispose);

        final fA = txA.sendFile(srcFile);
        expect(await _waitForCondition(() => rxA.receivedChunks >= 1), isTrue);
        await txA.cancel();
        await fA;
        await rxA.stopListening();
        // Destination directory stays completely clean when aborted.
        expect(saveDir.existsSync(), isFalse);

        // Case B: Resumable (resumeStore != null) -> stopListening closes handle, discardPartialTransfer deletes staging files cleanly.
        final busB = _DuplexBus();
        final storeB = TransferResumeStore(directory: resumeDir);
        final rxB = AcousticReceiveController(
          modem: modem,
          audioServiceFactory: () => busB.createEndpoint(isA: false),
          saveDirectoryResolver: () async => saveDir,
          resumeStore: storeB,
          sendAcks: true,
          ackPreSilenceSeconds: 0.01,
          ackPostSilenceSeconds: 0.14,
          ackEchoGuardSeconds: 0.0,
        );
        addTearDown(rxB.dispose);
        await rxB.startListening();

        final txB = AcousticSendController(
          modem: modem,
          audioServiceFactory: () => busB.createEndpoint(isA: true),
          requireAck: true,
          chunkSize: 128,
          useAdaptiveChunkSize: false,
          preSilenceSeconds: 0.01,
          postSilenceSeconds: 0.14,
          chunkLeadSilenceSeconds: 0.01,
          echoGuardSeconds: 0.0,
          ackTimeout: const Duration(seconds: 5),
        );
        addTearDown(txB.dispose);

        final fB = txB.sendFile(srcFile);
        expect(await _waitForCondition(() => rxB.receivedChunks >= 1), isTrue);
        await txB.cancel();
        await fB;
        await rxB.stopListening();

        expect(rxB.phase, AcousticReceivePhase.interrupted);
        expect(rxB.canDiscardPartialTransfer, isTrue);
        await rxB.discardPartialTransfer();
        expect(rxB.phase, AcousticReceivePhase.idle);
        expect(storeB.listRecoverableSummaries(), isEmpty);
        // Checkpoint directory was deleted cleanly with zero locked handles.
        expect(resumeDir.listSync(), isEmpty);

        // Case C: Synchronous rxC.dispose() mid-transfer closes RandomAccessFile handle cleanly.
        final busC = _DuplexBus();
        final storeC = TransferResumeStore(directory: resumeDir);
        final rxC = AcousticReceiveController(
          modem: modem,
          audioServiceFactory: () => busC.createEndpoint(isA: false),
          saveDirectoryResolver: () async => saveDir,
          resumeStore: storeC,
          sendAcks: true,
          ackPreSilenceSeconds: 0.01,
          ackPostSilenceSeconds: 0.14,
          ackEchoGuardSeconds: 0.0,
        );
        await rxC.startListening();

        final txC = AcousticSendController(
          modem: modem,
          audioServiceFactory: () => busC.createEndpoint(isA: true),
          requireAck: true,
          chunkSize: 128,
          useAdaptiveChunkSize: false,
          preSilenceSeconds: 0.01,
          postSilenceSeconds: 0.14,
          chunkLeadSilenceSeconds: 0.01,
          echoGuardSeconds: 0.0,
          ackTimeout: const Duration(seconds: 5),
        );
        final fC = txC.sendFile(srcFile);
        expect(await _waitForCondition(() => rxC.receivedChunks >= 1), isTrue);
        rxC.dispose();
        await txC.cancel();
        await fC;
        txC.dispose();
        // Immediately delete checkpoint dir synchronously on Windows -> proves handle was closed!
        resumeDir.deleteSync(recursive: true);
        expect(resumeDir.existsSync(), isFalse);
      },
    );
  });
}
