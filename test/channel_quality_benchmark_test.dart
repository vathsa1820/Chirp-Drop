import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/modem.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final modem = OfdmIntegratedModem();
  const simulator = DeterministicChannelSimulator();

  group('ChannelQualityAggregator metrics calculations', () {
    test(
      'computes PDR, PER, failure breakdown, BER, throughput and separates measured vs estimated metrics',
      () {
        const cfg = ChannelSimulationConfig(
          name: 'unit_mixed',
          snrDb: 12.0,
          cfoHz: 2.5,
          seed: 42,
        );

        // Exact bit-error counter check (including Hamming distance + byte diff).
        final bDiff = ChannelQualityAggregator.countByteBitErrors(
          const [0x00, 0xFF, 0xA5],
          const [0x01, 0xFE, 0xA5],
        );
        expect(bDiff.bitErrors, 2);
        expect(bDiff.bitsEvaluated, 24);

        final trials = <OfdmPacketTrialResult>[
          // Trial 0: clean delivered packet with infinite estimated SNR
          const OfdmPacketTrialResult(
            conditionName: 'unit_mixed',
            trialIndex: 0,
            packetId: 1,
            payloadBytes: 32,
            wireBytes: 48,
            codedBits: 396,
            symbolCount: 3,
            waveformDurationSeconds: 0.5,
            delivered: true,
            isSyncFailure: false,
            isCrcFailure: false,
            measuredPayloadBitErrors: 0,
            measuredPayloadBitsEvaluated: 256,
            measuredTrueChannelSnrDb: 12.1,
            estimatedSnrDb: double.infinity,
            estimatedCfoHz: 2.45,
            estimatedResidualCfoHz: 0.01,
            estimatedChirpConfidence: 0.95,
            estimatedEvmDb: -25.0,
            estimatedRawCodedBitErrors: 0,
            usedPilotChannelFallback: false,
          ),
          // Trial 1: delivered packet with finite SNR and raw coded bit errors before FEC
          const OfdmPacketTrialResult(
            conditionName: 'unit_mixed',
            trialIndex: 1,
            packetId: 2,
            payloadBytes: 32,
            wireBytes: 48,
            codedBits: 396,
            symbolCount: 3,
            waveformDurationSeconds: 0.5,
            delivered: true,
            isSyncFailure: false,
            isCrcFailure: false,
            measuredPayloadBitErrors: 0,
            measuredPayloadBitsEvaluated: 256,
            measuredTrueChannelSnrDb: 11.9,
            estimatedSnrDb: 11.4,
            estimatedCfoHz: 2.55,
            estimatedResidualCfoHz: -0.01,
            estimatedChirpConfidence: 0.85,
            estimatedEvmDb: -11.0,
            estimatedRawCodedBitErrors: 12,
            usedPilotChannelFallback: true,
          ),
          // Trial 2: sync failure
          const OfdmPacketTrialResult(
            conditionName: 'unit_mixed',
            trialIndex: 2,
            packetId: 3,
            payloadBytes: 32,
            wireBytes: 48,
            codedBits: 396,
            symbolCount: 3,
            waveformDurationSeconds: 0.5,
            delivered: false,
            failureStage: OfdmDecodeFailureStage.sync,
            isSyncFailure: true,
            isCrcFailure: false,
            measuredPayloadBitErrors: 0,
            measuredPayloadBitsEvaluated: 0,
            measuredTrueChannelSnrDb: 11.8,
            usedPilotChannelFallback: false,
          ),
          // Trial 3: CRC failure
          const OfdmPacketTrialResult(
            conditionName: 'unit_mixed',
            trialIndex: 3,
            packetId: 4,
            payloadBytes: 32,
            wireBytes: 48,
            codedBits: 396,
            symbolCount: 3,
            waveformDurationSeconds: 0.5,
            delivered: false,
            failureStage: OfdmDecodeFailureStage.fecOrCrc,
            isSyncFailure: false,
            isCrcFailure: true,
            measuredPayloadBitErrors: 0,
            measuredPayloadBitsEvaluated: 0,
            measuredTrueChannelSnrDb: 12.2,
            estimatedSnrDb: 10.6,
            estimatedCfoHz: 2.50,
            estimatedResidualCfoHz: 0.02,
            estimatedChirpConfidence: 0.72,
            usedPilotChannelFallback: false,
          ),
        ];

        final report = ChannelQualityAggregator.aggregateCondition(cfg, trials);
        final m = report.measured;
        final e = report.estimated;

        expect(m.totalPackets, 4);
        expect(m.deliveredPackets, 2);
        expect(m.packetDeliveryRatio, closeTo(0.5, 1e-12));
        expect(m.packetErrorRate, closeTo(0.5, 1e-12));
        expect(m.syncFailures, 1);
        expect(m.crcFailures, 1);
        expect(m.decodeFailures, 2);
        expect(m.totalTransmittedPayloadBytes, 128);
        expect(m.totalDeliveredPayloadBytes, 64);
        expect(m.totalWaveformDurationSeconds, closeTo(2.0, 1e-12));
        expect(m.effectivePayloadBytesPerSecond, closeTo(32.0, 1e-12));
        expect(m.effectivePayloadBitsPerSecond, closeTo(256.0, 1e-12));
        expect(m.measuredPayloadBitErrors, 0);
        expect(m.measuredPayloadBitsEvaluated, 512);
        expect(m.measuredPayloadBer, 0.0);
        expect(m.meanTrueChannelSnrDb, closeTo(12.0, 1e-9));

        expect(e.infiniteSnrSampleCount, 1);
        expect(e.finiteSnrSampleCount, 2);
        expect(e.meanEstimatedSnrDb, closeTo(11.0, 1e-9));
        expect(e.minEstimatedSnrDb, closeTo(10.6, 1e-9));
        expect(e.maxEstimatedSnrDb, closeTo(11.4, 1e-9));
        expect(e.meanEstimatedCfoHz, closeTo(2.5, 1e-9));
        expect(e.meanChirpConfidence, closeTo((0.95 + 0.85 + 0.72) / 3, 1e-9));
        expect(e.meanEvmDb, closeTo(-18.0, 1e-9));
        expect(e.estimatedRawCodedBitErrors, 12);
        expect(e.estimatedRawCodedBitsEvaluated, 792);
        expect(e.estimatedRawCodedBer, closeTo(12 / 792, 1e-12));
        expect(e.pilotFallbackUsedCount, 1);

        // Must serialize cleanly to JSON even when a reading had double.infinity SNR.
        final suite = OfdmBenchmarkSuiteReport(
          masterSeed: 42,
          trialsPerCondition: 4,
          payloadBytes: 32,
          useBlindPayloadLength: true,
          conditions: [report],
        );
        final encodedJson = suite.toJsonString(includeTrials: true);
        final decoded = jsonDecode(encodedJson) as Map<String, dynamic>;
        expect(decoded['conditions'], hasLength(1));
      },
    );
  });

  group('DeterministicChannelSimulator behavior', () {
    test(
      'applies AWGN accurately, preserves noiseless signals, and guarantees seed determinism',
      () {
        final tx = modem.encodeFrame(
          List<int>.generate(24, (i) => i & 0xFF),
          packetId: 77,
        );

        const cleanCfg = ChannelSimulationConfig(
          name: 'clean',
          snrDb: null,
          leadingOffsetSamples: 300,
          trailingSilenceSamples: 500,
        );
        final cleanRes = simulator.apply(tx.waveform, cleanCfg);
        expect(cleanRes.measuredAppliedSnrDb, isNull);
        expect(cleanRes.noiseSigma, 0.0);
        expect(cleanRes.signalStartIndex, 300);
        expect(cleanRes.signalSampleCount, tx.totalSamples);
        for (int i = 0; i < 300; i++) {
          expect(cleanRes.samples[i], 0.0);
        }
        for (int i = 0; i < tx.waveform.length; i++) {
          expect(cleanRes.samples[300 + i], closeTo(tx.waveform[i], 1e-6));
        }

        for (final targetSnr in const [25.0, 15.0, 8.0]) {
          final awgnCfg = ChannelSimulationConfig(
            name: 'awgn_$targetSnr',
            snrDb: targetSnr,
            leadingOffsetSamples: 512,
            seed: 98765,
          );
          final r1 = simulator.apply(tx.waveform, awgnCfg);
          final r2 = simulator.apply(tx.waveform, awgnCfg);

          expect(r1.samples, orderedEquals(r2.samples));
          expect(r1.measuredAppliedSnrDb, isNotNull);
          expect(r1.measuredAppliedSnrDb!, closeTo(targetSnr, 0.35));
        }

        // Different seed produces different noise samples.
        final otherSeed = simulator.apply(
          tx.waveform,
          const ChannelSimulationConfig(
            name: 'awgn_other',
            snrDb: 15.0,
            seed: 12345,
          ),
        );
        final sameSeed = simulator.apply(
          tx.waveform,
          const ChannelSimulationConfig(
            name: 'awgn_same',
            snrDb: 15.0,
            seed: 98765,
          ),
        );
        expect(otherSeed.samples, isNot(equals(sameSeed.samples)));
      },
    );

    test(
      'applies amplitude scaling, timing offset, CFO, multipath superposition and clipping accurately',
      () {
        final tx = modem.encodeFrame(
          List<int>.generate(20, (i) => (i * 11) & 0xFF),
          packetId: 88,
        );

        // 1. Amplitude scaling
        final full = simulator.apply(
          tx.waveform,
          const ChannelSimulationConfig(
            name: 'full',
            amplitudeGain: 1.0,
            leadingOffsetSamples: 0,
            trailingSilenceSamples: 0,
          ),
        );
        final quarter = simulator.apply(
          tx.waveform,
          const ChannelSimulationConfig(
            name: 'quarter',
            amplitudeGain: 0.25,
            leadingOffsetSamples: 0,
            trailingSilenceSamples: 0,
          ),
        );
        expect(quarter.signalRms, closeTo(0.25 * full.signalRms, 1e-6));

        // 2. Exact timing offset verification at cfoHz = 0.0
        const timingOffset = 1234;
        final pureTiming = simulator.apply(
          tx.waveform,
          const ChannelSimulationConfig(
            name: 'pure_timing',
            snrDb: null,
            cfoHz: 0.0,
            leadingOffsetSamples: timingOffset,
            trailingSilenceSamples: OfdmConfig.symbolSamples,
          ),
        );
        final rxPure = modem.decodeFrame(pureTiming.samples);
        expect(rxPure.detectedChirpIndex, timingOffset);
        expect(rxPure.packetId, 88);

        // 3. Frequency offset + timing offset (chirp range-Doppler coupling stays well within CP backoff)
        const injectedCfo = -4.75;
        final cfoAndTiming = simulator.apply(
          tx.waveform,
          const ChannelSimulationConfig(
            name: 'cfo_timing',
            snrDb: null,
            cfoHz: injectedCfo,
            leadingOffsetSamples: timingOffset,
            trailingSilenceSamples: OfdmConfig.symbolSamples,
          ),
        );
        final rx = modem.decodeFrame(cfoAndTiming.samples);
        expect((rx.detectedChirpIndex - timingOffset).abs(), lessThanOrEqualTo(6));
        expect(rx.cfoResult.estimatedCfoHz, closeTo(injectedCfo, 0.1));
        expect(rx.packetId, 88);

        // 3. Multipath impulse superposition linearity
        final impulse = Float32List(100);
        impulse[0] = 0.8;
        final mp = simulator.apply(
          impulse,
          const ChannelSimulationConfig(
            name: 'mp_impulse',
            amplitudeGain: 0.5,
            multipathTaps: <MultipathTap>[
              MultipathTap(delaySamples: 0, gain: 1.0),
              MultipathTap(delaySamples: 30, gain: 0.5),
            ],
            leadingOffsetSamples: 10,
            trailingSilenceSamples: 5,
          ),
        );
        expect(mp.signalSampleCount, 100 + 30);
        expect(mp.samples[10], closeTo(0.4, 1e-6));
        expect(mp.samples[10 + 30], closeTo(0.2, 1e-6));

        // 4. Hard clipping telemetry
        final clipTest = simulator.apply(
          Float32List.fromList(<double>[0.5, 2.0, -2.5]),
          const ChannelSimulationConfig(
            name: 'clip',
            leadingOffsetSamples: 0,
            trailingSilenceSamples: 0,
            clipLimit: 1.0,
          ),
        );
        expect(clipTest.clippedSampleCount, 2);
        expect(clipTest.peakAmplitude, closeTo(1.0, 1e-6));
        expect(clipTest.samples[1], closeTo(1.0, 1e-6));
        expect(clipTest.samples[2], closeTo(-1.0, 1e-6));
      },
    );
  });

  group('OfdmChannelBenchmark reproducibility, condition scaling and export', () {
    test(
      'produces identical JSON and CSV reports across repeated runs with fixed seed',
      () async {
        final dir = Directory.systemTemp.createTempSync('chirpdrop_bench_');
        addTearDown(() {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });

        final b1 = OfdmChannelBenchmark(masterSeed: 20261213);
        final b2 = OfdmChannelBenchmark(masterSeed: 20261213);

        final subset = b1.defaultConditions().sublist(0, 4);
        final r1 = b1.runSuite(
          conditions: subset,
          trialsPerCondition: 2,
          payloadBytes: 24,
        );
        final r2 = b2.runSuite(
          conditions: subset,
          trialsPerCondition: 2,
          payloadBytes: 24,
        );

        expect(r1.toJsonString(includeTrials: true), r2.toJsonString(includeTrials: true));
        expect(r1.toCsv(), r2.toCsv());

        final files = await r1.writeReports(dir, includeTrialsInJson: true);
        expect(files.jsonFile.existsSync(), isTrue);
        expect(files.csvFile.existsSync(), isTrue);

        final parsedJson =
            jsonDecode(files.jsonFile.readAsStringSync()) as Map<String, dynamic>;
        final meta = parsedJson['metadata'] as Map<String, dynamic>;
        expect(meta['simulationOnly'], isTrue);
        expect(meta['masterSeed'], 20261213);

        final csvLines = files.csvFile
            .readAsLinesSync()
            .where((l) => l.trim().isNotEmpty)
            .toList();
        expect(csvLines.length, subset.length + 1);
        expect(csvLines.first, contains('measured_pdr'));
        expect(csvLines.first, contains('estimated_mean_snr_db'));
      },
    );

    test(
      'measures clean baseline, multipath+CFO recovery, CRC failures, and sync failures accurately',
      () {
        final benchmark = OfdmChannelBenchmark(masterSeed: 7777);
        final conditions = <ChannelSimulationConfig>[
          const ChannelSimulationConfig(
            name: 'ideal',
            snrDb: null,
            leadingOffsetSamples: 300,
            seed: 100,
          ),
          const ChannelSimulationConfig(
            name: 'awgn_22db',
            snrDb: 22.0,
            leadingOffsetSamples: 400,
            seed: 200,
          ),
          const ChannelSimulationConfig(
            name: 'multipath_cfo',
            snrDb: 18.0,
            cfoHz: 4.0,
            amplitudeGain: 0.75,
            multipathTaps: <MultipathTap>[
              MultipathTap(delaySamples: 0, gain: 1.0),
              MultipathTap(delaySamples: 360, gain: 0.5),
            ],
            leadingOffsetSamples: 500,
            seed: 300,
          ),
          const ChannelSimulationConfig(
            name: 'cfo_extreme_crc_fail',
            snrDb: 25.0,
            cfoHz: 70.0, // Exceeds even +/- 58.59 Hz wide-CFO search limit
            leadingOffsetSamples: 300,
            seed: 400,
          ),
          const ChannelSimulationConfig(
            name: 'sync_failure_noise',
            snrDb: -24.0,
            amplitudeGain: 0.05,
            leadingOffsetSamples: 300,
            seed: 500,
          ),
        ];

        final suite = benchmark.runSuite(
          conditions: conditions,
          trialsPerCondition: 3,
          payloadBytes: 24,
        );

        final byName = <String, ChannelConditionReport>{
          for (final c in suite.conditions) c.config.name: c,
        };

        final ideal = byName['ideal']!;
        expect(ideal.measured.packetDeliveryRatio, 1.0);
        expect(ideal.measured.packetErrorRate, 0.0);
        expect(ideal.measured.decodeFailures, 0);
        expect(ideal.measured.measuredPayloadBer, 0.0);
        expect(ideal.measured.effectivePayloadBytesPerSecond, greaterThan(0.0));
        expect(ideal.estimated.infiniteSnrSampleCount, 3);
        expect(ideal.estimated.estimatedRawCodedBer, 0.0);

        final awgn = byName['awgn_22db']!;
        expect(awgn.measured.packetDeliveryRatio, 1.0);
        expect(awgn.measured.meanTrueChannelSnrDb!, closeTo(22.0, 0.5));
        expect(awgn.estimated.finiteSnrSampleCount, 3);
        expect(awgn.estimated.meanEstimatedSnrDb!, greaterThan(15.0));

        final mpCfo = byName['multipath_cfo']!;
        expect(mpCfo.measured.packetDeliveryRatio, 1.0);
        expect(mpCfo.estimated.meanEstimatedCfoHz!, closeTo(4.0, 0.2));

        final cfoFail = byName['cfo_extreme_crc_fail']!;
        expect(cfoFail.measured.packetDeliveryRatio, 0.0);
        expect(cfoFail.measured.packetErrorRate, 1.0);
        expect(cfoFail.measured.decodeFailures, 3);
        expect(cfoFail.measured.effectivePayloadBytesPerSecond, 0.0);

        final syncFail = byName['sync_failure_noise']!;
        expect(syncFail.measured.packetDeliveryRatio, 0.0);
        expect(syncFail.measured.syncFailures, 3);
        expect(syncFail.measured.decodeFailures, 3);

        // Guard SNR threshold monotonic comparison on estimated SNR.
        expect(
          math.min(awgn.estimated.meanEstimatedSnrDb!, 100.0),
          greaterThan(mpCfo.estimated.meanEstimatedSnrDb! - 10.0),
        );
      },
    );
  });
}
