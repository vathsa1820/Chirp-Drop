import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/ggwave/ggwave_native.dart';
import 'package:chirpdrop/services/platform/platform.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

bool _containsSubsequence(List<int> haystack, List<int> needle) {
  if (needle.isEmpty || needle.length > haystack.length) return false;
  for (int i = 0; i <= haystack.length - needle.length; i++) {
    bool match = true;
    for (int j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        match = false;
        break;
      }
    }
    if (match) return true;
  }
  return false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Task 1: Encrypted Staging At Rest, Nonces, Key Lifecycle & Tampering', () {
    late Directory tempRoot;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('chirpdrop_stage_sec_');
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('encrypts payload.part, chunks.log, and manifest.json at rest using OS-protected keys', () async {
      final ckptRoot = Directory('${tempRoot.path}${Platform.pathSeparator}ckpt');
      final keyDir = Directory('${tempRoot.path}${Platform.pathSeparator}dpapi');
      final SecureKeyStorage keyStore = Platform.isWindows
          ? WindowsDpapiKeyStorage(storageDirectory: keyDir)
          : MemorySecureKeyStorage();
      final store = TransferResumeStore(
        directory: ckptRoot,
        secureKeyStorage: keyStore,
        encryptAtRest: true,
      );

      final secretText = 'TOP-SECRET-ACOUSTIC-STAGING-PAYLOAD-XYZ-2026!';
      final secretBytes = Uint8List.fromList([
        ...utf8.encode(secretText),
        ...List<int>.generate(40, (i) => (i * 11 + 3) & 0xFF),
      ]);
      final prep = FileTransferCodec.prepareTransfer(
        fileName: 'confidential_report.pdf',
        fileBytes: secretBytes,
        chunkSize: 32,
      );

      final rx = FileTransferReceiverSession.diskBacked(
        expectedFileId: prep.metadata.fileId,
        stagingFileResolver: store.stagingPayloadFileFor,
        stagingEncryptionResolver: store.createSinkStagingContext,
        autoFinalizeOnLastChunk: false,
      );

      await store.prepareStagingKeyAsync(prep.metadata);
      rx.ingestValidatedPdu(
        MetaTransferPdu(metadata: prep.metadata, transportPacketId: 1, crc32: 0),
      );
      store.saveMetadata(prep.metadata);

      rx.ingestValidatedPdu(
        ChunkTransferPdu(chunk: prep.chunks[0], transportPacketId: 2, crc32: 0),
      );
      store.recordStagedChunk(prep.metadata, prep.chunks[0]);
      rx.ingestValidatedPdu(
        ChunkTransferPdu(chunk: prep.chunks[1], transportPacketId: 3, crc32: 0),
      );
      store.recordStagedChunk(prep.metadata, prep.chunks[1]);
      store.flushAndCloseLogs();
      await rx.flushAndCloseHandle();

      final dir = store.checkpointDirectoryFor(prep.metadata);
      final manifestRaw = File(
        '${dir.path}${Platform.pathSeparator}manifest.json',
      ).readAsStringSync();
      final logRaw = File(
        '${dir.path}${Platform.pathSeparator}chunks.log',
      ).readAsStringSync();
      final partRaw = File(
        '${dir.path}${Platform.pathSeparator}payload.part',
      ).readAsBytesSync();

      // Zero plaintext payload, filename, or full SHA-256 on disk.
      expect(manifestRaw, contains('"encrypted":true'));
      expect(manifestRaw, isNot(contains('confidential_report.pdf')));
      expect(manifestRaw, isNot(contains(prep.metadata.sha256Hex)));
      expect(logRaw.trim().startsWith('ENC1:'), isTrue);
      expect(logRaw, isNot(contains('"seq"')));
      expect(logRaw, isNot(contains(computeSha256Hex(prep.chunks[0].data))));
      expect(
        _containsSubsequence(partRaw, utf8.encode('TOP-SECRET-ACOUSTIC')),
        isFalse,
      );

      // Staging master key is persisted in SecureKeyStorage.
      final keyId = StagingEncryptionContext.storageKeyFor(
        fileId: prep.metadata.fileId,
        sha256Hex: prep.metadata.sha256Hex,
      );
      final persistedKey = await keyStore.readSecret(keyId);
      expect(persistedKey, isNotNull);
      expect(persistedKey!.length, 32);

      // Restart store with empty memory cache and finish remaining chunks -> verify SHA-256 & cleanup.
      store.wipeCachedSecrets();
      final restartedStore = TransferResumeStore(
        directory: ckptRoot,
        secureKeyStorage: keyStore,
        encryptAtRest: true,
      );
      await restartedStore.prepareAllStagingKeysAsync();
      final summaries = restartedStore.listRecoverableSummaries();
      expect(summaries.length, 1);
      expect(summaries.single.verifiedChunkCount, 2);
      expect(summaries.single.metadata.fileName, 'confidential_report.pdf');

      final rx2 = FileTransferReceiverSession.diskBacked(
        expectedFileId: prep.metadata.fileId,
        stagingFileResolver: restartedStore.stagingPayloadFileFor,
        stagingEncryptionResolver: restartedStore.createSinkStagingContext,
        autoFinalizeOnLastChunk: false,
      );
      final lookup = restartedStore.loadForDiskResume(
        prep.metadata,
        onPrepareSink: (m, hasPrior) =>
            rx2.beginCheckpointRestore(metadata: m, markAsResumed: hasPrior),
        onSeedChunk: rx2.restoreCheckpointChunk,
      );
      expect(lookup.status, ResumeLookupStatus.matched);
      expect(lookup.verifiedChunkCount, 2);
      rx2.finishCheckpointRestore(finalizeNow: false);

      for (int s = 2; s < prep.chunks.length; s++) {
        rx2.ingestValidatedPdu(
          ChunkTransferPdu(chunk: prep.chunks[s], transportPacketId: 10 + s, crc32: 0),
        );
        restartedStore.recordStagedChunk(prep.metadata, prep.chunks[s]);
      }

      final fin = await rx2.finalizeDiskTransferAsync();
      expect(fin.isCompleteAndVerified, isTrue);
      final verifiedOut = File(fin.completedTransfer!.stagingFilePath!);
      expect(verifiedOut.readAsBytesSync(), equals(secretBytes));

      await restartedStore.deleteCheckpointAsync(
        fileId: prep.metadata.fileId,
        sha256Hex: prep.metadata.sha256Hex,
      );
      expect(dir.existsSync(), isFalse);
      expect(await keyStore.readSecret(keyId), isNull);
    });

    test('guarantees unique (key, nonce) across re-seals & binds ciphertext to chunk slot AAD', () {
      final key = ChirpCryptoUtils.randomBytes(32);
      final payload = Uint8List.fromList(List<int>.filled(64, 0x41));
      final prep = FileTransferCodec.prepareTransfer(
        fileName: 'nonce_test.bin',
        fileBytes: payload,
        chunkSize: 32,
      );

      final ctx1 = StagingEncryptionContext.fromMasterKey(
        masterKey: key,
        metadata: prep.metadata,
      );
      final ctx2 = StagingEncryptionContext.fromMasterKey(
        masterKey: key,
        metadata: prep.metadata,
      );

      // Same chunk encrypted twice (same context & restarted context) yields distinct ciphertexts/salts/counters.
      final sealA = ctx1.sealChunkSlot(0, prep.chunks[0].data);
      final sealB = ctx1.sealChunkSlot(0, prep.chunks[0].data);
      final sealRestart = ctx2.sealChunkSlot(0, prep.chunks[0].data);
      expect(sealA, isNot(equals(sealB)));
      expect(sealA, isNot(equals(sealRestart)));

      // Swapping encrypted slot 0 into slot 1 fails AAD authentication.
      expect(
        () => ctx1.openChunkSlot(1, sealA),
        throwsA(isA<AuthenticationFailedException>()),
      );
      expect(ctx1.openChunkSlot(0, sealA), equals(prep.chunks[0].data));
      expect(ctx1.openChunkSlot(0, sealRestart), equals(prep.chunks[0].data));

      // Wiping secrets clears buffers and blocks further cryptographic operations.
      ctx1.wipeSecrets();
      expect(ctx1.isWiped, isTrue);
      expect(
        () => ctx1.sealChunkSlot(0, prep.chunks[0].data),
        throwsA(isA<ChirpSecurityException>()),
      );
      ctx2.wipeSecrets();
      ChirpCryptoUtils.zeroBytes(key);
    });

    test('tolerates crash-truncated log tail while rejecting tampered logs, wrong keys & missing keys', () async {
      final ckptRoot = Directory('${tempRoot.path}${Platform.pathSeparator}ckpt2');
      final keyStore = MemorySecureKeyStorage();
      final store = TransferResumeStore(
        directory: ckptRoot,
        secureKeyStorage: keyStore,
        encryptAtRest: true,
      );

      final bytes = Uint8List.fromList(List<int>.generate(128, (i) => i ^ 0x55));
      final prep = FileTransferCodec.prepareTransfer(
        fileName: 'tamper_case.bin',
        fileBytes: bytes,
        chunkSize: 32,
      );

      final rx = FileTransferReceiverSession.diskBacked(
        expectedFileId: prep.metadata.fileId,
        stagingFileResolver: store.stagingPayloadFileFor,
        stagingEncryptionResolver: store.createSinkStagingContext,
        autoFinalizeOnLastChunk: false,
      );
      rx.ingestValidatedPdu(
        MetaTransferPdu(metadata: prep.metadata, transportPacketId: 1, crc32: 0),
      );
      store.saveMetadata(prep.metadata);
      rx.ingestValidatedPdu(
        ChunkTransferPdu(chunk: prep.chunks[0], transportPacketId: 2, crc32: 0),
      );
      store.recordStagedChunk(prep.metadata, prep.chunks[0]);
      rx.ingestValidatedPdu(
        ChunkTransferPdu(chunk: prep.chunks[1], transportPacketId: 3, crc32: 0),
      );
      store.recordStagedChunk(prep.metadata, prep.chunks[1]);
      store.flushAndCloseLogs();
      await rx.flushAndCloseHandle();

      final dir = store.checkpointDirectoryFor(prep.metadata);
      final logFile = File('${dir.path}${Platform.pathSeparator}chunks.log');
      final originalLog = logFile.readAsStringSync();

      // 1. Simulated mid-append crash leaving an incomplete unterminated line at EOF preserves chunks 0 & 1.
      logFile.writeAsStringSync('${originalLog}ENC1:truncated_mid_write', flush: true);
      expect(store.listRecoverableSummaries().single.verifiedChunkCount, 2);

      // 2. Replacing complete newline-terminated log with unauthenticated plaintext is rejected.
      logFile.writeAsStringSync('0:32:${computeSha256Hex(prep.chunks[0].data)}\n', flush: true);
      expect(
        () => store.listRecoverableSummaries(),
        throwsA(isA<FileTransferProtocolException>()),
      );
      final badLogLookup = store.loadForDiskResume(
        prep.metadata,
        onPrepareSink: (_, _) {},
        onSeedChunk: (_, _) {},
      );
      expect(badLogLookup.status, ResumeLookupStatus.corrupted);

      // 3. Bit-flipped complete ENC1 log line is rejected.
      final firstLineEnd = originalLog.indexOf('\n');
      final tamperedChar = originalLog[8] == 'A' ? 'B' : 'A';
      final tamperedLog =
          '${originalLog.substring(0, 8)}$tamperedChar${originalLog.substring(9, firstLineEnd + 1)}';
      logFile.writeAsStringSync(tamperedLog, flush: true);
      expect(
        () => store.listRecoverableSummaries(),
        throwsA(isA<FileTransferProtocolException>()),
      );

      // 4. Restore valid log, then swap in invalid-length & wrong master keys -> rejected cleanly.
      logFile.writeAsStringSync(originalLog, flush: true);
      final keyId = StagingEncryptionContext.storageKeyFor(
        fileId: prep.metadata.fileId,
        sha256Hex: prep.metadata.sha256Hex,
      );
      await keyStore.writeSecret(keyId, Uint8List(16)); // Invalid length
      store.wipeCachedSecrets();
      expect(
        () => store.listRecoverableSummaries(),
        throwsA(isA<FileTransferProtocolException>()),
      );

      await keyStore.writeSecret(keyId, ChirpCryptoUtils.randomBytes(32)); // Wrong key
      store.wipeCachedSecrets();
      expect(
        () => store.listRecoverableSummaries(),
        throwsA(isA<FileTransferProtocolException>()),
      );

      await keyStore.deleteSecret(keyId); // Missing key
      store.wipeCachedSecrets();
      final missingLookup = store.loadForDiskResume(
        prep.metadata,
        onPrepareSink: (_, _) {},
        onSeedChunk: (_, _) {},
      );
      expect(missingLookup.status, ResumeLookupStatus.corrupted);
    });

    test('encrypts ephemeral (non-resumable) payload.part at rest when using StagingEncryptionContext.ephemeral', () async {
      final bytes = Uint8List.fromList(utf8.encode('EPHEMERAL-SENSITIVE-DATA-BLOCK-9999'));
      final prep = FileTransferCodec.prepareTransfer(
        fileName: 'ephemeral.txt',
        fileBytes: bytes,
        chunkSize: 16,
      );
      final stageDir = Directory('${tempRoot.path}${Platform.pathSeparator}ephemeral');
      final rx = FileTransferReceiverSession.diskBacked(
        expectedFileId: prep.metadata.fileId,
        stagingDirectory: stageDir,
        stagingEncryptionResolver: (meta) =>
            StagingEncryptionContext.ephemeral(metadata: meta),
      );

      rx.ingestValidatedPdu(
        MetaTransferPdu(metadata: prep.metadata, transportPacketId: 1, crc32: 0),
      );
      for (int i = 0; i < prep.chunks.length - 1; i++) {
        rx.ingestValidatedPdu(
          ChunkTransferPdu(chunk: prep.chunks[i], transportPacketId: 2 + i, crc32: 0),
        );
      }
      await rx.flushAndCloseHandle();
      final onDisk = File(rx.stagingFilePath!).readAsBytesSync();
      expect(
        _containsSubsequence(onDisk, utf8.encode('EPHEMERAL-SENSITIVE')),
        isFalse,
      );
      await rx.discardStaging();
    });
  });

  group('Task 2: macOS/iOS Platform Interfaces, Apple Adapters & Readiness', () {
    test('platform factory routes macOS/iOS cleanly without faking native support', () {
      final macAudio = createPlatformAudioService(hostOverride: ChirpHostPlatform.macos);
      final iosAudio = createPlatformAudioService(hostOverride: ChirpHostPlatform.ios);
      expect(macAudio, isA<AppleAudioIoService>());
      expect(iosAudio, isA<AppleAudioIoService>());

      final macKeys = createPlatformSecureKeyStorage(
        hostOverride: ChirpHostPlatform.macos,
      );
      final iosKeys = createPlatformSecureKeyStorage(
        hostOverride: ChirpHostPlatform.ios,
      );
      expect(macKeys, isA<AppleKeychainKeyStorage>());
      expect(iosKeys, isA<AppleKeychainKeyStorage>());
      expect(macKeys.isHardwareOrOsProtected, isTrue);

      // Without Xcode Swift plugins registered, adapters fail honestly.
      expect(
        () => macAudio.hasMicrophonePermission(),
        throwsA(isA<AudioDeviceException>()),
      );
      expect(
        () => iosKeys.readSecret('test'),
        throwsA(isA<ChirpSecurityException>()),
      );

      final macReport = ChirpPlatformReadiness.forPlatform(ChirpHostPlatform.macos);
      final iosReport = ChirpPlatformReadiness.forPlatform(ChirpHostPlatform.ios);
      final winReport = ChirpPlatformReadiness.forPlatform(ChirpHostPlatform.windows);
      final andReport = ChirpPlatformReadiness.forPlatform(ChirpHostPlatform.android);
      expect(macReport.isFullyImplementedAndBuildable, isFalse);
      expect(iosReport.isFullyImplementedAndBuildable, isFalse);
      expect(winReport.isFullyImplementedAndBuildable, isTrue);
      expect(andReport.isFullyImplementedAndBuildable, isTrue);
      expect(macReport.requiredNativeComponents, isNotEmpty);
      expect(
        iosReport.requiredEntitlementsAndKeys,
        anyElement(contains('NSMicrophoneUsageDescription')),
      );
    });

    test('Apple MethodChannel/EventChannel adapters work cleanly across audio, Keychain & files', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

      // 1. Mock Apple Audio MethodChannel + EventChannel
      bool captureRunning = false;
      Object? lastMicPermArgs;
      messenger.setMockMethodCallHandler(
        const MethodChannel(AppleAudioIoService.methodChannelName),
        (call) async {
          switch (call.method) {
            case 'hasMicrophonePermission':
              lastMicPermArgs = call.arguments;
              return true;
            case 'requestMicrophonePermission':
              return true;
            case 'listInputDevices':
              return [
                {'id': 'builtin-mic', 'name': 'iPhone Mic', 'maxChannels': 1},
              ];
            case 'listOutputDevices':
              return [
                {'id': 'builtin-spk', 'name': 'iPhone Speaker', 'maxChannels': 2},
              ];
            case 'startCapture':
              captureRunning = true;
              return null;
            case 'stopCapture':
              captureRunning = false;
              return null;
            case 'play':
              return null;
            case 'record':
              return {
                'samples': Float32List.fromList([0.1, -0.2, 0.3]),
                'sampleRate': 48000,
                'channels': 1,
              };
            default:
              return null;
          }
        },
      );
      messenger.setMockStreamHandler(
        const EventChannel(AppleAudioIoService.streamChannelName),
        MockStreamHandler.inline(
          onListen: (args, events) {
            events.success(Float32List.fromList([0.25, -0.25, 0.5]));
          },
        ),
      );

      // 2. Mock Apple Keychain MethodChannel
      final keychainMem = <String, Uint8List>{};
      messenger.setMockMethodCallHandler(
        const MethodChannel(AppleKeychainKeyStorage.methodChannelName),
        (call) async {
          switch (call.method) {
            case 'writeSecret':
              keychainMem[call.arguments['key'] as String] =
                  Uint8List.fromList(call.arguments['value'] as Uint8List);
              return null;
            case 'readSecret':
              return keychainMem[call.arguments['key'] as String];
            case 'deleteSecret':
              keychainMem.remove(call.arguments['key'] as String);
              return null;
            case 'listKeys':
              final prefix = call.arguments['prefix'] as String? ?? '';
              return keychainMem.keys.where((k) => k.startsWith(prefix)).toList();
            case 'clearAll':
              keychainMem.clear();
              return null;
            default:
              return null;
          }
        },
      );

      // 3. Mock Apple Files MethodChannel
      final sandboxDir = Directory.systemTemp.createTempSync('chirp_apple_sandbox_');
      addTearDown(() {
        messenger.setMockMethodCallHandler(
          const MethodChannel(AppleAudioIoService.methodChannelName),
          null,
        );
        messenger.setMockStreamHandler(
          const EventChannel(AppleAudioIoService.streamChannelName),
          null,
        );
        messenger.setMockMethodCallHandler(
          const MethodChannel(AppleKeychainKeyStorage.methodChannelName),
          null,
        );
        messenger.setMockMethodCallHandler(
          const MethodChannel(AppleFileStorageAdapter.methodChannelName),
          null,
        );
        if (sandboxDir.existsSync()) sandboxDir.deleteSync(recursive: true);
      });

      final pickedFile = File('${sandboxDir.path}/sample.pdf')
        ..writeAsBytesSync([1, 2, 3, 4], flush: true);
      messenger.setMockMethodCallHandler(
        const MethodChannel(AppleFileStorageAdapter.methodChannelName),
        (call) async {
          switch (call.method) {
            case 'getStorageDirectories':
              return {
                'documentsDir': '${sandboxDir.path}/Documents',
                'appSupportDir': '${sandboxDir.path}/ApplicationSupport',
              };
            case 'pickDocument':
              return {
                'path': pickedFile.path,
                'fileName': 'sample.pdf',
                'sizeBytes': 4,
                'isTemporary': true,
              };
            case 'hasPhotoPermission':
              return true;
            case 'cleanupTempFile':
              final p = File(call.arguments['path'] as String);
              if (p.existsSync()) p.deleteSync();
              return true;
            default:
              return null;
          }
        },
      );

      // Verify AppleAudioIoService
      final audio = AppleAudioIoService(isIos: true);
      expect(await audio.hasMicrophonePermission(), isTrue);
      expect(lastMicPermArgs, equals({'promptIfDenied': true}));
      expect((await audio.listInputDevices()).single.name, 'iPhone Mic');
      final cap = await audio.startCapture();
      final firstChunk = await cap.stream.first;
      expect(captureRunning, isTrue);
      expect(firstChunk, equals(Float32List.fromList([0.25, -0.25, 0.5])));
      await cap.stop();
      expect(captureRunning, isFalse);
      final rec = await audio.record(const Duration(milliseconds: 20));
      expect(rec.samples.length, 3);
      await audio.dispose();

      // Verify AppleKeychainKeyStorage
      final keychain = AppleKeychainKeyStorage();
      await keychain.writeSecret('pair_1', Uint8List.fromList([9, 8, 7]));
      expect(await keychain.readSecret('pair_1'), equals([9, 8, 7]));
      expect(await keychain.listKeys(prefix: 'pair_'), equals(['pair_1']));
      await keychain.deleteSecret('pair_1');
      expect(await keychain.readSecret('pair_1'), isNull);

      // Verify AppleFileStorageAdapter & AppleDevicePermissionService
      final files = AppleFileStorageAdapter(isIos: true);
      final recvDir = await files.resolveReceiveDirectory();
      expect(recvDir.path, contains('Documents'));
      expect(files.resolveResumeStagingDirectory().path, contains('ApplicationSupport'));
      final picked = await files.pickAttachment(source: AttachmentPickSource.document);
      expect(picked!.fileName, 'sample.pdf');
      expect(picked.isTemporary, isTrue);
      await files.cleanupTemporaryPath(picked.path);
      expect(pickedFile.existsSync(), isFalse);

      final perms = AppleDevicePermissionService(isIos: true);
      expect(await perms.hasMicrophonePermission(), isTrue);
      expect(await perms.requestMicrophonePermission(), isTrue);
      expect(await perms.hasAttachmentLibraryPermission(), isTrue);
    });

    test('GGWave dynamic library lookup resolves Apple framework & dylib fallback paths cleanly', () {
      final macCandidates = GgwaveNativeBindings.libraryCandidatesFor(
        operatingSystem: 'macos',
        executablePath: '/Applications/ChirpDrop.app/Contents/MacOS/chirpdrop',
      );
      expect(
        macCandidates,
        contains('/Applications/ChirpDrop.app/Contents/Frameworks/libggwave.dylib'),
      );

      final iosCandidates = GgwaveNativeBindings.libraryCandidatesFor(
        operatingSystem: 'ios',
        executablePath: '/var/containers/Bundle/Application/ChirpDrop.app/chirpdrop',
      );
      expect(
        iosCandidates,
        contains('/var/containers/Bundle/Application/ChirpDrop.app/Frameworks/ggwave.framework/ggwave'),
      );

      final attempted = <String>[];
      final lib = GgwaveNativeBindings.openDynamicLibraryForPlatform(
        operatingSystem: 'macos',
        executablePath: '/Applications/ChirpDrop.app/Contents/MacOS/chirpdrop',
        openProcess: () {
          attempted.add('process');
          // DynamicLibrary.executable() does not expose ggwave_getDefaultParameters
          // in unit tests, exercising the providesSymbol fallback check.
          return DynamicLibrary.executable();
        },
        fileExists: (p) => p.endsWith('ggwave.framework/ggwave'),
        openByPath: (p) {
          attempted.add(p);
          return DynamicLibrary.executable();
        },
      );
      expect(lib, isNotNull);
      expect(attempted.first, 'process');
      expect(attempted.last, endsWith('ggwave.framework/ggwave'));
      expect(attempted.length, 2);
    });

    test('macOS and iOS Runner projects, Swift native plugins, entitlements, and offline Info.plist descriptions are present', () {
      final root = Directory.current;
      final requiredPaths = <String>[
        'native/ggwave/build_apple.sh',
        'macos/Runner/AppleAudioPlugin.swift',
        'macos/Runner/AppleKeychainPlugin.swift',
        'macos/Runner/AppleFilesPlugin.swift',
        'macos/Runner/ChirpDropGgwaveExport.h',
        'macos/Runner/ChirpDropGgwaveExport.c',
        'macos/Runner/Runner-Bridging-Header.h',
        'macos/Runner/MainFlutterWindow.swift',
        'macos/Runner/Info.plist',
        'macos/Runner/DebugProfile.entitlements',
        'macos/Runner/Release.entitlements',
        'macos/Runner.xcodeproj/project.pbxproj',
        'ios/Runner/AppleAudioPlugin.swift',
        'ios/Runner/AppleKeychainPlugin.swift',
        'ios/Runner/AppleFilesPlugin.swift',
        'ios/Runner/ChirpDropGgwaveExport.h',
        'ios/Runner/ChirpDropGgwaveExport.c',
        'ios/Runner/Runner-Bridging-Header.h',
        'ios/Runner/AppDelegate.swift',
        'ios/Runner/Info.plist',
        'ios/Runner.xcodeproj/project.pbxproj',
      ];
      for (final rel in requiredPaths) {
        expect(
          File('${root.path}/$rel').existsSync(),
          isTrue,
          reason: 'Expected Apple foundation file missing: $rel',
        );
      }

      for (final entPath in [
        'macos/Runner/DebugProfile.entitlements',
        'macos/Runner/Release.entitlements',
      ]) {
        final content = File('${root.path}/$entPath').readAsStringSync();
        expect(content, contains('com.apple.security.device.audio-input'));
        expect(content, contains('com.apple.security.files.user-selected.read-write'));
        expect(content, isNot(contains('com.apple.security.network.client')));
      }
      final releaseEnt =
          File('${root.path}/macos/Runner/Release.entitlements').readAsStringSync();
      expect(releaseEnt, isNot(contains('com.apple.security.network.server')));

      final macInfo = File('${root.path}/macos/Runner/Info.plist').readAsStringSync();
      final iosInfo = File('${root.path}/ios/Runner/Info.plist').readAsStringSync();
      expect(macInfo, contains('NSMicrophoneUsageDescription'));
      expect(iosInfo, contains('NSMicrophoneUsageDescription'));
      expect(iosInfo, contains('NSPhotoLibraryUsageDescription'));

      final macWindow =
          File('${root.path}/macos/Runner/MainFlutterWindow.swift').readAsStringSync();
      final iosDelegate =
          File('${root.path}/ios/Runner/AppDelegate.swift').readAsStringSync();
      for (final reg in [macWindow, iosDelegate]) {
        expect(reg, contains('AppleAudioPlugin.register'));
        expect(reg, contains('AppleKeychainPlugin.register'));
        expect(reg, contains('AppleFilesPlugin.register'));
        expect(reg, contains('chirpdrop_ggwave_symbol_table'));
      }

      final macProj =
          File('${root.path}/macos/Runner.xcodeproj/project.pbxproj').readAsStringSync();
      final iosProj =
          File('${root.path}/ios/Runner.xcodeproj/project.pbxproj').readAsStringSync();
      for (final proj in [macProj, iosProj]) {
        expect(proj, contains('AppleAudioPlugin.swift'));
        expect(proj, contains('AppleKeychainPlugin.swift'));
        expect(proj, contains('AppleFilesPlugin.swift'));
        expect(proj, contains('ChirpDropGgwaveExport.c'));
      }
      expect(iosProj, contains('-Wl,-exported_symbol,_ggwave_getDefaultParameters'));

      final macReport = ChirpPlatformReadiness.forPlatform(ChirpHostPlatform.macos);
      final iosReport = ChirpPlatformReadiness.forPlatform(ChirpHostPlatform.ios);
      expect(macReport.isFullyImplementedAndBuildable, isFalse);
      expect(iosReport.isFullyImplementedAndBuildable, isFalse);
      expect(
        macReport.audioImplementationSummary,
        contains('UNCOMPILED until Xcode on macOS builds Runner'),
      );
      expect(
        iosReport.audioImplementationSummary,
        contains('UNCOMPILED until Xcode on macOS builds Runner'),
      );
      expect(
        File('${root.path}/macos/Runner/AppleKeychainPlugin.swift').readAsStringSync(),
        contains('com.chirpdrop.app.keys.v2'),
      );
      expect(
        File('${root.path}/ios/Runner/AppleKeychainPlugin.swift').readAsStringSync(),
        contains('com.chirpdrop.app.keys.v2'),
      );
    });

    test('unified platform factories provide real permission and file adapters across all 4 OSes', () {
      for (final os in [
        ChirpHostPlatform.windows,
        ChirpHostPlatform.android,
        ChirpHostPlatform.macos,
        ChirpHostPlatform.ios,
      ]) {
        final perms = createPlatformPermissionService(hostOverride: os);
        final files = createPlatformFileAccessService(hostOverride: os);
        expect(perms.hostPlatform, os);
        expect(files.hostPlatform, os);
        final expectedReady =
            os == ChirpHostPlatform.windows || os == ChirpHostPlatform.android;
        expect(files.hasNativeFilePicker, expectedReady);
        expect(perms.requiredPlatformPermissionKeys, isNotEmpty);
      }
      expect(
        createPlatformPermissionService(hostOverride: ChirpHostPlatform.windows),
        isA<WindowsDevicePermissionService>(),
      );
      expect(
        createPlatformPermissionService(hostOverride: ChirpHostPlatform.android),
        isA<AndroidDevicePermissionService>(),
      );
      expect(
        createPlatformFileAccessService(hostOverride: ChirpHostPlatform.windows),
        isA<WindowsFileStorageAdapter>(),
      );
      expect(
        createPlatformFileAccessService(hostOverride: ChirpHostPlatform.android),
        isA<AndroidFileStorageAdapter>(),
      );
    });
  });
}
