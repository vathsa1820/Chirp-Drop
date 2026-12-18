import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Tristate;

import 'package:chirpdrop/models/chat_models.dart';
import 'package:chirpdrop/models/home_models.dart';
import 'package:chirpdrop/screens/chat_screen.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/chat/chat_history_store.dart';
import 'package:chirpdrop/services/chat/reaction_codec.dart';
import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/profile/profile.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/chat/chat_message_bubble.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _TestCaptureSession implements AudioCaptureSession {
  _TestCaptureSession(this._onStopped);

  final void Function() _onStopped;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  @override
  AudioDeviceInfo? get device => const AudioDeviceInfo(
    id: 'test_mic',
    name: 'Test Microphone',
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

class _TestAudioService implements AudioIoService {
  _TestAudioService({List<Float32List>? sharedPlayedBuffers})
    : playedBuffers = sharedPlayedBuffers ?? <Float32List>[];

  final List<Float32List> playedBuffers;
  final List<_TestCaptureSession> captureSessions = <_TestCaptureSession>[];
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
    if (_isDisposed) {
      throw const AudioDisposedException('Audio service is disposed.');
    }
    _isPlaying = true;
    try {
      playedBuffers.add(Float32List.fromList(samples));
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
    _isCapturing = true;
    final session = _TestCaptureSession(() => _isCapturing = false);
    captureSessions.add(session);
    return session;
  }

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) {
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

Future<void> _feedWave(
  _TestCaptureSession capture,
  Float32List samples,
) async {
  final padded = Float32List(samples.length + GgwaveConfig.samplesPerFrame * 6);
  padded.setAll(0, samples);
  for (int off = 0; off < padded.length; off += 2048) {
    final end = math.min(off + 2048, padded.length);
    capture.emitChunk(padded.sublist(off, end));
  }
  await Future<void>.delayed(const Duration(milliseconds: 50));
}

Future<
  ({
    OfflinePairingManager aliceMgr,
    OfflinePairingManager bobMgr,
    PeerSecuritySession aliceSess,
    PeerSecuritySession bobSess,
  })
>
_createVerifiedPair() async {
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
    aliceSess: await aliceMgr.openVerifiedSession(completed.peer.pairId),
    bobSess: await bobMgr.openVerifiedSession(accepted.peer.pairId),
  );
}

void main() {
  group('MessageReactionCodec', () {
    test('round-trips all six supported emojis and removal under 71-byte encrypted limit', () {
      expect(
        MessageReactionCodec.supportedEmojis,
        equals(const ['👍', '❤️', '😂', '😮', '😢', '🔥']),
      );

      for (final emoji in MessageReactionCodec.supportedEmojis) {
        final wire = MessageReactionCodec.encodeReaction(
          protocolMessageKey: 'g:1:2:42',
          emoji: emoji,
        );
        expect(MessageReactionCodec.isReactionFrame(wire), isTrue);
        expect(
          utf8.encode(wire).length,
          lessThanOrEqualTo(MessageReactionCodec.maxWireUtf8Bytes),
        );

        final parsed = MessageReactionCodec.tryParse(wire);
        expect(parsed, isNotNull);
        expect(parsed!.protocolMessageKey, equals('g:1:2:42'));
        expect(parsed.emoji, equals(emoji));
        expect(parsed.isRemoval, isFalse);
      }

      // Reaction targeting encrypted OFDM file key + removal via null and '-'.
      final fileWire = MessageReactionCodec.encodeReaction(
        protocolMessageKey: 'f:0a1b2c3d4e5f6071',
        emoji: '🔥',
      );
      expect(
        utf8.encode(fileWire).length,
        lessThanOrEqualTo(MessageReactionCodec.maxWireUtf8Bytes),
      );
      expect(
        MessageReactionCodec.tryParse(fileWire),
        equals(
          const MessageReactionPayload(
            protocolMessageKey: 'f:0a1b2c3d4e5f6071',
            emoji: '🔥',
          ),
        ),
      );

      final removeNull = MessageReactionCodec.encodeReaction(
        protocolMessageKey: 'g:1:1:9',
        emoji: null,
      );
      final removeToken = MessageReactionCodec.encodeReaction(
        protocolMessageKey: 'g:1:1:9',
        emoji: '-',
      );
      expect(removeNull, equals('CDR1|1|g:1:1:9|-'));
      expect(removeToken, equals(removeNull));

      final parsedRemove = MessageReactionCodec.tryParse(removeNull);
      expect(parsedRemove, isNotNull);
      expect(parsedRemove!.protocolMessageKey, equals('g:1:1:9'));
      expect(parsedRemove.emoji, isNull);
      expect(parsedRemove.isRemoval, isTrue);
    });

    test('rejects local ChatMessage IDs, unsupported emojis, malformed frames, and oversized payloads', () {
      // Never accept local ChatMessage IDs as target identifiers.
      for (final badKey in <String>[
        '',
        'msg_1765900000000',
        'rx_text_1765900000000',
        'tx_card_123',
        'real_tx_123',
        'g:1:1:0',
        'g:1:3:5',
        'g:01:1:5',
        'g:1:1:05',
        'g:1:1:9999999999999999', // > uint48
        'f:short',
        'f:0123456789ABCDEF', // uppercase hex rejected
        'g:1:1|5',
      ]) {
        expect(MessageReactionCodec.isValidProtocolMessageKey(badKey), isFalse);
        expect(
          () => MessageReactionCodec.encodeReaction(
            protocolMessageKey: badKey,
            emoji: '👍',
          ),
          throwsFormatException,
        );
        expect(MessageReactionCodec.tryParse('CDR1|1|$badKey|👍'), isNull);
      }

      // Unsupported emojis / empty / arbitrary strings rejected.
      for (final badEmoji in <String>['', '🎉', '🚀', 'ok', '--', '👍 ', '👍|x']) {
        expect(
          () => MessageReactionCodec.encodeReaction(
            protocolMessageKey: 'g:1:1:5',
            emoji: badEmoji,
          ),
          throwsFormatException,
        );
        expect(MessageReactionCodec.tryParse('CDR1|1|g:1:1:5|$badEmoji'), isNull);
      }

      // Malformed versions, prefixes, segment counts, and control characters.
      expect(MessageReactionCodec.tryParse(''), isNull);
      expect(MessageReactionCodec.tryParse('CDUP|1|g:1:1:5|👍'), isNull);
      expect(MessageReactionCodec.tryParse('CDC1|1|g:1:1:5|👍'), isNull);
      expect(MessageReactionCodec.tryParse('CDR1|2|g:1:1:5|👍'), isNull);
      expect(MessageReactionCodec.tryParse('CDR1|1|g:1:1:5'), isNull);
      expect(MessageReactionCodec.tryParse('CDR1|1|g:1:1:5|👍|extra'), isNull);
      expect(MessageReactionCodec.tryParse('CDR1|1|g:1:1:5\n|👍'), isNull);
      expect(MessageReactionCodec.tryParse('CDR1|1|g:1:1:5|👍\x00'), isNull);
      expect(MessageReactionCodec.tryParse('CDR1|1|g:1:1:5|👍\x7F'), isNull);

      // Oversized payload > 71 UTF-8 bytes rejected cleanly.
      final oversized = 'CDR1|1|g:1:1:5|${'👍' * 16}'; // 78 bytes > 71
      expect(utf8.encode(oversized).length, greaterThan(71));
      expect(MessageReactionCodec.tryParse(oversized), isNull);
    });
  });

  group('AcousticTextController encrypted Message Reactions transport', () {
    final codec = NativeGgwaveCodec();

    test('transmits & receives all 6 emojis + removals, matches target protocolMessageKey, and keeps text & contact cards clean', () async {
      final pair = await _createVerifiedPair();
      final txWaves = <Float32List>[];
      final rxAudio = _TestAudioService();

      final rxTexts = <AcousticReceivedTextEvent>[];
      final rxCards = <AcousticReceivedContactCardEvent>[];
      final rxReactionsStream = <AcousticReceivedReactionEvent>[];
      final rxReactionsCallback = <AcousticReceivedReactionEvent>[];

      final sender = AcousticTextController(
        codec: codec,
        audioServiceFactory: () =>
            _TestAudioService(sharedPlayedBuffers: txWaves),
        securitySession: pair.aliceSess,
        requireEncryption: true,
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.15,
      );
      final receiver = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => rxAudio,
        securitySession: pair.bobSess,
        requireEncryption: true,
        onReactionReceived: rxReactionsCallback.add,
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.15,
      );
      addTearDown(() {
        sender.dispose();
        receiver.dispose();
      });

      final textSub = receiver.receivedMessages.listen(rxTexts.add);
      final cardSub = receiver.receivedContactCards.listen(rxCards.add);
      final reactSub = receiver.receivedReactions.listen(rxReactionsStream.add);
      addTearDown(() async {
        await textSub.cancel();
        await cardSub.cancel();
        await reactSub.cancel();
      });

      expect(await receiver.startListening(), isTrue);
      final capture = rxAudio.captureSessions.single;

      // 1. Send two identical normal text messages; record both protocolMessageKeys.
      final msg1 = await sender.sendText('Same text');
      final msg2 = await sender.sendText('Same text');
      expect(msg1.succeeded, isTrue);
      expect(msg2.succeeded, isTrue);
      expect(msg1.protocolMessageKey, isNotNull);
      expect(msg2.protocolMessageKey, isNotNull);
      expect(msg1.protocolMessageKey, isNot(equals(msg2.protocolMessageKey)));
      for (final w in txWaves) {
        await _feedWave(capture, w);
      }
      expect(rxTexts.length, equals(2));
      expect(rxTexts[0].protocolMessageKey, equals(msg1.protocolMessageKey));
      expect(rxTexts[1].protocolMessageKey, equals(msg2.protocolMessageKey));

      // 2. React with all 6 emojis specifically targeting msg1.protocolMessageKey, then remove.
      for (final emoji in MessageReactionCodec.supportedEmojis) {
        txWaves.clear();
        final r = await sender.sendReaction(
          protocolMessageKey: msg1.protocolMessageKey!,
          emoji: emoji,
        );
        expect(r.succeeded, isTrue);
        expect(txWaves.length, equals(1));
        await _feedWave(capture, txWaves.single);
      }
      expect(rxReactionsStream.length, equals(6));
      expect(rxReactionsCallback.length, equals(6));
      expect(
        rxReactionsStream.map((e) => e.emoji).toList(),
        equals(MessageReactionCodec.supportedEmojis),
      );
      for (final ev in rxReactionsStream) {
        expect(ev.targetProtocolMessageKey, equals(msg1.protocolMessageKey));
        expect(ev.pairId, equals(pair.bobSess.pairId));
        expect(ev.isRemoval, isFalse);
      }

      // Remove reaction ('-') targeting msg1 + react on an encrypted file transfer key.
      txWaves.clear();
      final rmRes = await sender.sendReaction(
        protocolMessageKey: msg1.protocolMessageKey!,
        emoji: null,
      );
      expect(rmRes.succeeded, isTrue);
      await _feedWave(capture, txWaves.single);
      expect(rxReactionsStream.length, equals(7));
      expect(rxReactionsStream.last.isRemoval, isTrue);
      expect(rxReactionsStream.last.emoji, isNull);
      expect(
        rxReactionsStream.last.targetProtocolMessageKey,
        equals(msg1.protocolMessageKey),
      );

      txWaves.clear();
      final fileReactRes = await sender.sendReaction(
        protocolMessageKey: 'f:0123456789abcdef',
        emoji: '🔥',
      );
      expect(fileReactRes.succeeded, isTrue);
      await _feedWave(capture, txWaves.single);
      expect(rxReactionsStream.length, equals(8));
      expect(
        rxReactionsStream.last.targetProtocolMessageKey,
        equals('f:0123456789abcdef'),
      );
      expect(rxReactionsStream.last.emoji, equals('🔥'));

      // 3. Verify normal messages (long multi-chunk), contact cards, and CDUP still work,
      //    and zero CDR1 reaction payloads ever appear in receivedMessages!
      txWaves.clear();
      const longMsg =
          'Multi-chunk normal message (>71 B) still passes intact alongside reactions and contact cards!';
      final longRes = await sender.sendText(longMsg);
      expect(longRes.succeeded, isTrue);
      for (final w in txWaves) {
        await _feedWave(capture, w);
      }
      expect(rxTexts.length, equals(3));
      expect(rxTexts.last.text, equals(longMsg));

      txWaves.clear();
      const card = ContactCardPayload(
        chirpDropId: 'CD-CAFE-1234',
        displayName: 'Alice',
        about: 'Lab Node',
      );
      final cardRes = await sender.sendContactCard(card);
      expect(cardRes.succeeded, isTrue);
      for (final w in txWaves) {
        await _feedWave(capture, w);
      }
      expect(rxCards.length, equals(1));
      expect(rxCards.single.contactCard, equals(card));

      txWaves.clear();
      final cdupRes = await sender.sendProfileUpdate(
        UserProfileRecord(
          chirpDropId: 'CD-CAFE-1234',
          displayName: 'Alice Sync',
          about: 'Ready',
          updatedAtUtc: DateTime.utc(2026, 12, 18),
        ),
      );
      expect(cdupRes.succeeded, isTrue);
      await _feedWave(capture, txWaves.single);
      expect(rxTexts.length, equals(4));
      expect(ProfileShareCodec.isProfileShareFrame(rxTexts.last.text), isTrue);

      expect(
        rxTexts.any((e) => e.text.startsWith('CDR1|')),
        isFalse,
      );
      expect(receiver.receivedReactionCount, equals(8));
    });

    test('enforces verified session, rejects unencrypted/malformed frames, and blocks replay', () async {
      final pair = await _createVerifiedPair();
      final txWaves = <Float32List>[];

      // 1. TX refuses when securitySession is null or unverified.
      final noSessTx = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => _TestAudioService(sharedPlayedBuffers: txWaves),
      );
      final noSessRes = await noSessTx.sendReaction(
        protocolMessageKey: 'g:1:1:1',
        emoji: '👍',
      );
      expect(noSessRes.succeeded, isFalse);
      expect(txWaves, isEmpty);
      noSessTx.dispose();

      final savedAliceRec = pair.aliceSess.record;
      await pair.aliceMgr.restorePeerRecord(
        savedAliceRec.copyWith(isVerified: false),
      );
      final unverifiedTx = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => _TestAudioService(sharedPlayedBuffers: txWaves),
        securitySession: pair.aliceSess,
        requireEncryption: true,
      );
      final unverifiedRes = await unverifiedTx.sendReaction(
        protocolMessageKey: 'g:1:1:1',
        emoji: '❤️',
      );
      expect(unverifiedRes.succeeded, isFalse);
      expect(txWaves, isEmpty);
      unverifiedTx.dispose();

      // Invalid key or unsupported emoji rejected cleanly before TX.
      await pair.aliceMgr.restorePeerRecord(savedAliceRec);
      final aliceTx = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => _TestAudioService(sharedPlayedBuffers: txWaves),
        securitySession: pair.aliceSess,
        requireEncryption: true,
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.15,
      );
      addTearDown(aliceTx.dispose);

      expect(
        (await aliceTx.sendReaction(
          protocolMessageKey: 'msg_1234',
          emoji: '👍',
        )).succeeded,
        isFalse,
      );
      expect(
        (await aliceTx.sendReaction(
          protocolMessageKey: 'g:1:1:1',
          emoji: '🎉',
        )).succeeded,
        isFalse,
      );
      expect(txWaves, isEmpty);

      // 2. Unencrypted broadcast listener must reject plaintext CDR1 frames
      //    (both direct & chunked) without emitting to receivedReactions or receivedMessages.
      final openRxAudio = _TestAudioService();
      final openRx = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => openRxAudio,
        requireEncryption: false,
      );
      final openTexts = <AcousticReceivedTextEvent>[];
      final openReacts = <AcousticReceivedReactionEvent>[];
      final openTextSub = openRx.receivedMessages.listen(openTexts.add);
      final openReactSub = openRx.receivedReactions.listen(openReacts.add);
      addTearDown(() async {
        await openTextSub.cancel();
        await openReactSub.cancel();
        openRx.dispose();
      });

      expect(await openRx.startListening(), isTrue);
      final openCapture = openRxAudio.captureSessions.single;
      await _feedWave(openCapture, codec.encodeText('CDR1|1|g:1:1:1|👍'));
      expect(openReacts, isEmpty);
      expect(openTexts, isEmpty);
      expect(openRx.unauthenticatedMessageCount, equals(1));

      // 3. Verified encrypted receiver: tests encrypted malformed payload, replay,
      //    plaintext downgrade injection, and session unverification.
      final encRxAudio = _TestAudioService();
      final encRx = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => encRxAudio,
        securitySession: pair.bobSess,
        requireEncryption: true,
      );
      final encTexts = <AcousticReceivedTextEvent>[];
      final encReacts = <AcousticReceivedReactionEvent>[];
      final encTextSub = encRx.receivedMessages.listen(encTexts.add);
      final encReactSub = encRx.receivedReactions.listen(encReacts.add);
      addTearDown(() async {
        await encTextSub.cancel();
        await encReactSub.cancel();
        encRx.dispose();
      });

      expect(await encRx.startListening(), isTrue);
      final encCapture = encRxAudio.captureSessions.single;

      // Plaintext CDR1 injected into encrypted receiver -> rejected.
      await _feedWave(encCapture, codec.encodeText('CDR1|1|g:1:1:1|👍'));
      expect(encReacts, isEmpty);
      expect(encTexts, isEmpty);
      expect(encRx.unauthenticatedMessageCount, equals(1));

      // Encrypted malformed CDR1 (unsupported emoji / bad key) -> rejected, never leaks as text.
      txWaves.clear();
      expect(
        (await aliceTx.sendText('CDR1|1|msg_local_id|🎉')).succeeded,
        isTrue,
      );
      await _feedWave(encCapture, txWaves.single);
      expect(encReacts, isEmpty);
      expect(encTexts, isEmpty);
      expect(encRx.corruptedFrameCount, equals(2));

      // Valid encrypted reaction accepted once, then exact captured waveform replayed -> rejected!
      txWaves.clear();
      expect(
        (await aliceTx.sendReaction(
          protocolMessageKey: 'g:1:1:1',
          emoji: '😂',
        )).succeeded,
        isTrue,
      );
      final capturedReactionWave = txWaves.single;
      await _feedWave(encCapture, capturedReactionWave);
      expect(encReacts.length, equals(1));
      expect(encReacts.single.emoji, equals('😂'));
      expect(encTexts, isEmpty);

      // Replay the exact captured encrypted audio waveform -> anti-replay rejects!
      await _feedWave(encCapture, capturedReactionWave);
      expect(encReacts.length, equals(1));
      expect(encTexts, isEmpty);
      expect(encRx.unauthenticatedMessageCount, equals(2));

      // Revoke Bob's verification -> subsequent valid encrypted reaction rejected!
      txWaves.clear();
      expect(
        (await aliceTx.sendReaction(
          protocolMessageKey: 'g:1:1:1',
          emoji: '😮',
        )).succeeded,
        isTrue,
      );
      final savedBobRec = pair.bobSess.record;
      await pair.bobMgr.restorePeerRecord(
        savedBobRec.copyWith(isVerified: false),
      );
      await _feedWave(encCapture, txWaves.single);
      expect(encReacts.length, equals(1));
      expect(encTexts, isEmpty);
      expect(encRx.unauthenticatedMessageCount, equals(3));
    });
  });

  group('ChatMessage & ChatHistoryStore reactions persistence', () {
    test('stores local and peer reactions, preserves timestamps & previews, and reloads across restart', () async {
      final tempDir = await Directory.systemTemp.createTemp('chirp_react_hist_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final pair = await _createVerifiedPair();
      final store = ChatHistoryStore(storageDirectory: tempDir);
      await store.initialize();
      final conv = await store.upsertTrustedPeer(pair.aliceSess.record);

      final t0 = DateTime.utc(2026, 12, 18, 12, 0, 0);
      final msg = ChatMessage(
        id: 'm_persist_1',
        isSent: true,
        timeLabel: '12:00 pm',
        deliveryState: MessageDeliveryState.sent,
        text: 'Original body',
        isEncrypted: true,
        timestampEpochMs: t0.millisecondsSinceEpoch,
        protocolMessageKey: 'g:1:1:10',
      );
      await store.appendMessage(conv.id, msg, timestamp: t0);
      final beforeLastMsg = store.conversationById(conv.id)!.lastMessage;
      final beforeActivity = store.conversationById(conv.id)!.lastActivityEpochMs;

      // Local adds 👍 -> changes to ❤️; peer adds ❤️ -> count 2!
      await store.updateMessageReaction(
        conv.id,
        'm_persist_1',
        participant: ChatMessage.reactionActorLocal,
        emoji: '👍',
      );
      await store.updateMessageReaction(
        conv.id,
        'm_persist_1',
        participant: ChatMessage.reactionActorLocal,
        emoji: '❤️',
      );
      await store.updateMessageReaction(
        conv.id,
        'm_persist_1',
        participant: ChatMessage.reactionActorPeer,
        emoji: '❤️',
      );
      await store.flushPersistence();

      // Timestamps, last-message preview, and activity timestamp unchanged!
      final storedMsg = store.messagesFor(conv.id).single;
      expect(storedMsg.timestampEpochMs, equals(t0.millisecondsSinceEpoch));
      expect(storedMsg.timeLabel, equals('12:00 pm'));
      expect(store.conversationById(conv.id)!.lastMessage, equals(beforeLastMsg));
      expect(
        store.conversationById(conv.id)!.lastActivityEpochMs,
        equals(beforeActivity),
      );
      expect(storedMsg.reactions, equals({'local': '❤️', 'peer': '❤️'}));
      expect(storedMsg.groupedReactions, equals([(emoji: '❤️', count: 2, isLocal: true)]));

      // Reopen store from disk -> reactions restored identically.
      final reloaded = ChatHistoryStore(storageDirectory: tempDir);
      await reloaded.initialize();
      final reloadedMsg = reloaded.messagesFor(conv.id).single;
      expect(reloadedMsg.reactions, equals({'local': '❤️', 'peer': '❤️'}));

      // Remove local reaction -> peer reaction remains; persists cleanly.
      await reloaded.updateMessageReaction(
        conv.id,
        'm_persist_1',
        participant: ChatMessage.reactionActorLocal,
        emoji: null,
      );
      await reloaded.flushPersistence();
      final reloaded2 = ChatHistoryStore(storageDirectory: tempDir);
      await reloaded2.initialize();
      expect(reloaded2.messagesFor(conv.id).single.reactions, equals({'peer': '❤️'}));

      // Backward compatibility: legacy JSON without reactions loads cleanly.
      final histFile = File(
        '${tempDir.path}${Platform.pathSeparator}chat_history_v1.json',
      );
      final rawJson =
          jsonDecode(await histFile.readAsString()) as Map<String, dynamic>;
      final msgsMap = Map<String, dynamic>.from(rawJson['messages'] as Map);
      final convList = List<Map<String, dynamic>>.from(
        (msgsMap[conv.id] as List).map((e) => Map<String, dynamic>.from(e as Map)),
      );
      convList.single.remove('reactions');
      msgsMap[conv.id] = convList;
      rawJson['messages'] = msgsMap;
      await histFile.writeAsString(jsonEncode(rawJson), flush: true);

      final legacyStore = ChatHistoryStore(storageDirectory: tempDir);
      await legacyStore.initialize();
      expect(legacyStore.messagesFor(conv.id).single.reactions, isEmpty);
    });
  });

  group('Message Reactions UI & ChatScreen integration', () {
    final codec = NativeGgwaveCodec();

    testWidgets(
      'displays reactions, counts & local highlight, supports add/change/remove/peer sync, isolates identical messages, persists across reopen, enforces verified session, and keeps contact cards working',
      (tester) async {
        late ({
          OfflinePairingManager aliceMgr,
          OfflinePairingManager bobMgr,
          PeerSecuritySession aliceSess,
          PeerSecuritySession bobSess,
        }) pair;
        late ChatHistoryStore aliceHistory;
        late UserProfileStore aliceProfileStore;
        late ConversationPreview aliceConv;

        await tester.runAsync(() async {
          pair = await _createVerifiedPair();
          aliceHistory = ChatHistoryStore(inMemoryOnly: true);
          await aliceHistory.initialize();
          aliceConv = await aliceHistory.upsertTrustedPeer(
            pair.aliceSess.record,
            isOnline: true,
          );

          aliceProfileStore = UserProfileStore(inMemoryOnly: true);
          await aliceProfileStore.initialize();
          await aliceProfileStore.updateDetails(
            displayName: 'Alice Host',
            about: 'Acoustic Tester',
          );
        });

        final aliceTxWaves = <Float32List>[];
        final aliceRxAudio = _TestAudioService();
        final bobTxWaves = <Float32List>[];
        final bobRxAudio = _TestAudioService();

        final aliceCtrl = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => _CapturingDualAudio(
            sharedPlayedBuffers: aliceTxWaves,
            rxService: aliceRxAudio,
          ),
          securitySession: pair.aliceSess,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.15,
        );
        final bobCtrl = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => _CapturingDualAudio(
            sharedPlayedBuffers: bobTxWaves,
            rxService: bobRxAudio,
          ),
          securitySession: pair.bobSess,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.15,
        );
        final aliceSendCtrl = AcousticSendController(
          audioServiceFactory: () => _TestAudioService(),
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              key: const ValueKey('alice_chat_screen'),
              conversation: aliceConv,
              onBack: () {},
              securitySession: pair.aliceSess,
              textController: aliceCtrl,
              sendController: aliceSendCtrl,
              historyStore: aliceHistory,
              userProfileStore: aliceProfileStore,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Start listening on Alice so Alice can receive Bob's reactions & messages.
        await tester.tap(find.byKey(const ValueKey('ggwave_listen_toggle_button')));
        await tester.pumpAndSettle();
        final aliceCapture = aliceRxAudio.captureSessions.single;

        Future<void> waitForRealIo(bool Function() condition) async {
          await tester.runAsync(() async {
            for (int i = 0; i < 80; i++) {
              await aliceHistory.flushPersistence();
              if (condition()) break;
              await Future<void>.delayed(const Duration(milliseconds: 15));
            }
            await aliceHistory.flushPersistence();
          });
          await tester.pumpAndSettle();
        }

        // 1. Send TWO identical messages ("Echo") through Alice's ChatScreen UI.
        var sentGoal = 0;
        Future<void> sendChatMessageUi(String body) async {
          sentGoal++;
          await tester.enterText(find.byType(TextField), body);
          await tester.pump();
          await tester.tap(find.byTooltip('Send ChirpText'));
          await waitForRealIo(() {
            final cur = aliceHistory.messagesFor(aliceConv.id);
            return cur.length >= sentGoal &&
                cur[sentGoal - 1].deliveryState == MessageDeliveryState.sent &&
                cur[sentGoal - 1].protocolMessageKey != null;
          });
        }

        await sendChatMessageUi('Echo');
        await sendChatMessageUi('Echo');

        final msgs = aliceHistory.messagesFor(aliceConv.id);
        expect(msgs.length, equals(2));
        final m1 = msgs[0];
        final m2 = msgs[1];
        expect(m1.protocolMessageKey, isNotNull);
        expect(m2.protocolMessageKey, isNotNull);
        expect(m1.protocolMessageKey, isNot(equals(m2.protocolMessageKey)));

        // Deliver both identical "Echo" waves to Bob's controller so Bob learns both exact keys!
        expect(aliceTxWaves.length, equals(2));
        final bobReceived = <AcousticReceivedTextEvent>[];
        await tester.runAsync(() async {
          final bobSub = bobCtrl.receivedMessages.listen(bobReceived.add);
          addTearDown(bobSub.cancel);
          await bobCtrl.startListening();
          final bobCap = bobRxAudio.captureSessions.single;
          for (final w in aliceTxWaves) {
            await _feedWave(bobCap, w);
          }
          for (int i = 0; i < 40 && bobReceived.length < 2; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        expect(bobReceived.length, equals(2));
        expect(bobReceived[0].protocolMessageKey, equals(m1.protocolMessageKey));
        expect(bobReceived[1].protocolMessageKey, equals(m2.protocolMessageKey));

        // 2. Alice opens picker on m1 -> picker shows all 6 emojis -> taps 👍!
        aliceTxWaves.clear();
        await tester.tap(find.byKey(ValueKey('react_button_${m1.id}')));
        await tester.pumpAndSettle();
        expect(find.byKey(ValueKey('reaction_picker_${m1.id}')), findsOneWidget);
        for (final e in MessageReactionCodec.supportedEmojis) {
          expect(
            find.byKey(ValueKey('reaction_picker_${m1.id}_$e')),
            findsOneWidget,
          );
        }

        await tester.tap(find.byKey(ValueKey('reaction_picker_${m1.id}_👍')));
        await waitForRealIo(
          () => aliceHistory.messagesFor(aliceConv.id)[0].localReaction == '👍',
        );

        expect(aliceTxWaves.length, equals(1));
        expect(find.byKey(ValueKey('reaction_chip_${m1.id}_👍')), findsOneWidget);
        // Only m1 got 👍; identical m2 stayed untouched!
        expect(find.byKey(ValueKey('reaction_chip_${m2.id}_👍')), findsNothing);

        // Local chip must be highlighted cleanly via selected semantics & mint border.
        final chipSemantics = tester.getSemantics(
          find.byKey(ValueKey('reaction_chip_${m1.id}_👍')),
        );
        expect(chipSemantics.flagsCollection.isSelected, equals(Tristate.isTrue));

        // 3. Peer (Bob) reacts 👍 on m1 (count becomes 👍 2) and 🔥 ONLY on m2!
        await tester.runAsync(() async {
          bobTxWaves.clear();
          expect(
            (await bobCtrl.sendReaction(
              protocolMessageKey: bobReceived[0].protocolMessageKey!,
              emoji: '👍',
            )).succeeded,
            isTrue,
          );
          expect(
            (await bobCtrl.sendReaction(
              protocolMessageKey: bobReceived[1].protocolMessageKey!,
              emoji: '🔥',
            )).succeeded,
            isTrue,
          );
          for (final w in bobTxWaves) {
            await _feedWave(aliceCapture, w);
          }
        });
        await waitForRealIo(
          () => aliceHistory.messagesFor(aliceConv.id)[1].peerReaction == '🔥',
        );

        // m1 displays count "👍 2" (local + peer); m2 displays "🔥" (peer-only, not selected).
        expect(find.text('👍 2'), findsOneWidget);
        expect(find.byKey(ValueKey('reaction_chip_${m2.id}_🔥')), findsOneWidget);
        final m2ChipSemantics = tester.getSemantics(
          find.byKey(ValueKey('reaction_chip_${m2.id}_🔥')),
        );
        expect(m2ChipSemantics.flagsCollection.isSelected, equals(Tristate.isFalse));
        expect(find.textContaining('CDR1|'), findsNothing);

        // 4. Alice changes reaction on m1 from 👍 -> ❤️ via picker -> m1 now shows both ❤️ (local) and 👍 (peer)!
        await tester.tap(find.byKey(ValueKey('react_button_${m1.id}')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ValueKey('reaction_picker_${m1.id}_❤️')));
        await waitForRealIo(
          () => aliceHistory.messagesFor(aliceConv.id)[0].localReaction == '❤️',
        );

        expect(find.byKey(ValueKey('reaction_chip_${m1.id}_❤️')), findsOneWidget);
        expect(find.byKey(ValueKey('reaction_chip_${m1.id}_👍')), findsOneWidget);
        expect(find.text('👍 2'), findsNothing);
        expect(
          aliceHistory.messagesFor(aliceConv.id)[0].reactions,
          equals({'local': '❤️', 'peer': '👍'}),
        );

        // 5. Alice taps active ❤️ chip -> removes local reaction (only peer 👍 remains on m1).
        await tester.tap(find.byKey(ValueKey('reaction_chip_${m1.id}_❤️')));
        await waitForRealIo(
          () => aliceHistory.messagesFor(aliceConv.id)[0].localReaction == null,
        );

        expect(find.byKey(ValueKey('reaction_chip_${m1.id}_❤️')), findsNothing);
        expect(find.byKey(ValueKey('reaction_chip_${m1.id}_👍')), findsOneWidget);
        expect(
          aliceHistory.messagesFor(aliceConv.id)[0].reactions,
          equals({'peer': '👍'}),
        );

        // 6. Existing Contact Card flow stays completely unaffected alongside reactions!
        aliceTxWaves.clear();
        await tester.tap(find.byIcon(Icons.attach_file_rounded));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('attach_share_contact_chip')));
        await waitForRealIo(
          () => aliceHistory.messagesFor(aliceConv.id).length == 3,
        );
        expect(
          find.byKey(
            ValueKey('contact_card_preview_${aliceProfileStore.profile.chirpDropId}'),
          ),
          findsOneWidget,
        );

        // 7. Reopen chat history in a fresh ChatScreen -> reactions persist & render!
        final reopenedConv = aliceHistory.conversationById(aliceConv.id)!;
        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              key: const ValueKey('alice_reopened_screen'),
              conversation: reopenedConv,
              onBack: () {},
              securitySession: pair.aliceSess,
              textController: aliceCtrl,
              sendController: aliceSendCtrl,
              historyStore: aliceHistory,
              userProfileStore: aliceProfileStore,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(ValueKey('reaction_chip_${m1.id}_👍')), findsOneWidget);
        expect(find.byKey(ValueKey('reaction_chip_${m2.id}_🔥')), findsOneWidget);

        // 8. Unverified/Broadcast ChatScreen & legacy messages without protocolMessageKey
        //    must NOT allow sending reactions.
        const broadcastConv = ConversationPreview(
          id: ChatHistoryStore.localBroadcastConversationId,
          senderName: 'Acoustic Room',
          deviceName: 'Open Room',
          initials: 'AR',
          timeLabel: 'Now',
          lastMessage: '',
          isOutgoing: false,
          unreadCount: 0,
          isOnline: false,
          deviceKind: DeviceKind.laptop,
          gradientColors: [Color(0xFF70B9B3), Color(0xFF426A85)],
          isTrustedPeer: false,
        );
        final unverifiedCtrl = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => _TestAudioService(),
        );
        final legacyMsg = const ChatMessage(
          id: 'legacy_no_key',
          isSent: true,
          timeLabel: 'Now',
          deliveryState: MessageDeliveryState.sent,
          text: 'Legacy unkeyed msg',
          protocolMessageKey: null,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              key: const ValueKey('broadcast_no_reactions'),
              conversation: broadcastConv,
              onBack: () {},
              textController: unverifiedCtrl,
              sendController: AcousticSendController(
                audioServiceFactory: () => _TestAudioService(),
              ),
              initialMessages: [legacyMsg],
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(ChatMessageBubble), findsOneWidget);
        expect(find.byKey(const ValueKey('react_button_legacy_no_key')), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        aliceCtrl.dispose();
        bobCtrl.dispose();
        unverifiedCtrl.dispose();
        aliceSendCtrl.dispose();
      },
    );
  });
}

class _CapturingDualAudio implements AudioIoService {
  _CapturingDualAudio({
    required this.sharedPlayedBuffers,
    required this.rxService,
  });

  final List<Float32List> sharedPlayedBuffers;
  final _TestAudioService rxService;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => rxService.isCapturing;

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => rxService.isDisposed;

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    sharedPlayedBuffers.add(Float32List.fromList(samples));
    return AudioPlaybackResult(
      samplesPlayed: samples.length,
      sampleRate: format.sampleRate,
      channels: format.channels,
      duration: const Duration(milliseconds: 30),
    );
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) => rxService.startCapture(
    inputDeviceId: inputDeviceId,
    chunkFrames: chunkFrames,
  );

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) {
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async {}

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];
}
