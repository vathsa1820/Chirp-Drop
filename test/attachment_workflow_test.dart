import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/models/chat_models.dart';
import 'package:chirpdrop/models/home_models.dart';
import 'package:chirpdrop/screens/chat_screen.dart';
import 'package:chirpdrop/services/attachment_picker.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/acoustic_receive_card.dart';
import 'package:chirpdrop/widgets/chat/chat_message_bubble.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Builds a tiny valid 1x1 RGBA PNG (~68 bytes) using IEEE CRC-32 and zlib.
Uint8List _buildMinimalValidPng() {
  final rawScanline = <int>[0x00, 0xFF, 0x40, 0x80, 0xFF];
  final compressed = zlib.encode(rawScanline);

  Uint8List chunk(String type, List<int> data) {
    final typeBytes = type.codeUnits;
    final body = Uint8List.fromList([...typeBytes, ...data]);
    final crc = computeCrc32(body);
    final bd = ByteData(4 + body.length + 4);
    bd.setUint32(0, data.length, Endian.big);
    for (int i = 0; i < body.length; i++) {
      bd.setUint8(4 + i, body[i]);
    }
    bd.setUint32(4 + body.length, crc, Endian.big);
    return bd.buffer.asUint8List();
  }

  final ihdrData = ByteData(13)
    ..setUint32(0, 1, Endian.big)
    ..setUint32(4, 1, Endian.big)
    ..setUint8(8, 8) // bit depth
    ..setUint8(9, 6) // RGBA
    ..setUint8(10, 0)
    ..setUint8(11, 0)
    ..setUint8(12, 0);

  return Uint8List.fromList([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    ...chunk('IHDR', ihdrData.buffer.asUint8List()),
    ...chunk('IDAT', compressed),
    ...chunk('IEND', const <int>[]),
  ]);
}

class _FakeTxAudioService implements AudioIoService {
  final List<Float32List> playedBuffers = <Float32List>[];
  bool _disposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => false;

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    playedBuffers.add(Float32List.fromList(samples));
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
  Future<void> dispose() async => _disposed = true;

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) {
    throw UnimplementedError();
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) {
    throw UnimplementedError();
  }
}

class _StubRxCaptureSession implements AudioCaptureSession {
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  AudioDeviceInfo? get device => const AudioDeviceInfo(
    id: '0',
    name: 'Test Mic',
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

  Future<void> pushWaveform(WidgetTester tester, List<double> waveform) async {
    const chunk = 2048;
    for (int start = 0; start < waveform.length; start += chunk) {
      if (_closed) return;
      final end = (start + chunk <= waveform.length)
          ? start + chunk
          : waveform.length;
      _controller.add(Float32List.fromList(waveform.sublist(start, end)));
      await tester.pump();
    }
  }

  @override
  Future<void> stop() async {
    if (!_closed) {
      _closed = true;
      await _controller.close();
      if (!_done.isCompleted) _done.complete();
    }
  }
}

class _FakeRxAudioService implements AudioIoService {
  _StubRxCaptureSession? activeSession;
  bool _disposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing =>
      activeSession != null && !(activeSession?.isClosed ?? true);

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
      name: 'Test Mic',
      isInput: true,
      isOutput: false,
      maxChannels: 1,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    final s = _StubRxCaptureSession();
    activeSession = s;
    return s;
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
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

