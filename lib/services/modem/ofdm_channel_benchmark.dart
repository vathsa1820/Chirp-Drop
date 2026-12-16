import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'channel_quality_metrics.dart';
import 'channel_simulator.dart';
import 'ofdm_config.dart';
import 'ofdm_integrated_modem.dart';

/// Complete reproducible suite report produced by [OfdmChannelBenchmark].
class OfdmBenchmarkSuiteReport {
  const OfdmBenchmarkSuiteReport({
    required this.masterSeed,
    required this.trialsPerCondition,
    required this.payloadBytes,
    required this.useBlindPayloadLength,
    required this.conditions,
  });

  final int masterSeed;
  final int trialsPerCondition;
  final int payloadBytes;
  final bool useBlindPayloadLength;
  final List<ChannelConditionReport> conditions;

  Map<String, Object?> toJson({bool includeTrials = false}) => <String, Object?>{
    'metadata': <String, Object?>{
      'simulationOnly': true,
      'note':
          'Generated using DeterministicChannelSimulator (not physical acoustic hardware).',
      'sampleRateHz': OfdmConfig.sampleRate,
      'fftSize': OfdmConfig.fftSize,
      'cpLengthSamples': OfdmConfig.cpLen,
      'dataCarriers': OfdmConfig.numDataCarriers,
      'pilotCarriers': OfdmConfig.numPilotCarriers,
      'masterSeed': masterSeed,
      'trialsPerCondition': trialsPerCondition,
      'payloadBytes': payloadBytes,
      'useBlindPayloadLength': useBlindPayloadLength,
    },
    'conditions': conditions
        .map((c) => c.toJson(includeTrials: includeTrials))
        .toList(),
  };

  String toJsonString({bool pretty = true, bool includeTrials = false}) {
    final map = toJson(includeTrials: includeTrials);
    return pretty
        ? const JsonEncoder.withIndent('  ').convert(map)
        : jsonEncode(map);
  }

  /// Exports condition-level measured and estimated metrics as CSV with
  /// explicit `measured_*` and `estimated_*` column prefixes.
  String toCsv() {
    final sb = StringBuffer();
    sb.writeln(
      'condition,target_snr_db,cfo_hz,amplitude_gain,multipath_taps,'
      'leading_offset_samples,seed,total_packets,delivered_packets,'
      'measured_pdr,measured_per,measured_sync_failures,measured_cfo_failures,'
      'measured_ltf_failures,measured_payload_symbol_failures,'
      'measured_crc_failures,measured_decode_failures,'
      'measured_delivered_payload_bytes,measured_waveform_duration_sec,'
      'measured_effective_throughput_bytes_per_sec,'
      'measured_effective_throughput_bps,measured_payload_bit_errors,'
      'measured_payload_bits_evaluated,measured_payload_ber,'
      'measured_true_channel_snr_db,estimated_finite_snr_count,'
      'estimated_infinite_snr_count,estimated_mean_snr_db,'
      'estimated_min_snr_db,estimated_max_snr_db,estimated_mean_cfo_hz,'
      'estimated_mean_residual_cfo_hz,estimated_mean_chirp_confidence,'
      'estimated_mean_evm_db,estimated_raw_coded_bit_errors,'
      'estimated_raw_coded_bits_evaluated,estimated_raw_coded_ber,'
      'estimated_pilot_fallback_count',
    );

    for (final c in conditions) {
      final cfg = c.config;
      final m = c.measured;
      final e = c.estimated;
      final tapsDesc = cfg.multipathTaps
          .map((t) => '${t.delaySamples}:${t.gain}')
          .join(';');

      final row = <String>[
        _csvEscape(cfg.name),
        _fmtDouble(cfg.snrDb, 3),
        _fmtDouble(cfg.cfoHz, 4),
        _fmtDouble(cfg.amplitudeGain, 4),
        _csvEscape(tapsDesc),
        '${cfg.leadingOffsetSamples}',
        '${cfg.seed}',
        '${m.totalPackets}',
        '${m.deliveredPackets}',
        _fmtDouble(m.packetDeliveryRatio, 6),
        _fmtDouble(m.packetErrorRate, 6),
        '${m.syncFailures}',
        '${m.cfoFailures}',
        '${m.ltfChannelFailures}',
        '${m.payloadSymbolFailures}',
        '${m.crcFailures}',
        '${m.decodeFailures}',
        '${m.totalDeliveredPayloadBytes}',
        _fmtDouble(m.totalWaveformDurationSeconds, 6),
        _fmtDouble(m.effectivePayloadBytesPerSecond, 4),
        _fmtDouble(m.effectivePayloadBitsPerSecond, 4),
        '${m.measuredPayloadBitErrors}',
        '${m.measuredPayloadBitsEvaluated}',
        _fmtDouble(m.measuredPayloadBer, 8),
        _fmtDouble(m.meanTrueChannelSnrDb, 4),
        '${e.finiteSnrSampleCount}',
        '${e.infiniteSnrSampleCount}',
        _fmtDouble(e.meanEstimatedSnrDb, 4),
        _fmtDouble(e.minEstimatedSnrDb, 4),
        _fmtDouble(e.maxEstimatedSnrDb, 4),
        _fmtDouble(e.meanEstimatedCfoHz, 4),
        _fmtDouble(e.meanEstimatedResidualCfoHz, 6),
        _fmtDouble(e.meanChirpConfidence, 4),
        _fmtDouble(e.meanEvmDb, 4),
        '${e.estimatedRawCodedBitErrors}',
        '${e.estimatedRawCodedBitsEvaluated}',
        _fmtDouble(e.estimatedRawCodedBer, 8),
        '${e.pilotFallbackUsedCount}',
      ];
      sb.writeln(row.join(','));
    }

    return sb.toString();
  }

