import 'dart:math' as math;
import 'dart:typed_data';

import 'convolutional_fec.dart';
import 'experimental_robust_receiver.dart';
import 'experimental_wide_cfo_modem.dart';
import 'fft.dart';
import 'frequency_interleaver.dart';
import 'ofdm_cfo.dart';
import 'ofdm_config.dart';
import 'ofdm_constellation.dart';
import 'ofdm_ltf_estimator.dart';
import 'ofdm_preamble.dart';
import 'ofdm_receiver.dart';
import 'ofdm_sync.dart';
import 'ofdm_transmitter.dart';
import 'packet_framing.dart';

/// Pipeline stage at which [OfdmIntegratedModem.decodeFrame] failed.
enum OfdmDecodeFailureStage {
  validation,
  sync,
  cfo,
  ltfChannel,
  payloadSymbol,
  fecOrCrc,
  unknown,
}

/// Exception thrown by [OfdmIntegratedModem] on frame assembly, sync, channel,
/// truncation, or CRC validation failures.
class OfdmIntegratedException implements Exception {
  const OfdmIntegratedException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => cause == null
      ? 'OfdmIntegratedException: $message'
      : 'OfdmIntegratedException: $message ($cause)';
}

/// Enriched [OfdmIntegratedException] carrying the exact failing stage and any
/// telemetry measured before failure (confidence, CFO, SNR, in-band ratios).
class OfdmStageDecodeException extends OfdmIntegratedException {
  const OfdmStageDecodeException(
    String message, {
    required this.stage,
    Object? cause,
    this.chirpConfidence,
    this.cfoHz,
    this.residualCfoHz,
    this.estimatedSnrDb,
    this.ltfInbandRatio,
    this.payloadInbandRatio,
    this.symbolCount,
    this.isCrcFailure = false,
  }) : super(message, cause);

  final OfdmDecodeFailureStage stage;
  final double? chirpConfidence;
  final double? cfoHz;
  final double? residualCfoHz;
  final double? estimatedSnrDb;
  final double? ltfInbandRatio;
  final double? payloadInbandRatio;
  final int? symbolCount;
  final bool isCrcFailure;
}

/// Complete transmitted acoustic OFDM frame waveform and framing/FEC metadata.
class IntegratedFrameTransmitResult {
  const IntegratedFrameTransmitResult({
    required this.waveform,
    required this.packetId,
    required this.payloadBytes,
    required this.wireLength,
    required this.wireBytes,
    required this.codedBitCount,
    required this.symbolCount,
    required this.paddingBits,
    required this.preambleSamples,
    required this.payloadSamples,
    required this.totalSamples,
    required this.sampleRate,
    required this.durationSeconds,
    required this.peak,
    required this.rms,
    this.modulation = OfdmModulation.qpsk,
  });

  final Float32List waveform;
  final int packetId;
  final int payloadBytes;
  final int wireLength;
  final Uint8List wireBytes;
  final int codedBitCount;
  final int symbolCount;
  final int paddingBits;
  final int preambleSamples;
  final int payloadSamples;
  final int totalSamples;
  final int sampleRate;
  final double durationSeconds;
  final double peak;
  final double rms;
  final OfdmModulation modulation;
}

/// Recovered packet payload paired with synchronization, CFO, channel,
/// constellation, and FEC diagnostics.
class IntegratedFrameDecodeResult {
  const IntegratedFrameDecodeResult({
    required this.packet,
    required this.wireBytes,
    required this.symbolCount,
    required this.sampleRate,
    required this.cpBackoff,
    required this.detectedChirpIndex,
    required this.detectionConfidence,
    required this.detectedTimeSeconds,
    required this.cfoResult,
    required this.channelEstimate,
    required this.meanPilotGainRatio,
    required this.meanResidualCpeRad,
    required this.payloadInbandEnergyRatio,
    required this.constellationEvmRms,
    required this.constellationEvmDb,
    required this.minConstellationMargin,
    required this.rawHardBitErrorsEstimated,
    this.modulation = OfdmModulation.qpsk,
    this.usedPilotChannelFallback = false,
    this.usedWideCfoFallback = false,
    this.usedRobustNoiseFallback = false,
    this.usedListViterbiFallback = false,
  });

  final DecodedPacket packet;
  final Uint8List wireBytes;
  final int symbolCount;
  final int sampleRate;
  final int cpBackoff;

  final int detectedChirpIndex;
  final double detectionConfidence;
  final double detectedTimeSeconds;
  final CfoResult cfoResult;
  final LtfChannelEstimate channelEstimate;

  final double meanPilotGainRatio;
  final double meanResidualCpeRad;
  final double payloadInbandEnergyRatio;
  final double constellationEvmRms;
  final double constellationEvmDb;
  final double minConstellationMargin;
  final int rawHardBitErrorsEstimated;
  final OfdmModulation modulation;
  final bool usedPilotChannelFallback;
  final bool usedWideCfoFallback;
  final bool usedRobustNoiseFallback;
  final bool usedListViterbiFallback;

  Uint8List get payload => packet.payload;
  int get packetId => packet.packetId;
  int get crc32 => packet.crc32;
}

