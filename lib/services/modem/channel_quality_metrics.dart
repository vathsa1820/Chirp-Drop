import 'dart:math' as math;
import 'dart:typed_data';

import 'channel_simulator.dart';
import 'ofdm_integrated_modem.dart';

/// Per-packet outcome separating known ground-truth measurements from receiver-
/// side signal estimates.
class OfdmPacketTrialResult {
  const OfdmPacketTrialResult({
    required this.conditionName,
    required this.trialIndex,
    required this.packetId,
    required this.payloadBytes,
    required this.wireBytes,
    required this.codedBits,
    required this.symbolCount,
    required this.waveformDurationSeconds,
    required this.delivered,
    this.failureStage,
    required this.isSyncFailure,
    required this.isCrcFailure,
    required this.measuredPayloadBitErrors,
    required this.measuredPayloadBitsEvaluated,
    this.measuredTrueChannelSnrDb,
    this.estimatedSnrDb,
    this.estimatedCfoHz,
    this.estimatedResidualCfoHz,
    this.estimatedChirpConfidence,
    this.estimatedEvmDb,
    this.estimatedRawCodedBitErrors,
    required this.usedPilotChannelFallback,
    this.failureMessage,
  });

  final String conditionName;
  final int trialIndex;
  final int packetId;
  final int payloadBytes;
  final int wireBytes;
  final int codedBits;
  final int symbolCount;
  final double waveformDurationSeconds;

  // --- Measured ground-truth outcomes ---
  final bool delivered;
  final OfdmDecodeFailureStage? failureStage;
  final bool isSyncFailure;
  final bool isCrcFailure;
  final int measuredPayloadBitErrors;
  final int measuredPayloadBitsEvaluated;
  final double? measuredTrueChannelSnrDb;

  // --- Estimated receiver DSP metrics ---
  final double? estimatedSnrDb;
  final double? estimatedCfoHz;
  final double? estimatedResidualCfoHz;
  final double? estimatedChirpConfidence;
  final double? estimatedEvmDb;
  final int? estimatedRawCodedBitErrors;
  final bool usedPilotChannelFallback;
  final String? failureMessage;

  bool get isDecodeFailure => !delivered;

  Map<String, Object?> toJson() => <String, Object?>{
    'conditionName': conditionName,
    'trialIndex': trialIndex,
    'packetId': packetId,
    'payloadBytes': payloadBytes,
    'wireBytes': wireBytes,
    'codedBits': codedBits,
    'symbolCount': symbolCount,
    'waveformDurationSeconds': waveformDurationSeconds,
    'measured': <String, Object?>{
      'delivered': delivered,
      'failureStage': failureStage?.name,
      'isSyncFailure': isSyncFailure,
      'isCrcFailure': isCrcFailure,
      'isDecodeFailure': isDecodeFailure,
      'payloadBitErrors': measuredPayloadBitErrors,
      'payloadBitsEvaluated': measuredPayloadBitsEvaluated,
      'trueChannelSnrDb': _finiteOrNull(measuredTrueChannelSnrDb),
    },
    'estimated': <String, Object?>{
      'snrDb': _finiteOrNull(estimatedSnrDb),
      'snrWasInfinite': estimatedSnrDb?.isInfinite ?? false,
      'cfoHz': _finiteOrNull(estimatedCfoHz),
      'residualCfoHz': _finiteOrNull(estimatedResidualCfoHz),
      'chirpConfidence': _finiteOrNull(estimatedChirpConfidence),
      'evmDb': _finiteOrNull(estimatedEvmDb),
      'rawCodedBitErrors': estimatedRawCodedBitErrors,
      'usedPilotChannelFallback': usedPilotChannelFallback,
    },
    'failureMessage': failureMessage,
  };
}

/// Strictly ground-truth measured delivery, error, BER, and throughput metrics
/// aggregated over a set of [OfdmPacketTrialResult] trials.
class MeasuredChannelMetrics {
  const MeasuredChannelMetrics({
    required this.totalPackets,
    required this.deliveredPackets,
    required this.packetDeliveryRatio,
    required this.packetErrorRate,
    required this.syncFailures,
    required this.cfoFailures,
    required this.ltfChannelFailures,
    required this.payloadSymbolFailures,
    required this.crcFailures,
    required this.otherFailures,
    required this.decodeFailures,
    required this.totalTransmittedPayloadBytes,
    required this.totalDeliveredPayloadBytes,
    required this.totalWaveformDurationSeconds,
    required this.effectivePayloadBytesPerSecond,
    required this.effectivePayloadBitsPerSecond,
    required this.measuredPayloadBitErrors,
    required this.measuredPayloadBitsEvaluated,
    this.measuredPayloadBer,
    this.meanTrueChannelSnrDb,
  });