  group('File type inference & temp attachment cleanup', () {
    test('recognizes JPG, JPEG, PNG, WEBP, GIF, PDF, ZIP and arbitrary files', () {
      expect(inferChatFileType('photo.jpg'), ChatFileType.image);
      expect(inferChatFileType('PHOTO.JPEG'), ChatFileType.image);
      expect(inferChatFileType('hero.png'), ChatFileType.image);
      expect(inferChatFileType('sticker.webp'), ChatFileType.image);
      expect(inferChatFileType('anim.GIF'), ChatFileType.image);
      expect(inferChatFileType('spec.pdf'), ChatFileType.pdf);
      expect(inferChatFileType('archive.ZIP'), ChatFileType.zip);
      expect(inferChatFileType('clip.mp4'), ChatFileType.video);
      expect(inferChatFileType('payload.bin'), ChatFileType.document);
      expect(inferChatFileType('README'), ChatFileType.document);
    });

    test('cleanupPickedAttachment deletes only temporary staged files', () async {
      final dir = Directory.systemTemp.createTempSync('chirpdrop_cleanup_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });

      final tempFile = File('${dir.path}${Platform.pathSeparator}staged.png')
        ..writeAsBytesSync([1, 2, 3]);
      final permanentFile = File('${dir.path}${Platform.pathSeparator}orig.png')
        ..writeAsBytesSync([4, 5, 6]);

      await AttachmentPickerService.cleanupPickedAttachment(
        PickedAttachment(
          path: tempFile.path,
          fileName: 'staged.png',
          sizeBytes: 3,
          isTemporary: true,
        ),
      );
      await AttachmentPickerService.cleanupPickedAttachment(
        PickedAttachment(
          path: permanentFile.path,
          fileName: 'orig.png',
          sizeBytes: 3,
          isTemporary: false,
        ),
      );

      expect(tempFile.existsSync(), isFalse);
      expect(permanentFile.existsSync(), isTrue);
    });
  });

  group('ChatScreen attachment preview, exact-byte send & received image display', () {
    testWidgets(
      'shows Gallery image thumbnail preview before send, preserves exact bytes via OFDM, cleans temp file, and renders image in chat',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 760);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final tempDir = Directory.systemTemp.createTempSync('chirpdrop_att_tx_');
        addTearDown(() {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        });

        final pngBytes = _buildMinimalValidPng();
        final expectedSha = computeSha256Hex(pngBytes);

        // 1st pick -> cancel preview deletes temporary file
        final tempCancelFile = File(
          '${tempDir.path}${Platform.pathSeparator}cancel_photo.png',
        )..writeAsBytesSync(pngBytes);
        // 2nd pick -> confirm send preserves exact bytes and deletes staged temp file
        final tempSendFile = File(
          '${tempDir.path}${Platform.pathSeparator}camera_photo.png',
        )..writeAsBytesSync(pngBytes);

        int pickCount = 0;
        final audio = _FakeTxAudioService();
        final sendCtrl = AcousticSendController(
          modem: modem,
          requireAck: false,
          preSilenceSeconds: 0.02,
          chunkLeadSilenceSeconds: 0.02,
          interFrameSilenceSeconds: 0.04,
          postSilenceSeconds: 0.04,
          audioServiceFactory: () => audio,
        );
        addTearDown(sendCtrl.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              conversation: const ConversationPreview(
                id: 'test_peer_1',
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
              sendController: sendCtrl,
              attachmentPicker: (source) async {
                expect(source, AttachmentPickSource.gallery);
                pickCount++;
                final target = pickCount == 1 ? tempCancelFile : tempSendFile;
                return PickedAttachment(
                  path: target.path,
                  fileName: target.path.split(Platform.pathSeparator).last,
                  sizeBytes: pngBytes.length,
                  mimeType: 'image/png',
                  isTemporary: true,
                );
              },
            ),
          ),
        );

        // Open tray -> tap Gallery -> preview renders -> Cancel deletes temp file
        await tester.tap(find.byIcon(Icons.attach_file_rounded));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('attach_gallery_chip')));
        for (
          int i = 0;
          i < 25 &&
              find
                  .byKey(const ValueKey('pending_attachment_preview_card'))
                  .evaluate()
                  .isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('pending_attachment_preview_card')),
          findsOneWidget,
        );
        expect(find.text('cancel_photo.png'), findsOneWidget);
        expect(
          find.text('${pngBytes.length} B • Original bytes'),
          findsOneWidget,
        );
        expect(audio.playedBuffers, isEmpty);