/// Complete integrated acoustic OFDM frame transmitter and receiver combining:
/// - Binary packet framing + IEEE CRC-32 ([encodePacket] / [decodePacket])
/// - Terminated K=7 rate-1/2 convolutional FEC ([ConvolutionalFecCodec])
/// - Stride-29 frequency interleaving ([FrequencyInterleaver])
/// - QPSK-OFDM modulation & FFT demodulation ([OfdmTransmitter] / [OfdmReceiver])
/// - Hybrid chirp + double-LTF preamble & sync ([OfdmPreamble] / [OfdmSynchronizer])
/// - Fractional CFO estimation & correction ([OfdmCfoEstimator])
/// - Dense 96-bin LTF channel estimation & CSI-weighted soft Viterbi decoding ([OfdmLtfEstimator])
class OfdmIntegratedModem {
  OfdmIntegratedModem({
    OfdmTransmitter? transmitter,
    OfdmReceiver? receiver,
    OfdmSynchronizer? synchronizer,
    OfdmCfoEstimator? cfoEstimator,
    OfdmLtfEstimator? ltfEstimator,
  }) : _tx = transmitter ?? const OfdmTransmitter(),
       _rx = receiver ?? const OfdmReceiver(),
       _sync = synchronizer ?? const OfdmSynchronizer(),
       _cfo = cfoEstimator ?? const OfdmCfoEstimator(),
       _ltf = ltfEstimator ?? const OfdmLtfEstimator();

  final OfdmTransmitter _tx;
  final OfdmReceiver _rx;
  final OfdmSynchronizer _sync;
  final OfdmCfoEstimator _cfo;
  final OfdmLtfEstimator _ltf;

  static const double _regEps = 1e-18;
  static const double _minSymbolActiveEnergy = 1e-12;
  static const double _maxReverbTailEnergyRatio = 0.25;
  static const double defaultPilotFallbackWeight = 0.25;

  static final List<int> _pilotPosInActive = List<int>.unmodifiable(
    OfdmConfig.pilotBins.map((b) => OfdmConfig.activeBins.indexOf(b)),
  );
  static final List<int> _dataPosInActive = List<int>.unmodifiable(
    OfdmConfig.dataBins.map((b) => OfdmConfig.activeBins.indexOf(b)),
  );

  /// Encodes an arbitrary binary [payload] and [packetId] into a complete
  /// acoustic OFDM frame (`hybrid preamble + coded interleaved OFDM symbols`).
  IntegratedFrameTransmitResult encodeFrame(
    List<int> payload, {
    int packetId = 0,
    double amplitude = OfdmConfig.defaultAmplitude,
    OfdmModulation modulation = OfdmModulation.qpsk,
  }) {
    if (!amplitude.isFinite || amplitude <= 0.0 || amplitude > 1.0) {
      throw OfdmIntegratedException(
        'amplitude must be in (0.0, 1.0], got $amplitude.',
      );
    }

    try {
      final preambleOut = OfdmPreamble.generateHybridPreamble(
        amplitude: amplitude,
      );
      final codedTx = _tx.encodeCodedPacket(
        payload,
        packetId: packetId,
        amplitude: amplitude,
        modulation: modulation,
      );

      final pre = preambleOut.waveform;
      final pay = codedTx.waveform;
      final totalSamples = pre.length + pay.length;
      final frame = Float32List(totalSamples)
        ..setAll(0, pre)
        ..setAll(pre.length, pay);

      double peak = 0.0;
      double sumSq = 0.0;
      for (int i = 0; i < frame.length; i++) {
        final v = frame[i];
        final absV = v.abs();
        if (absV > peak) peak = absV;
        sumSq += v * v;
      }
      final rms = totalSamples > 0 ? math.sqrt(sumSq / totalSamples) : 0.0;

      return IntegratedFrameTransmitResult(
        waveform: frame,
        packetId: packetId,
        payloadBytes: payload.length,
        wireLength: codedTx.wireBytes.length,
        wireBytes: codedTx.wireBytes,
        codedBitCount: codedTx.codedBits.length,
        symbolCount: codedTx.stats.symbolCount,
        paddingBits: codedTx.stats.paddingBits,
        preambleSamples: pre.length,
        payloadSamples: pay.length,
        totalSamples: totalSamples,
        sampleRate: OfdmConfig.sampleRate,
        durationSeconds: totalSamples / OfdmConfig.sampleRate,
        peak: peak,
        rms: rms,
        modulation: modulation,
      );
    } catch (e) {
      if (e is OfdmIntegratedException) rethrow;
      throw OfdmIntegratedException('Failed to encode integrated OFDM frame.', e);
    }
  }

