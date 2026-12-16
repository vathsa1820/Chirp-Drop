import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestGgwaveCodec implements GgwaveCodec {
  final List<String> encodedWirePayloads = <String>[];
  final Map<int, String> _tagToWire = <int, String>{};
  int _nextTag = 1;

  @override
  Float32List encodeText(
    String text, {
    int protocolId = GgwaveConfig.defaultProtocolId,
    int volume = GgwaveConfig.defaultVolume,
  }) {
    final utf8Len = utf8.encode(text).length;
    if (utf8Len > GgwaveConfig.maxTextBytes) {
      throw GgwavePayloadTooLargeException(
        'Payload $utf8Len exceeds GGWave ${GgwaveConfig.maxTextBytes} B.',
      );
    }
    encodedWirePayloads.add(text);
    final id = _nextTag++;
    _tagToWire[id] = text;
    return Float32List(1024)..[0] = (0.05 + 0.01 * id).clamp(-0.99, 0.99);
  }

  @override
  GgwaveReceiverSession createReceiver() => _TestGgwaveRxSession(_tagToWire);
}

class _TestGgwaveRxSession implements GgwaveReceiverSession {
  _TestGgwaveRxSession(this._tagToWire);

  final Map<int, String> _tagToWire;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  List<String> feedFloat32(Float32List samples) {
    if (_closed) return const <String>[];
    final out = <String>[];
    for (int i = 0; i < samples.length; i += 1024) {
      final sample = samples[i];
      if (sample >= 0.055) {
        final id = ((sample - 0.05) / 0.01).round();
        final decoded = _tagToWire[id];
        if (decoded != null) {
          out.add(decoded);
        }
      }
    }
    return out;
  }

  @override
  String? decodePcmBytes(Uint8List pcmBytes) => null;

  @override
  void close() => _closed = true;
}

class _LoopbackCaptureSession implements AudioCaptureSession {
  _LoopbackCaptureSession(this.device, this.onStopped);

  @override
  final AudioDeviceInfo? device;

  final VoidCallback onStopped;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;
  Future<void> _deliveryChain = Future<void>.value();

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  Stream<Float32List> get stream => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  Future<void> deliverWaveform(
    Float32List samples, {
    int chunkFrames = 2048,
  }) {
    final next = _deliveryChain.then((_) async {
      for (int off = 0; off < samples.length && !_closed; off += chunkFrames) {
        final end = math.min(off + chunkFrames, samples.length);
        if (!_controller.isClosed) {
          _controller.add(Float32List.fromList(samples.sublist(off, end)));
        }
        await Future<void>.delayed(Duration.zero);
      }
    });
    _deliveryChain = next.catchError((_) {});
    return next;
  }

  @override
  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    await _controller.close();
    onStopped();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

class _VirtualSecurityBus {
  final List<_LoopbackCaptureSession> _aCaptures = <_LoopbackCaptureSession>[];
  final List<_LoopbackCaptureSession> _bCaptures = <_LoopbackCaptureSession>[];
  final List<Float32List> recordedAToBWaveforms = <Float32List>[];
  final List<Float32List> recordedBToAWaveforms = <Float32List>[];

  Float32List? Function(Float32List samples, int txIndex)? transformAToB;
  int aToBTx = 0;
  int bToATx = 0;

  AudioIoService createEndpoint({required bool isA}) {
    return _VirtualEndpoint(bus: this, isA: isA);
  }

  Future<void> injectReplayToB(Float32List capturedWaveform) async {
    for (final cap in List<_LoopbackCaptureSession>.from(_bCaptures)) {
      if (!cap.isClosed) {
        await cap.deliverWaveform(capturedWaveform);
      }
    }
  }

  Future<void> _onPlay({required bool fromA, required Float32List samples}) async {
    final idx = fromA ? aToBTx++ : bToATx++;
    final copy = Float32List.fromList(samples);
    if (fromA) {
      recordedAToBWaveforms.add(copy);
    } else {
      recordedBToAWaveforms.add(copy);
    }
    final out = (fromA && transformAToB != null)
        ? transformAToB!(copy, idx)
        : copy;
    if (out == null) return;
    final targets = List<_LoopbackCaptureSession>.from(
      fromA ? _bCaptures : _aCaptures,
    );
    for (final cap in targets) {
      if (!cap.isClosed) {
        unawaited(cap.deliverWaveform(out));
      }
    }
  }
}

class _VirtualEndpoint implements AudioIoService {
  _VirtualEndpoint({required this.bus, required this.isA});

