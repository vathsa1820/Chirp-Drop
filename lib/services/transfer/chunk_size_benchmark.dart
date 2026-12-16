import 'dart:typed_data';

import '../modem/ofdm_config.dart';
import '../modem/ofdm_integrated_modem.dart';
import '../modem/packet_framing.dart';
import 'file_transfer_codec.dart';
import 'file_transfer_session.dart';
import 'sha256.dart';
import 'transfer_models.dart';

/// Measured performance & reliability metrics for one candidate [chunkSize].
class ChunkSizeBenchmarkResult {
  const ChunkSizeBenchmarkResult({
    required this.chunkSize,
    required this.payloadBytes,
    required this.chunkCount,
    required this.totalPacketsSent,
    required this.retransmissionCount,
    required this.totalOfdmSymbols,
    required this.encodingDurationMs,
    required this.acousticPlaybackDurationSeconds,
    this.ackWaitDurationMs = 0.0,
    this.retransmissionOverheadSeconds = 0.0,
    required this.decodingSuccessRate,
    required this.sha256Verified,
    required this.effectiveGoodputBytesPerSecond,
  });

  final int chunkSize;
  final int payloadBytes;
  final int chunkCount;
  final int totalPacketsSent;
  final int retransmissionCount;
  final int totalOfdmSymbols;
  final double encodingDurationMs;
  final double acousticPlaybackDurationSeconds;
  final double ackWaitDurationMs;
  final double retransmissionOverheadSeconds;
  final double decodingSuccessRate;
  final bool sha256Verified;
  final double effectiveGoodputBytesPerSecond;
}

/// Benchmarks configurable chunk sizes (`32, 64, 128, 256` bytes) across
/// full CRC-32 framing, OFDM encoding, acoustic waveform generation, ACK/ARQ
/// exchange, decoding, and SHA-256 verification without altering defaults.
class ChunkSizeBenchmark {
  const ChunkSizeBenchmark({
    this.modem,
    this.sampleRate = OfdmConfig.sampleRate,
    this.preSilenceSeconds = 0.60,
    this.chunkLeadSilenceSeconds = 0.30,
    this.postSilenceSeconds = 0.22,
    this.echoGuardSeconds = 0.08,
    this.ackLeadSilenceSeconds = 0.30,
    this.ackTailSilenceSeconds = 0.20,
    this.ackEchoGuardSeconds = 0.08,
    this.ackWindowSize = 1,
    this.interFrameGapSeconds = 0.16,
  });

  /// Previous conservative pre-optimization silence parameters for before/after comparisons.
  const ChunkSizeBenchmark.baselineSilence({
    this.modem,
    this.sampleRate = OfdmConfig.sampleRate,
  }) : preSilenceSeconds = 0.60,
       chunkLeadSilenceSeconds = 0.30,
       postSilenceSeconds = 0.50,
       echoGuardSeconds = 0.15,
       ackLeadSilenceSeconds = 0.45,
       ackTailSilenceSeconds = 0.25,
       ackEchoGuardSeconds = 0.15,
       ackWindowSize = 1,
       interFrameGapSeconds = 0.22;

  static const List<int> defaultCandidateChunkSizes = <int>[32, 64, 128, 256];

  final OfdmIntegratedModem? modem;
  final int sampleRate;
  final double preSilenceSeconds;
  final double chunkLeadSilenceSeconds;
  final double postSilenceSeconds;
  final double echoGuardSeconds;
  final double ackLeadSilenceSeconds;
  final double ackTailSilenceSeconds;
  final double ackEchoGuardSeconds;
  final int ackWindowSize;
  final double interFrameGapSeconds;