  /// Synchronizes, corrects CFO, estimates the dense 96-bin LTF channel,
  /// demodulates CSI-weighted soft bits, deinterleaves, Viterbi decodes, and
  /// validates framing & IEEE CRC-32 from a received PCM [samples] buffer.
  IntegratedFrameDecodeResult decodeFrame(
    List<double> samples, {
    int? expectedPayloadLength,
    int cpBackoff = OfdmCfoEstimator.defaultCpBackoff,
    int sampleRate = OfdmConfig.sampleRate,
    double detectionThreshold = OfdmSynchronizer.defaultDetectionThreshold,
    bool averageLtf = true,
    double referenceAmplitude = OfdmConfig.defaultAmplitude,
    double minInbandRatio = OfdmLtfEstimator.minInbandEnergyRatio,
    bool trackPilotPhase = true,
    bool enablePilotChannelFallback = true,
    bool enableWideCfoFallback = true,
    bool enableRobustNoiseFallback = true,
    bool enableListViterbiFallback = true,
    OfdmModulation modulation = OfdmModulation.qpsk,
  }) {
    if (sampleRate <= 0) {
      throw OfdmIntegratedException(
        'sampleRate must be positive, got $sampleRate.',
      );
    }
    if (cpBackoff < 0 || cpBackoff > OfdmConfig.cpLen ~/ 2) {
      throw OfdmIntegratedException(
        'cpBackoff must be in [0, ${OfdmConfig.cpLen ~/ 2}], got $cpBackoff.',
      );
    }
    if (expectedPayloadLength != null && expectedPayloadLength < 0) {
      throw OfdmIntegratedException(
        'expectedPayloadLength must be >= 0, got $expectedPayloadLength.',
      );
    }
    for (int i = 0; i < samples.length; i++) {
      if (!samples[i].isFinite) {
        throw OfdmIntegratedException(
          'Waveform contains NaN or Infinity at index $i.',
        );
      }
    }

    final minSamplesForOneSymbol =
        OfdmPreamble.preambleSamples + OfdmConfig.symbolSamples - cpBackoff;
    if (samples.length < minSamplesForOneSymbol) {
      throw OfdmIntegratedException(
        'Waveform too short (${samples.length} samples): requires at least '
        '$minSamplesForOneSymbol samples for preamble + payload.',
      );
    }

    try {
      // Step 1: Hybrid chirp synchronization.
      final ChirpDetection? chirpHit;
      try {
        chirpHit = _sync.detectChirp(
          samples,
          threshold: detectionThreshold,
        );
      } catch (e) {
        throw OfdmStageDecodeException(
          'Synchronization failed: $e',
          stage: OfdmDecodeFailureStage.sync,
          cause: e,
        );
      }
      if (chirpHit == null) {
        throw OfdmStageDecodeException(
          'No synchronization chirp detected (threshold=$detectionThreshold).',
          stage: OfdmDecodeFailureStage.sync,
        );
      }

      // Step 2: Fractional CFO estimation and Hilbert analytic correction.
      final ({Float64List corrected, CfoResult result}) cfoOut;
      try {
        cfoOut = _cfo.estimateAndCorrectCfo(
          samples,
          chirpIndex: chirpHit.sampleIndex,
          cpBackoff: cpBackoff,
          sampleRate: sampleRate,
        );
      } catch (e) {
        throw OfdmStageDecodeException(
          'CFO estimation/correction failed: $e',
          stage: OfdmDecodeFailureStage.cfo,
          cause: e,
          chirpConfidence: chirpHit.confidence,
        );
      }

      try {
        return _decodePostCfo(
          corrected: cfoOut.corrected,
          cfoResult: cfoOut.result,
          chirpHit: chirpHit,
          expectedPayloadLength: expectedPayloadLength,
          cpBackoff: cpBackoff,
          sampleRate: sampleRate,
          averageLtf: averageLtf,
          referenceAmplitude: referenceAmplitude,
          minInbandRatio: minInbandRatio,
          trackPilotPhase: trackPilotPhase,
          enablePilotChannelFallback: enablePilotChannelFallback,
          usedWideCfoFallback: false,
          enableListViterbiFallback: enableListViterbiFallback,
          modulation: modulation,
        );
      } on OfdmStageDecodeException {
        if (!enableWideCfoFallback) rethrow;

        // Secondary CRC-gated wide-CFO ambiguity resolver for offsets exceeding
        // ±11.71875 Hz (e.g., ±12..±58 Hz crystal skew). Only re-decodes when m != 0.
        final wideResolver = ExperimentalWideCfoEstimator(cfo: _cfo);
        final binEst = wideResolver.resolveIntegerBinOffsetFromFracCorrected(
          cfoOut.corrected,
          chirpIndex: chirpHit.sampleIndex,
          cpBackoff: cpBackoff,
          referenceAmplitude: referenceAmplitude,
        );
        if (binEst.selectedBinOffset == 0) {
          rethrow;
        }

        final subcarrierSpacing = sampleRate / OfdmConfig.fftSize;
        final totalCfoHz =
            cfoOut.result.estimatedCfoHz +
            binEst.selectedBinOffset * subcarrierSpacing;
        final widerCorrected = _cfo.correctCfo(
          samples,
          totalCfoHz,
          sampleRate: sampleRate,
        );
        final afterWide = _cfo.extractLtfSymbols(
          widerCorrected,
          chirpIndex: chirpHit.sampleIndex,
          cpBackoff: cpBackoff,
        );
        final wideResidual = _cfo.estimateCfo(
          afterWide.ltf1,
          afterWide.ltf2,
          sampleRate: sampleRate,
        );
        final wideCfoResult = CfoResult(
          estimatedCfoHz: totalCfoHz,
          residualCfoHz: wideResidual.cfoHz,
          phaseDiffBeforeRad: cfoOut.result.phaseDiffBeforeRad,
          phaseDiffAfterRad: wideResidual.phaseDiffRad,
          ltfRelErrorBefore: cfoOut.result.ltfRelErrorBefore,
          ltfRelErrorAfter: _cfo.measureLtfRelativeError(
            afterWide.ltf1,
            afterWide.ltf2,
          ),
        );

        try {
          return _decodePostCfo(
            corrected: widerCorrected,
            cfoResult: wideCfoResult,
            chirpHit: chirpHit,
            expectedPayloadLength: expectedPayloadLength,
            cpBackoff: cpBackoff,
            sampleRate: sampleRate,
            averageLtf: averageLtf,
            referenceAmplitude: referenceAmplitude,
            minInbandRatio: minInbandRatio,
            trackPilotPhase: trackPilotPhase,
            enablePilotChannelFallback: enablePilotChannelFallback,
            usedWideCfoFallback: true,
            enableListViterbiFallback: enableListViterbiFallback,
            modulation: modulation,
          );
        } catch (_) {
          // Propagate primary stage error unless wide-CFO retry passes CRC cleanly.
        }
        rethrow;
      }
    } on OfdmStageDecodeException {
      if (!enableRobustNoiseFallback || modulation != OfdmModulation.qpsk) {
        rethrow;
      }
      try {
        final robustReceiver = ExperimentalRobustOfdmReceiver(
          sync: _sync,
          cfo: _cfo,
          ltf: _ltf,
          rx: _rx,
          enablePilotChannelFallback: enablePilotChannelFallback,
          enableDecisionDirectedFallback: enablePilotChannelFallback,
          enableWideCfoFallback: enableWideCfoFallback,
          enableListViterbiFallback: enableListViterbiFallback,
        );
        return robustReceiver.decodeFrame(
          samples,
          expectedPayloadLength: expectedPayloadLength,
          cpBackoff: cpBackoff,
          sampleRate: sampleRate,
          detectionThreshold: detectionThreshold,
          referenceAmplitude: referenceAmplitude,
          minInbandRatio: minInbandRatio,
        );
      } catch (_) {
        // Propagate primary stage failure if robust noise/multipath recovery also fails CRC.
      }
      rethrow;
    }
  }

