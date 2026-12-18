import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/models/home_models.dart';
import 'package:chirpdrop/screens/chat_screen.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/chat/chat_history_store.dart';
import 'package:chirpdrop/services/discovery/acoustic_discovery_service.dart';
import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/profile/profile.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/contacts_devices_workspace.dart';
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

Float32List _concatSamples(List<Float32List> parts) {
  final total = parts.fold<int>(0, (sum, p) => sum + p.length);
  final out = Float32List(total);
  var offset = 0;
  for (final p in parts) {
    out.setAll(offset, p);
    offset += p.length;
  }
  return out;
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

  final aliceSess = await aliceMgr.openVerifiedSession(completed.peer.pairId);
  final bobSess = await bobMgr.openVerifiedSession(accepted.peer.pairId);
  return (
    aliceMgr: aliceMgr,
    bobMgr: bobMgr,
    aliceSess: aliceSess,
    bobSess: bobSess,
  );
}

Future<void> _feedWave(
  _TestCaptureSession capture,
  Float32List samples,
) async {
  final padded = _concatSamples([
    samples,
    Float32List(GgwaveConfig.samplesPerFrame * 6),
  ]);
  for (var off = 0; off < padded.length; off += 2048) {
    final end = math.min(off + 2048, padded.length);
    capture.emitChunk(padded.sublist(off, end));
  }
  await Future<void>.delayed(const Duration(milliseconds: 50));
}

