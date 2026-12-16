import 'dart:typed_data';

import '../modem/ofdm_config.dart';
import '../modem/ofdm_integrated_modem.dart';
import '../modem/packet_framing.dart';
import 'file_transfer_codec.dart';
import 'file_transfer_session.dart';
import 'sha256.dart';
import 'transfer_models.dart';

/// Metrics produced by [ExperimentalWindowedTransferBenchmark].
class WindowedBenchmarkResult {
  const WindowedBenchmarkResult({
    required this.chunkSize,
    required this.windowSize,
    required this.payloadBytes,
    required this.chunkCount,
    required this.totalPacketsSent,
    required this.ackPacketsSent,
    required this.retransmissionCount,
    required this.decodingSuccessRate,
    required this.sha256Verified,
    required this.acousticDurationSeconds,
    required this.cpuTimeMs,
    required this.effectiveGoodputBytesPerSecond,
  });

  final int chunkSize;
  final int windowSize;
  final int payloadBytes;
  final int chunkCount;
  final int totalPacketsSent;
  final int ackPacketsSent;
  final int retransmissionCount;
  final double decodingSuccessRate;
  final bool sha256Verified;
  final double acousticDurationSeconds;
  final double cpuTimeMs;
  final double effectiveGoodputBytesPerSecond;
}

/// Isolated evaluator comparing Stop-and-Wait (`windowSize = 1`) against
/// pipelined Selective-Repeat Batch-ACK (`windowSize > 1`) over the EXACT
/// existing ChirpDrop wire PDUs (`META`, `CHUNK`, `AckKind.selectiveAck`) and
/// [OfdmIntegratedModem].
class ExperimentalWindowedTransferBenchmark {
  const ExperimentalWindowedTransferBenchmark({
    this.modem,
    this.sampleRate = OfdmConfig.sampleRate,
    this.preSilenceSeconds = 0.60,
    this.chunkLeadSilenceSeconds = 0.30,
    this.interFrameGapSeconds = 0.16,
    this.postSilenceSeconds = 0.22,
    this.echoGuardSeconds = 0.08,
    this.ackLeadSilenceSeconds = 0.30,
    this.ackTailSilenceSeconds = 0.20,
    this.ackEchoGuardSeconds = 0.08,
  });

  final OfdmIntegratedModem? modem;
  final int sampleRate;
  final double preSilenceSeconds;
  final double chunkLeadSilenceSeconds;
  final double interFrameGapSeconds;
  final double postSilenceSeconds;
  final double echoGuardSeconds;
  final double ackLeadSilenceSeconds;
  final double ackTailSilenceSeconds;
  final double ackEchoGuardSeconds;