  IntegratedFrameDecodeResult _decodePostCfo({
    required Float64List corrected,
    required CfoResult cfoResult,
    required ChirpDetection chirpHit,
    required int? expectedPayloadLength,
    required int cpBackoff,
    required int sampleRate,
    required bool averageLtf,
    required double referenceAmplitude,
    required double minInbandRatio,
    required bool trackPilotPhase,
    required bool enablePilotChannelFallback,
    required bool usedWideCfoFallback,
    required bool enableListViterbiFallback,
    required OfdmModulation modulation,
  }) {
    final cfoOut = (corrected: corrected, result: cfoResult);

    // Step 3: Dense 96-bin LTF channel estimation sharing timing & CP backoff.
    final LtfChannelEstimate chEst;
    try {
      chEst = _ltf.estimateChannel(
        corrected,
        chirpIndex: chirpHit.sampleIndex,
        cpBackoff: cpBackoff,
        average: averageLtf,
        referenceAmplitude: referenceAmplitude,
        minInbandRatio: minInbandRatio,
      );
    } catch (e) {
      throw OfdmStageDecodeException(
        'LTF channel estimation failed: $e',
        stage: OfdmDecodeFailureStage.ltfChannel,
        cause: e,
        chirpConfidence: chirpHit.confidence,
        cfoHz: cfoOut.result.estimatedCfoHz,
        residualCfoHz: cfoOut.result.residualCfoHz,
      );
    }

    // Step 4: Locate and extract active payload OFDM symbols.
    final payloadStart = chirpHit.sampleIndex + OfdmPreamble.preambleSamples;
    final int maxSymbolCount;
    try {
      maxSymbolCount = _resolveCodedSymbolCount(
        corrected.length,
        payloadStart,
        cpBackoff: cpBackoff,
        expectedPayloadLength: expectedPayloadLength,
        modulation: modulation,
      );
    } catch (e) {
      throw OfdmStageDecodeException(
        e is OfdmIntegratedException ? e.message : e.toString(),
        stage: OfdmDecodeFailureStage.payloadSymbol,
        cause: e,
        chirpConfidence: chirpHit.confidence,
        cfoHz: cfoOut.result.estimatedCfoHz,
        residualCfoHz: cfoOut.result.residualCfoHz,
        estimatedSnrDb: chEst.estimatedSnrDb,
        ltfInbandRatio: chEst.inbandEnergyRatio,
      );
    }

    // Minimum valid coded frame carries >= 16 wire bytes -> 268 coded bits.
    final minRequiredSyms = modulation == OfdmModulation.qam16 ? 1 : 2;
    if (maxSymbolCount < minRequiredSyms) {
      throw OfdmStageDecodeException(
        'Incomplete coded OFDM payload: at least $minRequiredSyms OFDM payload symbols are '
        'required for a ${modulation.label} framed packet.',
        stage: OfdmDecodeFailureStage.payloadSymbol,
        chirpConfidence: chirpHit.confidence,
        cfoHz: cfoOut.result.estimatedCfoHz,
        residualCfoHz: cfoOut.result.residualCfoHz,
        estimatedSnrDb: chEst.estimatedSnrDb,
        ltfInbandRatio: chEst.inbandEnergyRatio,
      );
    }

    // Step 5: Demodulate payload symbols with CP phase comp + pilot tracking.
    final numActive = OfdmConfig.numActiveCarriers;
    final numData = OfdmConfig.numDataCarriers;
    final numPilots = OfdmConfig.numPilotCarriers;

    final phaseComp = List<Complex>.generate(numActive, (m) {
      final bin = OfdmConfig.activeBins[m];
      final angle = 2.0 * math.pi * bin * cpBackoff / OfdmConfig.fftSize;
      return Complex(math.cos(angle), math.sin(angle));
    });

    final hData = List<Complex>.generate(
      numData,
      (k) => chEst.hComplex[_dataPosInActive[k]],
    );
    final predPilots = List<Complex>.generate(
      numPilots,
      (p) => chEst.hComplex[_pilotPosInActive[p]] * OfdmConfig.defaultPilots[p],
    );
    double pilotDenom = _regEps;
    for (final p in predPilots) {
      pilotDenom += p.absSquared;
    }

    final yNormDataPerSymbol = <List<Complex>>[];
    final hPilotPerSymbol = <List<Complex>>[];
    final symPilotGainRatios = <double>[];
    final symResidualCpes = <double>[];
    final symInbands = <double>[];
    final symActiveEnergies = <double>[];
    int symbolCount = 0;
    double refSymActiveEnergy = 0.0;
    double sumActiveEnergy = 0.0;

    for (int m = 0; m < maxSymbolCount; m++) {
      final winStart =
          payloadStart + m * OfdmConfig.symbolSamples + OfdmConfig.cpLen - cpBackoff;
      final window = Float64List.sublistView(
        corrected,
        winStart,
        winStart + OfdmConfig.fftSize,
      );
      final spec = _rx.fftDemodulate(window);
      final symInband = _rx.computeInbandEnergyRatio(spec);

      double symActiveEnergy = 0.0;
      final yAct = List<Complex>.generate(numActive, (i) {
        final c = spec[OfdmConfig.activeBins[i]];
        symActiveEnergy += c.absSquared;
        return c * phaseComp[i];
      });

      if (expectedPayloadLength == null && m >= 1) {
        // Stop cleanly at post-transmission silence or background noise tail.
        if (symInband < minInbandRatio ||
            symActiveEnergy < 0.05 * refSymActiveEnergy) {
          break;
        }
      }

      if (symInband < minInbandRatio) {
        throw OfdmStageDecodeException(
          'Payload symbol $m failed in-band energy ratio check '
          '($symInband < $minInbandRatio).',
          stage: OfdmDecodeFailureStage.payloadSymbol,
          chirpConfidence: chirpHit.confidence,
          cfoHz: cfoOut.result.estimatedCfoHz,
          residualCfoHz: cfoOut.result.residualCfoHz,
          estimatedSnrDb: chEst.estimatedSnrDb,
          ltfInbandRatio: chEst.inbandEnergyRatio,
          payloadInbandRatio: symInband,
          symbolCount: m,
        );
      }
      if (symActiveEnergy <= _minSymbolActiveEnergy) {
        throw OfdmStageDecodeException(
          'Payload symbol $m has insufficient active-subcarrier energy.',
          stage: OfdmDecodeFailureStage.payloadSymbol,
          chirpConfidence: chirpHit.confidence,
          cfoHz: cfoOut.result.estimatedCfoHz,
          residualCfoHz: cfoOut.result.residualCfoHz,
          estimatedSnrDb: chEst.estimatedSnrDb,
          ltfInbandRatio: chEst.inbandEnergyRatio,
          payloadInbandRatio: symInband,
          symbolCount: m,
        );
      }
      if (m == 0) {
        refSymActiveEnergy = symActiveEnergy;
      }
      symbolCount++;
      sumActiveEnergy += symActiveEnergy;
      symInbands.add(symInband);
      symActiveEnergies.add(symActiveEnergy);

      Complex alpha = Complex.one;
      if (trackPilotPhase) {
        double dotRe = 0.0;
        double dotIm = 0.0;
        for (int p = 0; p < numPilots; p++) {
          final prod = predPilots[p].conj * yAct[_pilotPosInActive[p]];
          dotRe += prod.real;
          dotIm += prod.imag;
        }
        alpha = Complex(dotRe / pilotDenom, dotIm / pilotDenom);
        if (alpha.abs <= 1e-12) {
          throw OfdmStageDecodeException(
            'Payload symbol $m has near-zero pilot gain ratio (${alpha.abs}).',
            stage: OfdmDecodeFailureStage.payloadSymbol,
            chirpConfidence: chirpHit.confidence,
            cfoHz: cfoOut.result.estimatedCfoHz,
            residualCfoHz: cfoOut.result.residualCfoHz,
            estimatedSnrDb: chEst.estimatedSnrDb,
            ltfInbandRatio: chEst.inbandEnergyRatio,
            payloadInbandRatio: symInband,
            symbolCount: m,
          );
        }
      }
      symPilotGainRatios.add(alpha.abs);
      symResidualCpes.add(math.atan2(alpha.imag, alpha.real).abs());

      yNormDataPerSymbol.add(
        List<Complex>.generate(
          numData,
          (k) => yAct[_dataPosInActive[k]] / alpha,
          growable: false,
        ),
      );
      hPilotPerSymbol.add(
        List<Complex>.generate(
          numPilots,
          (p) => (yAct[_pilotPosInActive[p]] / alpha) / OfdmConfig.defaultPilots[p],
          growable: false,
        ),
      );
    }

    if (symbolCount < minRequiredSyms) {
      throw OfdmStageDecodeException(
        'Incomplete coded OFDM payload: at least $minRequiredSyms active OFDM payload symbols '
        'are required for a ${modulation.label} framed packet.',
        stage: OfdmDecodeFailureStage.payloadSymbol,
        chirpConfidence: chirpHit.confidence,
        cfoHz: cfoOut.result.estimatedCfoHz,
        residualCfoHz: cfoOut.result.residualCfoHz,
        estimatedSnrDb: chEst.estimatedSnrDb,
        ltfInbandRatio: chEst.inbandEnergyRatio,
        symbolCount: symbolCount,
      );
    }

    // Check for an incomplete truncated OFDM symbol at buffer end when no silence
    // boundary terminated the burst cleanly.
    if (expectedPayloadLength == null && symbolCount == maxSymbolCount) {
      try {
        _checkUnconsumedTail(
          corrected,
          payloadStart,
          symbolCount,
          meanSymbolActiveEnergy: sumActiveEnergy / symbolCount,
          minInbandRatio: minInbandRatio,
        );
      } catch (e) {
        throw OfdmStageDecodeException(
          e is OfdmIntegratedException ? e.message : e.toString(),
          stage: OfdmDecodeFailureStage.payloadSymbol,
          cause: e,
          chirpConfidence: chirpHit.confidence,
          cfoHz: cfoOut.result.estimatedCfoHz,
          residualCfoHz: cfoOut.result.residualCfoHz,
          estimatedSnrDb: chEst.estimatedSnrDb,
          ltfInbandRatio: chEst.inbandEnergyRatio,
          symbolCount: symbolCount,
        );
      }
    }

    // Step 6: Primary LTF decoding path, followed by CRC-gated blended pilot fallback
    // (and one reverberant-tail trimmed blind retry when applicable).
    try {
      return _decodeForSymbolCount(
        targetSymbolCount: symbolCount,
        yNormDataPerSymbol: yNormDataPerSymbol,
        hPilotPerSymbol: hPilotPerSymbol,
        hData: hData,
        symPilotGainRatios: symPilotGainRatios,
        symResidualCpes: symResidualCpes,
        symInbands: symInbands,
        expectedPayloadLength: expectedPayloadLength,
        sampleRate: sampleRate,
        cpBackoff: cpBackoff,
        chirpHit: chirpHit,
        cfoResult: cfoOut.result,
        channelEstimate: chEst,
        enablePilotChannelFallback: enablePilotChannelFallback,
        usedWideCfoFallback: usedWideCfoFallback,
        enableListViterbiFallback: enableListViterbiFallback,
        modulation: modulation,
      );
    } catch (primaryError) {
      final canRetryWithoutReverbTail =
          expectedPayloadLength == null &&
          symbolCount >= minRequiredSyms + 1 &&
          symActiveEnergies[symbolCount - 1] <
              _maxReverbTailEnergyRatio * refSymActiveEnergy;
      if (canRetryWithoutReverbTail) {
        try {
          return _decodeForSymbolCount(
            targetSymbolCount: symbolCount - 1,
            yNormDataPerSymbol: yNormDataPerSymbol,
            hPilotPerSymbol: hPilotPerSymbol,
            hData: hData,
            symPilotGainRatios: symPilotGainRatios,
            symResidualCpes: symResidualCpes,
            symInbands: symInbands,
            expectedPayloadLength: null,
            sampleRate: sampleRate,
            cpBackoff: cpBackoff,
            chirpHit: chirpHit,
            cfoResult: cfoOut.result,
            channelEstimate: chEst,
            enablePilotChannelFallback: enablePilotChannelFallback,
            usedWideCfoFallback: usedWideCfoFallback,
            enableListViterbiFallback: enableListViterbiFallback,
            modulation: modulation,
          );
        } catch (_) {
          // Ignore secondary failure and propagate primary exception below.
        }
      }
      if (primaryError is OfdmStageDecodeException) {
        rethrow;
      }
      throw OfdmStageDecodeException(
        primaryError is OfdmIntegratedException
            ? primaryError.message
            : primaryError.toString(),
        stage: OfdmDecodeFailureStage.fecOrCrc,
        cause: primaryError,
        chirpConfidence: chirpHit.confidence,
        cfoHz: cfoOut.result.estimatedCfoHz,
        residualCfoHz: cfoOut.result.residualCfoHz,
        estimatedSnrDb: chEst.estimatedSnrDb,
        ltfInbandRatio: chEst.inbandEnergyRatio,
        symbolCount: symbolCount,
        isCrcFailure: true,
      );
    }
  }

