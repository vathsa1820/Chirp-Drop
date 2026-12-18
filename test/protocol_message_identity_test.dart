import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/models/chat_models.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/chat/chat_history_store.dart';
import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/modem/ofdm_integrated_modem.dart';
import 'package:chirpdrop/services/profile/profile.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:flutter_test/flutter_test.dart';

class _LoopbackCaptureSession implements AudioCaptureSession {
  _LoopbackCaptureSession(this._onStopped);

  final void Function() _onStopped;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  @override
  AudioDeviceInfo? get device => const AudioDeviceInfo(
    id: 'loop_mic',
    name: 'Loopback Microphone',
    isInput: true,
    isOutput: false,
    maxChannels: 1,
    supportsTargetFormat: true,
    isDefault: true,
  );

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

  @override
  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    await _controller.close();
    _onStopped();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

class _DuplexAudioBus {
  _LoopbackCaptureSession? _aCapture;
  _LoopbackCaptureSession? _bCapture;

  AudioIoService createEndpoint({required bool isA}) {
    return _DuplexBusEndpoint(bus: this, isA: isA);
  }

  void _deliver({required bool fromA, required Float32List samples}) {
    final target = fromA ? _bCapture : _aCapture;
    if (target == null || target.isClosed) return;
    for (int off = 0; off < samples.length; off += 2048) {
      final end = math.min(off + 2048, samples.length);
      target.emitChunk(samples.sublist(off, end));
    }
    target.emitChunk(Float32List(8192));
  }
}

class _DuplexBusEndpoint implements AudioIoService {
  _DuplexBusEndpoint({required this.bus, required this.isA});

  final _DuplexAudioBus bus;
  final bool isA;
  bool _isCapturing = false;
  bool _isPlaying = false;
  bool _isDisposed = false;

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
    if (_isDisposed) throw const AudioDisposedException('Disposed');
    _isPlaying = true;
    try {
      bus._deliver(fromA: isA, samples: samples);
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
    final session = _LoopbackCaptureSession(() {
      _isCapturing = false;
      if (isA) {
        bus._aCapture = null;
      } else {
        bus._bCapture = null;
      }
    });
    if (isA) {
      bus._aCapture = session;
    } else {
      bus._bCapture = session;
    }
    return session;
  }

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) {
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async {
    _isDisposed = true;
  }

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];
}

class _CapturingAudioService implements AudioIoService {
  _CapturingAudioService(this.playedBuffers);

  final List<Float32List> playedBuffers;
  _LoopbackCaptureSession? capture;
  bool _isDisposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => capture != null && !capture!.isClosed;

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => _isDisposed;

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
      duration: const Duration(milliseconds: 50),
    );
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    capture = _LoopbackCaptureSession(() {});
    return capture!;
  }

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) {
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async {
    _isDisposed = true;
  }

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];
}

Future<
  ({
    OfflinePairingManager aliceMgr,
    OfflinePairingManager bobMgr,
    PeerSecuritySession alice,
    PeerSecuritySession bob,
  })
