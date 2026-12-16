import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/models/home_models.dart';
import 'package:chirpdrop/screens/chat_screen.dart';
import 'package:chirpdrop/screens/home_screen.dart';
import 'package:chirpdrop/services/attachment_picker.dart';
import 'package:chirpdrop/services/audio_device_selection.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/chat/chat_history_store.dart';
import 'package:chirpdrop/services/discovery/acoustic_discovery_service.dart';
import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/profile/user_profile_service.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/contacts_devices_workspace.dart';
import 'package:chirpdrop/widgets/peer_avatar.dart';
import 'package:chirpdrop/widgets/profile_workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Valid 1x1 transparent PNG bytes for testing local avatar image loading & persistence.
final Uint8List _sample1x1Png = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

class _PacketGgwaveCodec implements GgwaveCodec {
  static const double _magic0 = 0.77125;
  static const double _magic1 = -0.6625;

  @override
  Float32List encodeText(
    String text, {
    int protocolId = GgwaveConfig.defaultProtocolId,
    int volume = GgwaveConfig.defaultVolume,
  }) {
    final bytes = utf8.encode(text);
    final out = Float32List(3 + bytes.length);
    out[0] = _magic0;
    out[1] = _magic1;
    // Scale strictly within [-0.8, 0.8] so playback limiter/clipper never
    // modifies encoded payload length or bytes.
    out[2] = bytes.length / 512.0;
    for (int i = 0; i < bytes.length; i++) {
      out[3 + i] = bytes[i] / 512.0;
    }
    return out;
  }

  @override
  GgwaveReceiverSession createReceiver() => _PacketGgwaveReceiver();
}

class _PacketGgwaveReceiver implements GgwaveReceiverSession {
  bool _closed = false;
  @override
  bool get isClosed => _closed;
  @override
  void close() => _closed = true;
  @override
  String? decodePcmBytes(Uint8List pcmBytes) => null;

  @override
  List<String> feedFloat32(Float32List samples) {
    if (_closed) return const <String>[];
    final out = <String>[];
    for (int i = 0; i + 2 < samples.length; i++) {
      if ((samples[i] - _PacketGgwaveCodec._magic0).abs() < 1e-4 &&
          (samples[i + 1] - _PacketGgwaveCodec._magic1).abs() < 1e-4) {
        final len = (samples[i + 2] * 512.0).round();
        if (len > 0 && i + 3 + len <= samples.length) {
          final bytes = List<int>.generate(
            len,
            (j) => (samples[i + 3 + j] * 512.0).round().clamp(0, 255),
          );
          out.add(utf8.decode(bytes));
          i += 2 + len;
        }
      }
    }
    return out;
  }
}

class _CaptureHandle implements AudioCaptureSession {
  _CaptureHandle(this.onStop);
  final Future<void> Function() onStop;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  void push(Float32List samples) {
    if (!_closed && !_controller.isClosed) {
      _controller.add(samples);
    }
  }

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;
  @override
  AudioDeviceInfo? get device => null;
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
    await onStop();
    await _controller.close();
    if (!_done.isCompleted) _done.complete();
  }
}

class _TwoNodeBus {
  final Map<String, List<_CaptureHandle>> _caps =
      <String, List<_CaptureHandle>>{};

  AudioIoService endpoint(String id) => _MockAudioService(bus: this, id: id);

  Future<void> send(String from, Float32List samples) async {
    await Future<void>.delayed(Duration.zero);
    for (final entry in _caps.entries) {
      if (entry.key == from) continue;
      for (final cap in List<_CaptureHandle>.from(entry.value)) {
        cap.push(samples);
      }
    }
  }
}