void main() {
  group('ContactCardCodec & ContactCardPayload', () {
    test('encodes and parses CDC1|1| contact cards with full field limits', () {
      const payload = ContactCardPayload(
        chirpDropId: 'CD-CAFE-1234',
        displayName: 'Alice Nguyễn 🚀',
        about: 'Hardware lab • Acoustic contact',
      );

      final wire = ContactCardCodec.encode(payload);
      expect(wire, startsWith('CDC1|1|CAFE1234|'));
      expect(ContactCardCodec.isContactCardFrame(wire), isTrue);
      expect(ProfileShareCodec.isProfileShareFrame(wire), isFalse);

      final parsed = ContactCardCodec.tryParse(wire);
      expect(parsed, equals(payload));

      // Maximum allowed displayName (28 chars, <=40 B) and About (72 chars, <=96 B).
      final maxName = 'N' * UserProfileValidator.maxDisplayNameChars;
      final maxAbout = 'A' * UserProfileValidator.maxAboutChars;
      final maxWire = ContactCardCodec.encode(
        ContactCardPayload(
          chirpDropId: 'cd-0011-ffaa',
          displayName: maxName,
          about: maxAbout,
        ),
      );
      expect(
        utf8.encode(maxWire).length,
        lessThanOrEqualTo(ContactCardCodec.maxWireUtf8Bytes),
      );
      final parsedMax = ContactCardCodec.tryParse(maxWire);
      expect(parsedMax?.chirpDropId, equals('CD-0011-FFAA'));
      expect(parsedMax?.displayName, equals(maxName));
      expect(parsedMax?.about, equals(maxAbout));
    });

    test('sanitizes pipe delimiters and unsafe characters while keeping CDUP separate', () {
      final profile = UserProfileRecord(
        chirpDropId: 'CD-DEAD-BEEF',
        displayName: 'Alice | Lab\nHost',
        about: 'Field 1 | Field 2\tReady',
        photoPath: '/tmp/avatar.png',
        updatedAtUtc: DateTime.utc(2026, 12, 17),
      );

      final contactWire = ContactCardCodec.encodeProfile(profile);
      final profileWire = ProfileShareCodec.encode(profile);

      expect(ContactCardCodec.isContactCardFrame(contactWire), isTrue);
      expect(ContactCardCodec.isContactCardFrame(profileWire), isFalse);
      expect(ProfileShareCodec.isProfileShareFrame(profileWire), isTrue);
      expect(ProfileShareCodec.isProfileShareFrame(contactWire), isFalse);

      final parsed = ContactCardCodec.tryParse(contactWire);
      expect(parsed, isNotNull);
      expect(parsed!.chirpDropId, equals('CD-DEAD-BEEF'));
      expect(parsed.displayName, equals('Alice LabHost'));
      expect(parsed.about, equals('Field 1 Field 2Ready'));
      expect(contactWire, isNot(contains('avatar.png')));
    });

    test('rejects malformed, wrong-version, control-char, and oversized payloads', () {
      // Malformed structure / versions / IDs.
      expect(ContactCardCodec.tryParse(''), isNull);
      expect(ContactCardCodec.tryParse('CDUP|1|CAFE1234|Alice|Hi'), isNull);
      expect(ContactCardCodec.tryParse('CDC1|2|CAFE1234|Alice|Hi'), isNull);
      expect(ContactCardCodec.tryParse('CDC1|1|CAFE1234|Alice'), isNull);
      expect(ContactCardCodec.tryParse('CDC1|1|CAFE1234|Alice|Extra|Pipe'), isNull);
      expect(ContactCardCodec.tryParse('CDC1|1|INVALID!|Alice|Hi'), isNull);
      expect(ContactCardCodec.tryParse('CDC1|1|CAFE1234|   |Hi'), isNull);

      // Control characters.
      expect(ContactCardCodec.tryParse('CDC1|1|CAFE1234|Alice\n|Hi'), isNull);
      expect(ContactCardCodec.tryParse('CDC1|1|CAFE1234|Alice|Hi\x00'), isNull);
      expect(ContactCardCodec.tryParse('CDC1|1|CAFE1234|Alice|Hi\x7F'), isNull);

      // Oversized UTF-8 name (>40 B, even with <28 characters) and About (>96 B).
      final overNameBytes = '🚀' * 11; // 44 UTF-8 bytes
      expect(
        ContactCardCodec.tryParse('CDC1|1|CAFE1234|$overNameBytes|Hi'),
        isNull,
      );
      final overAboutBytes = '🚀' * 25; // 100 UTF-8 bytes
      expect(
        ContactCardCodec.tryParse('CDC1|1|CAFE1234|Alice|$overAboutBytes'),
        isNull,
      );

      // Oversized wire (>153 UTF-8 bytes).
      final overChars = 'CDC1|1|CAFE1234|Alice|${'X' * 140}';
      expect(ContactCardCodec.tryParse(overChars), isNull);

      // Invalid encode inputs throw FormatException.
      expect(
        () => ContactCardCodec.encode(
          const ContactCardPayload(
            chirpDropId: 'BAD-ID',
            displayName: 'Alice',
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => ContactCardCodec.encode(
          const ContactCardPayload(
            chirpDropId: 'CD-CAFE-1234',
            displayName: '   ',
          ),
        ),
        throwsFormatException,
      );
    });
  });

  group('SavedContactRecord & ContactBookStore', () {
    test('serializes records without cryptographic keys or pairing credentials', () {
      final ts = DateTime.utc(2026, 12, 17, 10, 30, 0);
      final record = SavedContactRecord(
        chirpDropId: 'CD-1122-3344',
        displayName: 'Bob',
        about: 'Studio laptop',
        savedAtUtc: ts,
        sourcePairId: 42,
      );

      final jsonMap = record.toJson();
      expect(jsonMap.keys, unorderedEquals([
        'chirpDropId',
        'displayName',
        'about',
        'savedAtUtc',
        'sourcePairId',
      ]));
      expect(jsonMap.containsKey('rootKey'), isFalse);
      expect(jsonMap.containsKey('peerPublicKey'), isFalse);
      expect(jsonMap.containsKey('sasCode'), isFalse);
      expect(jsonMap.containsKey('isVerified'), isFalse);

      final parsed = SavedContactRecord.fromJson(jsonMap);
      expect(parsed, isNotNull);
      expect(parsed!.chirpDropId, equals('CD-1122-3344'));
      expect(parsed.displayName, equals('Bob'));
      expect(parsed.about, equals('Studio laptop'));
      expect(parsed.savedAtUtc, equals(ts));
      expect(parsed.sourcePairId, equals(42));

      // Rejects invalid JSON entries safely.
      expect(SavedContactRecord.fromJson('not-a-map'), isNull);
      expect(
        SavedContactRecord.fromJson({'chirpDropId': 'BAD', 'displayName': 'X'}),
        isNull,
      );
      expect(
        SavedContactRecord.fromJson({
          'chirpDropId': 'CD-1122-3344',
          'displayName': '   ',
        }),
        isNull,
      );
    });

    test('deduplicates by normalized ChirpDrop ID and supports update, search & delete in memory', () async {
      final store = ContactBookStore(inMemoryOnly: true);
      await store.initialize();
      expect(store.isInitialized, isTrue);
      expect(store.count, equals(0));

      await store.upsertFromPayload(
        const ContactCardPayload(
          chirpDropId: 'cd-aabb-ccdd',
          displayName: 'Alice',
          about: 'First note',
        ),
        sourcePairId: 7,
      );
      // Same peer ID in compact lowercase form must update instead of duplicating.
      await store.saveContact(
        chirpDropId: 'aabbccdd',
        displayName: 'Alice Updated',
        about: 'Acoustic relay',
      );
      await store.saveContact(
        chirpDropId: 'CD-9988-7766',
        displayName: 'Zara',
        about: 'Field phone',
      );

      expect(store.count, equals(2));
      final alice = store.findByChirpDropId('AABBCCDD');
      expect(alice, isNotNull);
      expect(alice!.chirpDropId, equals('CD-AABB-CCDD'));
      expect(alice.displayName, equals('Alice Updated'));
      expect(alice.about, equals('Acoustic relay'));
      expect(alice.sourcePairId, equals(7));

      // Update existing contact explicitly.
      final missing = await store.updateContact(
        chirpDropId: 'CD-0000-0000',
        displayName: 'Nobody',
      );
      expect(missing, isNull);

      final updatedZara = await store.updateContact(
        chirpDropId: '99887766',
        displayName: 'Zara K.',
        about: 'Updated phone',
      );
      expect(updatedZara?.displayName, equals('Zara K.'));

      // Search by name, formatted/compact ID, and about text.
      expect(store.search('alice').map((c) => c.chirpDropId), ['CD-AABB-CCDD']);
      expect(store.search('99887766').map((c) => c.chirpDropId), ['CD-9988-7766']);
      expect(store.search('acoustic').map((c) => c.chirpDropId), ['CD-AABB-CCDD']);
      expect(store.search('').length, equals(2));

      // Delete normalized ID.
      expect(await store.deleteContact('cd-aabb-ccdd'), isTrue);
      expect(await store.deleteContact('cd-aabb-ccdd'), isFalse);
      expect(store.contains('CD-AABB-CCDD'), isFalse);
      expect(store.count, equals(1));
    });

    test('persists atomically to chirpdrop_saved_contacts.json across restarts without conferring device trust', () async {
      final tempDir = await Directory.systemTemp.createTemp('chirp_contacts_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final pairingMgr = OfflinePairingManager(
        storage: MemorySecureKeyStorage(),
        localDeviceName: 'LocalPC',
      );
      await pairingMgr.initialize();

      final store = ContactBookStore(storageDirectory: tempDir);
      await store.initialize();
      await store.upsertFromPayload(
        const ContactCardPayload(
          chirpDropId: 'CD-4455-6677',
          displayName: 'Carol',
          about: 'Desk speaker node',
        ),
        sourcePairId: 99,
      );
      await store.saveContact(
        chirpDropId: 'CD-8899-0011',
        displayName: 'Dan',
        about: 'Portable node',
      );
      await store.flushPersistence();

      final persistedFile = File(
        '${tempDir.path}${Platform.pathSeparator}chirpdrop_saved_contacts.json',
      );
      final tmpFile = File('${persistedFile.path}.tmp');
      expect(await persistedFile.exists(), isTrue);
      expect(await tmpFile.exists(), isFalse);

      // Saving contacts never creates trusted or pending device pairings.
      expect(pairingMgr.trustedPeers, isEmpty);
      expect(pairingMgr.pendingUnverifiedPeers, isEmpty);

      // Restart store from same directory.
      final reloaded = ContactBookStore(storageDirectory: tempDir);
      await reloaded.initialize();
      expect(reloaded.count, equals(2));
      expect(reloaded.findByChirpDropId('CD-4455-6677')?.displayName, 'Carol');
      expect(reloaded.findByChirpDropId('CD-4455-6677')?.sourcePairId, 99);
      expect(reloaded.findByChirpDropId('CD-8899-0011')?.displayName, 'Dan');

      // Delete persists across next restart as well.
      expect(await reloaded.deleteContact('CD-4455-6677'), isTrue);
      final reloadedAfterDelete = ContactBookStore(storageDirectory: tempDir);
      await reloadedAfterDelete.initialize();
      expect(reloadedAfterDelete.count, equals(1));
      expect(reloadedAfterDelete.contains('CD-4455-6677'), isFalse);
      expect(reloadedAfterDelete.contains('CD-8899-0011'), isTrue);
    });
  });

  group('AcousticTextController Contact Exchange integration', () {
    final codec = NativeGgwaveCodec();

    test(
      'verified peer sends encrypted single-frame & multi-chunk contact cards and keeps text/CDUP intact',
      () async {
        final pair = await _createVerifiedPair();
        final contactBook = ContactBookStore(inMemoryOnly: true);
        await contactBook.initialize();

        final txBuffers = <Float32List>[];
        final rxAudio = _TestAudioService();
        final receivedTexts = <AcousticReceivedTextEvent>[];
        final streamCards = <AcousticReceivedContactCardEvent>[];
        final callbackCards = <AcousticReceivedContactCardEvent>[];

        final sender = AcousticTextController(
          codec: codec,
          audioServiceFactory: () =>
              _TestAudioService(sharedPlayedBuffers: txBuffers),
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
          onContactCardReceived: callbackCards.add,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.15,
        );
        addTearDown(() {
          sender.dispose();
          receiver.dispose();
        });

        final textSub = receiver.receivedMessages.listen(receivedTexts.add);
        final cardSub = receiver.receivedContactCards.listen(streamCards.add);
        addTearDown(() async {
          await textSub.cancel();
          await cardSub.cancel();
        });

        expect(await receiver.startListening(), isTrue);
        final capture = rxAudio.captureSessions.single;

        // 1. Short contact card (<= 71 B) uses 1 encrypted CD2 frame and emits ONLY on contact card channel.
        const shortCard = ContactCardPayload(
          chirpDropId: 'CD-CAFE-1234',
          displayName: 'Alice',
          about: 'Lab PC',
        );
        expect(
          utf8.encode(ContactCardCodec.encode(shortCard)).length,
          lessThanOrEqualTo(EncryptedPacketCodec.ggwaveMaxPlaintextUtf8Bytes),
        );
        final shortRes = await sender.sendContactCard(shortCard);
        expect(shortRes.succeeded, isTrue);
        expect(txBuffers.length, equals(1));

        await _feedWave(capture, txBuffers.single);
        expect(streamCards.length, equals(1));
        expect(callbackCards.length, equals(1));
        expect(streamCards.single.contactCard, equals(shortCard));
        expect(streamCards.single.pairId, equals(pair.bobSess.pairId));
        expect(receivedTexts, isEmpty);
        expect(receiver.receivedCount, equals(0));
        expect(receiver.receivedContactCardCount, equals(1));
        // Receiving never auto-saves contacts or alters pairing trust.
        expect(contactBook.count, equals(0));
        expect(pair.bobMgr.trustedPeers.length, equals(1));

        // 2. Multi-chunk contact card (> 71 B) automatically splits via CDT1 + CD2 and reassembles cleanly.
        txBuffers.clear();
        const longCard = ContactCardPayload(
          chirpDropId: 'CD-BEEF-9876',
          displayName: 'Alice Field Node 🚀',
          about:
              'Acoustic transceiver operator at Station 4 • Full multi-chunk bio test!',
        );
        expect(
          utf8.encode(ContactCardCodec.encode(longCard)).length,
          greaterThan(EncryptedPacketCodec.ggwaveMaxPlaintextUtf8Bytes),
        );
        final longRes = await sender.sendContactCard(longCard);
        expect(longRes.succeeded, isTrue);
        expect(txBuffers.length, greaterThanOrEqualTo(2));

        for (final buf in txBuffers) {
          await _feedWave(capture, buf);
        }
        expect(streamCards.length, equals(2));
        expect(callbackCards.length, equals(2));
        expect(streamCards.last.contactCard, equals(longCard));
        // Wire frames never leak as ordinary chat text.
        expect(receivedTexts, isEmpty);
        expect(receiver.receivedCount, equals(0));
        expect(receiver.receivedContactCardCount, equals(2));

        // 3. Normal chat text and CDUP profile sharing remain completely compatible.
        txBuffers.clear();
        final textRes = await sender.sendText('Regular chat ping 🔐');
        expect(textRes.succeeded, isTrue);
        await _feedWave(capture, txBuffers.single);
        expect(receivedTexts.map((e) => e.text).toList(), [
          'Regular chat ping 🔐',
        ]);

        txBuffers.clear();
        final profile = UserProfileRecord(
          chirpDropId: 'CD-CAFE-1234',
          displayName: 'Alice Profile',
          about: 'Silent sync',
          updatedAtUtc: DateTime.utc(2026, 12, 17),
        );
        final profileRes = await sender.sendProfileUpdate(profile);
        expect(profileRes.succeeded, isTrue);
        await _feedWave(capture, txBuffers.single);
        expect(receivedTexts.length, equals(2));
        expect(ProfileShareCodec.isProfileShareFrame(receivedTexts.last.text), isTrue);
        expect(streamCards.length, equals(2));
      },
    );

    test(
      'rejects unverified sessions, unencrypted contact cards, and malformed CDC1 frames',
      () async {
        final pair = await _createVerifiedPair();
        final txBuffers = <Float32List>[];
        final rxAudioOpen = _TestAudioService();
        final rxAudioEncrypted = _TestAudioService();

        // A. TX rejects null or unverified PeerSecuritySession.
        final noSessionSender = AcousticTextController(
          codec: codec,
          audioServiceFactory: () =>
              _TestAudioService(sharedPlayedBuffers: txBuffers),
        );
        final noSessRes = await noSessionSender.sendContactCard(
          const ContactCardPayload(
            chirpDropId: 'CD-1111-2222',
            displayName: 'Alice',
          ),
        );
        expect(noSessRes.succeeded, isFalse);
        expect(txBuffers, isEmpty);
        noSessionSender.dispose();

        // Revoke verification on Alice's session and ensure TX refuses.
        final verifiedAliceRecord = pair.aliceSess.record;
        await pair.aliceMgr.restorePeerRecord(
          verifiedAliceRecord.copyWith(isVerified: false),
        );
        final unverifiedSender = AcousticTextController(
          codec: codec,
          audioServiceFactory: () =>
              _TestAudioService(sharedPlayedBuffers: txBuffers),
          securitySession: pair.aliceSess,
          requireEncryption: true,
        );
        final unverifiedTxRes = await unverifiedSender.sendContactCard(
          const ContactCardPayload(
            chirpDropId: 'CD-1111-2222',
            displayName: 'Alice',
          ),
        );
        expect(unverifiedTxRes.succeeded, isFalse);
        expect(txBuffers, isEmpty);
        unverifiedSender.dispose();

        // Restore Alice verification for sealing malformed / session-revocation tests.
        await pair.aliceMgr.restorePeerRecord(verifiedAliceRecord);
        final aliceSender = AcousticTextController(
          codec: codec,
          audioServiceFactory: () =>
              _TestAudioService(sharedPlayedBuffers: txBuffers),
          securitySession: pair.aliceSess,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.15,
        );
        addTearDown(aliceSender.dispose);

        // B. Open (unencrypted) receiver must reject plaintext CDC1 cards (single & chunked)
        //    and must NEVER emit them to receivedMessages or receivedContactCards.
        final openTexts = <AcousticReceivedTextEvent>[];
        final openCards = <AcousticReceivedContactCardEvent>[];
        final openReceiver = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => rxAudioOpen,
          requireEncryption: false,
        );
        final openTextSub = openReceiver.receivedMessages.listen(openTexts.add);
        final openCardSub = openReceiver.receivedContactCards.listen(openCards.add);
        addTearDown(() async {
          await openTextSub.cancel();
          await openCardSub.cancel();
          openReceiver.dispose();
        });

        expect(await openReceiver.startListening(), isTrue);
        final openCapture = rxAudioOpen.captureSessions.single;
        final rawPlainCardWave = codec.encodeText('CDC1|1|CAFE1234|Spoofed|NoKey');
        await _feedWave(openCapture, rawPlainCardWave);
        expect(openCards, isEmpty);
        expect(openTexts, isEmpty);
        expect(openReceiver.unauthenticatedMessageCount, equals(1));

        // Plaintext multi-chunk CDT1 carrying CDC1 must also be rejected cleanly.
        final chunkedPlainCard = TextChunkingCodec.encodeMessage(
          'CDC1|1|CAFE1234|Spoofed Multi-Chunk User|Attempted unencrypted card injection past 71B!',
          maxChunkBytes: 71,
        );
        expect(chunkedPlainCard.isChunked, isTrue);
        for (final frame in chunkedPlainCard.frames) {
          await _feedWave(openCapture, codec.encodeText(frame));
        }
        expect(openCards, isEmpty);
        expect(openTexts, isEmpty);
        expect(openReceiver.unauthenticatedMessageCount, equals(2));

        // C. Verified encrypted receiver rejects encrypted malformed CDC1 frames & revoked sessions.
        final encTexts = <AcousticReceivedTextEvent>[];
        final encCards = <AcousticReceivedContactCardEvent>[];
        final encReceiver = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => rxAudioEncrypted,
          securitySession: pair.bobSess,
          requireEncryption: true,
        );
        final encTextSub = encReceiver.receivedMessages.listen(encTexts.add);
        final encCardSub = encReceiver.receivedContactCards.listen(encCards.add);
        addTearDown(() async {
          await encTextSub.cancel();
          await encCardSub.cancel();
          encReceiver.dispose();
        });

        expect(await encReceiver.startListening(), isTrue);
        final encCapture = rxAudioEncrypted.captureSessions.single;

        // Send encrypted malformed CDC1 frame via sendText (missing/bad fields).
        txBuffers.clear();
        final badRes = await aliceSender.sendText('CDC1|9|BADID|Alice|BadVersion');
        expect(badRes.succeeded, isTrue);
        await _feedWave(encCapture, txBuffers.single);
        expect(encCards, isEmpty);
        expect(encTexts, isEmpty);
        expect(encReceiver.corruptedFrameCount, equals(1));

        // Send valid encrypted CDC1 while Bob's session becomes unverified -> rejected!
        txBuffers.clear();
        final validRes = await aliceSender.sendContactCard(
          const ContactCardPayload(
            chirpDropId: 'CD-CAFE-1234',
            displayName: 'Alice',
          ),
        );
        expect(validRes.succeeded, isTrue);
        final verifiedBobRecord = pair.bobSess.record;
        await pair.bobMgr.restorePeerRecord(
          verifiedBobRecord.copyWith(isVerified: false),
        );
        await _feedWave(encCapture, txBuffers.single);
        expect(encCards, isEmpty);
        expect(encTexts, isEmpty);
        expect(encReceiver.unauthenticatedMessageCount, equals(1));
      },
    );
  });

  group('Contact Exchange UI integration', () {
    final codec = NativeGgwaveCodec();

    testWidgets(
      'sends local contact card via shelf, previews incoming cards, saves & updates without granting trust',
      (tester) async {
        late ({
          OfflinePairingManager aliceMgr,
          OfflinePairingManager bobMgr,
          PeerSecuritySession aliceSess,
          PeerSecuritySession bobSess,
        }) pair;
        late UserProfileStore aliceProfileStore;
        late UserProfileStore bobProfileStore;
        late ContactBookStore bobContactBook;
        late ChatHistoryStore aliceHistory;
        late ChatHistoryStore bobHistory;
        late ConversationPreview aliceConvForBob;
        late ConversationPreview bobConvForAlice;

        await tester.runAsync(() async {
          pair = await _createVerifiedPair();
          aliceProfileStore = UserProfileStore(inMemoryOnly: true);
          await aliceProfileStore.initialize();
          await aliceProfileStore.updateDetails(
            displayName: 'Alice Local',
            about: 'Acoustic Relay Host',
          );

          bobProfileStore = UserProfileStore(inMemoryOnly: true);
          await bobProfileStore.initialize();
          await bobProfileStore.updateDetails(
            displayName: 'Bob Peer',
            about: 'Android Node',
          );

          bobContactBook = ContactBookStore(inMemoryOnly: true);
          await bobContactBook.initialize();

          aliceHistory = ChatHistoryStore(inMemoryOnly: true);
          await aliceHistory.initialize();
          aliceConvForBob = await aliceHistory.upsertTrustedPeer(
            pair.aliceSess.record,
            isOnline: true,
          );

          bobHistory = ChatHistoryStore(inMemoryOnly: true);
          await bobHistory.initialize();
          bobConvForAlice = await bobHistory.upsertTrustedPeer(
            pair.bobSess.record,
            isOnline: true,
          );
        });

        final aliceTxBuffers = <Float32List>[];
        final bobTxBuffers = <Float32List>[];
        final bobRxAudio = _TestAudioService();

        final aliceTextController = AcousticTextController(
          codec: codec,
          audioServiceFactory: () =>
              _TestAudioService(sharedPlayedBuffers: aliceTxBuffers),
          securitySession: pair.aliceSess,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.15,
        );
        final bobTextController = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => bobRxAudio,
          securitySession: pair.bobSess,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.15,
        );
        final aliceSendController = AcousticSendController(
          audioServiceFactory: () => _TestAudioService(),
        );
        final bobSendController = AcousticSendController(
          audioServiceFactory: () => _TestAudioService(),
        );

        // 1. Sender ChatScreen (Alice): open attachment shelf & tap Share Contact.
        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              key: const ValueKey('alice_chat'),
              conversation: aliceConvForBob,
              onBack: () {},
              securitySession: pair.aliceSess,
              textController: aliceTextController,
              sendController: aliceSendController,
              historyStore: aliceHistory,
              userProfileStore: aliceProfileStore,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Open attachment tray -> verify Share Contact chip is shown for verified peer.
        await tester.tap(find.byIcon(Icons.attach_file_rounded));
        await tester.pumpAndSettle();
        final shareChip = find.byKey(const ValueKey('attach_share_contact_chip'));
        expect(shareChip, findsOneWidget);

        await tester.tap(shareChip);
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        });
        await tester.pumpAndSettle();

        expect(aliceTxBuffers.length, greaterThanOrEqualTo(1));
        expect(find.text('Alice Local'), findsWidgets);
        expect(find.text(aliceProfileStore.profile.chirpDropId), findsOneWidget);
        expect(find.textContaining('CDC1|'), findsNothing);

        // 2. Receiver ChatScreen (Bob): start listening, feed Alice's encrypted contact wave.
        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              key: const ValueKey('bob_chat'),
              conversation: bobConvForAlice,
              onBack: () {},
              securitySession: pair.bobSess,
              textController: bobTextController,
              sendController: bobSendController,
              historyStore: bobHistory,
              userProfileStore: bobProfileStore,
              contactBookStore: bobContactBook,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('ggwave_listen_toggle_button')));
        await tester.pumpAndSettle();
        final bobCapture = bobRxAudio.captureSessions.single;

        await tester.runAsync(() async {
          for (final wave in aliceTxBuffers) {
            await _feedWave(bobCapture, wave);
          }
        });
        await tester.pumpAndSettle();

        // Card is displayed with details & Save Contact button, NOT raw text, NOT auto-saved!
        final aliceId = aliceProfileStore.profile.chirpDropId;
        expect(find.byKey(ValueKey('contact_card_preview_$aliceId')), findsOneWidget);
        expect(find.text('Alice Local'), findsOneWidget);
        expect(find.text(aliceId), findsOneWidget);
        expect(find.text('Acoustic Relay Host'), findsOneWidget);
        expect(find.textContaining('CDC1|'), findsNothing);
        expect(bobContactBook.count, equals(0));

        final saveBtn = find.byKey(ValueKey('save_contact_button_$aliceId'));
        expect(saveBtn, findsOneWidget);
        expect(find.text('Save Contact'), findsOneWidget);

        // Tap Save Contact -> saved to ContactBookStore, button flips to Saved, trust unchanged.
        await tester.tap(saveBtn);
        await tester.runAsync(() async {
          await bobContactBook.flushPersistence();
        });
        await tester.pumpAndSettle();

        expect(bobContactBook.count, equals(1));
        expect(bobContactBook.findByChirpDropId(aliceId)?.displayName, 'Alice Local');
        expect(find.text('Saved'), findsOneWidget);
        expect(find.text('Save Contact'), findsNothing);
        expect(pair.bobMgr.trustedPeers.length, equals(1));

        // 3. Receive updated contact card for same ChirpDrop ID -> shows Update Contact.
        const updatedBobContact = ContactCardPayload(
          chirpDropId: 'CD-9999-8888',
          displayName: 'Bob Friend',
          about: 'Old Studio',
        );
        await tester.runAsync(() async {
          await bobContactBook.upsertFromPayload(updatedBobContact);
        });

        final changedPeerSender = AcousticTextController(
          codec: codec,
          audioServiceFactory: () =>
              _TestAudioService(sharedPlayedBuffers: bobTxBuffers),
          securitySession: pair.aliceSess,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.15,
        );
        await tester.runAsync(() async {
          await changedPeerSender.sendContactCard(
            const ContactCardPayload(
              chirpDropId: 'CD-9999-8888',
              displayName: 'Bob Friend Updated',
              about: 'New Studio Room',
            ),
          );
          for (final wave in bobTxBuffers) {
            await _feedWave(bobCapture, wave);
          }
        });
        await tester.pumpAndSettle();

        expect(find.text('Update Contact'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('save_contact_button_CD-9999-8888')));
        await tester.runAsync(() async {
          await bobContactBook.flushPersistence();
        });
        await tester.pumpAndSettle();

        expect(
          bobContactBook.findByChirpDropId('CD-9999-8888')?.displayName,
          'Bob Friend Updated',
        );
        expect(
          bobContactBook.findByChirpDropId('CD-9999-8888')?.about,
          'New Studio Room',
        );
        expect(find.text('Update Contact'), findsNothing);
        expect(find.text('Saved'), findsNWidgets(2));

        // 4. Unverified Broadcast Room does NOT expose Share Contact chip.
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
        final unverifiedTextCtrl = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => _TestAudioService(),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              key: const ValueKey('broadcast_chat'),
              conversation: broadcastConv,
              onBack: () {},
              textController: unverifiedTextCtrl,
              sendController: AcousticSendController(
                audioServiceFactory: () => _TestAudioService(),
              ),
              userProfileStore: aliceProfileStore,
              contactBookStore: bobContactBook,
            ),
          ),
        );
        await tester.pumpAndSettle(const Duration(seconds: 5));
        await tester.tap(find.byIcon(Icons.attach_file_rounded));
        await tester.pumpAndSettle();
        expect(find.text('Send File'), findsOneWidget);
        expect(find.byKey(const ValueKey('attach_share_contact_chip')), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        aliceTextController.dispose();
        bobTextController.dispose();
        changedPeerSender.dispose();
        unverifiedTextCtrl.dispose();
        aliceSendController.dispose();
        bobSendController.dispose();
      },
    );

    testWidgets(
      'ContactsDevicesWorkspace displays Saved Contacts labeled Not paired with search and delete',
      (tester) async {
        late OfflinePairingManager mgr;
        late PeerSecuritySession trustedSess;
        late ContactBookStore contactBook;

        await tester.runAsync(() async {
          final pair = await _createVerifiedPair();
          mgr = pair.bobMgr;
          trustedSess = pair.bobSess;
          contactBook = ContactBookStore(inMemoryOnly: true);
          await contactBook.initialize();
          await contactBook.saveContact(
            chirpDropId: 'CD-1111-AAAA',
            displayName: 'Carol Field',
            about: 'Outdoor hydrophone test',
          );
          await contactBook.saveContact(
            chirpDropId: 'CD-2222-BBBB',
            displayName: 'Dave Studio',
            about: 'Desk reference rig',
          );
        });

        final discovery = AcousticDiscoveryService(
          codec: codec,
          audioServiceFactory: () => _TestAudioService(),
          localDeviceName: 'BobPhone',
          trustedPeersProvider: () => mgr.trustedPeers,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: Scaffold(
              backgroundColor: ChirpColors.canvas,
              body: ContactsDevicesWorkspace(
                discoveryService: discovery,
                trustedPeers: mgr.trustedPeers,
                pendingPeers: mgr.pendingUnverifiedPeers,
                searchQuery: '',
                contactBookStore: contactBook,
                onToggleScanning: () {},
                onBroadcastPing: () {},
                onOpenPairDialog: () {},
                onOpenPeerChat: (_) {},
                onUnpairPeer: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Scroll to Saved Contacts section & verify both saved cards + "Not paired" labels.
        final searchField = find.byKey(
          const ValueKey('saved_contacts_search_field'),
        );
        await tester.scrollUntilVisible(
          searchField,
          240,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        expect(find.text('Saved Contacts'), findsOneWidget);
        expect(find.text('2 saved'), findsOneWidget);
        expect(find.text('Carol Field'), findsOneWidget);
        expect(find.text('Dave Studio'), findsOneWidget);
        expect(find.text('Not paired'), findsNWidgets(2));

        // Search filters saved contacts cleanly without affecting Trusted Devices.
        await tester.enterText(searchField, 'hydrophone');
        await tester.pumpAndSettle();
        expect(find.text('Carol Field'), findsOneWidget);
        expect(find.text('Dave Studio'), findsNothing);
        expect(find.text('1 saved'), findsOneWidget);

        // Clear search -> both return.
        await tester.tap(find.byKey(const ValueKey('saved_contacts_search_clear')));
        await tester.pumpAndSettle();
        expect(find.text('Dave Studio'), findsOneWidget);

        // Delete Carol -> removed from ContactBookStore, Dave stays, trusted device stays!
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('delete_saved_contact_CD-1111-AAAA')),
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(
          find.byKey(const ValueKey('delete_saved_contact_CD-1111-AAAA')),
        );
        await tester.pumpAndSettle();

        expect(contactBook.count, equals(1));
        expect(contactBook.contains('CD-1111-AAAA'), isFalse);
        expect(contactBook.contains('CD-2222-BBBB'), isTrue);
        expect(find.text('Carol Field'), findsNothing);
        expect(find.text('Dave Studio'), findsOneWidget);
        // Cryptographic device pairing remains completely intact.
        expect(mgr.trustedPeers.length, equals(1));
        expect(mgr.trustedPeers.single.pairId, equals(trustedSess.pairId));

        await tester.pumpWidget(const SizedBox.shrink());
        discovery.dispose();
        contactBook.dispose();
      },
    );
  });
}