  final _VirtualSecurityBus bus;
  final bool isA;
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
  Future<List<AudioDeviceInfo>> listInputDevices() async => [
    AudioDeviceInfo(
      id: '0',
      name: isA ? 'Dev-A Mic' : 'Dev-B Mic',
      isInput: true,
      isOutput: false,
      maxChannels: 1,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => [
    AudioDeviceInfo(
      id: '0',
      name: isA ? 'Dev-A Speaker' : 'Dev-B Speaker',
      isInput: false,
      isOutput: true,
      maxChannels: 2,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    _playing = true;
    try {
      await bus._onPlay(fromA: isA, samples: samples);
      return AudioPlaybackResult(
        samplesPlayed: samples.length,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: Duration(
          microseconds: (samples.length * 1e6 / format.sampleRate).round(),
        ),
      );
    } finally {
      _playing = false;
    }
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    _capturing = true;
    final dev = (await listInputDevices()).first;
    late final _LoopbackCaptureSession cap;
    cap = _LoopbackCaptureSession(dev, () {
      _capturing = false;
      (isA ? bus._aCaptures : bus._bCaptures).remove(cap);
    });
    (isA ? bus._aCaptures : bus._bCaptures).add(cap);
    return cap;
  }

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) =>
      throw UnimplementedError();

  @override
  Future<void> dispose() async {
    _disposed = true;
  }
}

Future<({OfflinePairingManager alice, OfflinePairingManager bob, int pairId})>
_pairVerifiedPeers({
  ChirpCipherSuite cipherSuite = ChirpCipherSuite.chaCha20Poly1305,
  SecureKeyStorage? aliceStorage,
  SecureKeyStorage? bobStorage,
}) async {
  final alice = OfflinePairingManager(
    storage: aliceStorage ?? MemorySecureKeyStorage(),
    localDeviceName: 'Alice Workstation',
  );
  final bob = OfflinePairingManager(
    storage: bobStorage ?? MemorySecureKeyStorage(),
    localDeviceName: 'Bob Pixel',
  );
  await alice.initialize();
  await bob.initialize();

  final offer = await alice.createPairingOffer(cipherSuite: cipherSuite);
  // Ensure shareable bundle never contains Alice's private X25519 seed.
  final reparsedOffer = PairingBundle.fromShareableCode(offer.toShareableCode());
  expect(reparsedOffer.publicKey, alice.localPublicKey);

  final accepted = await bob.acceptPairingOffer(reparsedOffer);
  final reparsedResponse = PairingBundle.fromShareableCode(
    accepted.responseBundle.toShareableCode(),
  );
  final completed = await alice.completePairingWithResponse(
    localOffer: offer,
    remoteResponse: reparsedResponse,
  );

  expect(accepted.sasCode, completed.sasCode);
  expect(accepted.sasCode.length, 6);
  expect(accepted.peer.pairId, completed.peer.pairId);

  // Unverified peers must not be permitted to open sessions.
  await expectLater(
    alice.openVerifiedSession(accepted.peer.pairId),
    throwsA(isA<PairingVerificationException>()),
  );

  await alice.confirmPeerTrust(completed.peer.pairId);
  await bob.confirmPeerTrust(accepted.peer.pairId);
  return (alice: alice, bob: bob, pairId: completed.peer.pairId);
}

void main() {
  group('Task 1: AEAD Ciphers, HKDF Parity & Integrity Verification', () {
    test('sync HKDF-SHA256 matches cryptography Hkdf reference & isolates domains', () async {
      final rootKey = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
      final salt = Uint8List.fromList(List<int>.generate(16, (i) => 200 - i));

      final syncKey = ChirpKeyDerivation.deriveSessionKeySync(
        rootKey: rootKey,
        salt: salt,
        domain: 'file_data',
        pairId: 12345,
        keyEpoch: 2,
        senderDir: 1,
        cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
      );

      final refHkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
      final refKey = await refHkdf.deriveKey(
        secretKey: SecretKeyData(rootKey),
        nonce: salt,
        info: ascii.encode('ChirpDrop-v2|file_data|pair=12345|epoch=2|dir=1|cipher=1'),
      );
      expect(syncKey, equals(Uint8List.fromList(await refKey.extractBytes())));

      final ackKey = ChirpKeyDerivation.deriveSessionKeySync(
        rootKey: rootKey,
        salt: salt,
        domain: 'file_ack',
        pairId: 12345,
        keyEpoch: 2,
        senderDir: 1,
        cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
      );
      final reverseDirKey = ChirpKeyDerivation.deriveSessionKeySync(
        rootKey: rootKey,
        salt: salt,
        domain: 'file_data',
        pairId: 12345,
        keyEpoch: 2,
        senderDir: 2,
        cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
      );
      expect(syncKey, isNot(equals(ackKey)));
      expect(syncKey, isNot(equals(reverseDirKey)));
    });

    test('evaluates ChaCha20-Poly1305 & AES-256-GCM round-trip, tamper, AAD & wrong key rejection', () {
      final key = Uint8List.fromList(List<int>.generate(32, (i) => (i * 19 + 7) & 0xFF));
      final wrongKey = Uint8List.fromList(key)..[0] ^= 0x01;
      final nonce = Uint8List.fromList(List<int>.generate(12, (i) => i + 10));
      final aad = Uint8List.fromList(utf8.encode('ChirpDrop-v2|META|ctx'));
      final wrongAad = Uint8List.fromList(utf8.encode('ChirpDrop-v2|CHUNK|ctx'));
      final plain = Uint8List.fromList(List<int>.generate(512, (i) => i & 0xFF));

      for (final suite in ChirpCipherSuite.values) {
        final aead = ChirpAeadCipher(suite);
        final sw = Stopwatch()..start();
        for (int iter = 0; iter < 50; iter++) {
          final box = aead.sealSync(
            plaintext: plain,
            key: key,
            nonce: nonce,
            aad: aad,
          );
          final out = aead.openSync(
            ciphertext: box.ciphertext,
            mac: box.mac,
            key: key,
            nonce: nonce,
            aad: aad,
          );
          expect(out, equals(plain));
        }
        sw.stop();
        debugPrint(
          'AEAD eval ${suite.displayName}: 50x512B seal+open in ${sw.elapsedMicroseconds} us',
        );

        final box = aead.sealSync(plaintext: plain, key: key, nonce: nonce, aad: aad);
        final flippedCt = Uint8List.fromList(box.ciphertext)..[12] ^= 0x80;
        expect(
          () => aead.openSync(
            ciphertext: flippedCt,
            mac: box.mac,
            key: key,
            nonce: nonce,
            aad: aad,
          ),
          throwsA(isA<AuthenticationFailedException>()),
        );

        final flippedMac = Uint8List.fromList(box.mac)..[0] ^= 0x01;
        expect(
          () => aead.openSync(
            ciphertext: box.ciphertext,
            mac: flippedMac,
            key: key,
            nonce: nonce,
            aad: aad,
          ),
          throwsA(isA<AuthenticationFailedException>()),
        );

        expect(
          () => aead.openSync(
            ciphertext: box.ciphertext,
            mac: box.mac,
            key: wrongKey,
            nonce: nonce,
            aad: aad,
          ),
          throwsA(isA<AuthenticationFailedException>()),
        );

        expect(
          () => aead.openSync(
            ciphertext: box.ciphertext,
            mac: box.mac,
            key: key,
            nonce: nonce,
            aad: wrongAad,
          ),
          throwsA(isA<AuthenticationFailedException>()),
        );
      }
    });
  });

  group('Task 2: Offline Pairing, Secure Key Storage, Nonce & Replay Protection', () {
    test('offline X25519 pairing, key rotation, unpair/reset, and low-order key rejection', () async {
      final aliceStorage = MemorySecureKeyStorage();
      final bobStorage = MemorySecureKeyStorage();
      final paired = await _pairVerifiedPeers(
        aliceStorage: aliceStorage,
        bobStorage: bobStorage,
      );

      final aliceSession = await paired.alice.openVerifiedSession(paired.pairId);
      final bobSession = await paired.bob.openVerifiedSession(paired.pairId);

      // Low-order all-zero public key must be rejected cleanly.
      final freshKp = await ChirpKeyDerivation.generateIdentityKeyPair();
      await expectLater(
        ChirpKeyDerivation.computeSharedSecret(
          localKeyPair: freshKp,
          remotePublicKeyBytes: Uint8List(32),
        ),
        throwsA(isA<PairingVerificationException>()),
      );

      // Seal message in epoch 1 before rotation.
      final epoch1Cipher = await aliceSession.sealGgwaveText('Epoch 1 secret');
      expect(await bobSession.openGgwaveText(epoch1Cipher), 'Epoch 1 secret');

      // Rotate key symmetrically on both peers (epoch 1 -> epoch 2).
      final rotSalt = Uint8List.fromList(List<int>.generate(16, (i) => i + 99));
      final oldRootSnapshot = Uint8List.fromList(aliceSession.record.rootKey);
      final aliceRot = await paired.alice.rotatePeerKey(
        paired.pairId,
        rotationSalt: rotSalt,
      );
      final bobRot = await paired.bob.rotatePeerKey(
        paired.pairId,
        rotationSalt: rotSalt,
      );
      expect(aliceRot.keyEpoch, 2);
      expect(bobRot.keyEpoch, 2);
      expect(aliceRot.rootKey, equals(bobRot.rootKey));
      expect(aliceRot.rootKey, isNot(equals(oldRootSnapshot)));

      // Old epoch message rejected under epoch 2!
      await expectLater(
        bobSession.openGgwaveText(epoch1Cipher),
        throwsA(isA<AuthenticationFailedException>()),
      );

      // New epoch message succeeds and persists counters across reload.
      final epoch2Cipher = await aliceSession.sealGgwaveText('Epoch 2 rotated!');
      expect(await bobSession.openGgwaveText(epoch2Cipher), 'Epoch 2 rotated!');

      // Replay of epoch2Cipher must be rejected!
      await expectLater(
        bobSession.openGgwaveText(epoch2Cipher),
        throwsA(isA<ReplayDetectedException>()),
      );

      // Simulated restart reloading persisted nonces & keys from SecureKeyStorage.
      final aliceRestarted = OfflinePairingManager(storage: aliceStorage);
      await aliceRestarted.initialize();
      final aliceRestartedSession = await aliceRestarted.openVerifiedSession(paired.pairId);
      expect(aliceRestartedSession.record.txTextCounter, 1);

      final postRestartCipher = await aliceRestartedSession.sealGgwaveText('After restart');
      final parsedBefore = EncryptedPacketCodec.inspectGgwaveText(epoch2Cipher);
      final parsedAfter = EncryptedPacketCodec.inspectGgwaveText(postRestartCipher);
      expect(parsedAfter.messageCounter, greaterThan(parsedBefore.messageCounter));
      expect(await bobSession.openGgwaveText(postRestartCipher), 'After restart');

      // Pairing reset / unpair removes secrets cleanly.
      await paired.alice.unpairPeer(paired.pairId);
      expect(paired.alice.pairedPeers, isEmpty);
      await expectLater(
        paired.alice.openVerifiedSession(paired.pairId),
        throwsA(isA<PairingVerificationException>()),
      );

      await paired.bob.resetIdentityAndPairings();
      expect(paired.bob.pairedPeers, isEmpty);
    });

    if (Platform.isWindows) {
      test('Windows DPAPI key storage encrypts secrets at rest and rejects tampered blobs', () async {
        final tempDir = Directory('E:\\flutter_temp\\dpapi_test_${DateTime.now().microsecondsSinceEpoch}');
        tempDir.createSync(recursive: true);
        addTearDown(() {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        });

        final storage = WindowsDpapiKeyStorage(storageDirectory: tempDir);
        final secret = Uint8List.fromList(utf8.encode('super-secret-x25519-seed-material'));
        await storage.writeSecret('identity.test', secret);

        final files = tempDir.listSync().whereType<File>().toList();
        expect(files.length, 1);
        final rawOnDisk = files.first.readAsBytesSync();
        expect(rawOnDisk, isNot(containsAll(secret)));

        final recovered = await storage.readSecret('identity.test');
        expect(recovered, equals(secret));

        // Corrupt on-disk DPAPI blob -> must reject cleanly.
        rawOnDisk[rawOnDisk.length - 3] ^= 0xFF;
        files.first.writeAsBytesSync(rawOnDisk, flush: true);
        await expectLater(
          storage.readSecret('identity.test'),
          throwsA(isA<ChirpSecurityException>()),
        );

        await storage.deleteSecret('identity.test');
        expect(await storage.readSecret('identity.test'), isNull);
      });
    }

    test('EncryptedPacketCodec guarantees unique nonces & rejects tampered/replayed/downgraded frames', () async {
      final paired = await _pairVerifiedPeers();
      final alice = await paired.alice.openVerifiedSession(paired.pairId);
      final bob = await paired.bob.openVerifiedSession(paired.pairId);

      final txCtx = alice.createFileTransferContext();
      final seenNonces = <String>{};
      final wires = <Uint8List>[];

      final meta = FileTransferMetadata(
        fileId: 77,
        fileName: 'confidential_report.pdf',
        totalSize: 96,
        chunkSize: 32,
        chunkCount: 3,
        sha256Digest: Uint8List(32)..[0] = 0xAB,
      );
      wires.add(FileTransferCodec.encodeMetaWirePacket(meta, encryption: txCtx));
      for (int seq = 0; seq < 3; seq++) {
        wires.add(
          FileTransferCodec.encodeChunkWirePacket(
            FileChunk(
              fileId: 77,
              sequenceNumber: seq,
              data: Uint8List.fromList(List<int>.filled(32, seq + 1)),
            ),
            encryption: txCtx,
          ),
        );
      }
      // Simulate retransmission of chunk 1 -> MUST produce a new distinct counter/nonce.
      wires.add(
        FileTransferCodec.encodeChunkWirePacket(
          FileChunk(
            fileId: 77,
            sequenceNumber: 1,
            data: Uint8List.fromList(List<int>.filled(32, 2)),
          ),
          encryption: txCtx,
        ),
      );

      for (final w in wires) {
        final inner = w.sublist(12, w.length - 4);
        final hdr = EncryptedPacketCodec.inspectEnvelopeHeader(inner);
        final nonce = EncryptedPacketCodec.buildTransferNonce(
          contextType: hdr.contextType,
          senderDirection: hdr.senderDirection,
          keyEpoch: hdr.keyEpoch,
          frameCounter: hdr.frameCounter,
        );
        expect(
          seenNonces.add(base64Encode(nonce)),
          isTrue,
          reason: 'Every encrypted packet (including retries) must use a unique nonce',
        );
        // Secret filename must NOT appear in plaintext on wire.
        expect(utf8.decode(w, allowMalformed: true), isNot(contains('confidential_report.pdf')));
      }

      // Out-of-order valid decryption succeeds (e.g. chunk 1 before chunk 0).
      expect(
        FileTransferCodec.decodeTransferWirePacket(wires[2], peerSession: bob, allowLegacyPlaintext: false),
        isA<ChunkTransferPdu>(),
      );
      expect(
        FileTransferCodec.decodeTransferWirePacket(wires[0], peerSession: bob, allowLegacyPlaintext: false),
        isA<MetaTransferPdu>(),
      );

      // Tampering outer CRC-fixed payload fails AEAD authentication AND does not advance replay window!
      final tamperedWire = Uint8List.fromList(wires[1]);
      tamperedWire[12 + 40] ^= 0x55;
      // Fix outer CRC so only AEAD authentication catches the inner tamper.
      final recomputedCrc = computeCrc32(tamperedWire.sublist(0, tamperedWire.length - 4));
      ByteData.sublistView(tamperedWire).setUint32(
        tamperedWire.length - 4,
        recomputedCrc,
        Endian.big,
      );
      expect(
        () => FileTransferCodec.decodeTransferWirePacket(
          tamperedWire,
          peerSession: bob,
          allowLegacyPlaintext: false,
        ),
        throwsA(isA<AuthenticationFailedException>()),
      );
      // Authentic packet wires[1] with same counter STILL succeeds afterward!
      expect(
        FileTransferCodec.decodeTransferWirePacket(wires[1], peerSession: bob, allowLegacyPlaintext: false),
        isA<ChunkTransferPdu>(),
      );

      // Replaying wires[1] now MUST be rejected by ReplayProtectionWindow!
      expect(
        () => FileTransferCodec.decodeTransferWirePacket(wires[1], peerSession: bob, allowLegacyPlaintext: false),
        throwsA(isA<ReplayDetectedException>()),
      );

      // Plaintext v1 downgrade packet rejected when allowLegacyPlaintext=false!
      final legacyPlainWire = FileTransferCodec.encodeMetaWirePacket(meta);
      expect(
        () => FileTransferCodec.decodeTransferWirePacket(
          legacyPlainWire,
          peerSession: bob,
          allowLegacyPlaintext: false,
        ),
        throwsA(isA<SecurityDowngradeException>()),
      );
      // Yet legacy v1 packet STILL decodes when allowLegacyPlaintext=true (backward compatibility).
      expect(
        FileTransferCodec.decodeTransferWirePacket(legacyPlainWire, allowLegacyPlaintext: true),
        isA<MetaTransferPdu>(),
      );

      txCtx.dispose();
    });
  });

  group('Task 1 & 2 End-to-End Integration: GGWave Text & Acoustic File Transfers', () {
    test('AcousticTextController encrypts/decrypts UTF-8 via GGWave and rejects tamper/replay/downgrade', () async {
      final paired = await _pairVerifiedPeers(cipherSuite: ChirpCipherSuite.aes256Gcm);
      final alice = await paired.alice.openVerifiedSession(paired.pairId);
      final bob = await paired.bob.openVerifiedSession(paired.pairId);

      final bus = _VirtualSecurityBus();
      final codec = _TestGgwaveCodec();

      final rxController = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.0,
        securitySession: bob,
        requireEncryption: true,
      );
      addTearDown(rxController.dispose);

      final txController = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.0,
        securitySession: alice,
        requireEncryption: true,
      );
      addTearDown(txController.dispose);

      final received = <String>[];
      rxController.receivedMessages.listen((ev) => received.add(ev.text));

      expect(await rxController.startListening(), isTrue);
      const secretMsg = 'Meet offline @ gate 7 🔒';
      final sendRes = await txController.sendText(secretMsg);
      expect(sendRes.succeeded, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(received, equals([secretMsg]));
      // Wire GGWave payload is opaque encrypted CD2:... envelope, never plaintext!
      expect(codec.encodedWirePayloads.single.startsWith('CD2:'), isTrue);
      expect(codec.encodedWirePayloads.single, isNot(contains('gate 7')));

      // Replay captured GGWave waveform -> rejected cleanly!
      await bus.injectReplayToB(bus.recordedAToBWaveforms.first);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(received.length, 1);
      expect(rxController.unauthenticatedMessageCount, 1);

      // Inject legacy plaintext GGWave waveform -> downgrade rejected cleanly!
      final legacyTx = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.0,
      );
      addTearDown(legacyTx.dispose);
      await legacyTx.sendText('spoofed plaintext');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(received.length, 1);
      expect(rxController.unauthenticatedMessageCount, 2);
    });

    test('encrypted bidirectional file transfer (AES-256-GCM) with lossy retry and replay rejection', () async {
      final paired = await _pairVerifiedPeers(cipherSuite: ChirpCipherSuite.aes256Gcm);
      final alice = await paired.alice.openVerifiedSession(paired.pairId);
      final bob = await paired.bob.openVerifiedSession(paired.pairId);

      final bus = _VirtualSecurityBus();
      // Drop first CHUNK 0 to trigger real ARQ retry with incremented nonce/counter!
      bus.transformAToB = (samples, idx) => idx == 1 ? null : samples;

      final saveDir = Directory('E:\\flutter_temp\\enc_rx_${DateTime.now().microsecondsSinceEpoch}');
      saveDir.createSync(recursive: true);
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
      });

      final modem = OfdmIntegratedModem();
      final receiver = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        ackPreSilenceSeconds: 0.02,
        ackPostSilenceSeconds: 0.15,
        ackEchoGuardSeconds: 0.0,
        securitySession: bob,
        requireEncryption: true,
      );
      addTearDown(receiver.dispose);

      final sender = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        requireAck: true,
        ackTimeout: const Duration(seconds: 3),
        maxRetries: 3,
        preSilenceSeconds: 0.02,
        chunkLeadSilenceSeconds: 0.02,
        postSilenceSeconds: 0.15,
        echoGuardSeconds: 0.0,
        securitySession: alice,
        requireEncryption: true,
      );
      addTearDown(sender.dispose);