  final int totalPackets;
  final int deliveredPackets;
  final double packetDeliveryRatio;
  final double packetErrorRate;
  final int syncFailures;
  final int cfoFailures;
  final int ltfChannelFailures;
  final int payloadSymbolFailures;
  final int crcFailures;
  final int otherFailures;
  final int decodeFailures;
  final int totalTransmittedPayloadBytes;
  final int totalDeliveredPayloadBytes;
  final double totalWaveformDurationSeconds;
  final double effectivePayloadBytesPerSecond;
  final double effectivePayloadBitsPerSecond;
  final int measuredPayloadBitErrors;
  final int measuredPayloadBitsEvaluated;

  /// Ground-truth payload BER across recovered frames (`null` when 0 packets
  /// produced recovered payload bytes).
  final double? measuredPayloadBer;

  /// Mean actual injected SNR from [DeterministicChannelSimulator], or `null`
  /// when noiseless (`snrDb == null`) or evaluated on live uncalibrated input.
  final double? meanTrueChannelSnrDb;

  Map<String, Object?> toJson() => <String, Object?>{
    'totalPackets': totalPackets,
    'deliveredPackets': deliveredPackets,
    'packetDeliveryRatio': packetDeliveryRatio,
    'packetErrorRate': packetErrorRate,
    'syncFailures': syncFailures,
    'cfoFailures': cfoFailures,
    'ltfChannelFailures': ltfChannelFailures,
    'payloadSymbolFailures': payloadSymbolFailures,
    'crcFailures': crcFailures,
    'otherFailures': otherFailures,
    'decodeFailures': decodeFailures,
    'totalTransmittedPayloadBytes': totalTransmittedPayloadBytes,
    'totalDeliveredPayloadBytes': totalDeliveredPayloadBytes,
    'totalWaveformDurationSeconds': totalWaveformDurationSeconds,
    'effectivePayloadBytesPerSecond': effectivePayloadBytesPerSecond,
    'effectivePayloadBitsPerSecond': effectivePayloadBitsPerSecond,
    'measuredPayloadBitErrors': measuredPayloadBitErrors,
    'measuredPayloadBitsEvaluated': measuredPayloadBitsEvaluated,
    'measuredPayloadBer': _finiteOrNull(measuredPayloadBer),
    'meanTrueChannelSnrDb': _finiteOrNull(meanTrueChannelSnrDb),
  };
}

/// Receiver-estimated DSP quality metrics (derived from LTF, chirp correlator,
/// CFO tracker, QPSK constellation EVM, and post-Viterbi re-encoding).
class EstimatedChannelMetrics {
  const EstimatedChannelMetrics({
    required this.finiteSnrSampleCount,
    required this.infiniteSnrSampleCount,
    this.meanEstimatedSnrDb,
    this.minEstimatedSnrDb,
    this.maxEstimatedSnrDb,
    this.meanEstimatedCfoHz,
    this.meanEstimatedResidualCfoHz,
    this.meanChirpConfidence,
    this.meanEvmDb,
    required this.estimatedRawCodedBitErrors,
    required this.estimatedRawCodedBitsEvaluated,
    this.estimatedRawCodedBer,
    required this.pilotFallbackUsedCount,
  });

  final int finiteSnrSampleCount;
  final int infiniteSnrSampleCount;
  final double? meanEstimatedSnrDb;
  final double? minEstimatedSnrDb;
  final double? maxEstimatedSnrDb;
  final double? meanEstimatedCfoHz;
  final double? meanEstimatedResidualCfoHz;
  final double? meanChirpConfidence;
  final double? meanEvmDb;
  final int estimatedRawCodedBitErrors;
  final int estimatedRawCodedBitsEvaluated;
  final double? estimatedRawCodedBer;
  final int pilotFallbackUsedCount;

  Map<String, Object?> toJson() => <String, Object?>{
    'finiteSnrSampleCount': finiteSnrSampleCount,
    'infiniteSnrSampleCount': infiniteSnrSampleCount,
    'meanEstimatedSnrDb': _finiteOrNull(meanEstimatedSnrDb),
    'minEstimatedSnrDb': _finiteOrNull(minEstimatedSnrDb),
    'maxEstimatedSnrDb': _finiteOrNull(maxEstimatedSnrDb),
    'meanEstimatedCfoHz': _finiteOrNull(meanEstimatedCfoHz),
    'meanEstimatedResidualCfoHz': _finiteOrNull(meanEstimatedResidualCfoHz),
    'meanChirpConfidence': _finiteOrNull(meanChirpConfidence),
    'meanEvmDb': _finiteOrNull(meanEvmDb),
    'estimatedRawCodedBitErrors': estimatedRawCodedBitErrors,
    'estimatedRawCodedBitsEvaluated': estimatedRawCodedBitsEvaluated,
    'estimatedRawCodedBer': _finiteOrNull(estimatedRawCodedBer),
    'pilotFallbackUsedCount': pilotFallbackUsedCount,
  };
}

