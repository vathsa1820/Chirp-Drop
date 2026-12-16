import 'dart:async';
import 'dart:io';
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
import 'package:chirpdrop/widgets/acoustic_receive_card.dart';
import 'package:chirpdrop/widgets/chat/chat_message_bubble.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Uint8List _buildDeterministicPdfBytes(int bodyLen) {
  final header = '%PDF-1.7\n%\xE2\xE3\xCF\xD3\n1 0 obj\n<< /Length $bodyLen >>\nstream\n'
      .codeUnits;
  final body = List<int>.generate(bodyLen, (i) => (i * 67 + 0x96) & 0xFF);
  if (body.length >= 2) {
    body[0] = 0x00;
    body[body.length - 1] = 0xFF;
  }
  final trailer = '\nendstream\nendobj\n%%EOF\n'.codeUnits;
  return Uint8List.fromList([...header, ...body, ...trailer]);
}

Uint8List _buildDeterministicZipBytes(int payloadLen) {
  // PK\x03\x04 local header + raw uncompressed binary + PK\x05\x06 EOCD
  final payload = List<int>.generate(payloadLen, (i) => (i * 53 + 0xC5) & 0xFF);
  if (payload.length >= 2) {
    payload[0] = 0x96;
    payload[payload.length - 1] = 0x00;
  }
  final out = <int>[
    0x50, 0x4B, 0x03, 0x04, // Local file header signature
    0x14, 0x00, 0x00, 0x00, 0x00, 0x00, // version, flags, store
    ...payload,
    0x50, 0x4B, 0x05, 0x06, // End of central directory signature
    0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00,
    0x2E, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00,
    0x00, 0x00,
  ];
  return Uint8List.fromList(out);
}