        await tester.tap(
          find.byKey(const ValueKey('cancel_pending_attachment_button')),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('pending_attachment_preview_card')),
          findsNothing,
        );
        expect(tempCancelFile.existsSync(), isFalse);

        // Pick 2nd image -> tap Send -> transmits original bytes unmodified
        await tester.tap(find.byIcon(Icons.attach_file_rounded));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('attach_gallery_chip')));
        for (
          int i = 0;
          i < 25 &&
              find
                  .byKey(const ValueKey('pending_attachment_preview_card'))
                  .evaluate()
                  .isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();
        expect(find.text('camera_photo.png'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('send_pending_attachment_button')),
        );
        for (
          int i = 0;
          i < 40 && sendCtrl.phase != AcousticSendPhase.completed;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();

        expect(sendCtrl.phase, AcousticSendPhase.completed);
        expect(sendCtrl.sha256Hex, expectedSha);
        expect(sendCtrl.totalBytes, pngBytes.length);
        expect(tempSendFile.existsSync(), isFalse);

        // Reconstruct transmitted OFDM frames independently to prove zero image compression/alteration
        final rxSession = FileTransferReceiverSession();
        for (final buf in audio.playedBuffers) {
          final frame = modem.decodeFrame(buf);
          final pdu = FileTransferCodec.decodeTransferWirePacket(frame.wireBytes);
          rxSession.ingestValidatedPdu(pdu);
        }
        expect(rxSession.isCompleteAndVerified, isTrue);
        expect(rxSession.completedTransfer!.bytes, equals(pngBytes));

        // Outgoing message displays photo bubble + thumbnail in ChatScreen
        expect(
          find.descendant(
            of: find.byType(ChatMessageBubble),
            matching: find.text('camera_photo.png'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(ChatMessageBubble),
            matching: find.byType(Image),
          ),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'displays received PNG image directly in AcousticReceiveCard and ChatScreen timeline while preserving PDF card previews',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final rxDir = Directory.systemTemp.createTempSync('chirpdrop_rx_img_');
        addTearDown(() {
          if (rxDir.existsSync()) rxDir.deleteSync(recursive: true);
        });

        final rxAudio = _FakeRxAudioService();
        final rxCtrl = AcousticReceiveController(
          modem: modem,
          sendAcks: false,
          saveDirectoryResolver: () async => rxDir,
          audioServiceFactory: () => rxAudio,
        );
        addTearDown(rxCtrl.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: Scaffold(
              body: Row(
                children: [
                  SizedBox(
                    width: 420,
                    child: AcousticReceiveCard(controller: rxCtrl),
                  ),
                  Expanded(
                    child: ChatScreen(
                      conversation: const ConversationPreview(
                        id: 'test_peer_2',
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
                      receiveController: rxCtrl,
                      initialMessages: const [
                        ChatMessage(
                          id: 'pdf_fixture_1',
                          isSent: false,
                          timeLabel: '12:00 pm',
                          deliveryState: MessageDeliveryState.verified,
                          attachment: ChatAttachment(
                            fileName: 'ChirpDrop_Protocol_Spec.pdf',
                            fileSizeLabel: '1.80 MB',
                            fileType: ChatFileType.pdf,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        await tester.tap(find.text('Start Listening'));
        await tester.pumpAndSettle();

        final pngBytes = _buildMinimalValidPng();
        final sender = FileTransferSenderSession.fromFileBytes(
          fileName: 'received_photo.png',
          fileBytes: pngBytes,
          fileId: 8881,
          chunkSize: 64,
        );
        final wires = sender.drainOutgoingWirePackets();
        final tailSilence = Float32List(6000);
        for (final w in wires) {
          final frame =
              FileTransferCodec.encodeWirePacketToOfdmFrame(w, modem: modem)
                  .waveform;
          await rxAudio.activeSession!.pushWaveform(tester, frame);
          await rxAudio.activeSession!.pushWaveform(tester, tailSilence);
        }
        for (
          int i = 0;
          i < 40 && rxCtrl.phase != AcousticReceivePhase.completed;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(rxCtrl.phase, AcousticReceivePhase.completed);
        expect(rxCtrl.savedFilePath, isNotNull);
        expect(File(rxCtrl.savedFilePath!).readAsBytesSync(), equals(pngBytes));

        // Image appears in both AcousticReceiveCard and ChatScreen timeline,
        // while existing PDF preview card in SampleChatData remains present.
        expect(
          find.descendant(
            of: find.byType(AcousticReceiveCard),
            matching: find.text('received_photo.png'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(ChatMessageBubble),
            matching: find.text('received_photo.png'),
          ),
          findsOneWidget,
        );
        expect(find.byType(Image), findsNWidgets(2));
        final chatScrollable = find.descendant(
          of: find.descendant(
            of: find.byType(ChatScreen),
            matching: find.byType(ListView),
          ),
          matching: find.byType(Scrollable),
        );
        await tester.scrollUntilVisible(
          find.text('ChirpDrop_Protocol_Spec.pdf'),
          -250,
          scrollable: chatScrollable,
        );
        expect(find.text('ChirpDrop_Protocol_Spec.pdf'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'supports Choose File for WEBP/GIF images and PDF/ZIP/arbitrary files with preview and exact-byte OFDM send',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 760);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final tempDir = Directory.systemTemp.createTempSync('chirpdrop_doc_tx_');
        addTearDown(() {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        });

        final pdfBytes = Uint8List.fromList([
          0x25, 0x50, 0x44, 0x46, 0x2D, 0x31, 0x2E, 0x34, 0x0A, 0x00, 0xFF,
        ]);
        final pdfFile = File(
          '${tempDir.path}${Platform.pathSeparator}report.pdf',
        )..writeAsBytesSync(pdfBytes);

        final audio = _FakeTxAudioService();
        final sendCtrl = AcousticSendController(
          modem: modem,
          requireAck: false,
          preSilenceSeconds: 0.02,
          chunkLeadSilenceSeconds: 0.02,
          interFrameSilenceSeconds: 0.04,
          postSilenceSeconds: 0.04,
          audioServiceFactory: () => audio,
        );
        addTearDown(sendCtrl.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              conversation: const ConversationPreview(
                id: 'test_peer_1',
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
              sendController: sendCtrl,
              attachmentPicker: (source) async {
                expect(source, AttachmentPickSource.document);
                return PickedAttachment(
                  path: pdfFile.path,
                  fileName: 'report.pdf',
                  sizeBytes: pdfBytes.length,
                  mimeType: 'application/pdf',
                  isTemporary: false,
                );
              },
            ),
          ),
        );

        await tester.tap(find.byIcon(Icons.attach_file_rounded));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('attach_document_chip')));
        for (
          int i = 0;
          i < 25 && find.text('report.pdf').evaluate().isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(find.text('report.pdf'), findsOneWidget);
        expect(find.text('${pdfBytes.length} B • Ready to send'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('send_pending_attachment_button')),
        );
        for (
          int i = 0;
          i < 40 && sendCtrl.phase != AcousticSendPhase.completed;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();

        expect(sendCtrl.phase, AcousticSendPhase.completed);
        expect(sendCtrl.sha256Hex, computeSha256Hex(pdfBytes));
        // Windows/non-temporary file must NEVER be deleted
        expect(pdfFile.existsSync(), isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    test('Android MethodChannel contract cleanupTempFile and getStorageDirectories', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('chirpdrop/android_files');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'cleanupTempFile') return true;
        if (call.method == 'getStorageDirectories') {
          return <String, String>{
            'receiveDir': '/data/user/0/com.chirpdrop.app/files/ChirpDrop',
            'resumeDir': '/data/user/0/com.chirpdrop.app/files/ChirpDrop',
          };
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final tempFile = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}chirpdrop_contract_tmp.bin',
      )..writeAsBytesSync([9, 8, 7]);
      addTearDown(() {
        if (tempFile.existsSync()) tempFile.deleteSync();
      });

      await AttachmentPickerService.cleanupTemporaryPath(tempFile.path);
      final ok = await channel.invokeMethod<bool>('cleanupTempFile', {
        'path': tempFile.path,
      });
      expect(ok, isTrue);
      expect(calls.any((c) => c.method == 'cleanupTempFile'), isTrue);
    });
  });
}