  IntegratedFrameDecodeResult _decodeForSymbolCount({
    required int targetSymbolCount,
    required List<List<Complex>> yNormDataPerSymbol,
    required List<List<Complex>> hPilotPerSymbol,
    required List<Complex> hData,
    required List<double> symPilotGainRatios,
    required List<double> symResidualCpes,
    required List<double> symInbands,
    required int? expectedPayloadLength,
    required int sampleRate,
    required int cpBackoff,
    required ChirpDetection chirpHit,
    required CfoResult cfoResult,
    required LtfChannelEstimate channelEstimate,
    required bool enablePilotChannelFallback,
    required bool usedWideCfoFallback,
    required bool enableListViterbiFallback,
    required OfdmModulation modulation,
  }) {
    final ySlice = targetSymbolCount == yNormDataPerSymbol.length
        ? yNormDataPerSymbol
        : yNormDataPerSymbol.sublist(0, targetSymbolCount);
    final interleaver = FrequencyInterleaver(
      numCarriers: OfdmConfig.numDataCarriers,
      numSymbols: targetSymbolCount,
      bitsPerSubcarrier: modulation.bitsPerSymbol,
    );
    final candidateWireLengths = _candidateWireLengths(
      targetSymbolCount,
      expectedPayloadLength: expectedPayloadLength,
      modulation: modulation,
    );

    double sumGain = 0.0;
    double sumCpe = 0.0;
    double sumInband = 0.0;
    for (int i = 0; i < targetSymbolCount; i++) {
      sumGain += symPilotGainRatios[i];
      sumCpe += symResidualCpes[i];
      sumInband += symInbands[i];
    }
    final meanPilotGain = sumGain / targetSymbolCount;
    final meanCpe = sumCpe / targetSymbolCount;
    final meanPayInband = sumInband / targetSymbolCount;

    final hPrimaryGrid = List<List<Complex>>.filled(targetSymbolCount, hData);
    try {
      return _decodeWithChannelGrid(
        yNormDataPerSymbol: ySlice,
        hDataPerSymbol: hPrimaryGrid,
        interleaver: interleaver,
        candidateWireLengths: candidateWireLengths,
        sampleRate: sampleRate,
        cpBackoff: cpBackoff,
        chirpHit: chirpHit,
        cfoResult: cfoResult,
        channelEstimate: channelEstimate,
        meanPilotGainRatio: meanPilotGain,
        meanResidualCpeRad: meanCpe,
        payloadInbandEnergyRatio: meanPayInband,
        usedPilotChannelFallback: false,
        usedWideCfoFallback: usedWideCfoFallback,
        enableListViterbiFallback: enableListViterbiFallback,
        modulation: modulation,
      );
    } catch (primaryError) {
      if (!enablePilotChannelFallback) {
        if (primaryError is OfdmIntegratedException) rethrow;
        throw OfdmIntegratedException(
          'Failed to recover a CRC-valid OFDM packet from $targetSymbolCount symbol(s)',
          primaryError,
        );
      }

      // Secondary CRC-gated attempt: H_combined = 0.75 * H_ltf + 0.25 * H_pilot_linear
      // computed independently for each OFDM payload symbol.
      final hFallbackGrid = List<List<Complex>>.generate(
        targetSymbolCount,
        (m) => blendLtfAndPilotChannel(hData, hPilotPerSymbol[m]),
        growable: false,
      );
      try {
        return _decodeWithChannelGrid(
          yNormDataPerSymbol: ySlice,
          hDataPerSymbol: hFallbackGrid,
          interleaver: interleaver,
          candidateWireLengths: candidateWireLengths,
          sampleRate: sampleRate,
          cpBackoff: cpBackoff,
          chirpHit: chirpHit,
          cfoResult: cfoResult,
          channelEstimate: channelEstimate,
          meanPilotGainRatio: meanPilotGain,
          meanResidualCpeRad: meanCpe,
          payloadInbandEnergyRatio: meanPayInband,
          usedPilotChannelFallback: true,
          usedWideCfoFallback: usedWideCfoFallback,
          enableListViterbiFallback: enableListViterbiFallback,
          modulation: modulation,
        );
      } catch (fallbackError) {
        throw OfdmStageDecodeException(
          'Failed to recover a CRC-valid OFDM packet from $targetSymbolCount symbol(s) '
          '(primary and pilot-blended fallback failed)',
          stage: OfdmDecodeFailureStage.fecOrCrc,
          cause: fallbackError,
          chirpConfidence: chirpHit.confidence,
          cfoHz: cfoResult.estimatedCfoHz,
          residualCfoHz: cfoResult.residualCfoHz,
          estimatedSnrDb: channelEstimate.estimatedSnrDb,
          ltfInbandRatio: channelEstimate.inbandEnergyRatio,
          payloadInbandRatio: meanPayInband,
          symbolCount: targetSymbolCount,
          isCrcFailure: true,
        );
      }
    }
  }

