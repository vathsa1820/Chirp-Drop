import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/models/chat_models.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/acoustic_receive_card.dart';
import 'package:chirpdrop/widgets/chat/file_attachment_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Uint8List _buildDeterministicPngBytes(int targetBodyBytes) {
  final rawScanline = <int>[0x00, 0x11, 0x88, 0xCC, 0xFF];
  final compressed = zlib.encode(rawScanline);
  Uint8List chunk(String type, List<int> data) {
    final body = Uint8List.fromList([...type.codeUnits, ...data]);
    final crc = computeCrc32(body);
    final bd = ByteData(4 + body.length + 4)..setUint32(0, data.length, Endian.big);
    for (int i = 0; i < body.length; i++) {
      bd.setUint8(4 + i, body[i]);
    }
    bd.setUint32(4 + body.length, crc, Endian.big);
    return bd.buffer.asUint8List();
  }

  final ihdrData = ByteData(13)
    ..setUint32(0, 1, Endian.big)
    ..setUint32(4, 1, Endian.big)
    ..setUint8(8, 8)
    ..setUint8(9, 6);
  final extraComment = List<int>.generate(
    targetBodyBytes,
    (i) => (i * 73 + 0x96) & 0xFF,
  );
  return Uint8List.fromList([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    ...chunk('IHDR', ihdrData.buffer.asUint8List()),
    if (extraComment.isNotEmpty) ...chunk('tEXt', extraComment),
    ...chunk('IDAT', compressed),
    ...chunk('IEND', const <int>[]),
  ]);
}

Uint8List _buildDeterministicJpgBytes(int totalBytes) {
  final out = Uint8List(totalBytes);
  // JPEG SOI + APP0 JFIF + payload + EOI
  out[0] = 0xFF;
  out[1] = 0xD8;
  out[2] = 0xFF;
  out[3] = 0xE0;
  for (int i = 4; i < totalBytes - 2; i++) {
    out[i] = (i * 41 + 0xC5) & 0xFF;
  }
  out[totalBytes - 2] = 0xFF;
  out[totalBytes - 1] = 0xD9;
  return out;
}

Uint8List _buildDeterministicWebpBytes(int totalBytes) {
  final out = Uint8List(totalBytes);
  // RIFF....WEBP VP8 payload
  out.setRange(0, 4, 'RIFF'.codeUnits);
  ByteData.sublistView(out).setUint32(4, totalBytes - 8, Endian.little);
  out.setRange(8, 12, 'WEBP'.codeUnits);
  for (int i = 12; i < totalBytes; i++) {
    out[i] = (i * 29 + 0x5A) & 0xFF;
  }
  return out;
}

class _DuplexAcousticBus {
  final _a2b = _BusEndpoint(isSenderA: true);
  final _b2a = _BusEndpoint(isSenderA: false);
  bool dropNextPayloadPacket = false;

  void link() {
    _a2b._peer = _b2a;
    _b2a._peer = _a2b;
    _a2b.bus = this;
    _b2a.bus = this;
  }

  AudioIoService createEndpoint({required bool isA}) {
    link();
    return _BusAudioService(isA ? _a2b : _b2a);
  }
}