  /// Runs a full bidirectional Stop-and-Wait acoustic modem benchmark for each
  /// chunk size in [chunkSizes] over [payload], optionally injecting a synthetic
  /// channel or packet drop predicate [dropDataPacketIf] for ARQ loss testing.
  List<ChunkSizeBenchmarkResult> run({
    required Uint8List payload,
    List<int> chunkSizes = defaultCandidateChunkSizes,
    Float32List Function(Float32List waveform, int txIndex)? channelTransform,
    bool Function(int txIndex, bool isMeta, int? seq)? dropDataPacketIf,
    bool includeAckOverhead = true,
  }) {
    if (ackWindowSize < 1) {
      throw ArgumentError.value(ackWindowSize, 'ackWindowSize', 'Must be >= 1.');
    }
    final activeModem = modem ?? OfdmIntegratedModem();
    final results = <ChunkSizeBenchmarkResult>[];

    for (final size in chunkSizes) {
      if (size < 1) {
        throw ArgumentError.value(size, 'chunkSizes', 'All sizes must be >= 1.');
      }

      final sender = FileTransferSenderSession.fromFileBytes(
        fileName: 'bench_$size.bin',
        fileBytes: payload,
        fileId: 8000 + size,
        chunkSize: size,
      );
      final receiver = FileTransferReceiverSession(expectedFileId: 8000 + size);

      final swEncode = Stopwatch();
      final swAckProcess = Stopwatch();
      int totalDataSymbols = 0;
      int totalDataPlaybackSamples = 0;
      int totalAckPlaybackSamples = 0;
      int guardSamplesTotal = 0;
      int retransmissionSamples = 0;
      int packetsDecodedOk = 0;
      int txCount = 0;

      bool transmitPacket(
        Uint8List wire, {
        required bool isMeta,
        required int? seq,
        required double leadSec,
        required double tailSec,
        required bool isRetry,
      }) {
        final txIdx = txCount++;
        swEncode.start();
        final encoded = FileTransferCodec.encodeWirePacketToOfdmFrame(
          wire,
          modem: activeModem,
        );
        swEncode.stop();
        totalDataSymbols += encoded.symbolCount;
        final paddedSamples =
            ((leadSec + tailSec) * sampleRate).round() +
            encoded.waveform.length;
        final guardSamples = tailSec >= postSilenceSeconds
            ? (echoGuardSeconds * sampleRate).round()
            : 0;
        totalDataPlaybackSamples += paddedSamples;
        guardSamplesTotal += guardSamples;
        if (isRetry) {
          retransmissionSamples += paddedSamples + guardSamples;
        }

        if (dropDataPacketIf != null && dropDataPacketIf(txIdx, isMeta, seq)) {
          return false;
        }

        final rxWave = channelTransform != null
            ? channelTransform(encoded.waveform, txIdx)
            : encoded.waveform;

        try {
          final decoded = activeModem.decodeFrame(
            rxWave,
            expectedPayloadLength: wire.length - overheadSize,
          );
          final pdu = FileTransferCodec.decodeTransferWirePacket(
            decoded.wireBytes,
          );
          receiver.ingestValidatedPdu(pdu);
          packetsDecodedOk++;
          return true;
        } catch (_) {
          return false;
        }
      }

      void exchangeAck({required bool isRetry}) {
        if (!includeAckOverhead) return;
        swAckProcess.start();
        final ackWire = receiver.buildAckWirePacket();
        final ackFrame = FileTransferCodec.encodeWirePacketToOfdmFrame(
          ackWire,
          modem: activeModem,
        );
        final ackPadded =
            ((ackLeadSilenceSeconds + ackTailSilenceSeconds) * sampleRate)
                .round() +
            ackFrame.waveform.length;
        final ackGuard = (ackEchoGuardSeconds * sampleRate).round();
        totalAckPlaybackSamples += ackPadded;
        guardSamplesTotal += ackGuard;
        if (isRetry) {
          retransmissionSamples += ackPadded + ackGuard;
        }
        final decodedAck = activeModem.decodeFrame(
          ackFrame.waveform,
          expectedPayloadLength: ackWire.length - overheadSize,
        );
        sender.ingestAckWirePacket(decodedAck.wireBytes);
        swAckProcess.stop();
      }

      // Send META with ARQ retry until confirmed
      int guard = 0;
      while (!sender.metaAcknowledged && guard++ < 50) {
        final wire = sender.nextOutgoingWirePacket();
        if (wire == null) break;
        final isRetry = guard > 1;
        final delivered = transmitPacket(
          wire,
          isMeta: true,
          seq: null,
          leadSec: guard == 1 ? preSilenceSeconds : chunkLeadSilenceSeconds,
          tailSec: postSilenceSeconds,
          isRetry: isRetry,
        );
        if (delivered) {
          exchangeAck(isRetry: isRetry);
        } else {
          sender.applyAck(
            TransferAck(
              fileId: sender.metadata.fileId,
              kind: AckKind.metaMissing,
              highestContiguousSeq: TransferProtocolConstants.noContiguousSequence,
              missingSequences: const [],
            ),
          );
        }
      }

      // Send all CHUNKs with configurable window size (W=1 Stop-and-Wait or W>1 Selective-Repeat batching).
      final seenSeqs = <int>{};
      final sentInFlight = <int>{};
      while (!sender.isCompleted && guard++ < 500) {
        if (ackWindowSize == 1) {
          final seq = sender.nextPendingChunkSequence;
          if (seq == null) {
            sender.scheduleRetransmissions();
            continue;
          }
          final isRetry = !seenSeqs.add(seq);
          final wire = sender.nextOutgoingWirePacket()!;
          final delivered = transmitPacket(
            wire,
            isMeta: false,
            seq: seq,
            leadSec: chunkLeadSilenceSeconds,
            tailSec: postSilenceSeconds,
            isRetry: isRetry,
          );
          if (delivered) {
            exchangeAck(isRetry: isRetry);
          } else {
            sender.scheduleChunkRetransmissionFirst(seq);
          }
          continue;
        }

        final batchSeqs = <int>[];
        bool anyRetryInBatch = false;
        while (batchSeqs.length < ackWindowSize) {
          final seq = sender.nextPendingChunkSequence;
          if (seq == null) break;
          final isRetry = !seenSeqs.add(seq);
          if (isRetry) anyRetryInBatch = true;
          final wire = sender.nextOutgoingWirePacket()!;
          final isFirst = batchSeqs.isEmpty;
          batchSeqs.add(seq);
          sentInFlight.add(seq);
          final isLast =
              batchSeqs.length == ackWindowSize ||
              sender.nextPendingChunkSequence == null;
          transmitPacket(
            wire,
            isMeta: false,
            seq: seq,
            leadSec: isFirst ? chunkLeadSilenceSeconds : 0.0,
            tailSec: isLast ? postSilenceSeconds : interFrameGapSeconds,
            isRetry: isRetry,
          );
        }
        if (batchSeqs.isEmpty) {
          sender.scheduleRetransmissions();
          continue;
        }
        exchangeAck(isRetry: anyRetryInBatch);
        if (!sender.isCompleted && sender.nextPendingChunkSequence == null) {
          final acked = sender.ackedChunkSequences;
          final missing = <int>[
            for (final s in sentInFlight)
              if (!acked.contains(s)) s,
          ]..sort();
          if (missing.isNotEmpty) {
            sender.scheduleRetransmissions(missing);
          } else {
            sender.scheduleRetransmissions();
          }
        }
      }

      final acousticPlaybackSec =
          (totalDataPlaybackSamples + totalAckPlaybackSamples) / sampleRate;
      final ackWaitSec =
          totalAckPlaybackSamples / sampleRate +
          swAckProcess.elapsedMicroseconds / 1e6;
      final totalDurationSec =
          (totalDataPlaybackSamples +
                  totalAckPlaybackSamples +
                  guardSamplesTotal) /
              sampleRate +
          (swEncode.elapsedMicroseconds + swAckProcess.elapsedMicroseconds) /
              1e6;
      final completed = receiver.completedTransfer;
      final shaOk =
          completed != null &&
          completed.verifiedSha256 &&
          digestsEqual(computeSha256(completed.bytes), computeSha256(payload));

      final goodput = totalDurationSec > 0 && shaOk
          ? payload.length / totalDurationSec
          : 0.0;

      results.add(
        ChunkSizeBenchmarkResult(
          chunkSize: size,
          payloadBytes: payload.length,
          chunkCount: sender.metadata.chunkCount,
          totalPacketsSent: sender.totalPacketsSent,
          retransmissionCount: sender.retransmissionCount,
          totalOfdmSymbols: totalDataSymbols,
          encodingDurationMs: swEncode.elapsedMicroseconds / 1000.0,
          acousticPlaybackDurationSeconds: acousticPlaybackSec,
          ackWaitDurationMs: ackWaitSec * 1000.0,
          retransmissionOverheadSeconds: retransmissionSamples / sampleRate,
          decodingSuccessRate: txCount > 0 ? packetsDecodedOk / txCount : 0.0,
          sha256Verified: shaOk,
          effectiveGoodputBytesPerSecond: goodput,
        ),
      );
    }

    return results;
  }
}