class _DuplexBus {
  final _a2b = _BusEndpoint(isSenderA: true);
  final _b2a = _BusEndpoint(isSenderA: false);
  bool corruptNextSenderPacket = false;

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
    if (_ep.isSenderA && _ep.bus.corruptNextSenderPacket) {
      _ep.bus.corruptNextSenderPacket = false;
      txBuf = Float32List.fromList(samples);
      for (int i = OfdmPreamble.preambleSamples; i < txBuf.length; i++) {
        txBuf[i] = 0.0;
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

void main() {
  final modem = OfdmIntegratedModem();

  group('PDF & ZIP binary preservation, SHA-256 & ARQ reconstruction', () {
    test('preserves PDF and ZIP exact bytes, filenames, sizes and SHA-256 with ARQ recovery from corruption', () async {
      final cases = <({String name, Uint8List bytes})>[
        (name: 'Architecture_Spec.pdf', bytes: _buildDeterministicPdfBytes(190)),
        (name: 'Release_Bundle.zip', bytes: _buildDeterministicZipBytes(210)),
        (name: '2026 Report (v2) — Café 🚀.PDF', bytes: _buildDeterministicPdfBytes(95)),
        (name: 'bundle.v1.tar.ZIP', bytes: _buildDeterministicZipBytes(85)),
      ];

      for (int idx = 0; idx < cases.length; idx++) {
        final c = cases[idx];
        final expectedSha = computeSha256Hex(c.bytes);
        final root = Directory.systemTemp.createTempSync('chirpdrop_pz_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final srcDir = Directory('${root.path}${Platform.pathSeparator}src')
          ..createSync(recursive: true);
        final saveDir = Directory('${root.path}${Platform.pathSeparator}rx');

        final srcFile = File('${srcDir.path}${Platform.pathSeparator}${c.name}')
          ..writeAsBytesSync(c.bytes);

        final bus = _DuplexBus();
        if (idx == 1) {
          // Inject real acoustic frame corruption on ZIP chunk to force ARQ retransmission.
          bus.corruptNextSenderPacket = true;
        }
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

        final ok = await tx.sendFile(srcFile);
        expect(ok, isTrue, reason: '${c.name}: ${tx.errorMessage}');
        expect(tx.receiverSha256Confirmed, isTrue);

        for (
          int i = 0;
          i < 50 && rx.phase != AcousticReceivePhase.completed;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(rx.phase, AcousticReceivePhase.completed);
        expect(rx.savedFilePath, isNotNull);
        expect(rx.verifiedSha256Hex, equals(expectedSha));
        final savedBytes = File(rx.savedFilePath!).readAsBytesSync();
        expect(savedBytes.length, equals(c.bytes.length));
        expect(savedBytes, equals(c.bytes));
        expect(computeSha256Hex(savedBytes), equals(expectedSha));
        expect(rx.completedFiles.single.fileName, equals(c.name));

        await rx.stopListening();
      }
    });

    test('handles 0-byte empty PDF and ZIP files over reliable ARQ and preserves unique filenames', () async {
      const emptySha =
          'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_empty_pz_')
        ..createSync(recursive: true);
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
      });

      // Pre-create empty.pdf to also verify unique output collision avoidance
      File('${saveDir.path}${Platform.pathSeparator}empty.pdf')
          .writeAsBytesSync(const <int>[1, 2, 3]);

      for (final fileName in ['empty.pdf', 'empty.zip']) {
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
          ackTimeout: const Duration(seconds: 3),
          preSilenceSeconds: 0.01,
          chunkLeadSilenceSeconds: 0.01,
          postSilenceSeconds: 0.14,
          echoGuardSeconds: 0.0,
        );
        addTearDown(tx.dispose);

        final ok = await tx.sendBytes(
          fileName: fileName,
          bytes: Uint8List(0),
        );
        expect(ok, isTrue, reason: '$fileName: ${tx.errorMessage}');
        expect(tx.receiverSha256Confirmed, isTrue);

        for (
          int i = 0;
          i < 50 && rx.phase != AcousticReceivePhase.completed;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(rx.phase, AcousticReceivePhase.completed);
        expect(rx.verifiedSha256Hex, emptySha);
        expect(rx.savedFilePath, isNotNull);
        final saved = File(rx.savedFilePath!);
        expect(saved.existsSync(), isTrue);
        expect(saved.readAsBytesSync(), isEmpty);
        if (fileName == 'empty.pdf') {
          expect(saved.path.endsWith('empty (1).pdf'), isTrue);
        }
        await rx.stopListening();
      }
    });

    test('safely sanitizes Windows-reserved, control-character, and trailing-dot PDF/ZIP filenames when saving', () async {
      final unusualNames = <String>[
        'CON.pdf',
        'NUL.zip',
        'bad\tfile\nname.pdf',
        'notes.zip.. ',
      ];
      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_unusual_pz_');
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
      });

      final payload = _buildDeterministicZipBytes(20);
      final sha = computeSha256Hex(payload);

      for (final rawName in unusualNames) {
        final bus = _DuplexBus();
        final rx = AcousticReceiveController(
          modem: modem,
          audioServiceFactory: () => bus.createEndpoint(isA: false),
          saveDirectoryResolver: () async => saveDir,
          sendAcks: false,
        );
        addTearDown(rx.dispose);
        await rx.startListening();

        final tx = AcousticSendController(
          modem: modem,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          requireAck: false,
          preSilenceSeconds: 0.01,
          chunkLeadSilenceSeconds: 0.01,
          postSilenceSeconds: 0.14,
        );
        addTearDown(tx.dispose);

        final ok = await tx.sendBytes(fileName: rawName, bytes: payload);
        expect(ok, isTrue, reason: rawName);

        for (
          int i = 0;
          i < 50 && rx.phase != AcousticReceivePhase.completed;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(rx.phase, AcousticReceivePhase.completed);
        expect(rx.savedFilePath, isNotNull);
        expect(File(rx.savedFilePath!).existsSync(), isTrue);
        expect(File(rx.savedFilePath!).readAsBytesSync(), equals(payload));
        expect(rx.verifiedSha256Hex, equals(sha));
        await rx.stopListening();
      }
    });

    test('rejects corrupted SHA-256 PDF and handles incomplete ZIP transfer safely', () async {
      final root = Directory.systemTemp.createTempSync('chirpdrop_bad_pz_');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      final store = TransferResumeStore(
        directory: Directory('${root.path}${Platform.pathSeparator}resume'),
      );
      final saveDir = Directory('${root.path}${Platform.pathSeparator}save');

      // 1. Corrupted SHA-256 PDF must be rejected without writing output
      final pdfBytes = _buildDeterministicPdfBytes(32);
      final badMeta = FileTransferMetadata(
        fileId: 6161,
        fileName: 'tampered.pdf',
        totalSize: pdfBytes.length,
        chunkSize: 64,
        chunkCount: (pdfBytes.length + 63) ~/ 64,
        sha256Digest: Uint8List(32), // Wrong digest
      );
      final badChunks = FileTransferCodec.splitFileIntoChunks(
        pdfBytes,
        fileId: 6161,
        chunkSize: 64,
      );

      final bus1 = _DuplexBus();
      final rx1 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus1.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        resumeStore: store,
        sendAcks: false,
      );
      addTearDown(rx1.dispose);
      await rx1.startListening();
      final txAudio1 = bus1.createEndpoint(isA: true);
      addTearDown(txAudio1.dispose);

      for (final w in [
        FileTransferCodec.encodeMetaWirePacket(badMeta),
        for (final ch in badChunks) FileTransferCodec.encodeChunkWirePacket(ch),
      ]) {
        await txAudio1.play(
          FileTransferCodec.encodeWirePacketToOfdmFrame(w, modem: modem).waveform,
        );
      }
      for (int i = 0; i < 40 && rx1.phase != AcousticReceivePhase.error; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(rx1.phase, AcousticReceivePhase.error);
      expect(rx1.savedFilePath, isNull);
      expect(saveDir.existsSync(), isFalse);
      await rx1.stopListening();

      // 2. Incomplete ZIP stops cleanly with resumable partial state and discards safely
      final zipBytes = _buildDeterministicZipBytes(120);
      final preparedZip = FileTransferCodec.prepareTransfer(
        fileName: 'partial.zip',
        fileBytes: zipBytes,
        fileId: 6262,
        chunkSize: 32,
      );
      final bus2 = _DuplexBus();
      final rx2 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus2.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        resumeStore: store,
        sendAcks: false,
      );
      addTearDown(rx2.dispose);
      await rx2.startListening();
      final txAudio2 = bus2.createEndpoint(isA: true);
      addTearDown(txAudio2.dispose);

      for (final w in [
        FileTransferCodec.encodeMetaWirePacket(preparedZip.metadata),
        FileTransferCodec.encodeChunkWirePacket(preparedZip.chunks[0]),
      ]) {
        await txAudio2.play(
          FileTransferCodec.encodeWirePacketToOfdmFrame(w, modem: modem).waveform,
        );
      }
      for (int i = 0; i < 40 && rx2.receivedChunks < 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await rx2.stopListening();
      expect(rx2.phase, AcousticReceivePhase.interrupted);
      expect(rx2.savedFilePath, isNull);
      await rx2.discardPartialTransfer(discardAll: true);
      expect(store.listRecoverableSummaries(), isEmpty);
    });
  });

  group('UI exposure for received PDF and ZIP files', () {
    testWidgets('displays received PDF and ZIP in AcousticReceiveCard and ChatScreen timeline', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_ui_pz_');
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
      });

      final bus = _DuplexBus();
      final rx = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        sendAcks: false,
      );
      addTearDown(rx.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: Scaffold(
            body: Row(
              children: [
                SizedBox(
                  width: 420,
                  child: AcousticReceiveCard(controller: rx),
                ),
                Expanded(
                  child: ChatScreen(
                    conversation: const ConversationPreview(
                      id: 'test_pdf_zip_peer',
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
                    isEmbeddedDesktop: true,
                    onBack: () {},
                    receiveController: rx,
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      await tester.tap(find.text('Start Listening'));
      await tester.pumpAndSettle();

      final txAudio = bus.createEndpoint(isA: true);
      addTearDown(txAudio.dispose);

      final zipBytes = _buildDeterministicZipBytes(50);
      final senderZip = FileTransferSenderSession.fromFileBytes(
        fileName: 'deliverable.zip',
        fileBytes: zipBytes,
        fileId: 7373,
        chunkSize: 128,
      );
      for (final w in senderZip.drainOutgoingWirePackets()) {
        await txAudio.play(
          FileTransferCodec.encodeWirePacketToOfdmFrame(w, modem: modem).waveform,
        );
      }
      for (int i = 0; i < 40 && rx.phase != AcousticReceivePhase.completed; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(rx.phase, AcousticReceivePhase.completed);
      expect(
        find.descendant(
          of: find.byType(AcousticReceiveCard),
          matching: find.text('ZIP'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(ChatMessageBubble),
          matching: find.text('deliverable.zip'),
        ),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