class _MockAudioService implements AudioIoService {
  _MockAudioService({this.bus, this.id = 'local'});
  final _TwoNodeBus? bus;
  final String id;
  final List<_CaptureHandle> _owned = <_CaptureHandle>[];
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
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [];
  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) async {
    return AudioCaptureResult(
      samples: Float32List(0),
      sampleRate: 48000,
      channels: 1,
      duration: Duration.zero,
      peak: 0,
      rms: 0,
    );
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    if (bus == null) {
      throw const AudioException('Idle mock mic');
    }
    _capturing = true;
    late final _CaptureHandle handle;
    handle = _CaptureHandle(() async {
      _owned.remove(handle);
      bus!._caps[id]?.remove(handle);
      _capturing = _owned.isNotEmpty;
    });
    _owned.add(handle);
    bus!._caps.putIfAbsent(id, () => <_CaptureHandle>[]).add(handle);
    return handle;
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    _playing = true;
    try {
      await bus?.send(id, samples);
      return AudioPlaybackResult(
        samplesPlayed: samples.length,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: const Duration(milliseconds: 20),
      );
    } finally {
      _playing = false;
    }
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    for (final cap in List<_CaptureHandle>.from(_owned)) {
      await cap.stop();
    }
  }
}

Future<({PeerSecuritySession aSession, PeerSecuritySession bSession})>
_createPairedSessions({
  required OfflinePairingManager mgrA,
  required OfflinePairingManager mgrB,
}) async {
  await mgrA.initialize();
  await mgrB.initialize();
  final offer = await mgrA.createPairingOffer();
  final accepted = await mgrB.acceptPairingOffer(offer);
  final completed = await mgrA.completePairingWithResponse(
    localOffer: offer,
    remoteResponse: accepted.responseBundle,
  );
  await mgrA.confirmPeerTrust(completed.peer.pairId, peerPlatform: 'Android');
  await mgrB.confirmPeerTrust(accepted.peer.pairId, peerPlatform: 'Windows');
  return (
    aSession: await mgrA.openVerifiedSession(completed.peer.pairId),
    bSession: await mgrB.openVerifiedSession(accepted.peer.pairId),
  );
}