/// Complete channel-quality report for a single controlled channel condition.
class ChannelConditionReport {
  const ChannelConditionReport({
    required this.config,
    required this.measured,
    required this.estimated,
    required this.trials,
  });

  final ChannelSimulationConfig config;
  final MeasuredChannelMetrics measured;
  final EstimatedChannelMetrics estimated;
  final List<OfdmPacketTrialResult> trials;

  Map<String, Object?> toJson({bool includeTrials = false}) => <String, Object?>{
    'condition': config.toJson(),
    'measured': measured.toJson(),
    'estimated': estimated.toJson(),
    if (includeTrials) 'trials': trials.map((t) => t.toJson()).toList(),
  };
}

/// Computes exact ground-truth bit diffs and aggregates [OfdmPacketTrialResult]
/// records into [MeasuredChannelMetrics] and [EstimatedChannelMetrics].
abstract final class ChannelQualityAggregator {
  /// Counts differing bits between equal-length [expectedBytes] and
  /// [actualBytes], plus bit penalty for any byte length discrepancy.
  static ({int bitErrors, int bitsEvaluated}) countByteBitErrors(
    List<int> expectedBytes,
    List<int> actualBytes,
  ) {
    final minLen = math.min(expectedBytes.length, actualBytes.length);
    final maxLen = math.max(expectedBytes.length, actualBytes.length);
    int diffs = 0;
    for (int i = 0; i < minLen; i++) {
      diffs += _popCount8((expectedBytes[i] ^ actualBytes[i]) & 0xFF);
    }
    if (maxLen > minLen) {
      diffs += (maxLen - minLen) * 8;
    }
    return (bitErrors: diffs, bitsEvaluated: maxLen * 8);
  }

  /// Counts differing bits directly across equal-length `0`/`1` bit arrays.
  static int countBitArrayErrors(Uint8List expectedBits, Uint8List actualBits) {
    final minLen = math.min(expectedBits.length, actualBits.length);
    int diffs = (expectedBits.length - actualBits.length).abs();
    for (int i = 0; i < minLen; i++) {
      if (expectedBits[i] != actualBits[i]) {
        diffs++;
      }
    }
    return diffs;
  }