  /// Blends the dense LTF channel [hLtfData] (`80` bins) with piecewise-linear
  /// interpolated per-symbol pilot estimates [hPilotSym] (`16` bins):
  /// `H_combined = (1 - pilotWeight) * H_ltf + pilotWeight * H_pilot_linear`
  /// (defaults to `0.75 * H_ltf + 0.25 * H_pilot_linear`).
  List<Complex> blendLtfAndPilotChannel(
    List<Complex> hLtfData,
    List<Complex> hPilotSym, {
    double pilotWeight = defaultPilotFallbackWeight,
  }) {
    if (hLtfData.length != OfdmConfig.numDataCarriers) {
      throw OfdmIntegratedException(
        'Expected ${OfdmConfig.numDataCarriers} LTF data carriers, got ${hLtfData.length}.',
      );
    }
    if (hPilotSym.length != OfdmConfig.numPilotCarriers) {
      throw OfdmIntegratedException(
        'Expected ${OfdmConfig.numPilotCarriers} pilot estimates, got ${hPilotSym.length}.',
      );
    }
    if (!pilotWeight.isFinite || pilotWeight < 0.0 || pilotWeight > 1.0) {
      throw OfdmIntegratedException(
        'pilotWeight must be in [0.0, 1.0], got $pilotWeight.',
      );
    }

    final hPilotLinear = _rx.linearInterpComplex(
      OfdmConfig.dataBins,
      OfdmConfig.pilotBins,
      hPilotSym,
    );
    final ltfWeight = 1.0 - pilotWeight;
    return List<Complex>.generate(
      OfdmConfig.numDataCarriers,
      (k) => Complex(
        ltfWeight * hLtfData[k].real + pilotWeight * hPilotLinear[k].real,
        ltfWeight * hLtfData[k].imag + pilotWeight * hPilotLinear[k].imag,
      ),
      growable: false,
    );
  }