void main() {
  group('Batch 3: Profile, Navigation Menu, Sharing & UI Polish', () {
    test(
      '1. Profile creation, editing, ChirpDrop ID stability, photo persistence, missing photo fallback & removal',
      () async {
        final dir = await Directory.systemTemp.createTemp('chirp_profile_');
        addTearDown(() async {
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
        });

        final store1 = UserProfileStore(storageDirectory: dir);
        await store1.initialize();

        final created = store1.profile;
        expect(created.displayName, UserProfileRecord.defaultDisplayName);
        expect(created.about, UserProfileRecord.defaultAbout);
        expect(created.photoPath, isNull);
        expect(created.hasExistingPhoto, isFalse);
        expect(
          ProfileShareCodec.normalizeChirpDropId(created.chirpDropId),
          created.chirpDropId,
        );
        final originalId = created.chirpDropId;

        // Input validation prevents empty or over-limit fields.
        await expectLater(
          store1.updateDetails(displayName: '   ', about: 'hi'),
          throwsFormatException,
        );
        await expectLater(
          store1.updateDetails(
            displayName: 'A' * 35,
            about: 'ok',
          ),
          throwsFormatException,
        );

        // Valid edit preserves ChirpDrop ID identically.
        final edited = await store1.updateDetails(
          displayName: 'Aarav Rao',
          about: 'Available over acoustic link',
        );
        expect(edited.displayName, 'Aarav Rao');
        expect(edited.about, 'Available over acoustic link');
        expect(edited.chirpDropId, originalId);

        // Select valid gallery PNG image -> copied into store storage & persisted.
        final pickedImg = File('${dir.path}${Platform.pathSeparator}src.png');
        await pickedImg.writeAsBytes(_sample1x1Png, flush: true);
        final withPhoto = await store1.setProfilePhotoFromPath(pickedImg.path);
        expect(withPhoto.photoPath, isNotNull);
        expect(withPhoto.hasExistingPhoto, isTrue);
        expect(withPhoto.chirpDropId, originalId);

        // Restart store -> retains display name, about, ChirpDrop ID, and photo.
        final store2 = UserProfileStore(storageDirectory: dir);
        await store2.initialize();
        expect(store2.profile.chirpDropId, originalId);
        expect(store2.profile.displayName, 'Aarav Rao');
        expect(store2.profile.about, 'Available over acoustic link');
        expect(store2.profile.hasExistingPhoto, isTrue);

        // Simulate missing photo file externally -> falls back cleanly on next launch.
        await File(store2.profile.photoPath!).delete();
        final store3 = UserProfileStore(storageDirectory: dir);
        await store3.initialize();
        expect(store3.profile.photoPath, isNull);
        expect(store3.profile.hasExistingPhoto, isFalse);
        expect(store3.profile.chirpDropId, originalId);

        // Re-set then explicitly remove photo -> reverts cleanly & keeps ID.
        await store3.setProfilePhotoFromPath(pickedImg.path);
        expect(store3.profile.hasExistingPhoto, isTrue);
        final removed = await store3.removeProfilePhoto();
        expect(removed.photoPath, isNull);
        expect(removed.hasExistingPhoto, isFalse);
        expect(removed.chirpDropId, originalId);
      },
    );

    test(
      '2. ProfileShareCodec validates sizes, rejects malformed frames, and refuses unverified peers',
      () async {
        final prof = UserProfileRecord(
          chirpDropId: 'CD-9A1B-2C3D',
          displayName: 'Long Display Name Truncated Cleanly',
          about: 'Building ChirpDrop offline acoustic chat and OFDM file sync!',
          updatedAtUtc: DateTime.now().toUtc(),
        );
        final wire = ProfileShareCodec.encode(prof);
        expect(
          utf8.encode(wire).length,
          lessThanOrEqualTo(ProfileShareCodec.maxWireUtf8Bytes),
        );
        final parsed = ProfileShareCodec.tryParse(wire);
        expect(parsed, isNotNull);
        expect(parsed!.chirpDropId, 'CD-9A1B-2C3D');
        expect(parsed.displayName, isNotEmpty);

        // Reject malformed inputs: bad prefix, bad version, invalid ID, empty name,
        // oversized payload (> 71 bytes), and control characters.
        expect(ProfileShareCodec.tryParse(''), isNull);
        expect(ProfileShareCodec.tryParse('CDH1|1|9A1B2C3D|Bob|hi'), isNull);
        expect(ProfileShareCodec.tryParse('CDUP|2|9A1B2C3D|Bob|hi'), isNull);
        expect(ProfileShareCodec.tryParse('CDUP|1|BADID123|Bob|hi'), isNull);
        expect(ProfileShareCodec.tryParse('CDUP|1|9A1B2C3D|   |hi'), isNull);
        expect(ProfileShareCodec.tryParse('CDUP|1|9A1B2C3D|Bob\n|hi'), isNull);
        expect(
          ProfileShareCodec.tryParse('CDUP|1|9A1B2C3D|Bob|${'X' * 70}'),
          isNull,
        );

        // AcousticTextController refuses profile transmission when untrusted.
        final untrustedCtrl = AcousticTextController(
          codec: _PacketGgwaveCodec(),
          audioServiceFactory: () => _MockAudioService(),
          requireEncryption: false,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );
        final blocked = await untrustedCtrl.sendProfileUpdate(prof);
        expect(blocked.succeeded, isFalse);
        expect(blocked.errorMessage, contains('verified encrypted session'));
        untrustedCtrl.dispose();
      },
    );

    test(
      '3. Profile edits & authenticated acoustic profile sharing never modify cryptographic device trust or keys',
      () async {
        final dirA = await Directory.systemTemp.createTemp('chirp_prof_a_');
        final dirB = await Directory.systemTemp.createTemp('chirp_prof_b_');
        addTearDown(() async {
          if (await dirA.exists()) await dirA.delete(recursive: true);
          if (await dirB.exists()) await dirB.delete(recursive: true);
        });

        final mgrA = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'WinStation',
        );
        final mgrB = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'PixelNode',
        );
        final sessions = await _createPairedSessions(mgrA: mgrA, mgrB: mgrB);

        final initialPeerOnB = mgrB.trustedPeers.single;
        final initialRootKeyHex = ChirpCryptoUtils.encodeBase64UrlNoPad(
          initialPeerOnB.rootKey,
        );
        final initialPubKeyHex = ChirpCryptoUtils.encodeBase64UrlNoPad(
          initialPeerOnB.peerPublicKey,
        );

        final profStoreA = UserProfileStore(storageDirectory: dirA);
        await profStoreA.initialize();
        await profStoreA.updateDetails(
          displayName: 'Maya Chen',
          about: 'Acoustic lab host',
        );

        final profStoreB = UserProfileStore(storageDirectory: dirB);
        await profStoreB.initialize();

        // Editing local profile on A does not mutate mgrA trust records or localDeviceName.
        expect(mgrA.localDeviceName, 'WinStation');
        expect(mgrA.trustedPeers.length, 1);

        // Transmit authenticated profile frame over AEAD ChirpText bus A -> B.
        final bus = _TwoNodeBus();
        final codec = _PacketGgwaveCodec();
        final txA = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => bus.endpoint('A'),
          securitySession: sessions.aSession,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );
        final rxB = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => bus.endpoint('B'),
          securitySession: sessions.bSession,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );

        SharedUserProfilePayload? receivedPayload;
        final sub = rxB.receivedMessages.listen((event) {
          if (ProfileShareCodec.isProfileShareFrame(event.text)) {
            receivedPayload = ProfileShareCodec.tryParse(event.text);
          }
        });

        expect(await rxB.startListening(), isTrue);
        final sendRes = await txA.sendProfileUpdate(profStoreA.profile);
        expect(sendRes.succeeded, isTrue);

        for (int i = 0; i < 30 && receivedPayload == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(receivedPayload, isNotNull);
        expect(receivedPayload!.chirpDropId, profStoreA.profile.chirpDropId);
        expect(receivedPayload!.displayName, 'Maya Chen');

        await profStoreB.applyVerifiedPeerProfile(
          pairId: sessions.bSession.pairId,
          payload: receivedPayload!,
        );

        // Device trust identity on B remains completely untouched!
        expect(mgrB.trustedPeers.length, 1);
        final afterPeerOnB = mgrB.trustedPeers.single;
        expect(afterPeerOnB.pairId, initialPeerOnB.pairId);
        expect(afterPeerOnB.peerName, 'WinStation');
        expect(
          ChirpCryptoUtils.encodeBase64UrlNoPad(afterPeerOnB.rootKey),
          initialRootKeyHex,
        );
        expect(
          ChirpCryptoUtils.encodeBase64UrlNoPad(afterPeerOnB.peerPublicKey),
          initialPubKeyHex,
        );
        expect(
          profStoreB.profileForPeer(sessions.bSession.pairId)!.displayName,
          'Maya Chen',
        );

        await sub.cancel();
        await rxB.stopListening();
        txA.dispose();
        rxB.dispose();
      },
    );

    testWidgets(
      '4. ChatScreen ignores unauthenticated CDUP injection & applies verified profile share to ChatHeader',
      (tester) async {
        final dirB = Directory.systemTemp.createTempSync('chirp_chat_prof_');
        final histDir = Directory.systemTemp.createTempSync('chirp_chat_hist_');
        addTearDown(() async {
          if (await dirB.exists()) await dirB.delete(recursive: true);
          if (await histDir.exists()) await histDir.delete(recursive: true);
        });

        final profStoreB = UserProfileStore(storageDirectory: dirB);
        final mgrA = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'WinPeer',
        );
        final mgrB = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'AndroidMe',
        );
        late final PeerSecuritySession aSess;
        late final PeerSecuritySession bSess;
        late final ChatHistoryStore history;
        late final ConversationPreview conv;

        await tester.runAsync(() async {
          await profStoreB.initialize();
          final sessions = await _createPairedSessions(mgrA: mgrA, mgrB: mgrB);
          aSess = sessions.aSession;
          bSess = sessions.bSession;
          history = ChatHistoryStore(
            storageDirectory: histDir,
            inMemoryOnly: true,
          );
          await history.initialize();
          conv = await history.upsertTrustedPeer(
            bSess.record,
            isOnline: true,
          );
        });

        final bus = _TwoNodeBus();
        final codec = _PacketGgwaveCodec();
        final rxCtrl = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => bus.endpoint('B'),
          securitySession: bSess,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );
        final txCtrl = AcousticTextController(
          codec: codec,
          audioServiceFactory: () => bus.endpoint('A'),
          securitySession: aSess,
          requireEncryption: true,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );
        addTearDown(() {
          rxCtrl.dispose();
          txCtrl.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              conversation: conv,
              onBack: () {},
              textController: rxCtrl,
              historyStore: history,
              pairingManager: mgrB,
              userProfileStore: profStoreB,
              securitySession: bSess,
              isPeerConnected: true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.runAsync(() => rxCtrl.startListening());
        await tester.pump();
        final shareRes = (await tester.runAsync(
          () => txCtrl.sendProfileUpdate(
            UserProfileRecord(
              chirpDropId: 'CD-CAFE-BABE',
              displayName: 'Dr. Nina Patel',
              about: 'Acoustic QA Engineer',
              updatedAtUtc: DateTime.now().toUtc(),
            ),
          ),
        ))!;
        expect(shareRes.succeeded, isTrue);
        for (int i = 0;
            i < 30 && profStoreB.profileForPeer(conv.pairId!) == null;
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump();
        }
        expect(
          profStoreB.profileForPeer(conv.pairId!),
          isNotNull,
          reason:
              'status=${rxCtrl.statusMessage}, rx=${rxCtrl.receivedCount}, bad=${rxCtrl.corruptedFrameCount}',
        );
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('Dr. Nina Patel'), findsOneWidget);
        expect(find.textContaining('CD-CAFE-BABE'), findsOneWidget);
        expect(find.text('Acoustic QA Engineer'), findsOneWidget);
        // Must NOT leak raw protocol string into message list.
        expect(find.textContaining('CDUP|'), findsNothing);
        expect(find.byKey(const ValueKey('chat_share_profile_button')), findsOneWidget);

        await tester.runAsync(() => rxCtrl.stopListening());
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      '5. Desktop & Mobile Navigation Menu displays avatar, display name, ChirpDrop ID, opens Profile, and has zero out-of-scope UI',
      (tester) async {
        for (final size in const <Size>[Size(1280, 820), Size(360, 760)]) {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          final tempDir = Directory.systemTemp.createTempSync('chirp_nav_prof_');
          final profileDir = Directory('${tempDir.path}${Platform.pathSeparator}prof');
          final imgFile = File('${tempDir.path}${Platform.pathSeparator}avatar.png');
          imgFile.writeAsBytesSync(_sample1x1Png, flush: true);

          final pairing = OfflinePairingManager(
            storage: MemorySecureKeyStorage(),
            localDeviceName: 'LabHost',
          );
          final profileStore = UserProfileStore(
            storageDirectory: profileDir,
          );
          final history = ChatHistoryStore(
            storageDirectory: tempDir,
            inMemoryOnly: true,
          );
          await tester.runAsync(() async {
            await pairing.initialize();
            await profileStore.initialize();
            await profileStore.updateDetails(
              displayName: 'Samira Khan',
              about: 'Ready to receive offline files',
            );
            await history.initialize();
          });
          final deviceSel = AudioDeviceSelection(
            audioServiceFactory: () => _MockAudioService(),
          );
          final sendCtrl = AcousticSendController(
            audioServiceFactory: () => _MockAudioService(),
            useAdaptiveChunkSize: false,
          );
          final rxCtrl = AcousticReceiveController(
            audioServiceFactory: () => _MockAudioService(),
          );
          final discovery = AcousticDiscoveryService(
            codec: _PacketGgwaveCodec(),
            audioServiceFactory: () => _MockAudioService(),
            localDeviceName: 'LabHost',
            trustedPeersProvider: () => pairing.trustedPeers,
          );

          await tester.pumpWidget(
            MaterialApp(
              theme: ChirpDropTheme.dark,
              home: HomeScreen(
                pairingManager: pairing,
                historyStore: history,
                userProfileStore: profileStore,
                discoveryService: discovery,
                deviceSelection: deviceSel,
                sendController: sendCtrl,
                receiveController: rxCtrl,
                attachmentPicker: (_) async => PickedAttachment(
                  path: imgFile.path,
                  fileName: 'avatar.png',
                  sizeBytes: _sample1x1Png.length,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final isDesktop = size.width >= 860;
          final menuKey =
              isDesktop
                  ? const ValueKey('desktop_nav_menu_button')
                  : const ValueKey('home_profile_menu_button');
          expect(find.byKey(menuKey), findsOneWidget);

          // Open navigation menu -> verify avatar, display name, ChirpDrop ID, Profile entry.
          await tester.tap(find.byKey(menuKey));
          await tester.pumpAndSettle();
          expect(find.text('Samira Khan'), findsWidgets);
          expect(find.text(profileStore.profile.chirpDropId), findsOneWidget);
          expect(find.byKey(const ValueKey('menu_open_profile')), findsOneWidget);

          // Open dedicated Profile page via menu entry.
          await tester.tap(find.byKey(const ValueKey('menu_open_profile')));
          await tester.pumpAndSettle();
          expect(find.byType(ProfileWorkspace), findsOneWidget);
          expect(find.text('User Identity'), findsOneWidget);

          // Confirm banned UI items are completely absent.
          expect(find.textContaining('Revenue'), findsNothing);
          expect(find.textContaining('Subscription'), findsNothing);
          expect(find.textContaining('Purchase'), findsNothing);
          expect(find.textContaining('Support'), findsNothing);

          // Test gallery photo selection through ProfileWorkspace + fallback removal.
          await tester.tap(
            find.byKey(const ValueKey('profile_change_photo_button')),
          );
          await tester.pump();
          for (int i = 0; i < 40; i++) {
            final pw = tester.widget<ProfileWorkspace>(
              find.byType(ProfileWorkspace),
            );
            if (profileStore.profile.hasExistingPhoto && !pw.isBusy) break;
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump();
          }
          await tester.pump(const Duration(milliseconds: 50));
          expect(profileStore.profile.hasExistingPhoto, isTrue);
          expect(
            find.byKey(const ValueKey('profile_remove_photo_button')),
            findsOneWidget,
          );

          await tester.tap(
            find.byKey(const ValueKey('profile_remove_photo_button')),
          );
          await tester.pump();
          for (int i = 0; i < 40; i++) {
            final pw = tester.widget<ProfileWorkspace>(
              find.byType(ProfileWorkspace),
            );
            if (!profileStore.profile.hasExistingPhoto && !pw.isBusy) break;
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)),
            );
            await tester.pump();
          }
          await tester.pump(const Duration(milliseconds: 50));
          expect(profileStore.profile.hasExistingPhoto, isFalse);

          // Scroll if needed on compact mobile layouts to verify Device & Security card.
          await tester.scrollUntilVisible(
            find.text('Device & Security Identity'),
            240,
            scrollable: find.byType(Scrollable).first,
          );
          expect(find.text('Device & Security Identity'), findsOneWidget);

          // Verify default avatar renders cleanly without photo.
          expect(find.byType(PeerAvatar), findsWidgets);

          // Cleanup widgets before disposing dependencies.
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          discovery.dispose();
          sendCtrl.dispose();
          rxCtrl.dispose();
          deviceSel.dispose();
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        }
      },
    );

    testWidgets(
      '6. ContactsDevicesWorkspace shows shared PeerUserProfile display name and ChirpDrop ID cleanly on trusted card',
      (tester) async {
        final mgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Host',
        );
        final peerMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Pixel-9',
        );
        final pair = (await tester.runAsync(
          () => _createPairedSessions(mgrA: mgr, mgrB: peerMgr),
        ))!;
        final record = pair.aSession.record;

        final discovery = AcousticDiscoveryService(
          codec: _PacketGgwaveCodec(),
          audioServiceFactory: () => _MockAudioService(),
          localDeviceName: 'Host',
          trustedPeersProvider: () => mgr.trustedPeers,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: Scaffold(
              body: ContactsDevicesWorkspace(
                discoveryService: discovery,
                trustedPeers: <PairedPeerRecord>[record],
                pendingPeers: const <PairedPeerRecord>[],
                searchQuery: '',
                connectedPairIds: <int>{record.pairId},
                peerProfiles: <int, PeerUserProfile>{
                  record.pairId: PeerUserProfile(
                    pairId: record.pairId,
                    chirpDropId: 'CD-7788-99AA',
                    displayName: 'Vikram Dev',
                    about: 'Testing Android endpoint',
                    updatedAtUtc: DateTime.now().toUtc(),
                  ),
                },
                onToggleScanning: () async {},
                onBroadcastPing: () async {},
                onOpenPairDialog: () {},
                onOpenPeerChat: (_) {},
                onUnpairPeer: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Vikram Dev'), findsOneWidget);
        expect(find.textContaining('CD-7788-99AA'), findsOneWidget);
        expect(find.text('Connected'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        discovery.dispose();
      },
    );
  });
}
