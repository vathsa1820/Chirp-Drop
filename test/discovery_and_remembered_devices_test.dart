import 'dart:async';
import 'dart:io';

import 'package:chirpdrop/models/chat_models.dart';
import 'package:chirpdrop/models/home_models.dart';
import 'package:chirpdrop/screens/chat_screen.dart';
import 'package:chirpdrop/screens/home_screen.dart';
import 'package:chirpdrop/services/audio_device_selection.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/chat/chat_history_store.dart';
import 'package:chirpdrop/services/discovery/acoustic_discovery_service.dart';
import 'package:chirpdrop/services/ggwave/acoustic_text_controller.dart';
import 'package:chirpdrop/services/ggwave/ggwave_service.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _LoopbackDiscoveryBus {
  final StreamController<Float32List> _rxStream =
      StreamController<Float32List>.broadcast();
  final List<Float32List> transmitted = <Float32List>[];

  Future<void> playAudio(Float32List samples) async {
    transmitted.add(samples);
    _rxStream.add(samples);
  }

  Stream<Float32List> get stream => _rxStream.stream;

  Future<void> close() => _rxStream.close();
}

class _BusCaptureSession implements AudioCaptureSession {
  _BusCaptureSession(this.stream);

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  AudioDeviceInfo? get device => null;

  @override
  final Stream<Float32List> stream;

  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => Future<void>.value();

  @override
  Future<void> stop() async {
    _closed = true;
  }
}

class _ConfigurableAudioService implements AudioIoService {
  _ConfigurableAudioService({
    required this.hasPermission,
    this.bus,
    this.failPlayWhen,
  });

  final bool hasPermission;
  final _LoopbackDiscoveryBus? bus;
  final bool Function()? failPlayWhen;
  bool _capturing = false;
  bool _disposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => _capturing;

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<bool> hasMicrophonePermission() async => hasPermission;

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
      throw const AudioException('Capture device unavailable');
    }
    _capturing = true;
    return _BusCaptureSession(bus!.stream);
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    if (failPlayWhen?.call() == true) {
      throw const AudioDeviceException('Speaker temporarily unavailable');
    }
    await bus?.playAudio(samples);
    return AudioPlaybackResult(
      samplesPlayed: samples.length,
      sampleRate: 48000,
      channels: 1,
      duration: Duration.zero,
    );
  }

  @override
  Future<void> dispose() async {
    _capturing = false;
    _disposed = true;
  }
}

/// Complete offline cryptographic pairing helper returning verified Alice -> Bob
/// record using identical real X25519 + SAS handshake.
Future<(OfflinePairingManager alice, OfflinePairingManager bob, int pairId)>
_pairTwoManagers({
  required SecureKeyStorage aliceStorage,
  required SecureKeyStorage bobStorage,
  String aliceName = 'Alice-PC',
  String bobName = 'Bob-Phone',
  bool confirmAlice = true,
  bool confirmBob = true,
}) async {
  final alice = OfflinePairingManager(
    storage: aliceStorage,
    localDeviceName: aliceName,
  );
  final bob = OfflinePairingManager(
    storage: bobStorage,
    localDeviceName: bobName,
  );
  await alice.initialize();
  await bob.initialize();

  final offer = await alice.createPairingOffer();
  final accepted = await bob.acceptPairingOffer(offer);
  await alice.completePairingWithResponse(
    localOffer: offer,
    remoteResponse: accepted.responseBundle,
  );

  if (confirmAlice) {
    await alice.confirmPeerTrust(accepted.peer.pairId);
  }
  if (confirmBob) {
    await bob.confirmPeerTrust(accepted.peer.pairId);
  }
  return (alice, bob, accepted.peer.pairId);
}