  IntegratedFrameDecodeResult _decodeWithChannelGrid({
    required List<List<Complex>> yNormDataPerSymbol,
    required List<List<Complex>> hDataPerSymbol,
    required FrequencyInterleaver interleaver,
    required List<int> candidateWireLengths,
    required int sampleRate,
    required int cpBackoff,
    required ChirpDetection chirpHit,
    required CfoResult cfoResult,
    required LtfChannelEstimate channelEstimate,
    required double meanPilotGainRatio,
    required double meanResidualCpeRad,
    required double payloadInbandEnergyRatio,
    required bool usedPilotChannelFallback,
    required bool usedWideCfoFallback,
    required bool enableListViterbiFallback,
    required OfdmModulation modulation,
  }) {
    final symbolCount = yNormDataPerSymbol.length;
    final extracted = OfdmConstellationModem.computeSoftLlrs(
      yNormPerSym: yNormDataPerSymbol,
      hPerSym: hDataPerSymbol,
      modulation: modulation,
    );
    final softGrid = extracted.softLlrs;
    final evmRms = extracted.evmRms;
    final minMargin = extracted.minMargin;
    final softDeint = interleaver.deinterleaveSoft(softGrid);

    Object? lastError;
    for (final wireLen in candidateWireLengths) {
      try {
        Uint8List wireRx;
        DecodedPacket packet;
        var usedListFallback = false;

        if (enableListViterbiFallback && usedPilotChannelFallback) {
          final slva = ConvolutionalFecCodec.instance
              .decodeSoftBytesWithCrcFallback(
                softDeint,
                wireLen,
                maxListSize: 16,
              );
          if (slva == null) {
            throw const FormatException('List Viterbi failed CRC validation.');
          }
          wireRx = slva.wireBytes;
          packet = slva.packet;
          usedListFallback = slva.listRank > 1;
        } else {
          wireRx = ConvolutionalFecCodec.instance.decodeSoftToBytes(
            softDeint,
            wireLen,
          );
          packet = decodePacket(wireRx);
        }

        final cleanCoded = ConvolutionalFecCodec.instance.encodeBytes(wireRx);
        int hardDiffs = 0;
        for (int i = 0; i < cleanCoded.length; i++) {
          final pos = interleaver.permutation[i];
          final hardBit = softGrid[pos] >= 0.0 ? 0 : 1;
          if (hardBit != cleanCoded[i]) {
            hardDiffs++;
          }
        }

        final evmDb = evmRms > 0.0
            ? 20.0 * math.log(evmRms) / math.ln10
            : double.negativeInfinity;

        return IntegratedFrameDecodeResult(
          packet: packet,
          wireBytes: wireRx,
          symbolCount: symbolCount,
          sampleRate: sampleRate,
          cpBackoff: cpBackoff,
          detectedChirpIndex: chirpHit.sampleIndex,
          detectionConfidence: chirpHit.confidence,
          detectedTimeSeconds: chirpHit.timeSeconds,
          cfoResult: cfoResult,
          channelEstimate: channelEstimate,
          meanPilotGainRatio: meanPilotGainRatio,
          meanResidualCpeRad: meanResidualCpeRad,
          payloadInbandEnergyRatio: payloadInbandEnergyRatio,
          constellationEvmRms: evmRms,
          constellationEvmDb: evmDb,
          minConstellationMargin: minMargin,
          rawHardBitErrorsEstimated: hardDiffs,
          modulation: modulation,
          usedPilotChannelFallback: usedPilotChannelFallback,
          usedWideCfoFallback: usedWideCfoFallback,
          usedListViterbiFallback: usedListFallback,
        );
      } catch (e) {
        lastError = e;
      }
    }

    throw OfdmStageDecodeException(
      'Failed to recover a CRC-valid OFDM packet from $symbolCount symbol(s)',
      stage: OfdmDecodeFailureStage.fecOrCrc,
      cause: lastError,
      chirpConfidence: chirpHit.confidence,
      cfoHz: cfoResult.estimatedCfoHz,
      residualCfoHz: cfoResult.residualCfoHz,
      estimatedSnrDb: channelEstimate.estimatedSnrDb,
      ltfInbandRatio: channelEstimate.inbandEnergyRatio,
      payloadInbandRatio: payloadInbandEnergyRatio,
      symbolCount: symbolCount,
      isCrcFailure: true,
    );
  }