  static ChannelConditionReport aggregateCondition(
    ChannelSimulationConfig config,
    List<OfdmPacketTrialResult> trials,
  ) {
    final total = trials.length;
    int delivered = 0;
    int syncFailures = 0;
    int cfoFailures = 0;
    int ltfFailures = 0;
    int payloadSymFailures = 0;
    int crcFailures = 0;
    int otherFailures = 0;

    int totalTxPayloadBytes = 0;
    int totalDeliveredPayloadBytes = 0;
    double totalDurationSec = 0.0;
    int payloadBitErrors = 0;
    int payloadBitsEvaluated = 0;

    double trueSnrSum = 0.0;
    int trueSnrCount = 0;

    int finiteEstSnrCount = 0;
    int infiniteEstSnrCount = 0;
    double estSnrSum = 0.0;
    double estSnrMin = double.infinity;
    double estSnrMax = double.negativeInfinity;

    double estCfoSum = 0.0;
    int estCfoCount = 0;
    double estResCfoSum = 0.0;
    int estResCfoCount = 0;
    double chirpConfSum = 0.0;
    int chirpConfCount = 0;
    double evmDbSum = 0.0;
    int evmDbCount = 0;
    int estRawBitErrors = 0;
    int estRawBitsEvaluated = 0;
    int pilotFallbackCount = 0;

    for (final t in trials) {
      totalTxPayloadBytes += t.payloadBytes;
      totalDurationSec += t.waveformDurationSeconds;
      payloadBitErrors += t.measuredPayloadBitErrors;
      payloadBitsEvaluated += t.measuredPayloadBitsEvaluated;

      if (t.delivered) {
        delivered++;
        totalDeliveredPayloadBytes += t.payloadBytes;
      } else {
        if (t.isSyncFailure) {
          syncFailures++;
        } else if (t.failureStage == OfdmDecodeFailureStage.cfo) {
          cfoFailures++;
        } else if (t.failureStage == OfdmDecodeFailureStage.ltfChannel) {
          ltfFailures++;
        } else if (t.failureStage == OfdmDecodeFailureStage.payloadSymbol) {
          payloadSymFailures++;
        } else if (t.isCrcFailure ||
            t.failureStage == OfdmDecodeFailureStage.fecOrCrc) {
          crcFailures++;
        } else {
          otherFailures++;
        }
      }

      if (t.measuredTrueChannelSnrDb != null &&
          t.measuredTrueChannelSnrDb!.isFinite) {
        trueSnrSum += t.measuredTrueChannelSnrDb!;
        trueSnrCount++;
      }

      final estSnr = t.estimatedSnrDb;
      if (estSnr != null) {
        if (estSnr.isInfinite && estSnr > 0) {
          infiniteEstSnrCount++;
        } else if (estSnr.isFinite) {
          finiteEstSnrCount++;
          estSnrSum += estSnr;
          if (estSnr < estSnrMin) estSnrMin = estSnr;
          if (estSnr > estSnrMax) estSnrMax = estSnr;
        }
      }
      if (t.estimatedCfoHz != null && t.estimatedCfoHz!.isFinite) {
        estCfoSum += t.estimatedCfoHz!;
        estCfoCount++;
      }
      if (t.estimatedResidualCfoHz != null &&
          t.estimatedResidualCfoHz!.isFinite) {
        estResCfoSum += t.estimatedResidualCfoHz!;
        estResCfoCount++;
      }
      if (t.estimatedChirpConfidence != null &&
          t.estimatedChirpConfidence!.isFinite) {
        chirpConfSum += t.estimatedChirpConfidence!;
        chirpConfCount++;
      }
      if (t.estimatedEvmDb != null && t.estimatedEvmDb!.isFinite) {
        evmDbSum += t.estimatedEvmDb!;
        evmDbCount++;
      }
      if (t.estimatedRawCodedBitErrors != null) {
        estRawBitErrors += t.estimatedRawCodedBitErrors!;
        estRawBitsEvaluated += t.codedBits;
      }
      if (t.usedPilotChannelFallback) {
        pilotFallbackCount++;
      }
    }

    final decodeFailures = total - delivered;
    final pdr = total > 0 ? delivered / total : 0.0;
    final per = total > 0 ? decodeFailures / total : 0.0;
    final throughputBytesPerSec = totalDurationSec > 0.0
        ? totalDeliveredPayloadBytes / totalDurationSec
        : 0.0;

    return ChannelConditionReport(
      config: config,
      measured: MeasuredChannelMetrics(
        totalPackets: total,
        deliveredPackets: delivered,
        packetDeliveryRatio: pdr,
        packetErrorRate: per,
        syncFailures: syncFailures,
        cfoFailures: cfoFailures,
        ltfChannelFailures: ltfFailures,
        payloadSymbolFailures: payloadSymFailures,
        crcFailures: crcFailures,
        otherFailures: otherFailures,
        decodeFailures: decodeFailures,
        totalTransmittedPayloadBytes: totalTxPayloadBytes,
        totalDeliveredPayloadBytes: totalDeliveredPayloadBytes,
        totalWaveformDurationSeconds: totalDurationSec,
        effectivePayloadBytesPerSecond: throughputBytesPerSec,
        effectivePayloadBitsPerSecond: throughputBytesPerSec * 8.0,
        measuredPayloadBitErrors: payloadBitErrors,
        measuredPayloadBitsEvaluated: payloadBitsEvaluated,
        measuredPayloadBer: payloadBitsEvaluated > 0
            ? payloadBitErrors / payloadBitsEvaluated
            : null,
        meanTrueChannelSnrDb:
            trueSnrCount > 0 ? trueSnrSum / trueSnrCount : null,
      ),
      estimated: EstimatedChannelMetrics(
        finiteSnrSampleCount: finiteEstSnrCount,
        infiniteSnrSampleCount: infiniteEstSnrCount,
        meanEstimatedSnrDb:
            finiteEstSnrCount > 0 ? estSnrSum / finiteEstSnrCount : null,
        minEstimatedSnrDb: finiteEstSnrCount > 0 ? estSnrMin : null,
        maxEstimatedSnrDb: finiteEstSnrCount > 0 ? estSnrMax : null,
        meanEstimatedCfoHz: estCfoCount > 0 ? estCfoSum / estCfoCount : null,
        meanEstimatedResidualCfoHz:
            estResCfoCount > 0 ? estResCfoSum / estResCfoCount : null,
        meanChirpConfidence:
            chirpConfCount > 0 ? chirpConfSum / chirpConfCount : null,
        meanEvmDb: evmDbCount > 0 ? evmDbSum / evmDbCount : null,
        estimatedRawCodedBitErrors: estRawBitErrors,
        estimatedRawCodedBitsEvaluated: estRawBitsEvaluated,
        estimatedRawCodedBer: estRawBitsEvaluated > 0
            ? estRawBitErrors / estRawBitsEvaluated
            : null,
        pilotFallbackUsedCount: pilotFallbackCount,
      ),
      trials: List<OfdmPacketTrialResult>.unmodifiable(trials),
    );
  }
}

double? _finiteOrNull(double? v) => (v != null && v.isFinite) ? v : null;

int _popCount8(int byte) {
  int x = byte & 0xFF;
  int c = 0;
  while (x != 0) {
    c += x & 1;
    x >>>= 1;
  }
  return c;
}