>
_pairVerified() async {
  final aliceMgr = OfflinePairingManager(
    storage: MemorySecureKeyStorage(),
    localDeviceName: 'AliceWin',
  );
  final bobMgr = OfflinePairingManager(
    storage: MemorySecureKeyStorage(),
    localDeviceName: 'BobDroid',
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

  return (
    aliceMgr: aliceMgr,
    bobMgr: bobMgr,
    alice: await aliceMgr.openVerifiedSession(completed.peer.pairId),
    bob: await bobMgr.openVerifiedSession(accepted.peer.pairId),
  );
}

Future<void> _feedWave(
  _LoopbackCaptureSession capture,
  Float32List wave,
) async {
  final pad = Float32List(wave.length + GgwaveConfig.samplesPerFrame * 6);
  pad.setAll(0, wave);
  for (int off = 0; off < pad.length; off += 2048) {
    final end = math.min(off + 2048, pad.length);
    capture.emitChunk(pad.sublist(off, end));
  }
  await Future<void>.delayed(const Duration(milliseconds: 50));
}

void main() {
  group('ProtocolMessageKey & security metadata helpers', () {
    test('formats GGWave and file salt protocolMessageKeys cleanly', () {
      expect(
        ProtocolMessageKey.ggwave(
          keyEpoch: 2,
          senderDirection: 1,
          messageCounter: 47,
        ),
        equals('g:2:1:47'),
      );

      final salt16 = <int>[
        0x0A, 0x1B, 0x2C, 0x3D, 0x4E, 0x5F, 0x60, 0x71,
        0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA, 0x99, 0x88,
      ];
      expect(
        ProtocolMessageKey.fileFromSaltBytes(salt16),
        equals('f:0a1b2c3d4e5f6071'),
      );
      expect(
        () => ProtocolMessageKey.fileFromSaltBytes(<int>[1, 2, 3, 4]),
        throwsArgumentError,
      );
    });

    test('PeerSecuritySession sealGgwaveTextWithMetadata & openGgwaveTextWithMetadata match counters while preserving old APIs', () async {
      final pair = await _pairVerified();
      final sealed = await pair.alice.sealGgwaveTextWithMetadata('Ping');
      final opened = await pair.bob.openGgwaveTextWithMetadata(sealed.wireText);

      expect(opened.text, equals('Ping'));
      expect(opened.keyEpoch, equals(sealed.keyEpoch));
      expect(opened.senderDirection, equals(sealed.senderDirection));
      expect(opened.messageCounter, equals(sealed.messageCounter));
      expect(opened.messageCounter, equals(1));

      // Existing String-only APIs remain intact.
      final legacyWire = await pair.alice.sealGgwaveText('Legacy');
      final legacyClear = await pair.bob.openGgwaveText(legacyWire);
      expect(legacyClear, equals('Legacy'));
    });
  });

  group('GGWave & Contact Card cross-device protocolMessageKey propagation', () {
    final codec = NativeGgwaveCodec();

    test('identical encrypted short messages receive distinct matching keys while unencrypted broadcast stays null', () async {
      final pair = await _pairVerified();
      final bus = _DuplexAudioBus();

      final sender = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        securitySession: pair.alice,
        requireEncryption: true,
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.15,
      );
      final receiver = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        securitySession: pair.bob,
        requireEncryption: true,
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.15,
      );
      addTearDown(() {
        sender.dispose();
        receiver.dispose();
      });

      final rxTexts = <AcousticReceivedTextEvent>[];
      final rxCards = <AcousticReceivedContactCardEvent>[];
      final textSub = receiver.receivedMessages.listen(rxTexts.add);
      final cardSub = receiver.receivedContactCards.listen(rxCards.add);
      addTearDown(() async {
        await textSub.cancel();
        await cardSub.cancel();
      });

      expect(await receiver.startListening(), isTrue);

      // Two identical short messages -> distinct counters & protocolMessageKeys matching TX <-> RX.
      final res1 = await sender.sendText('OK');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final res2 = await sender.sendText('OK');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(res1.succeeded, isTrue);
      expect(res2.succeeded, isTrue);
      expect(rxTexts.length, equals(2));
      expect(res1.messageCounter, equals(1));
      expect(res2.messageCounter, equals(2));
      expect(res1.protocolMessageKey, equals(rxTexts[0].protocolMessageKey));
      expect(res2.protocolMessageKey, equals(rxTexts[1].protocolMessageKey));
      expect(res1.protocolMessageKey, isNot(equals(res2.protocolMessageKey)));
      expect(
        rxTexts[0].protocolMessageKey,
        equals(
          'g:${pair.alice.keyEpoch}:${pair.alice.record.localDirection}:1',
        ),
      );
      expect(rxTexts[0].keyEpoch, equals(res1.keyEpoch));
      expect(rxTexts[0].senderDirection, equals(res1.senderDirection));

      // Encrypted short contact card propagates identical protocolMessageKey & metadata.
      const card = ContactCardPayload(
        chirpDropId: 'CD-CAFE-1234',
        displayName: 'Alice',
        about: 'Lab',
      );
      final cardRes = await sender.sendContactCard(card);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(cardRes.succeeded, isTrue);
      expect(cardRes.messageCounter, equals(3));
      expect(rxCards.length, equals(1));
      expect(rxCards.single.protocolMessageKey, equals(cardRes.protocolMessageKey));
      expect(rxCards.single.keyEpoch, equals(cardRes.keyEpoch));
      expect(rxCards.single.senderDirection, equals(cardRes.senderDirection));
      expect(rxCards.single.messageCounter, equals(3));

      // Unencrypted broadcast room leaves protocolMessageKey & metadata null.
      final openBus = _DuplexAudioBus();
      final openTx = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => openBus.createEndpoint(isA: true),
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.15,
      );
      final openRx = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => openBus.createEndpoint(isA: false),
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.15,
      );
      addTearDown(() {
        openTx.dispose();
        openRx.dispose();
      });
      final openEvents = <AcousticReceivedTextEvent>[];
      final openSub = openRx.receivedMessages.listen(openEvents.add);
      addTearDown(openSub.cancel);
      expect(await openRx.startListening(), isTrue);

      final openTxRes = await openTx.sendText('Public ping');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(openTxRes.protocolMessageKey, isNull);
      expect(openTxRes.keyEpoch, isNull);
      expect(openEvents.single.protocolMessageKey, isNull);
      expect(openEvents.single.messageCounter, isNull);
    });

    test('multi-chunk text and contact cards always resolve to chunk 0 packet counter regardless of arrival order', () async {
      final pair = await _pairVerified();
      final txWaves = <Float32List>[];
      final rxAudio = _CapturingAudioService(const <Float32List>[]);

      final sender = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => _CapturingAudioService(txWaves),
        securitySession: pair.alice,
        requireEncryption: true,
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.15,
      );
      final receiver = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => rxAudio,
        securitySession: pair.bob,
        requireEncryption: true,
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.15,
      );
      addTearDown(() {
        sender.dispose();
        receiver.dispose();
      });

      final rxTexts = <AcousticReceivedTextEvent>[];
      final rxCards = <AcousticReceivedContactCardEvent>[];
      final textSub = receiver.receivedMessages.listen(rxTexts.add);
      final cardSub = receiver.receivedContactCards.listen(rxCards.add);
      addTearDown(() async {
        await textSub.cancel();
        await cardSub.cancel();
      });

      expect(await receiver.startListening(), isTrue);
      final capture = rxAudio.capture!;

      const longBody =
          'Identical long encrypted message payload exceeding 71 UTF-8 bytes so TextChunkingCodec emits >=3 chunks!';

      // 1. Send identical multi-chunk text twice.
      final resA = await sender.sendText(longBody);
      final wavesA = List<Float32List>.from(txWaves);
      txWaves.clear();
      expect(resA.succeeded, isTrue);
      expect(wavesA.length, greaterThanOrEqualTo(3));
      expect(resA.messageCounter, equals(1)); // Chunk 0 sealed with counter 1.

      final resB = await sender.sendText(longBody);
      final wavesB = List<Float32List>.from(txWaves);
      txWaves.clear();
      expect(resB.succeeded, isTrue);
      expect(wavesB.length, equals(wavesA.length));
      // Second message's chunk 0 counter follows all chunks of message A!
      expect(resB.messageCounter, equals(1 + wavesA.length));
      expect(resA.protocolMessageKey, isNot(equals(resB.protocolMessageKey)));

      // Deliver message A completely REVERSED: last .. chunk 1 .. chunk 0 LAST!
      for (int i = wavesA.length - 1; i >= 0; i--) {
        await _feedWave(capture, wavesA[i]);
      }
      expect(rxTexts.length, equals(1));
      expect(rxTexts[0].text, equals(longBody));
      expect(rxTexts[0].messageCounter, equals(resA.messageCounter));
      expect(rxTexts[0].protocolMessageKey, equals(resA.protocolMessageKey));

      // Deliver message B scrambled with chunk 0 arriving in the MIDDLE ([last, 0, middle...])!
      await _feedWave(capture, wavesB.last);
      await _feedWave(capture, wavesB.first);
      for (int i = 1; i < wavesB.length - 1; i++) {
        await _feedWave(capture, wavesB[i]);
      }
      expect(rxTexts.length, equals(2));
      expect(rxTexts[1].text, equals(longBody));
      expect(rxTexts[1].messageCounter, equals(resB.messageCounter));
      expect(rxTexts[1].protocolMessageKey, equals(resB.protocolMessageKey));

      // 2. Multi-chunk ContactCardPayload delivered in reverse order ([last..0]).
      const longCard = ContactCardPayload(
        chirpDropId: 'CD-1234-ABCD',
        displayName: 'Alice Station',
        about:
            'Bio over 71 B total wire size for multi-chunk CDC1 identity test!',
      );
      final cardRes = await sender.sendContactCard(longCard);
      final cardWaves = List<Float32List>.from(txWaves);
      expect(cardRes.succeeded, isTrue);
      expect(cardWaves.length, greaterThanOrEqualTo(2));

      for (int i = cardWaves.length - 1; i >= 0; i--) {
        await _feedWave(capture, cardWaves[i]);
      }
      expect(rxCards.length, equals(1));
      expect(rxCards.single.contactCard, equals(longCard));
      expect(rxCards.single.messageCounter, equals(cardRes.messageCounter));
      expect(
        rxCards.single.protocolMessageKey,
        equals(cardRes.protocolMessageKey),
      );
    });
  });

  group('Encrypted OFDM file transfer protocolMessageKey & ChatHistoryStore persistence', () {
    test('identical encrypted file transfers produce matching distinct f:<salt16> keys on TX & RX', () async {
      final pair = await _pairVerified();
      final bus = _DuplexAudioBus();

      final saveDir = Directory(
        'E:\\flutter_temp\\proto_id_rx_${DateTime.now().microsecondsSinceEpoch}',
      );
      await saveDir.create(recursive: true);
      addTearDown(() async {
        if (await saveDir.exists()) {
          await saveDir.delete(recursive: true);
        }
      });

      final modem = OfdmIntegratedModem();
      final receiver = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        ackPreSilenceSeconds: 0.02,
        ackPostSilenceSeconds: 0.10,
        ackEchoGuardSeconds: 0.0,
        securitySession: pair.bob,
        requireEncryption: true,
      );
      final sender = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        requireAck: true,
        ackTimeout: const Duration(seconds: 3),
        maxRetries: 2,
        preSilenceSeconds: 0.02,
        chunkLeadSilenceSeconds: 0.02,
        postSilenceSeconds: 0.15,
        echoGuardSeconds: 0.0,
        securitySession: pair.alice,
        requireEncryption: true,
      );
      addTearDown(() {
        receiver.dispose();
        sender.dispose();
      });

      await receiver.startListening();

      final payloadBytes = Uint8List.fromList(
        utf8.encode('Identical encrypted binary payload 0123456789ABCDEF'),
      );

      expect(
        await sender.sendBytes(fileName: 'same.bin', bytes: payloadBytes),
        isTrue,
      );
      for (int i = 0; i < 40 && receiver.completedFiles.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final txKey1 = sender.protocolMessageKey;
      final txSaltHex1 = sender.sessionSaltHex;
      expect(txKey1, isNotNull);
      expect(txKey1, startsWith('f:'));
      expect(txKey1!.length, equals(18)); // 'f:' + 16 hex chars
      expect(txSaltHex1, isNotNull);
      expect(txKey1, equals('f:${txSaltHex1!.substring(0, 16)}'));

      expect(receiver.completedFiles.length, equals(1));
      final rxRec1 = receiver.completedFiles.first;
      expect(rxRec1.protocolMessageKey, equals(txKey1));
      expect(rxRec1.sessionSaltHex, equals(txSaltHex1));

      // Restart listener for the second transfer of the EXACT SAME file ->
      // fresh sessionSalt -> distinct key matching TX <-> RX!
      await receiver.startListening();
      expect(
        await sender.sendBytes(fileName: 'same.bin', bytes: payloadBytes),
        isTrue,
      );
      for (int i = 0; i < 40 && receiver.completedFiles.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final txKey2 = sender.protocolMessageKey;
      expect(txKey2, isNotNull);
      expect(txKey2, startsWith('f:'));
      expect(txKey2, isNot(equals(txKey1)));

      expect(receiver.completedFiles.length, equals(2));
      expect(receiver.completedFiles[1].protocolMessageKey, equals(txKey2));
    });

    test('ChatHistoryStore persists protocolMessageKey and loads legacy history without protocolMessageKey', () async {
      final tempDir = await Directory.systemTemp.createTemp('chirp_proto_hist_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final pair = await _pairVerified();
      final store = ChatHistoryStore(storageDirectory: tempDir);
      await store.initialize();
      final conv = await store.upsertTrustedPeer(pair.alice.record);

      final sendingMsg = ChatMessage(
        id: 'tx_1',
        isSent: true,
        timeLabel: 'Now',
        deliveryState: MessageDeliveryState.sending,
        text: 'Hello',
        isEncrypted: true,
        timestampEpochMs: 1000,
      );
      await store.appendMessage(conv.id, sendingMsg);
      await store.updateMessageDelivery(
        conv.id,
        'tx_1',
        MessageDeliveryState.sent,
        protocolMessageKey: 'g:1:1:1',
      );

      final fileMsg = ChatMessage(
        id: 'rx_file_1',
        isSent: false,
        timeLabel: 'Now',
        deliveryState: MessageDeliveryState.verified,
        isEncrypted: true,
        timestampEpochMs: 2000,
        protocolMessageKey: 'f:0123456789abcdef',
        attachment: const ChatAttachment(
          fileName: 'doc.pdf',
          sizeLabel: '1 KB',
          fileType: ChatFileType.pdf,
          fileBytes: 1024,
        ),
      );
      await store.appendMessage(conv.id, fileMsg);
      await store.flushPersistence();

      // Reload from disk -> protocolMessageKey preserved cleanly.
      final reloaded = ChatHistoryStore(storageDirectory: tempDir);
      await reloaded.initialize();
      final loadedMsgs = reloaded.messagesFor(conv.id);
      expect(loadedMsgs.length, equals(2));
      expect(loadedMsgs[0].protocolMessageKey, equals('g:1:1:1'));
      expect(loadedMsgs[1].protocolMessageKey, equals('f:0123456789abcdef'));

      // Backward compatibility: strip protocolMessageKey from persisted JSON file & reload.
      final historyFile = File(
        '${tempDir.path}${Platform.pathSeparator}chat_history_v1.json',
      );
      final rawJson =
          jsonDecode(await historyFile.readAsString()) as Map<String, dynamic>;
      final msgsMap = Map<String, dynamic>.from(rawJson['messages'] as Map);
      final convList = List<Map<String, dynamic>>.from(
        (msgsMap[conv.id] as List).map((e) => Map<String, dynamic>.from(e as Map)),
      );
      for (final m in convList) {
        m.remove('protocolMessageKey');
      }
      msgsMap[conv.id] = convList;
      rawJson['messages'] = msgsMap;
      await historyFile.writeAsString(jsonEncode(rawJson), flush: true);

      final legacyStore = ChatHistoryStore(storageDirectory: tempDir);
      await legacyStore.initialize();
      final legacyMsgs = legacyStore.messagesFor(conv.id);
      expect(legacyMsgs.length, equals(2));
      expect(legacyMsgs[0].text, equals('Hello'));
      expect(legacyMsgs[0].protocolMessageKey, isNull);
      expect(legacyMsgs[1].attachment?.fileName, equals('doc.pdf'));
      expect(legacyMsgs[1].protocolMessageKey, isNull);
    });
  });
}