class _BusEndpoint {
  _BusEndpoint({required this.isSenderA});
  final bool isSenderA;
  late _BusEndpoint _peer;
  late _DuplexAcousticBus bus;
  _BusCaptureSession? activeCapture;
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
    name: 'Virtual Acoustic Mic',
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
  bool get isCapturing =>
      _ep.activeCapture != null && !_ep.activeCapture!.isClosed;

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
      name: 'Virtual Acoustic Mic',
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
      name: 'Virtual Acoustic Speaker',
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
    _ep.activeCapture = s;
    return s;
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    final dropThis = _ep.isSenderA && _ep.bus.dropNextPayloadPacket;
    if (dropThis) {
      _ep.bus.dropNextPayloadPacket = false;
    } else {
      final peerCapture = _ep._peer.activeCapture;
      if (peerCapture != null && !peerCapture.isClosed) {
        final withTail = Float32List(samples.length + 5000);
        withTail.setRange(0, samples.length, samples);
        const step = 2048;
        for (int off = 0; off < withTail.length; off += step) {
          final end = (off + step <= withTail.length) ? off + step : withTail.length;
          peerCapture.emit(Float32List.sublistView(withTail, off, end));
        }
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

void main() {
  final modem = OfdmIntegratedModem();

  group('Image byte-for-byte preservation & integrity (PNG/JPG/JPEG/WEBP)', () {
    test('preserves PNG, JPG, JPEG, and WEBP original bytes, metadata, and SHA-256 through bidirectional ARQ + OFDM', () async {
      final cases = <({String name, Uint8List bytes})>[
        (name: 'photo.png', bytes: _buildDeterministicPngBytes(90)),
        (name: 'camera.jpg', bytes: _buildDeterministicJpgBytes(180)),
        (name: 'portrait.JPEG', bytes: _buildDeterministicJpgBytes(145)),
        (name: 'sticker.webp', bytes: _buildDeterministicWebpBytes(160)),
      ];

      for (int idx = 0; idx < cases.length; idx++) {
        final c = cases[idx];
        final expectedSha = computeSha256Hex(c.bytes);
        final saveDir = Directory.systemTemp.createTempSync('chirpdrop_img_e2e_');
        addTearDown(() {
          if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
        });

        final bus = _DuplexAcousticBus();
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
          maxRetries: 3,
          ackTimeout: const Duration(seconds: 3),
          preSilenceSeconds: 0.01,
          chunkLeadSilenceSeconds: 0.01,
          postSilenceSeconds: 0.14,
          echoGuardSeconds: 0.0,
        );
        addTearDown(tx.dispose);

        final srcDir = Directory(
          '${saveDir.path}${Platform.pathSeparator}source',
        )..createSync(recursive: true);
        final sourceFile = File(
          '${srcDir.path}${Platform.pathSeparator}${c.name}',
        )..writeAsBytesSync(c.bytes);

        final ok = await tx.sendFile(sourceFile);
        expect(ok, isTrue, reason: 'Failed for ${c.name}: ${tx.errorMessage}');
        expect(tx.receiverSha256Confirmed, isTrue);
        expect(tx.sha256Hex, equals(expectedSha));
        expect(tx.totalBytes, equals(c.bytes.length));

        for (
          int i = 0;
          i < 50 && rx.phase != AcousticReceivePhase.completed;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(rx.phase, AcousticReceivePhase.completed);
        expect(rx.verifiedSha256Hex, equals(expectedSha));
        expect(rx.savedFilePath, isNotNull);
        expect(rx.completedFiles.length, 1);
        expect(rx.completedFiles.single.fileName, equals(c.name));
        expect(rx.completedFiles.single.totalBytes, equals(c.bytes.length));

        final savedBytes = File(rx.savedFilePath!).readAsBytesSync();
        expect(savedBytes.length, equals(c.bytes.length));
        expect(savedBytes, equals(c.bytes));
        expect(computeSha256Hex(savedBytes), equals(expectedSha));

        await rx.stopListening();
      }
    });

    test('keeps selectiveAck compact for large multi-hundred-chunk images', () {
      // Simulate a 400-chunk image (~100 KB at 256 B chunks)
      final largePayload = Uint8List.fromList(
        List<int>.generate(102400, (i) => (i * 37) & 0xFF),
      );
      final prepared = FileTransferCodec.prepareTransfer(
        fileName: 'large_image.webp',
        fileBytes: largePayload,
        fileId: 9191,
        chunkSize: 256,
      );
      expect(prepared.metadata.chunkCount, 400);

      final rx = FileTransferReceiverSession();
      expect(
        rx.ingestWirePacket(FileTransferCodec.encodeMetaWirePacket(prepared.metadata)).status,
        PacketIngestStatus.accepted,
      );
      expect(
        rx.ingestWirePacket(FileTransferCodec.encodeChunkWirePacket(prepared.chunks[0])).status,
        PacketIngestStatus.accepted,
      );

      final ack = rx.buildAck();
      final ackWire = rx.buildAckWirePacket();
      expect(ack.kind, AckKind.selectiveAck);
      expect(ack.highestContiguousSeq, 0);
      expect(ack.missingSequences, isEmpty);
      expect(
        ackWire.length,
        lessThanOrEqualTo(64),
        reason: 'Selective ACK must remain compact regardless of chunkCount',
      );
    });
  });

  group('Corrupted, incomplete & malformed image handling', () {
    test('rejects corrupted SHA-256 reassembled image and cleans checkpoints without saving bad file', () async {
      final rootDir = Directory.systemTemp.createTempSync('chirpdrop_corrupt_img_');
      addTearDown(() {
        if (rootDir.existsSync()) rootDir.deleteSync(recursive: true);
      });
      final resumeDir = Directory('${rootDir.path}${Platform.pathSeparator}resume');
      final saveDir = Directory('${rootDir.path}${Platform.pathSeparator}save');
      final store = TransferResumeStore(directory: resumeDir);

      final pngBytes = _buildDeterministicPngBytes(40);
      final wrongDigest = Uint8List(32); // Zero digest forces post-reassembly SHA-256 mismatch
      final badMeta = FileTransferMetadata(
        fileId: 4444,
        fileName: 'tampered.png',
        totalSize: pngBytes.length,
        chunkSize: 32,
        chunkCount: (pngBytes.length + 31) ~/ 32,
        sha256Digest: wrongDigest,
      );
      final chunks = FileTransferCodec.splitFileIntoChunks(
        pngBytes,
        fileId: 4444,
        chunkSize: 32,
      );

      final bus = _DuplexAcousticBus();
      final rx = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        resumeStore: store,
        sendAcks: false,
      );
      addTearDown(rx.dispose);

      await rx.startListening();
      final txAudio = bus.createEndpoint(isA: true);
      addTearDown(txAudio.dispose);

      final wires = <Uint8List>[
        FileTransferCodec.encodeMetaWirePacket(badMeta),
        for (final ch in chunks) FileTransferCodec.encodeChunkWirePacket(ch),
      ];
      for (final w in wires) {
        final frame = FileTransferCodec.encodeWirePacketToOfdmFrame(w, modem: modem);
        await txAudio.play(frame.waveform);
      }
      for (int i = 0; i < 40 && rx.phase != AcousticReceivePhase.error; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(rx.phase, AcousticReceivePhase.error);
      expect(rx.lastErrorMessage, contains('SHA-256'));
      expect(rx.savedFilePath, isNull);
      expect(rx.completedFiles, isEmpty);
      expect(saveDir.existsSync(), isFalse);
      expect(store.listRecoverableSummaries(), isEmpty);
    });

    test('handles incomplete interrupted image transfer safely and discards partial staging cleanly', () async {
      final rootDir = Directory.systemTemp.createTempSync('chirpdrop_inc_img_');
      addTearDown(() {
        if (rootDir.existsSync()) rootDir.deleteSync(recursive: true);
      });
      final resumeDir = Directory('${rootDir.path}${Platform.pathSeparator}resume');
      final saveDir = Directory('${rootDir.path}${Platform.pathSeparator}save');
      final store = TransferResumeStore(directory: resumeDir);

      final jpgBytes = _buildDeterministicJpgBytes(96);
      final prepared = FileTransferCodec.prepareTransfer(
        fileName: 'incomplete_photo.jpg',
        fileBytes: jpgBytes,
        fileId: 5555,
        chunkSize: 32,
      );

      final bus = _DuplexAcousticBus();
      final rx = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        resumeStore: store,
        sendAcks: false,
      );
      addTearDown(rx.dispose);

      await rx.startListening();
      final txAudio = bus.createEndpoint(isA: true);
      addTearDown(txAudio.dispose);

      // Send only META + chunk 0 out of 3 chunks -> stop mid-transfer
      for (final w in [
        FileTransferCodec.encodeMetaWirePacket(prepared.metadata),
        FileTransferCodec.encodeChunkWirePacket(prepared.chunks[0]),
      ]) {
        final frame = FileTransferCodec.encodeWirePacketToOfdmFrame(w, modem: modem);
        await txAudio.play(frame.waveform);
      }
      for (int i = 0; i < 40 && rx.receivedChunks < 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await rx.stopListening();

      expect(rx.phase, AcousticReceivePhase.interrupted);
      expect(rx.savedFilePath, isNull);
      expect(rx.completedFiles, isEmpty);
      expect(store.listRecoverableSummaries().length, 1);

      await rx.discardPartialTransfer(discardAll: true);
      expect(rx.phase, AcousticReceivePhase.idle);
      expect(store.listRecoverableSummaries(), isEmpty);
    });

    testWidgets('safely renders empty 0-byte and corrupted image previews without crashing', (
      WidgetTester tester,
    ) async {
      final tmpDir = Directory.systemTemp.createTempSync('chirpdrop_bad_preview_');
      addTearDown(() {
        try {
          if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
        } catch (_) {}
      });

      final emptyPng = File('${tmpDir.path}${Platform.pathSeparator}empty.png')
        ..writeAsBytesSync(const <int>[]);
      final corruptWebp = File(
        '${tmpDir.path}${Platform.pathSeparator}corrupt.webp',
      )..writeAsBytesSync(<int>[0x01, 0x02, 0x03, 0x04, 0xFF, 0x00, 0xAA]);

      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: Scaffold(
            body: Column(
              children: [
                FileAttachmentCard(
                  attachment: ChatAttachment(
                    fileName: 'empty.png',
                    fileSizeLabel: '0 B',
                    fileType: ChatFileType.image,
                    localFilePath: emptyPng.path,
                  ),
                  isSent: true,
                ),
                FileAttachmentCard(
                  attachment: ChatAttachment(
                    fileName: 'corrupt.webp',
                    fileSizeLabel: '7 B',
                    fileType: ChatFileType.image,
                    localFilePath: corruptWebp.path,
                  ),
                  isSent: false,
                ),
              ],
            ),
          ),
        ),
      );
      for (
        int i = 0;
        i < 25 && find.text('Preview unavailable').evaluate().isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('empty.png'), findsOneWidget);
      expect(find.text('corrupt.webp'), findsOneWidget);
      expect(find.text('Preview unavailable'), findsOneWidget);
      // 0-byte file cleanly suppresses Image.file; corrupt WEBP safely falls back.
      expect(find.byType(AcousticReceiveCard), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
    });
  });
}