  Future<({File jsonFile, File csvFile})> writeReports(
    Directory outputDir, {
    String baseName = 'ofdm_channel_benchmark',
    bool includeTrialsInJson = false,
  }) async {
    if (!await outputDir.exists()) {
      await outputDir.create(recursive: true);
    }
    final jsonFile = File(
      '${outputDir.path}${Platform.pathSeparator}$baseName.json',
    );
    final csvFile = File(
      '${outputDir.path}${Platform.pathSeparator}$baseName.csv',
    );
    await jsonFile.writeAsString(
      toJsonString(pretty: true, includeTrials: includeTrialsInJson),
      flush: true,
    );
    await csvFile.writeAsString(toCsv(), flush: true);
    return (jsonFile: jsonFile, csvFile: csvFile);
  }
}

/// Deterministic software channel-quality measurement and benchmark harness
/// operating directly over the production [OfdmIntegratedModem].
class OfdmChannelBenchmark {
  OfdmChannelBenchmark({
    OfdmIntegratedModem? modem,
    DeterministicChannelSimulator? simulator,
    this.masterSeed = 20261213,
    this.txAmplitude = OfdmConfig.defaultAmplitude,
    this.useBlindPayloadLength = true,
    this.enableWideCfoFallback = true,
    this.enableRobustNoiseFallback = true,
    this.enableListViterbiFallback = true,
  }) : _modem = modem ?? OfdmIntegratedModem(),
       _simulator = simulator ?? const DeterministicChannelSimulator();

  final OfdmIntegratedModem _modem;
  final DeterministicChannelSimulator _simulator;
  final int masterSeed;
  final double txAmplitude;
  final bool useBlindPayloadLength;
  final bool enableWideCfoFallback;
  final bool enableRobustNoiseFallback;
  final bool enableListViterbiFallback;