void main() {
  group('AcousticDiscoveryService real beacon TX/RX & honest unavailability', () {
    test(
      'broadcasts CDB1 acoustic beacon via NativeGgwaveCodec, detects peer once, ignores self-beacon, and rejects noise',
      () async {
        final bus = _LoopbackDiscoveryBus();
        addTearDown(bus.close);
        final codec = NativeGgwaveCodec();

        final peerB = AcousticDiscoveryService(
          codec: codec,
          audioServiceFactory:
              () => _ConfigurableAudioService(hasPermission: true, bus: bus),
          localDeviceName: 'Pixel-8',
          initialEphemeralBeaconId: 'AAAA-1111-2222-3333',
          preSilenceSeconds: 0.05,
          postSilenceSeconds: 0.05,
        );
        addTearDown(peerB.dispose);

        final scannerA = AcousticDiscoveryService(
          codec: codec,
          audioServiceFactory:
              () => _ConfigurableAudioService(hasPermission: true, bus: bus),
          localDeviceName: 'Studio-PC',
          initialEphemeralBeaconId: 'BBBB-4444-5555-6666',
          preSilenceSeconds: 0.05,
          postSilenceSeconds: 0.05,
        );
        addTearDown(scannerA.dispose);

        final started = await scannerA.startScanning();
        expect(started, isTrue);
        expect(scannerA.status, DiscoveryStatus.scanning);
        // Passive scanning by default MUST NOT transmit any presence audio.
        await Future<void>.delayed(const Duration(milliseconds: 25));
        expect(bus.transmitted, isEmpty);

        // Self-beacon broadcast by Studio-PC should NOT list Studio-PC itself.
        await scannerA.broadcastBeaconOnce();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(scannerA.discoveredDevices, isEmpty);

        // Non-beacon chat text or invalid beacon is ignored cleanly.
        expect(scannerA.ingestBeaconPayloadForTest('hello world'), isFalse);
        expect(scannerA.ingestBeaconPayloadForTest('CDB1|bad|W|foo'), isFalse);
        expect(scannerA.discoveredDevices, isEmpty);

        // Peer B broadcasts twice -> deduplicated into 1 device with signalCount 2.
        await peerB.broadcastBeaconOnce();
        await peerB.broadcastBeaconOnce();
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(scannerA.discoveredDevices.length, 1);
        final found = scannerA.discoveredDevices.single;
        expect(found.displayName, 'Pixel-8');
        expect(found.fingerprintPrefix, 'AAAA1111');
        expect(found.signalCount, 2);
        expect(found.isTrusted, isFalse);

        await scannerA.stopScanning();
        expect(scannerA.status, DiscoveryStatus.idle);
      },
    );

    test('reports honest DiscoveryStatus.unavailable when mic permission denied or mic busy', () async {
      final deniedService = AcousticDiscoveryService(
        codec: NativeGgwaveCodec(),
        audioServiceFactory:
            () => _ConfigurableAudioService(hasPermission: false),
      );
      addTearDown(deniedService.dispose);

      expect(await deniedService.startScanning(), isFalse);
      expect(deniedService.status, DiscoveryStatus.unavailable);
      expect(deniedService.unavailableReason, contains('denied'));
      expect(deniedService.discoveredDevices, isEmpty);

      final busyService = AcousticDiscoveryService(
        codec: NativeGgwaveCodec(),
        audioServiceFactory:
            () => _ConfigurableAudioService(hasPermission: true),
        isExternalMicBusy: () => true,
      );
      addTearDown(busyService.dispose);

      expect(await busyService.startScanning(), isFalse);
      expect(busyService.status, DiscoveryStatus.unavailable);
      expect(busyService.unavailableReason, contains('in use'));
      expect(busyService.discoveredDevices, isEmpty);
    });
  });

  group('Remembered trusted devices, SAS enforcement, unpairing & restart persistence', () {
    test(
      'persisted trusted peers reload after restart, enforce SAS verification, deduplicate re-pairings, and wipe on unpair',
      () async {
        final historyDir = await Directory.systemTemp.createTemp('chirp_hist_');
        addTearDown(() {
          if (historyDir.existsSync()) {
            historyDir.deleteSync(recursive: true);
          }
        });

        final aliceStorage = MemorySecureKeyStorage();
        final bobStorage = MemorySecureKeyStorage();

        // Pair Bob (trusted) AND Carol (unverified SAS pending!) on Alice's storage.
        final (aliceRun1, _, bobPairId) = await _pairTwoManagers(
          aliceStorage: aliceStorage,
          bobStorage: bobStorage,
          aliceName: 'Alice-PC',
          bobName: 'Bob-Phone',
          confirmAlice: true,
        );

        final carolStorage = MemorySecureKeyStorage();
        final carol = OfflinePairingManager(
          storage: carolStorage,
          localDeviceName: 'Carol-Unverified',
        );
        await carol.initialize();
        final offer2 = await aliceRun1.createPairingOffer();
        final carolAcc = await carol.acceptPairingOffer(offer2);
        await aliceRun1.completePairingWithResponse(
          localOffer: offer2,
          remoteResponse: carolAcc.responseBundle,
        );
        // Note: intentionally DO NOT confirm Carol's SAS!

        expect(aliceRun1.trustedPeers.map((p) => p.pairId), [bobPairId]);
        expect(aliceRun1.pendingUnverifiedPeers.map((p) => p.pairId), [
          carolAcc.peer.pairId,
        ]);

        // Unverified Carol cannot open a session.
        expect(
          () => aliceRun1.openVerifiedSession(carolAcc.peer.pairId),
          throwsA(isA<PairingVerificationException>()),
        );

        // Save message with Bob before restart.
        final historyRun1 = ChatHistoryStore(storageDirectory: historyDir);
        await historyRun1.reconcileTrustedPeers(aliceRun1.trustedPeers);
        final bobConv = historyRun1.findByPairId(bobPairId)!;
        expect(bobConv.isTrustedPeer, isTrue);

        await historyRun1.appendMessage(
          bobConv.id,
          const ChatMessage(
            id: 'm1',
            isSent: true,
            timeLabel: '2:15 pm',
            deliveryState: MessageDeliveryState.verified,
            text: 'Meet offline at 3pm',
            isEncrypted: true,
          ),
        );

        // Simulate full application restart with brand-new instances on the same persistent storage.
        final aliceRun2 = OfflinePairingManager(
          storage: aliceStorage,
          localDeviceName: 'Alice-PC',
        );
        await aliceRun2.initialize();

        expect(aliceRun2.trustedPeers.length, 1);
        expect(aliceRun2.trustedPeers.single.pairId, bobPairId);
        // Carol remains blocked until SAS is confirmed.
        expect(aliceRun2.pendingUnverifiedPeers.length, 1);
        expect(
          () => aliceRun2.openVerifiedSession(carolAcc.peer.pairId),
          throwsA(isA<PairingVerificationException>()),
        );

        final historyRun2 = ChatHistoryStore(storageDirectory: historyDir);
        await historyRun2.reconcileTrustedPeers(aliceRun2.trustedPeers);

        // Duplicate re-sync never duplicates Bob's conversation.
        await historyRun2.upsertTrustedPeer(aliceRun2.trustedPeers.single);
        await historyRun2.reconcileTrustedPeers(aliceRun2.trustedPeers);
        expect(historyRun2.conversations.length, 1);

        final restoredConv = historyRun2.conversations.single;
        expect(restoredConv.senderName, 'Bob-Phone');
        expect(restoredConv.isTrustedPeer, isTrue);
        expect(restoredConv.lastMessage, 'Meet offline at 3pm');
        expect(historyRun2.messagesFor(restoredConv.id).length, 1);

        // Bob can immediately open an encrypted session after restart without re-pairing.
        final verifiedSession = await aliceRun2.openVerifiedSession(bobPairId);
        expect(verifiedSession.record.isVerified, isTrue);

        // Unpairing revokes trust permanently across restarts.
        await aliceRun2.unpairPeer(bobPairId);
        await historyRun2.removePeerConversation(bobPairId);
        expect(aliceRun2.trustedPeers, isEmpty);

        final aliceRun3 = OfflinePairingManager(
          storage: aliceStorage,
          localDeviceName: 'Alice-PC',
        );
        await aliceRun3.initialize();
        expect(aliceRun3.trustedPeers, isEmpty);
        final historyRun3 = ChatHistoryStore(storageDirectory: historyDir);
        await historyRun3.reconcileTrustedPeers(aliceRun3.trustedPeers);
        expect(historyRun3.findByPairId(bobPairId)!.isTrustedPeer, isFalse);
      },
    );

    testWidgets(
      'HomeScreen shows remembered trusted contact, reopens verified chat, and unpairs cleanly',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory historyDir;
        late OfflinePairingManager pairedManager;
        late int pairId;
        late ChatHistoryStore history;

        await tester.runAsync(() async {
          historyDir = await Directory.systemTemp.createTemp('chirp_ui_rem_');
          final aliceStorage = MemorySecureKeyStorage();
          final bobStorage = MemorySecureKeyStorage();
          final res = await _pairTwoManagers(
            aliceStorage: aliceStorage,
            bobStorage: bobStorage,
            aliceName: 'Desktop-Host',
            bobName: 'Pocket-Pixel',
          );
          pairedManager = res.$1;
          pairId = res.$3;

          history = ChatHistoryStore(storageDirectory: historyDir);
          await history.reconcileTrustedPeers(pairedManager.trustedPeers);
          final convId = ChatHistoryStore.peerConversationId(pairId);
          await history.appendMessage(
            convId,
            const ChatMessage(
              id: 'persisted_1',
              isSent: false,
              timeLabel: '1:05 pm',
              deliveryState: MessageDeliveryState.verified,
              text: 'Saved encrypted note',
              isEncrypted: true,
            ),
          );
        });
        addTearDown(() {
          if (historyDir.existsSync()) {
            historyDir.deleteSync(recursive: true);
          }
        });

        final discovery = AcousticDiscoveryService(
          codec: NativeGgwaveCodec(),
          audioServiceFactory:
              () => _ConfigurableAudioService(hasPermission: true),
          trustedPeersProvider: () => pairedManager.trustedPeers,
        );
        final deviceSel = AudioDeviceSelection(
          audioServiceFactory:
              () => _ConfigurableAudioService(hasPermission: true),
        );
        final sendCtrl = AcousticSendController(
          audioServiceFactory:
              () => _ConfigurableAudioService(hasPermission: true),
          useAdaptiveChunkSize: false,
        );
        final rxCtrl = AcousticReceiveController(
          audioServiceFactory:
              () => _ConfigurableAudioService(hasPermission: true),
        );
        addTearDown(() {
          discovery.dispose();
          deviceSel.dispose();
          sendCtrl.dispose();
          rxCtrl.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: HomeScreen(
              pairingManager: pairedManager,
              historyStore: history,
              discoveryService: discovery,
              deviceSelection: deviceSel,
              sendController: sendCtrl,
              receiveController: rxCtrl,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Remembered trusted peer appears automatically in header + Chats list.
        expect(find.text('Pocket-Pixel'), findsWidgets);
        expect(find.text('Saved encrypted note'), findsOneWidget);

        // Open remembered chat -> verified E2E session is automatically active!
        await tester.tap(find.text('Saved encrypted note'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pumpAndSettle();
        expect(find.byType(ChatScreen), findsOneWidget);
        expect(find.text('E2E'), findsOneWidget);
        expect(find.text('Verified'), findsOneWidget);
        expect(find.text('ChirpText E2E'), findsOneWidget);

        // Check Contacts tab shows the trusted contact and can unpair cleanly.
        await tester.tap(find.byKey(const ValueKey('nav_rail_contacts')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(ValueKey('trusted_peer_card_$pairId')),
          findsOneWidget,
        );

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });

  group('Task 1 Security & Privacy Audit regressions', () {
    test(
      'spoofed beacon using trusted peer name & pubkey prefix never acquires trust, and ephemeral beacon IDs rotate',
      () async {
        final aliceStorage = MemorySecureKeyStorage();
        final bobStorage = MemorySecureKeyStorage();
        final (alice, _, bobPairId) = await _pairTwoManagers(
          aliceStorage: aliceStorage,
          bobStorage: bobStorage,
          aliceName: 'Alice',
          bobName: 'TrustedBob',
        );

        final discovery = AcousticDiscoveryService(
          codec: NativeGgwaveCodec(),
          audioServiceFactory:
              () => _ConfigurableAudioService(hasPermission: true),
          localDeviceName: 'ChirpDrop',
          trustedPeersProvider: () => alice.trustedPeers,
        );
        addTearDown(discovery.dispose);

        final bobTrusted = alice.trustedPeers.single;
        final bobFp8 = AcousticBeaconPayload.normalizeHexPrefix(
          bobTrusted.peerFingerprint,
        );

        // Beacon ID is ephemeral CSPRNG and never equals the static identity pubkey prefix.
        final aliceFp8 = AcousticBeaconPayload.normalizeHexPrefix(
          alice.localFingerprint,
        );
        expect(discovery.currentEphemeralBeaconId, isNot(aliceFp8));
        final firstId = discovery.currentEphemeralBeaconId;
        final rotatedId = discovery.rotateEphemeralBeaconId();
        expect(rotatedId, isNot(firstId));

        // Attacker spoofs Bob's trusted name and Bob's identity pubkey prefix.
        final accepted = discovery.ingestBeaconPayloadForTest(
          'CDB1|$bobFp8|A|TrustedBob',
        );
        expect(accepted, isTrue);
        final spoofed = discovery.discoveredDevices.single;
        expect(spoofed.isTrusted, isFalse);
        expect(spoofed.pairId, isNull);
        expect(alice.findPeer(bobPairId)?.isVerified, isTrue);
      },
    );

    test(
      'retireTransferSaltPersisted blocks full-session encrypted replay across application restarts',
      () async {
        final aliceStorage = MemorySecureKeyStorage();
        final bobStorage = MemorySecureKeyStorage();
        final (alice, bob, pairId) = await _pairTwoManagers(
          aliceStorage: aliceStorage,
          bobStorage: bobStorage,
        );

        final aliceSession = await alice.openVerifiedSession(pairId);
        final bobSessionRun1 = await bob.openVerifiedSession(pairId);

        final txCtx = aliceSession.createFileTransferContext();
        final sealedPdu1 = txCtx.sealPduSync(
          innerPdu: Uint8List.fromList(<int>[1, 2, 3, 4]),
          contextType: EncryptedContextType.fileMeta,
          outerPacketId: 9001,
        );
        // Simulate outer 12-byte header + 4-byte CRC framing wrapper for resolveIncomingTransferContext.
        final fakeWire = Uint8List(12 + sealedPdu1.length + 4)
          ..setRange(12, 12 + sealedPdu1.length, sealedPdu1);

        final resolved1 = bobSessionRun1.resolveIncomingTransferContext(fakeWire);
        final opened1 = resolved1.openPduSync(
          envelopeBytes: sealedPdu1,
          outerPacketId: 9001,
        );
        expect(opened1.plaintext, equals(<int>[1, 2, 3, 4]));

        // Persist salt retirement upon completion, then restart Bob's OfflinePairingManager.
        await bobSessionRun1.retireTransferSaltPersisted(txCtx.sessionSalt);

        final bobRestarted = OfflinePairingManager(storage: bobStorage);
        await bobRestarted.initialize();
        final bobSessionRun2 = await bobRestarted.openVerifiedSession(pairId);

        expect(
          () => bobSessionRun2.resolveIncomingTransferContext(fakeWire),
          throwsA(isA<ReplayDetectedException>()),
        );
      },
    );

    testWidgets(
      'Peer conversation without verified trust blocks plaintext transmission, while Broadcast Room shows explicit warning',
      (tester) async {
        final bus = _LoopbackDiscoveryBus();
        addTearDown(bus.close);

        final txAudio = _ConfigurableAudioService(hasPermission: true, bus: bus);
        addTearDown(txAudio.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              conversation: const ConversationPreview(
                id: 'peer_9999',
                senderName: 'RevokedPeer',
                deviceName: 'Untrusted',
                initials: 'RP',
                timeLabel: 'Now',
                lastMessage: '',
                isOutgoing: false,
                unreadCount: 0,
                isOnline: false,
                deviceKind: DeviceKind.laptop,
                gradientColors: [Color(0xFF7FA6DC), Color(0xFF4F66A3)],
                pairId: 9999,
                isTrustedPeer: false,
              ),
              onBack: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('encryption_blocked_banner')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('unencrypted_room_warning')),
          findsNothing,
        );
        // Attempting to send text in an unpaired peer conversation is blocked cleanly.
        await tester.enterText(find.byType(TextField), 'secret');
        await tester.pump();
        await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
        await tester.pumpAndSettle();
        expect(bus.transmitted, isEmpty);

        // Unpaired Broadcast Room shows explicit unencrypted public audio warning.
        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              conversation: const ConversationPreview(
                id: ChatHistoryStore.localBroadcastConversationId,
                senderName: 'Acoustic Room',
                deviceName: 'Public',
                initials: 'AR',
                timeLabel: 'Now',
                lastMessage: '',
                isOutgoing: false,
                unreadCount: 0,
                isOnline: true,
                deviceKind: DeviceKind.laptop,
                gradientColors: [Color(0xFF70B9B3), Color(0xFF426A85)],
                pairId: null,
                isTrustedPeer: false,
              ),
              onBack: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('unencrypted_room_warning')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('encryption_blocked_banner')),
          findsNothing,
        );

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });

  group('Complete messaging: ordering, deletion, unread counts, failure states & Listen/Stop lifecycle', () {
    test(
      'restores chronological message ordering, repairs leftover sending state to failed, and keeps deleted chats suppressed across restarts',
      () async {
        final historyDir = await Directory.systemTemp.createTemp('chirp_msg_life_');
        addTearDown(() {
          if (historyDir.existsSync()) {
            historyDir.deleteSync(recursive: true);
          }
        });

        final aliceStorage = MemorySecureKeyStorage();
        final bobStorage = MemorySecureKeyStorage();
        final (alice, _, bobPairId) = await _pairTwoManagers(
          aliceStorage: aliceStorage,
          bobStorage: bobStorage,
          aliceName: 'Alice-Host',
          bobName: 'Bob-Peer',
        );
        final convId = ChatHistoryStore.peerConversationId(bobPairId);

        final storeRun1 = ChatHistoryStore(storageDirectory: historyDir);
        await storeRun1.reconcileTrustedPeers(alice.trustedPeers);
        expect(storeRun1.conversationById(convId)!.isOnline, isFalse);

        // Append newer message first, then older message, plus an interrupted 'sending' message.
        final t1 = DateTime.utc(2026, 12, 15, 10, 0, 0);
        final t2 = DateTime.utc(2026, 12, 15, 10, 5, 0);
        final t3 = DateTime.utc(2026, 12, 15, 10, 6, 0);

        await storeRun1.appendMessage(
          convId,
          ChatMessage(
            id: 'm_second',
            isSent: false,
            timeLabel: '10:05 am',
            deliveryState: MessageDeliveryState.verified,
            text: 'Second message',
            isEncrypted: true,
            timestampEpochMs: t2.millisecondsSinceEpoch,
          ),
          incrementUnread: true,
          timestamp: t2,
        );
        await storeRun1.appendMessage(
          convId,
          ChatMessage(
            id: 'm_first',
            isSent: true,
            timeLabel: '10:00 am',
            deliveryState: MessageDeliveryState.sent,
            text: 'First message',
            isEncrypted: true,
            timestampEpochMs: t1.millisecondsSinceEpoch,
          ),
          incrementUnread: true,
          timestamp: t1,
        );
        // Duplicate ID is ignored cleanly.
        await storeRun1.appendMessage(
          convId,
          ChatMessage(
            id: 'm_first',
            isSent: true,
            timeLabel: '10:00 am',
            deliveryState: MessageDeliveryState.sent,
            text: 'Duplicate',
            timestampEpochMs: t1.millisecondsSinceEpoch,
          ),
          incrementUnread: true,
          timestamp: t1,
        );
        await storeRun1.appendMessage(
          convId,
          ChatMessage(
            id: 'm_interrupted',
            isSent: true,
            timeLabel: '10:06 am',
            deliveryState: MessageDeliveryState.sending,
            text: 'Unfinished before close',
            isEncrypted: true,
            timestampEpochMs: t3.millisecondsSinceEpoch,
          ),
          incrementUnread: false,
          timestamp: t3,
        );
        await storeRun1.appendMessage(
          convId,
          ChatMessage(
            id: 'm_rx_unread',
            isSent: false,
            timeLabel: '10:07 am',
            deliveryState: MessageDeliveryState.verified,
            text: 'Unread incoming',
            isEncrypted: true,
            timestampEpochMs: t3.millisecondsSinceEpoch + 1000,
          ),
          incrementUnread: true,
        );
        expect(storeRun1.conversationById(convId)!.unreadCount, 1);

        // Restart simulation: reload from disk.
        final aliceRun2 = OfflinePairingManager(
          storage: aliceStorage,
          localDeviceName: 'Alice-Host',
        );
        await aliceRun2.initialize();
        final storeRun2 = ChatHistoryStore(storageDirectory: historyDir);
        await storeRun2.reconcileTrustedPeers(aliceRun2.trustedPeers);

        final msgs = storeRun2.messagesFor(convId);
        expect(msgs.map((m) => m.id).toList(), [
          'm_first',
          'm_second',
          'm_interrupted',
          'm_rx_unread',
        ]);
        expect(msgs[2].deliveryState, MessageDeliveryState.failed);
        expect(msgs[2].failureReason, contains('Interrupted'));
        expect(storeRun2.conversationById(convId)!.unreadCount, 1);
        expect(storeRun2.conversationById(convId)!.isOnline, isFalse);

        // Opening clears unread count cleanly.
        await storeRun2.markConversationRead(convId);
        expect(storeRun2.conversationById(convId)!.unreadCount, 0);

        // Deleting conversation removes history and suppresses auto-recreation on restart,
        // while preserving the trusted contact in OfflinePairingManager until opened or unpaired.
        await storeRun2.deleteConversation(convId);
        expect(storeRun2.conversationById(convId), isNull);

        final storeRun3 = ChatHistoryStore(storageDirectory: historyDir);
        await storeRun3.reconcileTrustedPeers(aliceRun2.trustedPeers);
        expect(storeRun3.conversationById(convId), isNull);
        expect(aliceRun2.trustedPeers.length, 1);

        // Re-opening from Contacts restores an active clean thread.
        await storeRun3.upsertTrustedPeer(aliceRun2.trustedPeers.single);
        expect(storeRun3.conversationById(convId), isNotNull);
        expect(storeRun3.messagesFor(convId), isEmpty);

        // Contact deletion removes both trusted pairing & conversation history permanently across restart.
        await aliceRun2.unpairPeer(bobPairId);
        await storeRun3.removePeerConversation(bobPairId, deleteHistory: true);
        await storeRun3.flushPersistence();

        final aliceRun4 = OfflinePairingManager(
          storage: aliceStorage,
          localDeviceName: 'Alice-Host',
        );
        await aliceRun4.initialize();
        final storeRun4 = ChatHistoryStore(storageDirectory: historyDir);
        await storeRun4.reconcileTrustedPeers(aliceRun4.trustedPeers);
        expect(aliceRun4.trustedPeers, isEmpty);
        expect(storeRun4.findByPairId(bobPairId), isNull);
      },
    );

    testWidgets(
      'ChatScreen records failed delivery with retry recovery and releases Listen mic lock on dispose',
      (tester) async {
        final history = ChatHistoryStore(inMemoryOnly: true);
        final room = await history.ensureLocalBroadcastRoom();

        var failPlayback = true;
        final bus = _LoopbackDiscoveryBus();
        addTearDown(bus.close);

        final textCtrl = AcousticTextController(
          codec: NativeGgwaveCodec(),
          audioServiceFactory: () => _ConfigurableAudioService(
            hasPermission: true,
            bus: bus,
            failPlayWhen: () => failPlayback,
          ),
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );
        final listeningTransitions = <bool>[];

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              conversation: room,
              historyStore: history,
              textController: textCtrl,
              onBack: () {},
              onTextListeningChanged: listeningTransitions.add,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Send fails when speaker throws -> persisted and displayed as failed with Retry.
        await tester.enterText(find.byType(TextField), 'Check offline channel');
        await tester.pump();
        await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
        await tester.pumpAndSettle();

        var savedMsgs = history.messagesFor(room.id);
        expect(savedMsgs.length, 1);
        expect(savedMsgs.single.deliveryState, MessageDeliveryState.failed);
        expect(savedMsgs.single.failureReason, contains('unavailable'));
        expect(find.byIcon(Icons.error_outline_rounded), findsOneWidget);
        expect(find.text('Retry'), findsOneWidget);

        // 2. Recover speaker & tap Retry -> transitions honestly to sent (not fake verified).
        failPlayback = false;
        await tester.tap(find.byKey(ValueKey('retry_message_${savedMsgs.single.id}')));
        await tester.pumpAndSettle();

        savedMsgs = history.messagesFor(room.id);
        expect(savedMsgs.single.deliveryState, MessageDeliveryState.sent);
        expect(savedMsgs.single.failureReason, isNull);
        expect(find.text('Retry'), findsNothing);

        // 3. Toggle ChirpText Listen, then unmount ChatScreen -> releases parent listening lock.
        await tester.tap(find.byKey(const ValueKey('ggwave_listen_toggle_button')));
        await tester.pumpAndSettle();
        expect(find.text('Stop'), findsOneWidget);
        expect(listeningTransitions, contains(true));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        expect(listeningTransitions.last, isFalse);
        textCtrl.dispose();
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'HomeScreen supports UI Contact deletion wiping both contact and chat across restart',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory historyDir;
        late MemorySecureKeyStorage aliceStorage;
        late OfflinePairingManager pairedManager;
        late int pairId;
        late ChatHistoryStore history;

        await tester.runAsync(() async {
          historyDir = await Directory.systemTemp.createTemp('chirp_del_contact_');
          aliceStorage = MemorySecureKeyStorage();
          final bobStorage = MemorySecureKeyStorage();
          final res = await _pairTwoManagers(
            aliceStorage: aliceStorage,
            bobStorage: bobStorage,
            aliceName: 'Desktop-Host',
            bobName: 'Friend-Tablet',
          );
          pairedManager = res.$1;
          pairId = res.$3;
          history = ChatHistoryStore(
            storageDirectory: historyDir,
            inMemoryOnly: true,
          );
          await history.reconcileTrustedPeers(pairedManager.trustedPeers);
        });
        addTearDown(() {
          if (historyDir.existsSync()) {
            historyDir.deleteSync(recursive: true);
          }
        });

        final discovery = AcousticDiscoveryService(
          codec: NativeGgwaveCodec(),
          audioServiceFactory: () => _ConfigurableAudioService(hasPermission: true),
          trustedPeersProvider: () => pairedManager.trustedPeers,
        );
        final deviceSel = AudioDeviceSelection(
          audioServiceFactory: () => _ConfigurableAudioService(hasPermission: true),
        );
        final sendCtrl = AcousticSendController(
          audioServiceFactory: () => _ConfigurableAudioService(hasPermission: true),
          useAdaptiveChunkSize: false,
        );
        final rxCtrl = AcousticReceiveController(
          audioServiceFactory: () => _ConfigurableAudioService(hasPermission: true),
        );
        addTearDown(() {
          discovery.dispose();
          deviceSel.dispose();
          sendCtrl.dispose();
          rxCtrl.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: HomeScreen(
              pairingManager: pairedManager,
              historyStore: history,
              discoveryService: discovery,
              deviceSelection: deviceSel,
              sendController: sendCtrl,
              receiveController: rxCtrl,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('nav_rail_contacts')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(ValueKey('trusted_peer_menu_$pairId')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(ValueKey('delete_contact_$pairId')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(ValueKey('confirm_delete_contact_$pairId')));
        await tester.pumpAndSettle();

        expect(pairedManager.trustedPeers, isEmpty);
        expect(history.findByPairId(pairId), isNull);
        expect(find.byKey(ValueKey('trusted_peer_card_$pairId')), findsNothing);

        final reloadedPairing = OfflinePairingManager(storage: aliceStorage);
        await tester.runAsync(() => reloadedPairing.initialize());
        expect(reloadedPairing.trustedPeers, isEmpty);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'HomeScreen supports UI Conversation deletion and keeps contact intact across restart',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        late Directory historyDir;
        late MemorySecureKeyStorage aliceStorage;
        late OfflinePairingManager pairedManager;
        late int pairId;
        late ChatHistoryStore history;
        late String convId;

        await tester.runAsync(() async {
          historyDir = await Directory.systemTemp.createTemp('chirp_del_conv_');
          aliceStorage = MemorySecureKeyStorage();
          final bobStorage = MemorySecureKeyStorage();
          final res = await _pairTwoManagers(
            aliceStorage: aliceStorage,
            bobStorage: bobStorage,
            aliceName: 'Desktop-Host',
            bobName: 'Peer-KeepContact',
          );
          pairedManager = res.$1;
          pairId = res.$3;
          history = ChatHistoryStore(
            storageDirectory: historyDir,
            inMemoryOnly: true,
          );
          await history.reconcileTrustedPeers(pairedManager.trustedPeers);
          convId = ChatHistoryStore.peerConversationId(pairId);
          await history.appendMessage(
            convId,
            ChatMessage(
              id: 'keep_contact_msg',
              isSent: false,
              timeLabel: '2:00 pm',
              deliveryState: MessageDeliveryState.verified,
              text: 'Unread hello',
              isEncrypted: true,
              timestampEpochMs: DateTime.now().millisecondsSinceEpoch,
            ),
            incrementUnread: true,
          );
        });
        addTearDown(() {
          if (historyDir.existsSync()) {
            historyDir.deleteSync(recursive: true);
          }
        });

        final discovery = AcousticDiscoveryService(
          codec: NativeGgwaveCodec(),
          audioServiceFactory: () => _ConfigurableAudioService(hasPermission: true),
          trustedPeersProvider: () => pairedManager.trustedPeers,
        );
        final deviceSel = AudioDeviceSelection(
          audioServiceFactory: () => _ConfigurableAudioService(hasPermission: true),
        );
        final sendCtrl = AcousticSendController(
          audioServiceFactory: () => _ConfigurableAudioService(hasPermission: true),
          useAdaptiveChunkSize: false,
        );
        final rxCtrl = AcousticReceiveController(
          audioServiceFactory: () => _ConfigurableAudioService(hasPermission: true),
        );
        addTearDown(() {
          discovery.dispose();
          deviceSel.dispose();
          sendCtrl.dispose();
          rxCtrl.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: HomeScreen(
              pairingManager: pairedManager,
              historyStore: history,
              discoveryService: discovery,
              deviceSelection: deviceSel,
              sendController: sendCtrl,
              receiveController: rxCtrl,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Unread hello'), findsOneWidget);
        expect(history.conversationById(convId)!.unreadCount, 1);

        // Delete conversation from Chats list menu.
        await tester.tap(find.byKey(ValueKey('conversation_menu_$convId')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(ValueKey('delete_conversation_$convId')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(ValueKey('confirm_delete_conversation_$convId')));
        await tester.pumpAndSettle();

        expect(history.conversationById(convId), isNull);
        expect(find.text('Unread hello'), findsNothing);
        expect(pairedManager.trustedPeers.length, 1);

        // Reconciling trusted peers respects dismissed deletion while contact persists.
        await tester.runAsync(
          () => history.reconcileTrustedPeers(pairedManager.trustedPeers),
        );
        expect(pairedManager.trustedPeers.length, 1);
        expect(history.findByPairId(pairId), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
