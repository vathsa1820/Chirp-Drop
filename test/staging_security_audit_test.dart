import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Staging Encryption Security Audit Regression Tests', () {
    late Directory tempRoot;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('chirpdrop_audit_sec_');
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test(
      '1 & 2. Reopening transfer after repeated process/session initializations preserves verified chunks with distinct writer salts',
      () async {
        final ckptRoot = Directory('${tempRoot.path}${Platform.pathSeparator}ckpt');
        final keyStore = MemorySecureKeyStorage();
        final bytes = Uint8List.fromList(
          List<int>.generate(256, (i) => (i * 29 + 7) & 0xFF),
        );
        final prep = FileTransferCodec.prepareTransfer(
          fileName: 'repeated_restart_audit.bin',
          fileBytes: bytes,
          chunkSize: 32,
        );

        final observedPayloadSalts = <String>{};
        final observedLogSalts = <String>{};

        // Session 1: write chunks 0, 1 then simulate sudden close.
        {
          final store = TransferResumeStore(
            directory: ckptRoot,
            secureKeyStorage: keyStore,
            encryptAtRest: true,
          );
          await store.prepareStagingKeyAsync(prep.metadata);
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
          for (int s = 0; s < 2; s++) {
            rx.ingestValidatedPdu(
              ChunkTransferPdu(
                chunk: prep.chunks[s],
                transportPacketId: 10 + s,
                crc32: 0,
              ),
            );
            store.recordStagedChunk(prep.metadata, prep.chunks[s]);
          }
          store.flushAndCloseLogs();
          await rx.flushAndCloseHandle();
          store.wipeCachedSecrets();
        }

        // Sessions 2..4: repeated process restarts reading prior encrypted slots and adding more chunks.
        for (int sessionIdx = 1; sessionIdx <= 3; sessionIdx++) {
          final restarted = TransferResumeStore(
            directory: ckptRoot,
            secureKeyStorage: keyStore,
            encryptAtRest: true,
          );
          await restarted.prepareAllStagingKeysAsync();
          final rx = FileTransferReceiverSession.diskBacked(
            expectedFileId: prep.metadata.fileId,
            stagingFileResolver: restarted.stagingPayloadFileFor,
            stagingEncryptionResolver: restarted.createSinkStagingContext,
            autoFinalizeOnLastChunk: false,
          );
          final lookup = restarted.loadForDiskResume(
            prep.metadata,
            onPrepareSink: (m, hasPrior) =>
                rx.beginCheckpointRestore(metadata: m, markAsResumed: hasPrior),
            onSeedChunk: rx.restoreCheckpointChunk,
          );
          expect(lookup.status, ResumeLookupStatus.matched);
          expect(lookup.verifiedChunkCount, sessionIdx * 2);
          rx.finishCheckpointRestore(finalizeNow: false);

          final startSeq = sessionIdx * 2;
          for (int s = startSeq; s < startSeq + 2; s++) {
            rx.ingestValidatedPdu(
              ChunkTransferPdu(
                chunk: prep.chunks[s],
                transportPacketId: 100 * sessionIdx + s,
                crc32: 0,
              ),
            );
            restarted.recordStagedChunk(prep.metadata, prep.chunks[s]);
          }
          restarted.flushAndCloseLogs();
          await rx.flushAndCloseHandle();

          final dir = restarted.checkpointDirectoryFor(prep.metadata);
          final part = File(
            '${dir.path}${Platform.pathSeparator}${TransferResumeStore.stagingPayloadFileName}',
          ).readAsBytesSync();
          final stride = StagingEncryptionContext.slotStride(32);
          for (int s = 0; s < startSeq + 2; s++) {
            final saltSlice = Uint8List.sublistView(
              part,
              s * stride + 2,
              s * stride + 18,
            );
            observedPayloadSalts.add(
              ChirpCryptoUtils.encodeBase64UrlNoPad(saltSlice),
            );
          }
          final logLines = File(
            '${dir.path}${Platform.pathSeparator}chunks.log',
          ).readAsLinesSync();
          for (final l in logLines) {
            final frame = ChirpCryptoUtils.decodeBase64UrlNoPad(
              l.substring(StagingEncryptionContext.logLinePrefix.length),
            );
            observedLogSalts.add(
              ChirpCryptoUtils.encodeBase64UrlNoPad(frame.sublist(1, 17)),
            );
          }

          if (sessionIdx == 3) {
            // Reopen final session one last time to verify SHA-256 across all writer salts.
            final finalRx = FileTransferReceiverSession.diskBacked(
              expectedFileId: prep.metadata.fileId,
              stagingFileResolver: restarted.stagingPayloadFileFor,
              stagingEncryptionResolver: restarted.createSinkStagingContext,
              autoFinalizeOnLastChunk: false,
            );
            final finalLookup = restarted.loadForDiskResume(
              prep.metadata,
              onPrepareSink: (m, hasPrior) => finalRx.beginCheckpointRestore(
                metadata: m,
                markAsResumed: hasPrior,
              ),
              onSeedChunk: finalRx.restoreCheckpointChunk,
            );
            expect(finalLookup.verifiedChunkCount, prep.chunks.length);
            finalRx.finishCheckpointRestore(finalizeNow: false);
            final fin = await finalRx.finalizeDiskTransferAsync();
            expect(fin.isCompleteAndVerified, isTrue);
            expect(
              File(fin.completedTransfer!.stagingFilePath!).readAsBytesSync(),
              equals(bytes),
            );
          }
          restarted.wipeCachedSecrets();
        }

        // Multiple process restarts must produce distinct payload/log writer session salts.
        expect(observedPayloadSalts.length, greaterThanOrEqualTo(3));
        expect(observedLogSalts.length, greaterThanOrEqualTo(3));
      },
    );

    test(
      '3. Concurrent writer protection rejects simultaneous writers targeting the same checkpoint without corrupting owner state',
      () async {
        final ckptRoot = Directory(
          '${tempRoot.path}${Platform.pathSeparator}concurrent',
        );
        final keyStore = MemorySecureKeyStorage();
        final store1 = TransferResumeStore(
          directory: ckptRoot,
          secureKeyStorage: keyStore,
          encryptAtRest: true,
        );
        final store2 = TransferResumeStore(
          directory: ckptRoot,
          secureKeyStorage: keyStore,
          encryptAtRest: true,
        );
        final bytes = Uint8List.fromList(
          List<int>.generate(96, (i) => (i * 17) & 0xFF),
        );
        final prep = FileTransferCodec.prepareTransfer(
          fileName: 'concurrent_lock.bin',
          fileBytes: bytes,
          chunkSize: 32,
        );
        await store1.prepareStagingKeyAsync(prep.metadata);

        final sink1 = FileTransferReceiverSession.diskBacked(
          expectedFileId: prep.metadata.fileId,
          stagingFileResolver: store1.stagingPayloadFileFor,
          stagingEncryptionResolver: store1.createSinkStagingContext,
          autoFinalizeOnLastChunk: false,
        );
        final sink2 = FileTransferReceiverSession.diskBacked(
          expectedFileId: prep.metadata.fileId,
          stagingFileResolver: store2.stagingPayloadFileFor,
          stagingEncryptionResolver: store2.createSinkStagingContext,
          autoFinalizeOnLastChunk: false,
        );

        sink1.ingestValidatedPdu(
          MetaTransferPdu(metadata: prep.metadata, transportPacketId: 1, crc32: 0),
        );
        sink1.ingestValidatedPdu(
          ChunkTransferPdu(chunk: prep.chunks[0], transportPacketId: 2, crc32: 0),
        );
        store1.recordStagedChunk(prep.metadata, prep.chunks[0]);

        // Second concurrent sink opening the same payload.part must be rejected BEFORE truncating.
        expect(
          () => sink2.ingestValidatedPdu(
            MetaTransferPdu(metadata: prep.metadata, transportPacketId: 3, crc32: 0),
          ),
          throwsA(isA<FileTransferProtocolException>()),
        );

        // Second concurrent store appending chunks.log in the same folder must be rejected.
        expect(
          () => store2.recordStagedChunk(prep.metadata, prep.chunks[1]),
          throwsA(isA<FileTransferProtocolException>()),
        );

        // Second concurrent store calling loadForDiskResume while sink1 holds payload.part must be rejected.
        expect(
          () => store2.loadForDiskResume(
            prep.metadata,
            onPrepareSink: (_, _) {},
            onSeedChunk: (_, _) {},
          ),
          throwsA(isA<FileTransferProtocolException>()),
        );

        // Original writer completes cleanly without having been truncated.
        sink1.ingestValidatedPdu(
          ChunkTransferPdu(chunk: prep.chunks[1], transportPacketId: 4, crc32: 0),
        );
        store1.recordStagedChunk(prep.metadata, prep.chunks[1]);
        sink1.ingestValidatedPdu(
          ChunkTransferPdu(chunk: prep.chunks[2], transportPacketId: 5, crc32: 0),
        );
        store1.recordStagedChunk(prep.metadata, prep.chunks[2]);
        store1.flushAndCloseLogs();

        final fin = await sink1.finalizeDiskTransferAsync();
        expect(fin.isCompleteAndVerified, isTrue);
        expect(
          File(fin.completedTransfer!.stagingFilePath!).readAsBytesSync(),
          equals(bytes),
        );

        // Once owner 1 closes/finalizes, lock is released and new writer can initialize cleanly.
        await store1.deleteCheckpointAsync(
          fileId: prep.metadata.fileId,
          sha256Hex: prep.metadata.sha256Hex,
        );
        final sinkAfterRelease = FileTransferReceiverSession.diskBacked(
          expectedFileId: prep.metadata.fileId,
          stagingFileResolver: store2.stagingPayloadFileFor,
          stagingEncryptionResolver: store2.createSinkStagingContext,
          autoFinalizeOnLastChunk: false,
        );
        sinkAfterRelease.ingestValidatedPdu(
          MetaTransferPdu(metadata: prep.metadata, transportPacketId: 6, crc32: 0),
        );
        await sinkAfterRelease.discardStaging();
      },
    );

    test(
      '4. Nonce uniqueness under same derived key uses strictly monotonic uint48 counters and domain-separated salts',
      () {
        final masterKey = ChirpCryptoUtils.randomBytes(32);
        final payload = Uint8List.fromList(List<int>.generate(160, (i) => i));
        final prep = FileTransferCodec.prepareTransfer(
          fileName: 'monotonic_nonce.bin',
          fileBytes: payload,
          chunkSize: 32,
        );

        final ctx = StagingEncryptionContext.fromMasterKey(
          masterKey: masterKey,
          metadata: prep.metadata,
        );

        final chunkCounters = <int>[];
        final chunkSalts = <String>{};
        for (int i = 0; i < 8; i++) {
          final slot = ctx.sealChunkSlot(
            i % prep.chunks.length,
            prep.chunks[i % prep.chunks.length].data,
          );
          final salt = slot.sublist(2, 18);
          final view = ByteData.sublistView(slot);
          final ctr = view.getUint32(18, Endian.big) * 0x100000000 +
              view.getUint32(22, Endian.big);
          chunkSalts.add(ChirpCryptoUtils.encodeBase64UrlNoPad(salt));
          chunkCounters.add(ctr);
        }
        expect(chunkSalts.length, 1);
        expect(chunkCounters, equals([0, 1, 2, 3, 4, 5, 6, 7]));

        final logCounters = <int>[];
        final logSalts = <String>{};
        for (int i = 0; i < 5; i++) {
          final seq = i % prep.chunks.length;
          final line = ctx.sealLogRecord(
            sequenceNumber: seq,
            chunkLength: prep.chunks[seq].data.length,
            chunkSha256Digest: computeSha256(prep.chunks[seq].data),
          );
          final raw = ChirpCryptoUtils.decodeBase64UrlNoPad(
            line.trim().substring(StagingEncryptionContext.logLinePrefix.length),
          );
          logSalts.add(ChirpCryptoUtils.encodeBase64UrlNoPad(raw.sublist(1, 17)));
          final view = ByteData.sublistView(raw);
          logCounters.add(
            view.getUint32(17, Endian.big) * 0x100000000 +
                view.getUint32(21, Endian.big),
          );
        }
        expect(logSalts.length, 1);
        expect(logCounters, equals([0, 1, 2, 3, 4]));
        // Payload, log, and manifest keys use independent writer session salts.
        expect(chunkSalts.single, isNot(equals(logSalts.single)));

        ctx.wipeSecrets();
        ChirpCryptoUtils.zeroBytes(masterKey);
      },
    );

    test(
      '5 & 6. Rejects tampered records (slot/log/manifest/folder swap/untrimmed tail tampering) while recovering double-crash payload.part + .prev',
      () async {
        final ckptRoot = Directory('${tempRoot.path}${Platform.pathSeparator}tamper');
        final keyStore = MemorySecureKeyStorage();
        final bytes = Uint8List.fromList(
          List<int>.generate(128, (i) => (i * 19 + 5) & 0xFF),
        );
        final prep = FileTransferCodec.prepareTransfer(
          fileName: 'double_crash_tamper.bin',
          fileBytes: bytes,
          chunkSize: 32,
        );

        final store = TransferResumeStore(
          directory: ckptRoot,
          secureKeyStorage: keyStore,
          encryptAtRest: true,
        );
        await store.prepareStagingKeyAsync(prep.metadata);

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
        final partFile = File(
          '${dir.path}${Platform.pathSeparator}${TransferResumeStore.stagingPayloadFileName}',
        );
        final prevFile = File('${dir.path}${Platform.pathSeparator}payload.part.prev');
        final logFile = File('${dir.path}${Platform.pathSeparator}chunks.log');
        final manifestFile = File('${dir.path}${Platform.pathSeparator}manifest.json');

        // Double-crash scenario: leftover payload.part.prev holds chunk 0,
        // while payload.part holds newer chunk 1 (zeroed slot 0).
        final stride = StagingEncryptionContext.slotStride(32);
        final fullPart = partFile.readAsBytesSync();
        final onlyChunk0 = Uint8List.fromList(fullPart.sublist(0, stride));
        prevFile.writeAsBytesSync(onlyChunk0, flush: true);
        final wipedSlot0 = Uint8List.fromList(fullPart);
        wipedSlot0.fillRange(0, stride, 0);
        partFile.writeAsBytesSync(wipedSlot0, flush: true);

        // Resume recovers BOTH chunk 0 (from .prev) and chunk 1 (from payload.part)!
        final rxDoubleCrash = FileTransferReceiverSession.diskBacked(
          expectedFileId: prep.metadata.fileId,
          stagingFileResolver: store.stagingPayloadFileFor,
          stagingEncryptionResolver: store.createSinkStagingContext,
          autoFinalizeOnLastChunk: false,
        );
        try {
          final dblLookup = store.loadForDiskResume(
            prep.metadata,
            onPrepareSink: (m, hasPrior) => rxDoubleCrash.beginCheckpointRestore(
              metadata: m,
              markAsResumed: hasPrior,
            ),
            onSeedChunk: rxDoubleCrash.restoreCheckpointChunk,
          );
          expect(dblLookup.status, ResumeLookupStatus.matched);
          expect(dblLookup.verifiedChunkCount, 2);
          expect(dblLookup.corruptedSequences, isEmpty);
          expect(prevFile.existsSync(), isFalse);
        } finally {
          await rxDoubleCrash.flushAndCloseHandle();
        }

        // A genuine full-length (unterminated) tampered line in chunks.log must NOT be ignored.
        final validLog = logFile.readAsStringSync();
        final fakeFullLog = '${validLog}ENC1:${'A' * (StagingEncryptionContext.expectedLogLineChars - 5)}';
        logFile.writeAsStringSync(fakeFullLog, flush: true);
        expect(
          () => store.listRecoverableSummaries(),
          throwsA(isA<FileTransferProtocolException>()),
        );

        // Restore valid log + add crash-truncated short prefix -> tolerated cleanly.
        logFile.writeAsStringSync('${validLog}ENC1:partial', flush: true);
        expect(store.listRecoverableSummaries().single.verifiedChunkCount, 2);
        logFile.writeAsStringSync(validLog, flush: true);

        // Bit-flip payload.part slot MAC -> detected cleanly as corrupted sequence.
        final partCopy = partFile.readAsBytesSync();
        partCopy[stride - 1] ^= 0xFF;
        partFile.writeAsBytesSync(partCopy, flush: true);
        final resAfterFlip = store.listRecoverableSummaries().single;
        expect(resAfterFlip.corruptedChunkSequences, contains(0));

        // Renaming/moving checkpoint manifest into another tx_ directory must fail validation.
        final wrongFolder = Directory(
          '${ckptRoot.path}${Platform.pathSeparator}tx_${prep.metadata.fileId + 1}_${prep.metadata.sha256Hex.substring(0, 16)}',
        )..createSync(recursive: true);
        manifestFile.copySync('${wrongFolder.path}${Platform.pathSeparator}manifest.json');
        expect(
          () => store.listRecoverableSummaries(),
          throwsA(isA<FileTransferProtocolException>()),
        );
        wrongFolder.deleteSync(recursive: true);

        // Filename substitution breaks context-bound payload/log decryption even with same masterKey.
        final renamedMeta = FileTransferMetadata(
          fileId: prep.metadata.fileId,
          fileName: 'renamed_attack.bin',
          totalSize: prep.metadata.totalSize,
          chunkSize: prep.metadata.chunkSize,
          chunkCount: prep.metadata.chunkCount,
          sha256Digest: prep.metadata.sha256Digest,
        );
        final keyId = StagingEncryptionContext.storageKeyFor(
          fileId: prep.metadata.fileId,
          sha256Hex: prep.metadata.sha256Hex,
        );
        final masterKey = (await keyStore.readSecret(keyId))!;
        final wrongNameCtx = StagingEncryptionContext.fromMasterKey(
          masterKey: masterKey,
          metadata: renamedMeta,
        );
        expect(
          () => wrongNameCtx.openLogRecord(validLog.split('\n').first),
          throwsA(isA<AuthenticationFailedException>()),
        );
        wrongNameCtx.wipeSecrets();
        ChirpCryptoUtils.zeroBytes(masterKey);
      },
    );

    test(
      '7 & 8. Rejects wrong/corrupted keys and enforces full checkpoint + key cleanup on completion, cancellation, and integrity failure',
      () async {
        final ckptRoot = Directory('${tempRoot.path}${Platform.pathSeparator}cleanup');
        final SecureKeyStorage keyStore = Platform.isWindows
            ? WindowsDpapiKeyStorage(
                storageDirectory: Directory(
                  '${tempRoot.path}${Platform.pathSeparator}dpapi_keys',
                ),
              )
            : MemorySecureKeyStorage();
        final bytes = Uint8List.fromList(
          List<int>.generate(96, (i) => (i * 31 + 1) & 0xFF),
        );
        final prep = FileTransferCodec.prepareTransfer(
          fileName: 'cleanup_audit.bin',
          fileBytes: bytes,
          chunkSize: 32,
        );

        final store = TransferResumeStore(
          directory: ckptRoot,
          secureKeyStorage: keyStore,
          encryptAtRest: true,
        );
        await store.prepareStagingKeyAsync(prep.metadata);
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
        for (int i = 0; i < 2; i++) {
          rx.ingestValidatedPdu(
            ChunkTransferPdu(chunk: prep.chunks[i], transportPacketId: 2 + i, crc32: 0),
          );
          store.recordStagedChunk(prep.metadata, prep.chunks[i]);
        }
        store.flushAndCloseLogs();
        await rx.flushAndCloseHandle();

        final keyId = StagingEncryptionContext.storageKeyFor(
          fileId: prep.metadata.fileId,
          sha256Hex: prep.metadata.sha256Hex,
        );

        // Wrong-key store must reject decryption.
        final wrongKeyStore = MemorySecureKeyStorage();
        await wrongKeyStore.writeSecret(keyId, ChirpCryptoUtils.randomBytes(32));
        final wrongStore = TransferResumeStore(
          directory: ckptRoot,
          secureKeyStorage: wrongKeyStore,
          encryptAtRest: true,
        );
        expect(
          () => wrongStore.listRecoverableSummaries(),
          throwsA(isA<FileTransferProtocolException>()),
        );

        // Integrity failure on final SHA-256 mismatch wipes staging file & allows clean deleteCheckpoint.
        final badHashMeta = FileTransferMetadata(
          fileId: prep.metadata.fileId,
          fileName: prep.metadata.fileName,
          totalSize: prep.metadata.totalSize,
          chunkSize: prep.metadata.chunkSize,
          chunkCount: prep.metadata.chunkCount,
          sha256Digest: Uint8List(32)..[0] = 0xAA,
        );
        final badKeyId = StagingEncryptionContext.storageKeyFor(
          fileId: badHashMeta.fileId,
          sha256Hex: badHashMeta.sha256Hex,
        );
        final storeBad = TransferResumeStore(
          directory: ckptRoot,
          secureKeyStorage: keyStore,
          encryptAtRest: true,
        );
        await storeBad.prepareStagingKeyAsync(badHashMeta);
        final badRx = FileTransferReceiverSession.diskBacked(
          expectedFileId: badHashMeta.fileId,
          stagingFileResolver: storeBad.stagingPayloadFileFor,
          stagingEncryptionResolver: storeBad.createSinkStagingContext,
          autoFinalizeOnLastChunk: false,
        );
        badRx.ingestValidatedPdu(
          MetaTransferPdu(metadata: badHashMeta, transportPacketId: 10, crc32: 0),
        );
        for (int i = 0; i < prep.chunks.length; i++) {
          badRx.ingestValidatedPdu(
            ChunkTransferPdu(chunk: prep.chunks[i], transportPacketId: 20 + i, crc32: 0),
          );
        }
        final failedFin = await badRx.finalizeDiskTransferAsync();
        expect(failedFin.hasIntegrityError, isTrue);
        expect(failedFin.status, PacketIngestStatus.integrityFailed);
        await storeBad.deleteCheckpointAsync(
          fileId: badHashMeta.fileId,
          sha256Hex: badHashMeta.sha256Hex,
        );
        expect(await keyStore.readSecret(badKeyId), isNull);

        // Explicit cancellation / checkpoint deletion deletes dir & key cleanly.
        await store.deleteCheckpointAsync(
          fileId: prep.metadata.fileId,
          sha256Hex: prep.metadata.sha256Hex,
        );
        expect(store.checkpointDirectoryFor(prep.metadata).existsSync(), isFalse);
        expect(await keyStore.readSecret(keyId), isNull);

        await keyStore.clearAll();
        expect(await keyStore.listKeys(), isEmpty);
      },
    );
  });
}