  /// Reproducible baseline set of controlled software channel conditions.
  List<ChannelSimulationConfig> defaultConditions() => <ChannelSimulationConfig>[
    ChannelSimulationConfig(
      name: 'ideal_clean',
      description: 'Noiseless direct path with 400-sample leading offset',
      snrDb: null,
      cfoHz: 0.0,
      amplitudeGain: 1.0,
      leadingOffsetSamples: 400,
      seed: masterSeed + 100,
    ),
    ChannelSimulationConfig(
      name: 'awgn_25db',
      description: 'Clean-ish acoustic AWGN at 25 dB SNR',
      snrDb: 25.0,
      leadingOffsetSamples: 512,
      seed: masterSeed + 200,
    ),
    ChannelSimulationConfig(
      name: 'awgn_18db',
      description: 'Moderate acoustic AWGN at 18 dB SNR',
      snrDb: 18.0,
      leadingOffsetSamples: 512,
      seed: masterSeed + 300,
    ),
    ChannelSimulationConfig(
      name: 'awgn_12db',
      description: 'Noisy acoustic AWGN at 12 dB SNR',
      snrDb: 12.0,
      leadingOffsetSamples: 512,
      seed: masterSeed + 400,
    ),
    ChannelSimulationConfig(
      name: 'awgn_6db_stress',
      description: 'Low-SNR AWGN stress condition at 6 dB SNR',
      snrDb: 6.0,
      leadingOffsetSamples: 512,
      seed: masterSeed + 500,
    ),
    ChannelSimulationConfig(
      name: 'awgn_3db_severe',
      description: 'Severe AWGN stress condition at 3 dB SNR',
      snrDb: 3.0,
      leadingOffsetSamples: 512,
      seed: masterSeed + 600,
    ),
    ChannelSimulationConfig(
      name: 'cfo_plus_5hz',
      description: 'Clock skew +5.25 Hz CFO, 0.85x gain, 22 dB AWGN',
      snrDb: 22.0,
      cfoHz: 5.25,
      amplitudeGain: 0.85,
      leadingOffsetSamples: 750,
      seed: masterSeed + 700,
    ),
    ChannelSimulationConfig(
      name: 'attenuated_timing_offset',
      description: '0.25x amplitude attenuation, -3.5 Hz CFO, 2400-sample offset, 20 dB AWGN',
      snrDb: 20.0,
      cfoHz: -3.5,
      amplitudeGain: 0.25,
      leadingOffsetSamples: 2400,
      seed: masterSeed + 800,
    ),
    ChannelSimulationConfig(
      name: 'moderate_multipath',
      description: 'Within-CP echoes (240/0.45, 480/0.25), +2.0 Hz CFO, 20 dB AWGN',
      snrDb: 20.0,
      cfoHz: 2.0,
      multipathTaps: const <MultipathTap>[
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 240, gain: 0.45),
        MultipathTap(delaySamples: 480, gain: 0.25),
      ],
      leadingOffsetSamples: 600,
      seed: masterSeed + 900,
    ),
    ChannelSimulationConfig(
      name: 'strong_multipath_cfo',
      description: 'Strong reflections (480/0.65, 720/0.55), -6.5 Hz CFO, 0.7x gain, 18 dB AWGN',
      snrDb: 18.0,
      cfoHz: -6.5,
      amplitudeGain: 0.7,
      multipathTaps: const <MultipathTap>[
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 480, gain: 0.65),
        MultipathTap(delaySamples: 720, gain: 0.55),
      ],
      leadingOffsetSamples: 800,
      seed: masterSeed + 1000,
    ),
    ChannelSimulationConfig(
      name: 'cfo_plus_15hz_wide',
      description: 'Large +15.0 Hz CFO beyond ±11.72 Hz fractional limit (resolved via wide-CFO fallback)',
      snrDb: 25.0,
      cfoHz: 15.0,
      leadingOffsetSamples: 400,
      seed: masterSeed + 1100,
    ),
    ChannelSimulationConfig(
      name: 'cfo_out_of_range_stress',
      description: 'Extreme +70.0 Hz CFO beyond ±58.59 Hz 5-bin wide-CFO search radius',
      snrDb: 25.0,
      cfoHz: 70.0,
      leadingOffsetSamples: 400,
      seed: masterSeed + 1200,
    ),
  ];

  /// Evaluates a single transmitted packet over [config] and classifies measured
  /// ground-truth delivery/error outcomes separately from receiver estimates.
  OfdmPacketTrialResult measureSinglePacket({
    required ChannelSimulationConfig config,
    required List<int> payload,
    required int packetId,
    required int trialIndex,
  }) {
    final tx = _modem.encodeFrame(
      payload,
      packetId: packetId,
      amplitude: txAmplitude,
    );
    final sim = _simulator.apply(
      tx.waveform,
      config,
      trialSeedOffset: trialIndex * 7919,
    );

    try {
      final rx = _modem.decodeFrame(
        sim.samples,
        expectedPayloadLength: useBlindPayloadLength ? null : payload.length,
        referenceAmplitude: txAmplitude,
        enableWideCfoFallback: enableWideCfoFallback,
        enableRobustNoiseFallback: enableRobustNoiseFallback,
        enableListViterbiFallback: enableListViterbiFallback,
      );

      final bitDiff = ChannelQualityAggregator.countByteBitErrors(
        payload,
        rx.payload,
      );
      final exactMatch =
          bitDiff.bitErrors == 0 && rx.packetId == packetId;

      return OfdmPacketTrialResult(
        conditionName: config.name,
        trialIndex: trialIndex,
        packetId: packetId,
        payloadBytes: payload.length,
        wireBytes: tx.wireLength,
        codedBits: tx.codedBitCount,
        symbolCount: tx.symbolCount,
        waveformDurationSeconds: tx.durationSeconds,
        delivered: exactMatch,
        failureStage: exactMatch ? null : OfdmDecodeFailureStage.fecOrCrc,
        isSyncFailure: false,
        isCrcFailure: !exactMatch,
        measuredPayloadBitErrors: bitDiff.bitErrors,
        measuredPayloadBitsEvaluated: bitDiff.bitsEvaluated,
        measuredTrueChannelSnrDb: sim.measuredAppliedSnrDb,
        estimatedSnrDb: rx.channelEstimate.estimatedSnrDb,
        estimatedCfoHz: rx.cfoResult.estimatedCfoHz,
        estimatedResidualCfoHz: rx.cfoResult.residualCfoHz,
        estimatedChirpConfidence: rx.detectionConfidence,
        estimatedEvmDb: rx.constellationEvmDb,
        estimatedRawCodedBitErrors: rx.rawHardBitErrorsEstimated,
        usedPilotChannelFallback: rx.usedPilotChannelFallback,
        failureMessage: exactMatch
            ? null
            : 'Decoded payload/packetId did not match transmitted ground truth.',
      );
    } on OfdmStageDecodeException catch (e) {
      return OfdmPacketTrialResult(
        conditionName: config.name,
        trialIndex: trialIndex,
        packetId: packetId,
        payloadBytes: payload.length,
        wireBytes: tx.wireLength,
        codedBits: tx.codedBitCount,
        symbolCount: tx.symbolCount,
        waveformDurationSeconds: tx.durationSeconds,
        delivered: false,
        failureStage: e.stage,
        isSyncFailure: e.stage == OfdmDecodeFailureStage.sync,
        isCrcFailure:
            e.isCrcFailure || e.stage == OfdmDecodeFailureStage.fecOrCrc,
        measuredPayloadBitErrors: 0,
        measuredPayloadBitsEvaluated: 0,
        measuredTrueChannelSnrDb: sim.measuredAppliedSnrDb,
        estimatedSnrDb: e.estimatedSnrDb,
        estimatedCfoHz: e.cfoHz,
        estimatedResidualCfoHz: e.residualCfoHz,
        estimatedChirpConfidence: e.chirpConfidence,
        estimatedEvmDb: null,
        estimatedRawCodedBitErrors: null,
        usedPilotChannelFallback: false,
        failureMessage: e.message,
      );
    } catch (e) {
      return OfdmPacketTrialResult(
        conditionName: config.name,
        trialIndex: trialIndex,
        packetId: packetId,
        payloadBytes: payload.length,
        wireBytes: tx.wireLength,
        codedBits: tx.codedBitCount,
        symbolCount: tx.symbolCount,
        waveformDurationSeconds: tx.durationSeconds,
        delivered: false,
        failureStage: OfdmDecodeFailureStage.unknown,
        isSyncFailure: false,
        isCrcFailure: false,
        measuredPayloadBitErrors: 0,
        measuredPayloadBitsEvaluated: 0,
        measuredTrueChannelSnrDb: sim.measuredAppliedSnrDb,
        usedPilotChannelFallback: false,
        failureMessage: e.toString(),
      );
    }
  }

  /// Runs [trialsPerCondition] deterministic packets under [config].
  ChannelConditionReport benchmarkCondition(
    ChannelSimulationConfig config, {
    int trialsPerCondition = 5,
    int payloadBytes = 32,
  }) {
    config.validate();
    if (trialsPerCondition < 1) {
      throw ArgumentError.value(
        trialsPerCondition,
        'trialsPerCondition',
        'Must be >= 1.',
      );
    }
    if (payloadBytes < 0) {
      throw ArgumentError.value(payloadBytes, 'payloadBytes', 'Must be >= 0.');
    }

    final trials = <OfdmPacketTrialResult>[];
    for (int t = 0; t < trialsPerCondition; t++) {
      final prng = DeterministicPrng(
        masterSeed ^ (config.seed * 131) ^ (t * 977),
      );
      final payload = Uint8List(payloadBytes);
      for (int i = 0; i < payloadBytes; i++) {
        payload[i] = prng.nextUint32() & 0xFF;
      }
      trials.add(
        measureSinglePacket(
          config: config,
          payload: payload,
          packetId: 1000 + t,
          trialIndex: t,
        ),
      );
    }
    return ChannelQualityAggregator.aggregateCondition(config, trials);
  }

  /// Executes a complete reproducible multi-condition benchmark suite.
  OfdmBenchmarkSuiteReport runSuite({
    List<ChannelSimulationConfig>? conditions,
    int trialsPerCondition = 5,
    int payloadBytes = 32,
  }) {
    final activeConditions = conditions ?? defaultConditions();
    final reports = <ChannelConditionReport>[
      for (final cfg in activeConditions)
        benchmarkCondition(
          cfg,
          trialsPerCondition: trialsPerCondition,
          payloadBytes: payloadBytes,
        ),
    ];
    return OfdmBenchmarkSuiteReport(
      masterSeed: masterSeed,
      trialsPerCondition: trialsPerCondition,
      payloadBytes: payloadBytes,
      useBlindPayloadLength: useBlindPayloadLength,
      conditions: List<ChannelConditionReport>.unmodifiable(reports),
    );
  }
}

String _fmtDouble(double? v, int decimals) {
  if (v == null || !v.isFinite) return '';
  return v.toStringAsFixed(decimals);
}

String _csvEscape(String value) {
  if (!value.contains(',') && !value.contains('"') && !value.contains('\n')) {
    return value;
  }
  return '"${value.replaceAll('"', '""')}"';
}
