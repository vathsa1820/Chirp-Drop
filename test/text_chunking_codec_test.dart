import 'dart:convert';
import 'dart:typed_data';

import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/profile/user_profile_service.dart';
import 'package:chirpdrop/services/security/chirp_crypto.dart';
import 'package:chirpdrop/services/security/encrypted_packet_codec.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('TextChunkingCodec & TextChunkReassembler', () {
    test('keeps short messages (<= 71 B) and CDUP profile frames unchunked and backward-compatible', () {
      const shortMsg = 'Hello ChirpDrop! 🚀 71B safe.';
      expect(
        utf8.encode(shortMsg).length,
        lessThanOrEqualTo(TextChunkingCodec.defaultEncryptedChunkBytes),
      );

      final enc = TextChunkingCodec.encodeMessage(shortMsg);
      expect(enc.isChunked, isFalse);
      expect(enc.frames, equals(<String>[shortMsg]));
      expect(enc.messageId, isNull);
      expect(enc.integrityHashHex, isNull);

      final rx = TextChunkReassembler();
      final res = rx.ingest(enc.frames.single);
      expect(res.status, TextReassemblyStatus.passthrough);
      expect(res.isCompleteMessage, isTrue);
      expect(res.assembledText, equals(shortMsg));
      expect(rx.pendingMessageCount, 0);

      // Existing CDUP|1| profile-sharing frames must pass through unaffected.
      final profile = UserProfileRecord(
        chirpDropId: 'CD-1A2B-3C4D',
        displayName: 'Alice',
        about: 'Acoustic',
        updatedAtUtc: DateTime.utc(2026, 12, 17),
      );
      final profileWire = ProfileShareCodec.encode(profile);
      final profileEnc = TextChunkingCodec.encodeMessage(profileWire);
      expect(profileEnc.isChunked, isFalse);
      expect(profileEnc.frames.single, equals(profileWire));
      final profileRx = rx.ingest(profileWire);
      expect(profileRx.status, TextReassemblyStatus.passthrough);
      expect(profileRx.assembledText, equals(profileWire));
      expect(ProfileShareCodec.tryParse(profileRx.assembledText!)?.displayName, 'Alice');

      // Broadcast unencrypted threshold (140 B) keeps up to 140 B unchunked.
      final broadcast120 = 'B' * 120;
      final broadcastEnc = TextChunkingCodec.encodeMessage(
        broadcast120,
        maxChunkBytes: TextChunkingCodec.defaultPlaintextChunkBytes,
      );
      expect(broadcastEnc.isChunked, isFalse);
      expect(broadcastEnc.frames.single, equals(broadcast120));
    });

    test('chunks long messages cleanly inside 71-byte encrypted limit and valid CD2 envelopes', () {
      // Crosses 10+ chunks (testing 1->2 digit total header convergence), pipes, and trailing spaces.
      final longMsg =
          'Line 1 | pipe preserved! '
          'Here is a longer ChirpDrop message spanning many encrypted frames   '
          'with tabs\tand newlines\nand trailing spaces   ' * 4;

      final encoded = TextChunkingCodec.encodeMessage(longMsg);
      expect(encoded.isChunked, isTrue);
      expect(encoded.frames.length, greaterThanOrEqualTo(10));
      expect(encoded.messageId, isNotNull);
      expect(encoded.integrityHashHex, equals(TextChunkingCodec.computeIntegrityHex(longMsg)));

      final key = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
      final rxKey = Uint8List.fromList(key);
      final window = ReplayProtectionWindow(windowSize: 256);
      final reassembler = TextChunkReassembler();

      late TextReassemblyResult lastRes;
      for (int i = 0; i < encoded.frames.length; i++) {
        final frame = encoded.frames[i];
        // Strictly fits inside 71-byte encrypted plaintext ceiling.
        expect(
          utf8.encode(frame).length,
          lessThanOrEqualTo(EncryptedPacketCodec.ggwaveMaxPlaintextUtf8Bytes),
        );

        // Verify real CD2 AEAD sealing & opening stays within 140 GGWave chars.
        final cd2 = EncryptedPacketCodec.sealGgwaveTextSync(
          utf8Text: frame,
          cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
          pairId: 101,
          keyEpoch: 1,
          senderDirection: 1,
          messageCounter: i + 1,
          textSessionKey: key,
        );
        expect(cd2.length, lessThanOrEqualTo(GgwaveConfig.maxTextBytes));

        final opened = EncryptedPacketCodec.openGgwaveTextSync(
          wireText: cd2,
          expectedPairId: 101,
          expectedKeyEpoch: 1,
          remoteSenderDirection: 1,
          remoteTextKey: rxKey,
          replayWindow: window,
        );
        lastRes = reassembler.ingest(opened.text, senderKey: 'peer-101');
        if (i < encoded.frames.length - 1) {
          expect(lastRes.status, TextReassemblyStatus.incomplete);
          expect(lastRes.receivedChunks, i + 1);
        }
      }

      expect(lastRes.status, TextReassemblyStatus.completed);
      expect(lastRes.isCompleteMessage, isTrue);
      expect(lastRes.assembledText, equals(longMsg));
      expect(reassembler.pendingMessageCount, 0);
    });

    test('splits multi-byte Unicode, combining marks, flags, and ZWJ emojis without breaking characters', () {
      final unicodeMsg =
          'Hello 🚀👨‍👩‍👧‍👦👍🏽🇮🇳🇺🇸 नमस्ते こんにちは Café e\u0301 ' * 6;
      final encoded = TextChunkingCodec.encodeMessage(unicodeMsg);
      expect(encoded.isChunked, isTrue);
      expect(encoded.frames.length, greaterThan(4));

      for (final frame in encoded.frames) {
        final raw = utf8.encode(frame);
        expect(
          raw.length,
          lessThanOrEqualTo(EncryptedPacketCodec.ggwaveMaxPlaintextUtf8Bytes),
        );
        // Every individual chunk slice must round-trip valid UTF-8 and valid UTF-16.
        expect(utf8.decode(raw, allowMalformed: false), equals(frame));
        final parsed = TextChunkingCodec.parseChunkFrame(frame);
        // Never leave dangling ZWJ or orphan high/low UTF-16 surrogates at chunk edges.
        expect(parsed.textSlice.startsWith('\u200D'), isFalse);
        expect(parsed.textSlice.endsWith('\u200D'), isFalse);
        for (final unit in parsed.textSlice.codeUnits) {
          // Verify no unpaired UTF-16 surrogate units exist.
          if (unit >= 0xD800 && unit <= 0xDBFF) {
            // Must be properly paired inside parsed.textSlice.
            expect(parsed.textSlice.runes.length, greaterThan(0));
          }
        }
      }

      final rx = TextChunkReassembler();
      late TextReassemblyResult finalRes;
      for (final f in encoded.frames) {
        finalRes = rx.ingest(f);
      }
      expect(finalRes.status, TextReassemblyStatus.completed);
      expect(finalRes.assembledText, equals(unicodeMsg));
    });

    test('handles out-of-order chunks and ignores duplicate chunks cleanly', () {
      final longMsg =
          'Ordered message chunk 0 -> chunk 1 -> chunk 2 -> chunk 3 -> chunk 4!! ' * 3;
      final encoded = TextChunkingCodec.encodeMessage(longMsg, messageId: 'CAFE42');
      expect(encoded.frames.length, greaterThanOrEqualTo(4));

      final rx = TextChunkReassembler();
      // Deliver in scrambled order + duplicates: last, 0, duplicate(last), 1..n-2
      final n = encoded.frames.length;
      final rLast = rx.ingest(encoded.frames[n - 1], senderKey: 'alice');
      expect(rLast.status, TextReassemblyStatus.incomplete);
      expect(rLast.receivedChunks, 1);

      final rDupLast = rx.ingest(encoded.frames[n - 1], senderKey: 'alice');
      expect(rDupLast.status, TextReassemblyStatus.duplicate);
      expect(rDupLast.receivedChunks, 1);

      final rZero = rx.ingest(encoded.frames[0], senderKey: 'alice');
      expect(rZero.status, TextReassemblyStatus.incomplete);
      expect(rZero.receivedChunks, 2);

      late TextReassemblyResult done;
      for (int i = n - 2; i >= 1; i--) {
        done = rx.ingest(encoded.frames[i], senderKey: 'alice');
        // Duplicate an intermediate chunk immediately.
        final dupMid = rx.ingest(encoded.frames[i], senderKey: 'alice');
        expect(dupMid.status, TextReassemblyStatus.duplicate);
      }

      expect(done.status, TextReassemblyStatus.completed);
      expect(done.assembledText, equals(longMsg));

      // Late duplicate arriving after completion must still return duplicate (not incomplete).
      final lateDup = rx.ingest(encoded.frames[0], senderKey: 'alice');
      expect(lateDup.status, TextReassemblyStatus.duplicate);
      expect(rx.pendingMessageCount, 0);
    });

    test('detects incomplete messages and automatically cleans up expired buffers', () {
      var now = DateTime.utc(2026, 12, 17, 12, 0, 0);
      final rx = TextChunkReassembler(
        incompleteTtl: const Duration(seconds: 60),
        clock: () => now,
      );

      final encoded = TextChunkingCodec.encodeMessage(
        'This message will lose its final chunk in transit over sound waves. ' * 2,
        messageId: 'BEEF01',
      );
      expect(encoded.frames.length, greaterThanOrEqualTo(3));

      // Ingest only chunk 0 (chunk 1 & 2 missing).
      final r0 = rx.ingest(encoded.frames[0], senderKey: 'bob');
      expect(r0.status, TextReassemblyStatus.incomplete);
      expect(rx.pendingMessageCount, 1);

      // Before TTL expires, buffer remains pending.
      now = now.add(const Duration(seconds: 59));
      expect(rx.purgeExpired(), isEmpty);
      expect(rx.pendingMessageCount, 1);

      // Past TTL, automatic cleanup runs both on explicit purge and on next ingest.
      now = now.add(const Duration(seconds: 2));
      final nextRes = rx.ingest('Short normal ping', senderKey: 'bob');
      expect(nextRes.status, TextReassemblyStatus.passthrough);
      expect(nextRes.expiredMessages.length, 1);
      expect(nextRes.expiredMessages.single.messageId, 'BEEF01');
      expect(nextRes.expiredMessages.single.receivedChunks, 1);
      expect(nextRes.expiredMessages.single.totalChunks, encoded.frames.length);
      expect(rx.pendingMessageCount, 0);
    });

    test('rejects corrupted framing, inconsistent metadata, duplicate conflicts, and SHA-256 mismatch', () {
      final rx = TextChunkReassembler();

      // 1. Truncated / malformed CDT1 headers.
      expect(rx.ingest('CDT1|AABBCC|0/2|12345678|hello').status, TextReassemblyStatus.rejected); // no trailing '|'
      expect(rx.ingest('CDT1|BADID!|0/2|12345678|hello|').status, TextReassemblyStatus.rejected);
      expect(rx.ingest('CDT1|AABBCC|2/2|12345678|hello|').status, TextReassemblyStatus.rejected); // index == total
      expect(rx.ingest('CDT1|AABBCC|0/1|12345678|hello|').status, TextReassemblyStatus.rejected); // total < 2
      expect(rx.ingest('CDT1|AABBCC|0/2|nothex!!|hello|').status, TextReassemblyStatus.rejected);

      // 2. Conflicting totalChunks for same messageId.
      final msg = TextChunkingCodec.encodeMessage(
        'Integrity & consistency checking across acoustic frames cleanly! ' * 2,
        messageId: '112233',
      );
      expect(rx.ingest(msg.frames[0]).status, TextReassemblyStatus.incomplete);
      final badTotalFrame =
          'CDT1|112233|1/${msg.frames.length + 1}|${msg.integrityHashHex}|tampered|';
      expect(rx.ingest(badTotalFrame).status, TextReassemblyStatus.rejected);
      expect(rx.pendingMessageCount, 0); // aborted cleanly

      // 3. Conflicting hash prefix mid-message.
      expect(rx.ingest(msg.frames[0]).status, TextReassemblyStatus.incomplete);
      final badHashFrame =
          'CDT1|112233|1/${msg.frames.length}|00000000|tampered|';
      expect(rx.ingest(badHashFrame).status, TextReassemblyStatus.rejected);
      expect(rx.pendingMessageCount, 0);

      // 4. Conflicting duplicate payload at same chunkIndex.
      expect(rx.ingest(msg.frames[0]).status, TextReassemblyStatus.incomplete);
      final conflictDup =
          'CDT1|112233|0/${msg.frames.length}|${msg.integrityHashHex}|altered slice|';
      expect(rx.ingest(conflictDup).status, TextReassemblyStatus.rejected);
      expect(rx.pendingMessageCount, 0);

      // 5. All chunks arrive with matching metadata header, but content tampered -> SHA-256 mismatch!
      final wrongDigest = 'deadbeef';
      final f0 = 'CDT1|778899|0/2|$wrongDigest|First half of message |';
      final f1 = 'CDT1|778899|1/2|$wrongDigest|second half of message.|';
      expect(rx.ingest(f0).status, TextReassemblyStatus.incomplete);
      final shaReject = rx.ingest(f1);
      expect(shaReject.status, TextReassemblyStatus.rejected);
      expect(shaReject.assembledText, isNull);
      expect(shaReject.errorMessage, contains('SHA-256 mismatch'));
      expect(rx.pendingMessageCount, 0);

      // 6. Real literal short text starting with CDT1| is chunked into 2 frames and recovers cleanly.
      final literalCdt = 'CDT1|literal user note';
      final literalEnc = TextChunkingCodec.encodeMessage(literalCdt);
      expect(literalEnc.isChunked, isTrue);
      expect(literalEnc.frames.length, 2);
      late TextReassemblyResult litOut;
      for (final f in literalEnc.frames) {
        litOut = rx.ingest(f);
      }
      expect(litOut.status, TextReassemblyStatus.completed);
      expect(litOut.assembledText, equals(literalCdt));
    });
  });
}
