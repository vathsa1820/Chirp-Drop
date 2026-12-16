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

int _deterministicByteAt(int offset) =>
    (offset * 73 + (offset >> 8) * 19 + 0xA5) & 0xFF;

Future<String> _writeDeterministicLargeFile(File file, int totalBytes) async {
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
        buf[i] = _deterministicByteAt(written + i);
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

  group('IncrementalSha256 and computeFileSha256Streaming', () {
    test(
      'matches computeSha256Hex across 0-byte, block-boundary and irregular chunk slices',
      () {
        final emptyHasher = IncrementalSha256();
        expect(emptyHasher.bytesProcessed, 0);
        expect(emptyHasher.isFinalized, isFalse);
        expect(
          formatDigestHex(emptyHasher.digest()),
          'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
        );
        expect(emptyHasher.isFinalized, isTrue);
        expect(() => emptyHasher.add(const [1]), throwsStateError);

        final lengths = <int>[1, 55, 56, 63, 64, 65, 127, 128, 129, 255, 1025];
        for (final len in lengths) {
          final data = Uint8List.fromList(
            List<int>.generate(len, (i) => (i * 37 + 0x96) & 0xFF),
          );
          final expected = computeSha256Hex(data);

          for (final step in const [1, 7, 64, 137]) {
            final hasher = IncrementalSha256();
            for (int off = 0; off < data.length; off += step) {
              final end = (off + step <= data.length) ? off + step : data.length;
              hasher.add(data, off, end);
            }
            expect(hasher.bytesProcessed, len);
            expect(formatDigestHex(hasher.digest()), expected);
          }
        }
      },
    );

    test(
      'computes multi-megabyte disk file SHA-256 incrementally without full read',
      () async {
        final dir = Directory.systemTemp.createTempSync('chirpdrop_incsha_');
        addTearDown(() {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });

        const largeSize = 4 * 1024 * 1024 + 19;
        final file = File('${dir.path}${Platform.pathSeparator}large_4mib.bin');
        final expectedHex = await _writeDeterministicLargeFile(file, largeSize);

        final smallBufResult = await computeFileSha256Streaming(
          file,
          bufferBytes: 4096,
        );
        final defaultBufResult = await computeFileSha256Streaming(file);

        expect(smallBufResult.fileSize, largeSize);
        expect(defaultBufResult.fileSize, largeSize);
        expect(formatDigestHex(smallBufResult.digest), expectedHex);
        expect(formatDigestHex(defaultBufResult.digest), expectedHex);
      },
    );
  });

  group('Disk-backed FileTransferSenderSession streaming', () {
    test(
      'streams a >4 MiB file chunk-by-chunk with partial final chunk and random retransmission reads',
      () async {
        final dir = Directory.systemTemp.createTempSync('chirpdrop_stream_');
        addTearDown(() {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });

        const largeSize = 4 * 1024 * 1024 + 19;
        const chunkSize = 256;
        final file = File('${dir.path}${Platform.pathSeparator}huge_payload.bin');
        final expectedHex = await _writeDeterministicLargeFile(file, largeSize);

        final sender = await FileTransferSenderSession.fromFile(
          file,
          chunkSize: chunkSize,
        );
        addTearDown(() => sender.close());

        expect(sender.isDiskBacked, isTrue);
        expect(sender.isClosed, isFalse);
        // Disk-backed session must NOT populate an in-memory chunk list.
        expect(sender.chunks, isEmpty);
        expect(sender.metadata.totalSize, largeSize);
        expect(sender.metadata.sha256Hex, expectedHex);
        final expectedChunkCount = (largeSize + chunkSize - 1) ~/ chunkSize;
        expect(sender.metadata.chunkCount, expectedChunkCount);
        expect(sender.metadata.expectedChunkLength(expectedChunkCount - 1), 19);

        // Emit and verify META.
        final metaWire = await sender.nextOutgoingWirePacketAsync();
        expect(metaWire, isNotNull);
        final metaPdu = FileTransferCodec.decodeTransferWirePacket(metaWire!);
        expect(metaPdu, isA<MetaTransferPdu>());
        final meta = (metaPdu as MetaTransferPdu).metadata;
        expect(meta.sha256Hex, expectedHex);
        expect(meta.chunkCount, expectedChunkCount);

        // Read first chunk (seq 0).
        final c0Wire = await sender.nextOutgoingWirePacketAsync();
        expect(c0Wire, isNotNull);
        final c0Pdu =
            FileTransferCodec.decodeTransferWirePacket(c0Wire!)
                as ChunkTransferPdu;
        final c0 = c0Pdu.chunk;
        expect(c0.sequenceNumber, 0);
        expect(c0.data.length, chunkSize);
        for (int i = 0; i < c0.data.length; i++) {
          expect(c0.data[i], _deterministicByteAt(i));
        }

        // Schedule out-of-order retransmission of middle chunk + final partial chunk.
        final midSeq = expectedChunkCount ~/ 2;
        final lastSeq = expectedChunkCount - 1;
        sender.scheduleChunkRetransmissionFirst(lastSeq);
        sender.scheduleChunkRetransmissionFirst(midSeq);

        final midWire = await sender.nextOutgoingWirePacketAsync();
        final midChunk =
            (FileTransferCodec.decodeTransferWirePacket(midWire!)
                    as ChunkTransferPdu)
                .chunk;
        expect(midChunk.sequenceNumber, midSeq);
        expect(midChunk.data.length, chunkSize);
        for (int i = 0; i < midChunk.data.length; i++) {
          expect(
            midChunk.data[i],
            _deterministicByteAt(midSeq * chunkSize + i),
          );
        }

        final lastWire = await sender.nextOutgoingWirePacketAsync();
        final lastChunk =
            (FileTransferCodec.decodeTransferWirePacket(lastWire!)
                    as ChunkTransferPdu)
                .chunk;
        expect(lastChunk.sequenceNumber, lastSeq);
        expect(lastChunk.data.length, 19);
        for (int i = 0; i < lastChunk.data.length; i++) {
          expect(
            lastChunk.data[i],
            _deterministicByteAt(lastSeq * chunkSize + i),
          );
        }

        await sender.close();
        expect(sender.isClosed, isTrue);
        // Confirm no file lock lingers on Windows.
        file.deleteSync();
        expect(file.existsSync(), isFalse);
      },
    );

    test('handles empty 0-byte file streaming cleanly', () async {
      final dir = Directory.systemTemp.createTempSync('chirpdrop_empty_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });

      final srcDir = Directory('${dir.path}${Platform.pathSeparator}src')
        ..createSync(recursive: true);
      final saveDir = Directory('${dir.path}${Platform.pathSeparator}rx');
      final emptyFile = File('${srcDir.path}${Platform.pathSeparator}empty.bin')
        ..writeAsBytesSync(const []);

      final bus = _DuplexBus();
      final rx = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        sendAcks: true,
        finalAckTransmissions: 1,
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.14,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx.dispose);
      await rx.startListening();

      final tx = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        requireAck: true,
        preSilenceSeconds: 0.01,
        postSilenceSeconds: 0.14,
        chunkLeadSilenceSeconds: 0.01,
        echoGuardSeconds: 0.0,
        ackTimeout: const Duration(seconds: 5),
        maxRetries: 3,
      );
      addTearDown(tx.dispose);

      final ok = await tx.sendFile(emptyFile);
      expect(ok, isTrue, reason: tx.errorMessage);
      expect(tx.phase, AcousticSendPhase.completed);
      expect(tx.totalBytes, 0);
      expect(tx.totalChunks, 0);

      final rxDone = await _waitForCondition(
        () => rx.phase == AcousticReceivePhase.completed,
      );
      expect(rxDone, isTrue);
      expect(rx.savedFilePath, isNotNull);
      final saved = File(rx.savedFilePath!);
      expect(saved.lengthSync(), 0);

      // Source handle must be released cleanly.
      emptyFile.deleteSync();
      expect(emptyFile.existsSync(), isFalse);
    });

    test(
      'detects source file modification during chunk reads without silently sending corrupt bytes',
      () async {
        final dir = Directory.systemTemp.createTempSync('chirpdrop_mod_');
        addTearDown(() {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });

        final file = File('${dir.path}${Platform.pathSeparator}mutable.bin')
          ..writeAsBytesSync(
            Uint8List.fromList(
              List<int>.generate(300, (i) => (i * 17) & 0xFF),
            ),
          );

        final sender = await FileTransferSenderSession.fromFile(
          file,
          chunkSize: 128,
        );
        addTearDown(() => sender.close());

        // Emit META cleanly first.
        final metaWire = await sender.nextOutgoingWirePacketAsync();
        expect(metaWire, isNotNull);

        // Append extra bytes mid-transfer.
        file.writeAsBytesSync(
          const [0xDE, 0xAD, 0xBE, 0xEF],
          mode: FileMode.append,
        );

        await expectLater(
          sender.nextOutgoingWirePacketAsync(),
          throwsA(isA<FileTransferProtocolException>()),
        );
        await sender.close();
        expect(sender.isClosed, isTrue);
      },
    );
  });

  group(
    'AcousticSendController streaming end-to-end, ARQ, error cleanup and resume',
    () {
      test(
        'transmits file via sendFile with partial final chunk and forced ARQ chunk re-read from disk',
        () async {
          final dir = Directory.systemTemp.createTempSync('chirpdrop_arq_stream_');
          addTearDown(() {
            if (dir.existsSync()) dir.deleteSync(recursive: true);
          });

          final srcDir = Directory('${dir.path}${Platform.pathSeparator}src')
            ..createSync(recursive: true);
          final saveDir = Directory('${dir.path}${Platform.pathSeparator}rx');

          // 777 bytes at 128-byte chunks => 6 full chunks + 9-byte partial tail.
          final sourceBytes = Uint8List.fromList(
            List<int>.generate(
              777,
              (i) => i == 0
                  ? 0x00
                  : (i == 776 ? 0xFF : ((i * 59 + 0x96) & 0xFF)),
            ),
          );
          final expectedSha = computeSha256Hex(sourceBytes);
          final srcFile = File(
            '${srcDir.path}${Platform.pathSeparator}streamed.bin',
          )..writeAsBytesSync(sourceBytes);

          final bus = _DuplexBus();
          bus.onSenderPlay = (playIdx, _) async {
            // Corrupt chunk frame #1 (playIdx 2) so sender must re-read seq 1 from disk.
            if (playIdx == 2) {
              bus.corruptNextSenderPacket = true;
            }
          };

          final rx = AcousticReceiveController(
            modem: modem,
            audioServiceFactory: () => bus.createEndpoint(isA: false),
            saveDirectoryResolver: () async => saveDir,
            sendAcks: true,
            finalAckTransmissions: 1,
            ackPreSilenceSeconds: 0.01,
            ackPostSilenceSeconds: 0.14,
            ackEchoGuardSeconds: 0.0,
          );
          addTearDown(rx.dispose);
          await rx.startListening();

          final tx = AcousticSendController(
            modem: modem,
            audioServiceFactory: () => bus.createEndpoint(isA: true),
            requireAck: true,
            chunkSize: 128,
            useAdaptiveChunkSize: false,
            preSilenceSeconds: 0.01,
            postSilenceSeconds: 0.14,
            chunkLeadSilenceSeconds: 0.01,
            echoGuardSeconds: 0.0,
            ackTimeout: const Duration(seconds: 5),
            maxRetries: 3,
          );
          addTearDown(tx.dispose);

          final ok = await tx.sendFile(srcFile);
          expect(ok, isTrue, reason: tx.errorMessage);
          expect(tx.phase, AcousticSendPhase.completed);
          expect(tx.receiverSha256Confirmed, isTrue);
          expect(tx.retransmissionCount, greaterThanOrEqualTo(1));
          expect(tx.bytesConfirmed, sourceBytes.length);

          final rxDone = await _waitForCondition(
            () => rx.phase == AcousticReceivePhase.completed,
          );
          expect(rxDone, isTrue);
          expect(rx.verifiedSha256Hex, expectedSha);
          expect(rx.savedFilePath, isNotNull);
          final rxFile = File(rx.savedFilePath!);
          expect(rxFile.readAsBytesSync(), orderedEquals(sourceBytes));

          // Verify handle cleanup lets us delete source file immediately.
          srcFile.deleteSync();
          expect(srcFile.existsSync(), isFalse);
        },
      );

      test(
        'supports one-way mode streaming (requireAck: false) without drainOutgoingWirePackets',
        () async {
          final dir = Directory.systemTemp.createTempSync(
            'chirpdrop_oneway_stream_',
          );
          addTearDown(() {
            if (dir.existsSync()) dir.deleteSync(recursive: true);
          });

          final srcDir = Directory('${dir.path}${Platform.pathSeparator}src')
            ..createSync(recursive: true);
          final saveDir = Directory('${dir.path}${Platform.pathSeparator}rx');

          final bytes = Uint8List.fromList(
            List<int>.generate(300, (i) => (i * 41 + 0xC5) & 0xFF),
          );
          final expectedSha = computeSha256Hex(bytes);
          final srcFile = File(
            '${srcDir.path}${Platform.pathSeparator}oneway.bin',
          )..writeAsBytesSync(bytes);

          final bus = _DuplexBus();
          final rx = AcousticReceiveController(
            modem: modem,
            audioServiceFactory: () => bus.createEndpoint(isA: false),
            saveDirectoryResolver: () async => saveDir,
            sendAcks: false,
            ackEchoGuardSeconds: 0.0,
          );
          addTearDown(rx.dispose);
          await rx.startListening();

          final tx = AcousticSendController(
            modem: modem,
            audioServiceFactory: () => bus.createEndpoint(isA: true),
            requireAck: false,
            chunkSize: 128,
            useAdaptiveChunkSize: false,
            preSilenceSeconds: 0.01,
            interFrameSilenceSeconds: 0.05,
            postSilenceSeconds: 0.14,
            chunkLeadSilenceSeconds: 0.01,
          );
          addTearDown(tx.dispose);

          final ok = await tx.sendFile(srcFile);
          expect(ok, isTrue, reason: tx.errorMessage);
          expect(tx.phase, AcousticSendPhase.completed);
          expect(tx.bytesTransmitted, bytes.length);

          final rxDone = await _waitForCondition(
            () => rx.phase == AcousticReceivePhase.completed,
          );
          expect(rxDone, isTrue);
          expect(rx.verifiedSha256Hex, expectedSha);
          final saved = File(rx.savedFilePath!);
          expect(computeSha256Hex(saved.readAsBytesSync()), expectedSha);
        },
      );

      test(
        'transitions cleanly to error and closes handle when source file changes mid-transfer',
        () async {
          final dir = Directory.systemTemp.createTempSync('chirpdrop_midmod_');
          addTearDown(() {
            if (dir.existsSync()) dir.deleteSync(recursive: true);
          });

          final srcDir = Directory('${dir.path}${Platform.pathSeparator}src')
            ..createSync(recursive: true);
          final saveDir = Directory('${dir.path}${Platform.pathSeparator}rx');
          final srcFile = File(
            '${srcDir.path}${Platform.pathSeparator}tamper.bin',
          )..writeAsBytesSync(
              Uint8List.fromList(List<int>.generate(400, (i) => i & 0xFF)),
            );

          final bus = _DuplexBus();
          bus.onSenderPlay = (playIdx, _) async {
            // After META has been played (playIdx == 0), append to source file.
            if (playIdx == 0) {
              srcFile.writeAsBytesSync(
                const [0x01, 0x02],
                mode: FileMode.append,
              );
            }
          };

          final rx = AcousticReceiveController(
            modem: modem,
            audioServiceFactory: () => bus.createEndpoint(isA: false),
            saveDirectoryResolver: () async => saveDir,
            sendAcks: true,
            finalAckTransmissions: 1,
            ackPreSilenceSeconds: 0.01,
            ackPostSilenceSeconds: 0.14,
            ackEchoGuardSeconds: 0.0,
          );
          addTearDown(rx.dispose);
          await rx.startListening();

          final tx = AcousticSendController(
            modem: modem,
            audioServiceFactory: () => bus.createEndpoint(isA: true),
            requireAck: true,
            chunkSize: 128,
            useAdaptiveChunkSize: false,
            preSilenceSeconds: 0.01,
            postSilenceSeconds: 0.14,
            chunkLeadSilenceSeconds: 0.01,
            echoGuardSeconds: 0.0,
            ackTimeout: const Duration(seconds: 5),
            maxRetries: 2,
          );
          addTearDown(tx.dispose);

          final ok = await tx.sendFile(srcFile);
          expect(ok, isFalse);
          expect(tx.phase, AcousticSendPhase.error);
          expect(tx.errorMessage, contains('modified'));

          // Source handle must be unlocked so delete succeeds immediately.
          srcFile.deleteSync();
          expect(srcFile.existsSync(), isFalse);
        },
      );

      test(
        'releases file handles immediately on cancellation and synchronous dispose()',
        () async {
          final dir = Directory.systemTemp.createTempSync(
            'chirpdrop_cancel_handle_',
          );
          addTearDown(() {
            if (dir.existsSync()) dir.deleteSync(recursive: true);
          });

          final srcDir = Directory('${dir.path}${Platform.pathSeparator}src')
            ..createSync(recursive: true);
          final saveDir = Directory('${dir.path}${Platform.pathSeparator}rx');

          // Case 1: cancel() closes RandomAccessFile handle.
          final cancelFile = File(
            '${srcDir.path}${Platform.pathSeparator}cancel.bin',
          )..writeAsBytesSync(
              Uint8List.fromList(List<int>.generate(512, (i) => i & 0xFF)),
            );

          final cancelBus = _DuplexBus();
          final cancelRx = AcousticReceiveController(
            modem: modem,
            audioServiceFactory: () => cancelBus.createEndpoint(isA: false),
            saveDirectoryResolver: () async => saveDir,
            sendAcks: true,
            ackPreSilenceSeconds: 0.01,
            ackPostSilenceSeconds: 0.14,
            ackEchoGuardSeconds: 0.0,
          );
          addTearDown(cancelRx.dispose);
          await cancelRx.startListening();

          final sawFirstChunk = Completer<void>();
          cancelBus.onSenderPlay = (playIdx, _) async {
            if (playIdx == 1 && !sawFirstChunk.isCompleted) {
              sawFirstChunk.complete();
            }
          };

          final cancelTx = AcousticSendController(
            modem: modem,
            audioServiceFactory: () => cancelBus.createEndpoint(isA: true),
            requireAck: true,
            chunkSize: 128,
            useAdaptiveChunkSize: false,
            preSilenceSeconds: 0.01,
            postSilenceSeconds: 0.14,
            chunkLeadSilenceSeconds: 0.01,
            echoGuardSeconds: 0.0,
            ackTimeout: const Duration(seconds: 5),
          );
          addTearDown(cancelTx.dispose);

          final cancelFuture = cancelTx.sendFile(cancelFile);
          await sawFirstChunk.future;
          await cancelTx.cancel();
          final cancelOk = await cancelFuture;

          expect(cancelOk, isFalse);
          expect(cancelTx.phase, AcousticSendPhase.cancelled);
          expect(cancelTx.isBusy, isFalse);
          cancelFile.deleteSync();
          expect(cancelFile.existsSync(), isFalse);

          // Case 2: synchronous dispose() closes underlying file handle right away.
          final disposeFile = File(
            '${srcDir.path}${Platform.pathSeparator}dispose.bin',
          )..writeAsBytesSync(
              Uint8List.fromList(List<int>.generate(512, (i) => i & 0xFF)),
            );
          final disposeBus = _DuplexBus();
          final sawDisposeStart = Completer<void>();
          disposeBus.onSenderPlay = (playIdx, _) async {
            if (playIdx == 1 && !sawDisposeStart.isCompleted) {
              sawDisposeStart.complete();
            }
          };

          final disposeRx = AcousticReceiveController(
            modem: modem,
            audioServiceFactory: () => disposeBus.createEndpoint(isA: false),
            saveDirectoryResolver: () async => saveDir,
            sendAcks: true,
            ackPreSilenceSeconds: 0.01,
            ackPostSilenceSeconds: 0.14,
            ackEchoGuardSeconds: 0.0,
          );
          addTearDown(disposeRx.dispose);
          await disposeRx.startListening();

          final disposeTx = AcousticSendController(
            modem: modem,
            audioServiceFactory: () => disposeBus.createEndpoint(isA: true),
            requireAck: true,
            chunkSize: 128,
            useAdaptiveChunkSize: false,
            preSilenceSeconds: 0.01,
            postSilenceSeconds: 0.14,
            chunkLeadSilenceSeconds: 0.01,
            echoGuardSeconds: 0.0,
            ackTimeout: const Duration(seconds: 5),
          );

          final disposeFuture = disposeTx.sendFile(disposeFile);
          await sawDisposeStart.future;
          disposeTx.dispose();
          final disposeOk = await disposeFuture;
          expect(disposeOk, isFalse);
          disposeFile.deleteSync();
          expect(disposeFile.existsSync(), isFalse);
        },
      );

      test(
        'preserves persistent SenderResumeStore identity and selective-ACK resume for disk-backed sendFile',
        () async {
          final dir = Directory.systemTemp.createTempSync(
            'chirpdrop_resume_stream_',
          );
          addTearDown(() {
            if (dir.existsSync()) dir.deleteSync(recursive: true);
          });

          final srcDir = Directory('${dir.path}${Platform.pathSeparator}src')
            ..createSync(recursive: true);
          final saveDir = Directory('${dir.path}${Platform.pathSeparator}rx');
          final rxResumeDir = Directory(
            '${dir.path}${Platform.pathSeparator}rx_resume',
          );
          final txResumeDir = Directory(
            '${dir.path}${Platform.pathSeparator}tx_resume',
          );

          // 500 bytes at 128-byte chunks => 4 chunks (seq 0..3).
          final bytes = Uint8List.fromList(
            List<int>.generate(500, (i) => (i * 43 + 0x96) & 0xFF),
          );
          final expectedSha = computeSha256Hex(bytes);
          final srcFile = File(
            '${srcDir.path}${Platform.pathSeparator}resume_doc.pdf',
          )..writeAsBytesSync(bytes);

          final rxResumeStore = TransferResumeStore(directory: rxResumeDir);
          final txResumeStore = SenderResumeStore(directory: txResumeDir);

          // Phase 1: Send META + chunk 0 + chunk 1, then cancel once 2 chunks are stored.
          final bus1 = _DuplexBus();
          final rx1 = AcousticReceiveController(
            modem: modem,
            audioServiceFactory: () => bus1.createEndpoint(isA: false),
            saveDirectoryResolver: () async => saveDir,
            resumeStore: rxResumeStore,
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
            senderResumeStore: txResumeStore,
            requireAck: true,
            chunkSize: 128,
            useAdaptiveChunkSize: false,
            preSilenceSeconds: 0.01,
            postSilenceSeconds: 0.14,
            chunkLeadSilenceSeconds: 0.01,
            echoGuardSeconds: 0.0,
            ackTimeout: const Duration(seconds: 5),
          );

          final txFuture1 = tx1.sendFile(srcFile);
          final twoAcked = await _waitForCondition(
            () => tx1.ackedChunksCount >= 2,
          );
          expect(twoAcked, isTrue);
          await tx1.cancel();
          expect(await txFuture1, isFalse);
          await rx1.stopListening();
          tx1.dispose();
          rx1.dispose();

          // Phase 2: Fresh sender & receiver instances resume without re-sending chunks 0 & 1.
          final bus2 = _DuplexBus();
          final rx2 = AcousticReceiveController(
            modem: modem,
            audioServiceFactory: () => bus2.createEndpoint(isA: false),
            saveDirectoryResolver: () async => saveDir,
            resumeStore: rxResumeStore,
            sendAcks: true,
            finalAckTransmissions: 1,
            ackPreSilenceSeconds: 0.01,
            ackPostSilenceSeconds: 0.14,
            ackEchoGuardSeconds: 0.0,
          );
          addTearDown(rx2.dispose);
          await rx2.startListening();

          final tx2 = AcousticSendController(
            modem: modem,
            audioServiceFactory: () => bus2.createEndpoint(isA: true),
            senderResumeStore: txResumeStore,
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
          // Only remaining chunks (<= 2 chunks = 244 B) should be transmitted on resume.
          expect(tx2.bytesTransmitted, lessThan(bytes.length));
          expect(tx2.bytesConfirmed, bytes.length);
          expect(tx2.phase, AcousticSendPhase.completed);

          final rxDone = await _waitForCondition(
            () => rx2.phase == AcousticReceivePhase.completed,
          );
          expect(rxDone, isTrue);
          expect(rx2.verifiedSha256Hex, expectedSha);
          final saved = File(rx2.savedFilePath!);
          expect(computeSha256Hex(saved.readAsBytesSync()), expectedSha);
        },
      );
    },
  );
}