      await receiver.startListening();
      final payload = Uint8List.fromList(
        List<int>.generate(68, (i) => (i * 41 + 13) & 0xFF),
      );
      final ok = await sender.sendBytes(
        fileName: 'secret_notes.txt',
        bytes: payload,
        fileId: 8801,
      );
      expect(ok, isTrue, reason: 'err=${sender.errorMessage} | rxStatus=${receiver.statusMessage}');
      expect(sender.receiverSha256Confirmed, isTrue);
      expect(sender.retransmissionCount, greaterThanOrEqualTo(1));

      for (int i = 0; i < 40 && receiver.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(receiver.phase, AcousticReceivePhase.completed);
      expect(receiver.verifiedSha256Hex, computeSha256Hex(payload));
      expect(File(receiver.savedFilePath!).readAsBytesSync(), equals(payload));

      // Replay first recorded encrypted META frame after transfer completion -> MUST reject!
      await receiver.startListening();
      await bus.injectReplayToB(bus.recordedAToBWaveforms.first);
      for (int i = 0; i < 40 && receiver.unauthenticatedPacketsCount == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(receiver.unauthenticatedPacketsCount, 1);
      expect(receiver.decodedMetaCount, 0);
    });

    test('encrypted interrupted transfer resume + 2 MB disk-backed streaming with bounded memory', () async {
      final tempRoot = Directory('E:\\flutter_temp\\enc_stream_${DateTime.now().microsecondsSinceEpoch}');
      tempRoot.createSync(recursive: true);
      addTearDown(() {
        if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
      });

      final paired = await _pairVerifiedPeers(cipherSuite: ChirpCipherSuite.chaCha20Poly1305);
      final alice = await paired.alice.openVerifiedSession(paired.pairId);
      final bob = await paired.bob.openVerifiedSession(paired.pairId);

      const twoMb = 2 * 1024 * 1024;
      final srcFile = File('${tempRoot.path}${Platform.pathSeparator}large_secret_2mb.bin');
      final raf = srcFile.openSync(mode: FileMode.write);
      final block = Uint8List(65536);
      for (int b = 0; b < twoMb ~/ block.length; b++) {
        for (int i = 0; i < block.length; i++) {
          block[i] = (b * 13 + i * 7) & 0xFF;
        }
        raf.writeFromSync(block);
      }
      raf.closeSync();
      final expectedDigest = (await computeFileSha256Streaming(srcFile)).digest;
      final expectedHex = formatDigestHex(expectedDigest);

      final resumeDir = Directory('${tempRoot.path}${Platform.pathSeparator}resume')..createSync();
      final resumeStore = TransferResumeStore(directory: resumeDir);

      // Phase 1: Stream first 1,000 chunks encrypted on disk, then simulate crash/interruption!
      final ctx1 = alice.createFileTransferContext();
      final sender1 = await FileTransferSenderSession.fromFile(
        srcFile,
        fileId: 9001,
        chunkSize: 512,
        encryptionContext: ctx1,
      );
      final rx1 = FileTransferReceiverSession.diskBacked(
        stagingFileResolver: resumeStore.stagingPayloadFileFor,
        stagingEncryptionResolver: resumeStore.createSinkStagingContext,
        autoFinalizeOnLastChunk: false,
        onEarlyChunkPromoted: resumeStore.recordStagedChunk,
        peerSession: bob,
        allowLegacyPlaintext: false,
      );
      final meta1 = await sender1.nextOutgoingWirePacketAsync();
      expect(rx1.ingestWirePacket(meta1!).status, PacketIngestStatus.accepted);
      resumeStore.saveMetadata(rx1.metadata!);

      for (int i = 0; i < 1000; i++) {
        final w = await sender1.nextOutgoingWirePacketAsync();
        final pdu = FileTransferCodec.decodeTransferWirePacket(
          w!,
          decryption: rx1.activeEncryptionContext,
          allowLegacyPlaintext: false,
        ) as ChunkTransferPdu;
        final res = rx1.ingestValidatedPdu(pdu);
        expect(res.status, PacketIngestStatus.accepted);
        resumeStore.recordStagedChunk(rx1.metadata!, pdu.chunk);
      }
      await rx1.flushAndCloseHandle();
      resumeStore.flushAndCloseLogs();
      await sender1.close();
      ctx1.dispose();
      bob.retireTransferSalt(ctx1.sessionSalt);

      // Phase 2: Resume remaining chunks under a BRAND NEW encrypted sessionSalt + key derivation!
      final ctx2 = alice.createFileTransferContext();
      expect(ctx2.sessionSalt, isNot(equals(ctx1.sessionSalt)));
      final sender2 = await FileTransferSenderSession.fromFile(
        srcFile,
        fileId: 9001,
        chunkSize: 512,
        encryptionContext: ctx2,
      );
      final rx2 = FileTransferReceiverSession.diskBacked(
        stagingFileResolver: resumeStore.stagingPayloadFileFor,
        stagingEncryptionResolver: resumeStore.createSinkStagingContext,
        autoFinalizeOnLastChunk: false,
        peerSession: bob,
        allowLegacyPlaintext: false,
      );

      final meta2 = await sender2.nextOutgoingWirePacketAsync();
      final meta2Ctx = bob.resolveIncomingTransferContext(meta2!);
      rx2.attachEncryptionContext(meta2Ctx);
      final meta2Pdu = FileTransferCodec.decodeTransferWirePacket(
        meta2,
        decryption: meta2Ctx,
        allowLegacyPlaintext: false,
      ) as MetaTransferPdu;
      final loaded = resumeStore.loadForDiskResume(
        meta2Pdu.metadata,
        onPrepareSink: (meta, hasPriorChunks) {
          rx2.beginCheckpointRestore(
            metadata: meta,
            markAsResumed: hasPriorChunks,
          );
        },
        onSeedChunk: rx2.restoreCheckpointChunk,
      );
      rx2.finishCheckpointRestore(finalizeNow: false);
      expect(loaded.verifiedChunkCount, 1000);

      // Receiver builds AEAD-encrypted resumeAck under ctx2's ACK key!
      final encryptedResumeAck = rx2.buildAckWirePacket();
      sender2.ingestAckWirePacket(encryptedResumeAck);
      expect(sender2.ackedChunkCount, 1000);
      expect(sender2.remainingChunkCount, sender2.metadata.chunkCount - 1000);

      final rssStart = ProcessInfo.currentRss;
      int rssPeak = rssStart;
      int delivered = 0;
      while (true) {
        final w = await sender2.nextOutgoingWirePacketAsync();
        if (w == null) break;
        final res = rx2.ingestWirePacket(w);
        expect(res.status, PacketIngestStatus.accepted);
        delivered++;
        if (delivered % 500 == 0) {
          final rss = ProcessInfo.currentRss;
          if (rss > rssPeak) rssPeak = rss;
        }
      }

      final fin = await rx2.finalizeDiskTransferAsync();
      expect(fin.isCompleteAndVerified, isTrue);
      expect(fin.completedTransfer!.sha256Hex, expectedHex);
      expect(File(fin.completedTransfer!.stagingFilePath!).lengthSync(), twoMb);

      await rx2.discardStaging();
      resumeStore.deleteCheckpoint(fileId: 9001, sha256Hex: expectedHex);
      await sender2.close();
      ctx2.dispose();

      final rssDeltaMb = (rssPeak - rssStart) / (1024 * 1024);
      debugPrint(
        'Encrypted 2MB streaming resume: remaining=$delivered, '
        'rssDelta=${rssDeltaMb.toStringAsFixed(2)} MB',
      );
      expect(rssDeltaMb, lessThan(48.0));
    });
  });
}