  int _resolveCodedSymbolCount(
    int totalSamples,
    int payloadStart, {
    required int cpBackoff,
    required int? expectedPayloadLength,
    required OfdmModulation modulation,
  }) {
    final available = totalSamples - payloadStart;
    final minOneSym = OfdmConfig.symbolSamples - cpBackoff;
    if (available < minOneSym) {
      throw OfdmIntegratedException(
        'Incomplete OFDM payload: only ${math.max(0, available)} samples '
        'available after preamble (need at least $minOneSym).',
      );
    }

    if (expectedPayloadLength != null) {
      final exactWireLen = overheadSize + expectedPayloadLength;
      final reqSyms = FrequencyInterleaver.symbolsRequiredForBits(
        ConvolutionalFecCodec.encodedBitCount(exactWireLen * 8),
        numCarriers: OfdmConfig.numDataCarriers,
        bitsPerSymbol: modulation.bitsPerSymbol,
      );
      final reqEnd =
          payloadStart +
          (reqSyms - 1) * OfdmConfig.symbolSamples +
          OfdmConfig.cpLen -
          cpBackoff +
          OfdmConfig.fftSize;
      if (reqEnd > totalSamples) {
        throw OfdmIntegratedException(
          'Incomplete OFDM payload for expectedPayloadLength=$expectedPayloadLength '
          '($reqSyms symbols): need sample $reqEnd, got $totalSamples.',
        );
      }
      return reqSyms;
    }

    final inferredSyms = (available + cpBackoff) ~/ OfdmConfig.symbolSamples;
    if (inferredSyms < 1) {
      throw const OfdmIntegratedException(
        'Incomplete OFDM payload: no full payload symbol present.',
      );
    }
    return inferredSyms;
  }

  List<int> _candidateWireLengths(
    int symbolCount, {
    required int? expectedPayloadLength,
    required OfdmModulation modulation,
  }) {
    if (expectedPayloadLength != null) {
      return <int>[overheadSize + expectedPayloadLength];
    }
    final perSym = modulation.dataBitsPerOfdmSymbol;
    final prevCap = (symbolCount - 1) * perSym;
    final curCap = symbolCount * perSym;
    final minWire = math.max(minPacketSize, ((prevCap ~/ 2) - 6) ~/ 8 + 1);
    final maxWire = ((curCap ~/ 2) - 6) ~/ 8;
    final out = <int>[];
    for (int w = minWire; w <= maxWire; w++) {
      if (FrequencyInterleaver.symbolsRequiredForBits(
            ConvolutionalFecCodec.encodedBitCount(w * 8),
            numCarriers: OfdmConfig.numDataCarriers,
            bitsPerSymbol: modulation.bitsPerSymbol,
          ) ==
          symbolCount) {
        out.add(w);
      }
    }
    return out;
  }

  void _checkUnconsumedTail(
    Float64List corrected,
    int payloadStart,
    int symbolCount, {
    required double meanSymbolActiveEnergy,
    required double minInbandRatio,
  }) {
    final tailStart =
        payloadStart + symbolCount * OfdmConfig.symbolSamples + OfdmConfig.cpLen;
    if (tailStart >= corrected.length) return;

    final tailLen = corrected.length - tailStart;
    if (tailLen < 64) return;

    final paddedTail = Float64List(OfdmConfig.fftSize);
    final copyLen = math.min(tailLen, OfdmConfig.fftSize);
    for (int i = 0; i < copyLen; i++) {
      paddedTail[i] = corrected[tailStart + i];
    }

    final spec = Radix2Fft.forSize(OfdmConfig.fftSize).fftReal(paddedTail);
    final tailRatio = _rx.computeInbandEnergyRatio(spec);
    double tailActive = 0.0;
    for (final b in OfdmConfig.activeBins) {
      tailActive += spec[b].absSquared;
    }

    final expectedFrac = math.min(1.0, tailLen / OfdmConfig.fftSize);
    if (tailRatio >= minInbandRatio &&
        tailActive >= 0.25 * expectedFrac * meanSymbolActiveEnergy) {
      throw OfdmIntegratedException(
        'Incomplete trailing OFDM symbol detected ($tailLen active samples '
        'past final symbol CP guard).',
      );
    }
  }
}