  WindowedBenchmarkResult run({
    required Uint8List payload,
    required int chunkSize,
    required int windowSize,
    bool Function(int txIndex, bool isMeta, int? seq)? dropDataPacketIf,
  }) {
    if (windowSize < 1) {
      throw ArgumentError.value(windowSize, 'windowSize', 'Must be >= 1.');
    }
    final activeModem = modem ?? OfdmIntegratedModem();
    final sender = FileTransferSenderSession.fromFileBytes(
      fileName: 'exp_${chunkSize}_w$windowSize.bin',
      fileBytes: payload,
      fileId: 9100 + chunkSize * 10 + windowSize,
      chunkSize: chunkSize,
    );
    final receiver = FileTransferReceiverSession(
      expectedFileId: sender.metadata.fileId,
    );

    final swCpu = Stopwatch()..start();
    int totalAcousticSamples = 0;
    int packetsDecodedOk = 0;
    int txCount = 0;
    int ackPacketsSent = 0;

    bool transmitOne(
      Uint8List wire, {
      required bool isMeta,
      required int? seq,
      required double leadSec,
      required double tailSec,
    }) {
      final idx = txCount++;
      final frame = FileTransferCodec.encodeWirePacketToOfdmFrame(
        wire,
        modem: activeModem,
      );
      totalAcousticSamples +=
          ((leadSec + tailSec) * sampleRate).round() + frame.waveform.length;

      if (dropDataPacketIf != null && dropDataPacketIf(idx, isMeta, seq)) {
        return false;
      }

      try {
        final decoded = activeModem.decodeFrame(
          frame.waveform,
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

    void exchangeBatchAck() {
      ackPacketsSent++;
      final ackWire = receiver.buildAckWirePacket();
      final ackFrame = FileTransferCodec.encodeWirePacketToOfdmFrame(
        ackWire,
        modem: activeModem,
      );
      totalAcousticSamples +=
          ((echoGuardSeconds +
                      ackLeadSilenceSeconds +
                      ackTailSilenceSeconds +
                      ackEchoGuardSeconds) *
                  sampleRate)
              .round() +
          ackFrame.waveform.length;
      final decodedAck = activeModem.decodeFrame(
        ackFrame.waveform,
        expectedPayloadLength: ackWire.length - overheadSize,
      );
      sender.ingestAckWirePacket(decodedAck.wireBytes);
    }

    // 1. META handshake
    int guard = 0;
    while (!sender.metaAcknowledged && guard++ < 50) {
      final metaWire = sender.nextOutgoingWirePacket()!;
      final ok = transmitOne(
        metaWire,
        isMeta: true,
        seq: null,
        leadSec: guard == 1 ? preSilenceSeconds : chunkLeadSilenceSeconds,
        tailSec: postSilenceSeconds,
      );
      if (ok) {
        exchangeBatchAck();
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

    // 2. Pipelined batch chunk transmission + single Selective ACK per window
    final sentInFlight = <int>{};
    while (!sender.isCompleted && guard++ < 500) {
      final batchSeqs = <int>[];
      while (batchSeqs.length < windowSize) {
        final seq = sender.nextPendingChunkSequence;
        if (seq == null) break;
        final wire = sender.nextOutgoingWirePacket()!;
        final isFirstInBurst = batchSeqs.isEmpty;
        batchSeqs.add(seq);
        sentInFlight.add(seq);
        transmitOne(
          wire,
          isMeta: false,
          seq: seq,
          leadSec: isFirstInBurst ? chunkLeadSilenceSeconds : 0.0,
          tailSec: batchSeqs.length == windowSize ||
                  sender.nextPendingChunkSequence == null
              ? postSilenceSeconds
              : interFrameGapSeconds,
        );
      }
      if (batchSeqs.isEmpty) {
        sender.scheduleRetransmissions();
        continue;
      }
      exchangeBatchAck();
      if (sender.isCompleted) break;

      // If no sequential new chunks remain queued or gaps exist, schedule un-ACKed chunks.
      if (sender.nextPendingChunkSequence == null) {
        final unackedSent = <int>[
          for (final s in sentInFlight)
            if (!sender.ackedChunkSequences.contains(s)) s,
        ]..sort();
        if (unackedSent.isNotEmpty) {
          sender.scheduleRetransmissions(unackedSent);
        } else {
          sender.scheduleRetransmissions();
        }
      }
    }

    swCpu.stop();
    final completed = receiver.completedTransfer;
    final shaOk =
        completed != null &&
        completed.verifiedSha256 &&
        digestsEqual(computeSha256(completed.bytes), computeSha256(payload));

    final acousticSec = totalAcousticSamples / sampleRate;
    final totalSec = acousticSec + swCpu.elapsedMicroseconds / 1e6;

    return WindowedBenchmarkResult(
      chunkSize: chunkSize,
      windowSize: windowSize,
      payloadBytes: payload.length,
      chunkCount: sender.metadata.chunkCount,
      totalPacketsSent: sender.totalPacketsSent,
      ackPacketsSent: ackPacketsSent,
      retransmissionCount: sender.retransmissionCount,
      decodingSuccessRate: txCount > 0 ? packetsDecodedOk / txCount : 0.0,
      sha256Verified: shaOk,
      acousticDurationSeconds: acousticSec,
      cpuTimeMs: swCpu.elapsedMicroseconds / 1000.0,
      effectiveGoodputBytesPerSecond: shaOk && totalSec > 0
          ? payload.length / totalSec
          : 0.0,
    );
  }
}
