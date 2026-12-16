import 'dart:math' as math;
import 'dart:typed_data';

import 'channel_quality_metrics.dart';
import 'channel_simulator.dart';
import 'convolutional_fec.dart';
import 'fft.dart';
import 'frequency_interleaver.dart';
import 'ofdm_cfo.dart';
import 'ofdm_config.dart';
import 'ofdm_integrated_modem.dart';
import 'ofdm_ltf_estimator.dart';
import 'ofdm_preamble.dart';
import 'ofdm_receiver.dart';
import 'ofdm_sync.dart';
import 'packet_framing.dart';

/// Strategy used by [ExperimentalWideCfoEstimator] to resolve integer FFT-bin
/// (`k * fs / N = k * 23.4375 Hz`) ambiguities outside the baseline ±11.71875 Hz limit.
enum WideCfoResolutionStrategy {
  /// Resolves `m * df` using only the LTF active-vs-guard spectrum boundaries.
  preambleBandEdgeOnly,

  /// Resolves `m * df` jointly using LTF active-band energy and coherent
  /// 16-pilot BPSK projection across available payload OFDM symbols.
  jointLtfAndPilotCoherence,
}

/// Experimental wide-range CFO result preserving fractional + integer bin details.
class ExperimentalCfoEstimate {
  const ExperimentalCfoEstimate({
    required this.fractionalCfoHz,
    required this.selectedBinOffset,
    required this.totalCfoHz,
    required this.residualCfoHz,
    required this.bestScore,
    required this.runnerUpScore,
    required this.ltfRelErrorBefore,
    required this.ltfRelErrorAfter,
  });

  final double fractionalCfoHz;
  final int selectedBinOffset;
  final double totalCfoHz;
  final double residualCfoHz;
  final double bestScore;
  final double runnerUpScore;
  final double ltfRelErrorBefore;
  final double ltfRelErrorAfter;
}

/// Isolated experimental wide-range CFO estimator & receiver prototype.
///
/// Preserves the exact packet wire format, chirp/LTF preamble, subcarrier
/// mapping, and production [OfdmCfoEstimator] / [OfdmIntegratedModem] unchanged.
class ExperimentalWideCfoEstimator {
  const ExperimentalWideCfoEstimator({
    this.cfo = const OfdmCfoEstimator(),
    this.strategy = WideCfoResolutionStrategy.jointLtfAndPilotCoherence,
    this.maxBinSearchRadius = 2, // Covers up to ±58.59 Hz (5x ±11.72 Hz baseline)
  });

  final OfdmCfoEstimator cfo;
  final WideCfoResolutionStrategy strategy;
  final int maxBinSearchRadius;

  static const double _eps = 1e-18;

  /// Resolves fractional CFO (via LTF pair phase) + integer subcarrier bin shift
  /// `m * (fs / N)` over `[-maxBinSearchRadius .. +maxBinSearchRadius]`, then
  /// applies one clean analytic correction at `totalCfoHz = fFrac + m * df`.
  ({Float64List corrected, ExperimentalCfoEstimate estimate})
  estimateAndCorrectWideCfo(
    List<double> samples, {
    required int chirpIndex,
    int cpBackoff = OfdmCfoEstimator.defaultCpBackoff,
    int sampleRate = OfdmConfig.sampleRate,
    double referenceAmplitude = OfdmConfig.defaultAmplitude,
  }) {
    final before = cfo.extractLtfSymbols(
      samples,
      chirpIndex: chirpIndex,
      cpBackoff: cpBackoff,
    );
    final frac = cfo.estimateCfo(
      before.ltf1,
      before.ltf2,
      sampleRate: sampleRate,
    );
    final relErrBefore = cfo.measureLtfRelativeError(before.ltf1, before.ltf2);

    // Apply fractional correction once to align bins cleanly onto FFT grid.
    final fracCorrected = cfo.correctCfo(
      samples,
      frac.cfoHz,
      sampleRate: sampleRate,
    );

    final resolved = resolveIntegerBinOffsetFromFracCorrected(
      fracCorrected,
      chirpIndex: chirpIndex,
      cpBackoff: cpBackoff,
      referenceAmplitude: referenceAmplitude,
    );
    final bestM = resolved.selectedBinOffset;

    final subcarrierSpacing = sampleRate / OfdmConfig.fftSize;
    final totalCfoHz = frac.cfoHz + bestM * subcarrierSpacing;

    // Correct directly from original input waveform at totalCfoHz to avoid
    // double Hilbert-transform boundary distortion.
    final finalCorrected = bestM == 0
        ? fracCorrected
        : cfo.correctCfo(samples, totalCfoHz, sampleRate: sampleRate);

    final afterFinal = cfo.extractLtfSymbols(
      finalCorrected,
      chirpIndex: chirpIndex,
      cpBackoff: cpBackoff,
    );
    final residual = cfo.estimateCfo(
      afterFinal.ltf1,
      afterFinal.ltf2,
      sampleRate: sampleRate,
    );
    final relErrAfter = cfo.measureLtfRelativeError(
      afterFinal.ltf1,
      afterFinal.ltf2,
    );

    return (
      corrected: finalCorrected,
      estimate: ExperimentalCfoEstimate(
        fractionalCfoHz: frac.cfoHz,
        selectedBinOffset: bestM,
        totalCfoHz: totalCfoHz,
        residualCfoHz: residual.cfoHz,
        bestScore: resolved.bestScore,
        runnerUpScore: resolved.runnerUpScore,
        ltfRelErrorBefore: relErrBefore,
        ltfRelErrorAfter: relErrAfter,
      ),
    );
  }

  /// Resolves the integer subcarrier offset `m in [-maxBinSearchRadius..+maxBinSearchRadius]`
  /// given an already fractionally CFO-corrected waveform [fracCorrected].
  ({int selectedBinOffset, double bestScore, double runnerUpScore})
  resolveIntegerBinOffsetFromFracCorrected(
    Float64List fracCorrected, {
    required int chirpIndex,
    int cpBackoff = OfdmCfoEstimator.defaultCpBackoff,
    double referenceAmplitude = OfdmConfig.defaultAmplitude,
  }) {
    final afterFracLtf = cfo.extractLtfSymbols(
      fracCorrected,
      chirpIndex: chirpIndex,
      cpBackoff: cpBackoff,
    );
    final fft = Radix2Fft.forSize(OfdmConfig.fftSize);
    final ltfSpec1 = fft.fftReal(afterFracLtf.ltf1);
    final ltfSpec2 = fft.fftReal(afterFracLtf.ltf2);
    final ltfRefActive = const OfdmLtfEstimator().getReferenceLtfActiveSpectrum(
      amplitude: referenceAmplitude,
    );

    final payloadStart = chirpIndex + OfdmPreamble.preambleSamples;
    final payloadSpectra = <List<Complex>>[];
    if (strategy == WideCfoResolutionStrategy.jointLtfAndPilotCoherence) {
      int symIdx = 0;
      while (true) {
        final winStart =
            payloadStart +
            symIdx * OfdmConfig.symbolSamples +
            OfdmConfig.cpLen -
            cpBackoff;
        if (winStart < 0 || winStart + OfdmConfig.fftSize > fracCorrected.length) {
          break;
        }
        final symSlice = Float64List.sublistView(
          fracCorrected,
          winStart,
          winStart + OfdmConfig.fftSize,
        );
        payloadSpectra.add(fft.fftReal(symSlice));
        symIdx++;
      }
    }

    int bestM = 0;
    double bestScore = double.negativeInfinity;
    double runnerUpScore = double.negativeInfinity;

    for (int m = -maxBinSearchRadius; m <= maxBinSearchRadius; m++) {
      final score = _scoreBinShift(
        m: m,
        ltfSpec1: ltfSpec1,
        ltfSpec2: ltfSpec2,
        ltfRefActive: ltfRefActive,
        payloadSpectra: payloadSpectra,
        cpBackoff: cpBackoff,
      );
      if (score > bestScore) {
        runnerUpScore = bestScore;
        bestScore = score;
        bestM = m;
      } else if (score > runnerUpScore) {
        runnerUpScore = score;
      }
    }

    return (
      selectedBinOffset: bestM,
      bestScore: bestScore,
      runnerUpScore: runnerUpScore,
    );
  }

  double _scoreBinShift({
    required int m,
    required List<Complex> ltfSpec1,
    required List<Complex> ltfSpec2,
    required List<Complex> ltfRefActive,
    required List<List<Complex>> payloadSpectra,
    required int cpBackoff,
  }) {
    // 1. Active in-band LTF energy ratio at candidate shift [activeBins + m].
    double totalHalfEnergy = _eps;
    for (int b = 1; b < OfdmConfig.fftSize ~/ 2; b++) {
      totalHalfEnergy += 0.5 * (ltfSpec1[b].absSquared + ltfSpec2[b].absSquared);
    }

    double shiftedActiveEnergy = 0.0;
    for (final bin in OfdmConfig.activeBins) {
      final sb = bin + m;
      if (sb >= 1 && sb < OfdmConfig.fftSize ~/ 2) {
        shiftedActiveEnergy +=
            0.5 * (ltfSpec1[sb].absSquared + ltfSpec2[sb].absSquared);
      }
    }
    final inbandRatio = (shiftedActiveEnergy / totalHalfEnergy).clamp(0.0, 1.0);

    // Band-edge penalty against guard leakage immediately outside [52+m..147+m].
    final leftGuard = OfdmConfig.activeStartBin - 1 + m;
    final rightGuard = OfdmConfig.activeEndBin + 1 + m;
    final guardEnergy =
        0.5 *
            ((leftGuard >= 1 ? ltfSpec1[leftGuard].absSquared : 0.0) +
                (leftGuard >= 1 ? ltfSpec2[leftGuard].absSquared : 0.0)) +
        0.5 *
            ((rightGuard < OfdmConfig.fftSize ~/ 2
                    ? ltfSpec1[rightGuard].absSquared
                    : 0.0) +
                (rightGuard < OfdmConfig.fftSize ~/ 2
                    ? ltfSpec2[rightGuard].absSquared
                    : 0.0));
    final meanBinEnergy = shiftedActiveEnergy / OfdmConfig.numActiveCarriers + _eps;
    final edgeLeakPenalty = (guardEnergy / (2.0 * meanBinEnergy)).clamp(0.0, 1.0);
    final preambleScore = inbandRatio - 0.15 * edgeLeakPenalty;

    if (strategy == WideCfoResolutionStrategy.preambleBandEdgeOnly ||
        payloadSpectra.isEmpty) {
      return preambleScore;
    }

    // 2. Coherent projection across all 16 known BPSK pilots in active symbols.
    // Note: phase shift across symbol boundary `symbolSamples` differs by
    // 2*pi*m*(3072/2048) = 3*pi*m = pi*m (pi flip per symbol for odd m!), which
    // cancels inside `|dot|^2`, making coherent magnitude projection invariant!
    final pilotPosInActive = <int>[
      for (final pb in OfdmConfig.pilotBins) OfdmConfig.activeBins.indexOf(pb),
    ];
    final hEstPilots = List<Complex>.generate(OfdmConfig.numPilotCarriers, (p) {
      final idxInAct = pilotPosInActive[p];
      final sb = OfdmConfig.pilotBins[p] + m;
      final avgY = Complex(
        0.5 * (ltfSpec1[sb].real + ltfSpec2[sb].real),
        0.5 * (ltfSpec1[sb].imag + ltfSpec2[sb].imag),
      );
      return (avgY / ltfRefActive[idxInAct]);
    });

    double hPow = _eps;
    for (final h in hEstPilots) {
      hPow += h.absSquared;
    }

    // Stop accumulating if tail symbol is silence (<5% energy of first symbol).
    double sym0PilotPow = _eps;
    double coherenceSum = 0.0;
    int validSyms = 0;

    for (int s = 0; s < payloadSpectra.length; s++) {
      final spec = payloadSpectra[s];
      double yPow = 0.0;
      double dotRe = 0.0;
      double dotIm = 0.0;

      for (int p = 0; p < OfdmConfig.numPilotCarriers; p++) {
        final sb = OfdmConfig.pilotBins[p] + m;
        final yP = spec[sb];
        yPow += yP.absSquared;

        final refP = hEstPilots[p] * OfdmConfig.defaultPilots[p];
        final prod = refP.conj * yP;
        dotRe += prod.real;
        dotIm += prod.imag;
      }

      if (s == 0) {
        sym0PilotPow = math.max(yPow, _eps);
      } else if (yPow < 0.05 * sym0PilotPow) {
        break;
      }

      final dotMagSq = dotRe * dotRe + dotIm * dotIm;
      final coh = dotMagSq / (hPow * (yPow + _eps));
      coherenceSum += coh.clamp(0.0, 1.0);
      validSyms++;
    }

    final meanPilotCoherence = validSyms > 0 ? coherenceSum / validSyms : 0.0;
    return 0.75 * meanPilotCoherence + 0.25 * preambleScore;
  }
}

/// Experimental decoder pairing [ExperimentalWideCfoEstimator] with the
/// unchanged OFDM LTF estimator, equalizer, interleaver, Viterbi FEC & CRC-32.
class ExperimentalWideCfoDecoder {
  const ExperimentalWideCfoDecoder({
    this.sync = const OfdmSynchronizer(),
    this.ltf = const OfdmLtfEstimator(),
    this.rx = const OfdmReceiver(),
    this.wideCfo = const ExperimentalWideCfoEstimator(),
  });

  final OfdmSynchronizer sync;
  final OfdmLtfEstimator ltf;
  final OfdmReceiver rx;
  final ExperimentalWideCfoEstimator wideCfo;

  static final List<int> _pilotPosInActive = List<int>.unmodifiable(
    OfdmConfig.pilotBins.map((b) => OfdmConfig.activeBins.indexOf(b)),
  );
  static final List<int> _dataPosInActive = List<int>.unmodifiable(
    OfdmConfig.dataBins.map((b) => OfdmConfig.activeBins.indexOf(b)),
  );
  static const double _regEps = 1e-18;

  ({
    IntegratedFrameDecodeResult decodeResult,
    ExperimentalCfoEstimate cfoEstimate,
  })
  decodeFrame(
    List<double> samples, {
    int? expectedPayloadLength,
    int cpBackoff = OfdmCfoEstimator.defaultCpBackoff,
    int sampleRate = OfdmConfig.sampleRate,
    double detectionThreshold = OfdmSynchronizer.defaultDetectionThreshold,
    double referenceAmplitude = OfdmConfig.defaultAmplitude,
    double minInbandRatio = OfdmLtfEstimator.minInbandEnergyRatio,
  }) {
    final chirpHit = sync.detectChirp(samples, threshold: detectionThreshold);
    if (chirpHit == null) {
      throw OfdmStageDecodeException(
        'No synchronization chirp detected (threshold=$detectionThreshold).',
        stage: OfdmDecodeFailureStage.sync,
      );
    }

    final ({Float64List corrected, ExperimentalCfoEstimate estimate}) cfoOut;
    try {
      cfoOut = wideCfo.estimateAndCorrectWideCfo(
        samples,
        chirpIndex: chirpHit.sampleIndex,
        cpBackoff: cpBackoff,
        sampleRate: sampleRate,
        referenceAmplitude: referenceAmplitude,
      );
    } catch (e) {
      throw OfdmStageDecodeException(
        'Wide CFO estimation failed: $e',
        stage: OfdmDecodeFailureStage.cfo,
        cause: e,
        chirpConfidence: chirpHit.confidence,
      );
    }

    final corrected = cfoOut.corrected;
    final est = cfoOut.estimate;

    final LtfChannelEstimate chEst;
    try {
      chEst = ltf.estimateChannel(
        corrected,
        chirpIndex: chirpHit.sampleIndex,
        cpBackoff: cpBackoff,
        average: true,
        referenceAmplitude: referenceAmplitude,
        minInbandRatio: minInbandRatio,
      );
    } catch (e) {
      throw OfdmStageDecodeException(
        'LTF channel estimation failed: $e',
        stage: OfdmDecodeFailureStage.ltfChannel,
        cause: e,
        chirpConfidence: chirpHit.confidence,
        cfoHz: est.totalCfoHz,
        residualCfoHz: est.residualCfoHz,
      );
    }

    final payloadStart = chirpHit.sampleIndex + OfdmPreamble.preambleSamples;
    final available = corrected.length - payloadStart;
    final maxSyms = expectedPayloadLength != null
        ? FrequencyInterleaver.symbolsRequiredForBits(
            ConvolutionalFecCodec.encodedBitCount(
              (overheadSize + expectedPayloadLength) * 8,
            ),
            numCarriers: OfdmConfig.numDataCarriers,
          )
        : (available + cpBackoff) ~/ OfdmConfig.symbolSamples;

    if (maxSyms < 2) {
      throw OfdmStageDecodeException(
        'Insufficient payload symbols ($maxSyms).',
        stage: OfdmDecodeFailureStage.payloadSymbol,
        chirpConfidence: chirpHit.confidence,
        cfoHz: est.totalCfoHz,
        residualCfoHz: est.residualCfoHz,
        estimatedSnrDb: chEst.estimatedSnrDb,
        ltfInbandRatio: chEst.inbandEnergyRatio,
      );
    }

    final phaseComp = List<Complex>.generate(OfdmConfig.numActiveCarriers, (m) {
      final bin = OfdmConfig.activeBins[m];
      final angle = 2.0 * math.pi * bin * cpBackoff / OfdmConfig.fftSize;
      return Complex(math.cos(angle), math.sin(angle));
    });
    final hData = List<Complex>.generate(
      OfdmConfig.numDataCarriers,
      (k) => chEst.hComplex[_dataPosInActive[k]],
    );
    final predPilots = List<Complex>.generate(
      OfdmConfig.numPilotCarriers,
      (p) => chEst.hComplex[_pilotPosInActive[p]] * OfdmConfig.defaultPilots[p],
    );
    double pilotDenom = _regEps;
    for (final p in predPilots) {
      pilotDenom += p.absSquared;
    }

    final yNormPerSym = <List<Complex>>[];
    final hPilotPerSym = <List<Complex>>[];
    double sumGain = 0.0;
    double sumCpe = 0.0;
    double sumInband = 0.0;
    double refEnergy = 0.0;

    for (int m = 0; m < maxSyms; m++) {
      final winStart =
          payloadStart + m * OfdmConfig.symbolSamples + OfdmConfig.cpLen - cpBackoff;
      final spec = rx.fftDemodulate(
        Float64List.sublistView(
          corrected,
          winStart,
          winStart + OfdmConfig.fftSize,
        ),
      );
      final symInband = rx.computeInbandEnergyRatio(spec);
      double symEnergy = 0.0;
      final yAct = List<Complex>.generate(OfdmConfig.numActiveCarriers, (i) {
        final c = spec[OfdmConfig.activeBins[i]];
        symEnergy += c.absSquared;
        return c * phaseComp[i];
      });

      if (expectedPayloadLength == null && m >= 1) {
        if (symInband < minInbandRatio || symEnergy < 0.05 * refEnergy) {
          break;
        }
      }
      if (m == 0) refEnergy = symEnergy;

      double dotRe = 0.0;
      double dotIm = 0.0;
      for (int p = 0; p < OfdmConfig.numPilotCarriers; p++) {
        final prod = predPilots[p].conj * yAct[_pilotPosInActive[p]];
        dotRe += prod.real;
        dotIm += prod.imag;
      }
      final alpha = Complex(dotRe / pilotDenom, dotIm / pilotDenom);
      if (alpha.abs <= 1e-12) {
        throw OfdmStageDecodeException(
          'Near-zero pilot gain at symbol $m.',
          stage: OfdmDecodeFailureStage.payloadSymbol,
          chirpConfidence: chirpHit.confidence,
          cfoHz: est.totalCfoHz,
          residualCfoHz: est.residualCfoHz,
          estimatedSnrDb: chEst.estimatedSnrDb,
          ltfInbandRatio: chEst.inbandEnergyRatio,
          payloadInbandRatio: symInband,
        );
      }
      sumGain += alpha.abs;
      sumCpe += math.atan2(alpha.imag, alpha.real).abs();
      sumInband += symInband;

      yNormPerSym.add(
        List<Complex>.generate(
          OfdmConfig.numDataCarriers,
          (k) => yAct[_dataPosInActive[k]] / alpha,
          growable: false,
        ),
      );
      hPilotPerSym.add(
        List<Complex>.generate(
          OfdmConfig.numPilotCarriers,
          (p) => (yAct[_pilotPosInActive[p]] / alpha) / OfdmConfig.defaultPilots[p],
          growable: false,
        ),
      );
    }

    final symbolCount = yNormPerSym.length;
    if (symbolCount < 2) {
      throw OfdmStageDecodeException(
        'Incomplete payload ($symbolCount symbols).',
        stage: OfdmDecodeFailureStage.payloadSymbol,
        chirpConfidence: chirpHit.confidence,
        cfoHz: est.totalCfoHz,
        residualCfoHz: est.residualCfoHz,
        estimatedSnrDb: chEst.estimatedSnrDb,
        ltfInbandRatio: chEst.inbandEnergyRatio,
      );
    }

    final helper = OfdmIntegratedModem();
    final interleaver = FrequencyInterleaver(
      numCarriers: OfdmConfig.numDataCarriers,
      numSymbols: symbolCount,
    );

    final prevCap = (symbolCount - 1) * OfdmConfig.dataBitsPerOfdmSymbol;
    final curCap = symbolCount * OfdmConfig.dataBitsPerOfdmSymbol;
    final minWire = math.max(minPacketSize, ((prevCap ~/ 2) - 6) ~/ 8 + 1);
    final maxWire = ((curCap ~/ 2) - 6) ~/ 8;
    final candidates = expectedPayloadLength != null
        ? <int>[overheadSize + expectedPayloadLength]
        : <int>[
            for (int w = minWire; w <= maxWire; w++)
              if (FrequencyInterleaver.symbolsRequiredForBits(
                    ConvolutionalFecCodec.encodedBitCount(w * 8),
                    numCarriers: OfdmConfig.numDataCarriers,
                  ) ==
                  symbolCount)
                w,
          ];

    IntegratedFrameDecodeResult attemptGrid(
      List<List<Complex>> hGrid,
      bool usedFallback,
    ) {
      double hPowSum = 0.0;
      for (final row in hGrid) {
        for (final h in row) {
          hPowSum += h.absSquared;
        }
      }
      final llrScale = ((hPowSum / (symbolCount * OfdmConfig.numDataCarriers)) + _regEps) * OfdmConfig.invSqrt2;
      final softGrid = Float64List(symbolCount * OfdmConfig.dataBitsPerOfdmSymbol);
      double sumEvmSq = 0.0;
      double minMargin = double.infinity;

      for (int m = 0; m < symbolCount; m++) {
        final base = m * OfdmConfig.dataBitsPerOfdmSymbol;
        for (int k = 0; k < OfdmConfig.numDataCarriers; k++) {
          final yNorm = yNormPerSym[m][k];
          final h = hGrid[m][k];
          final mf = yNorm * h.conj;
          softGrid[base + 2 * k] = mf.real / llrScale;
          softGrid[base + 2 * k + 1] = mf.imag / llrScale;

          final zfDenom = h.absSquared + _regEps;
          final eq = Complex(mf.real / zfDenom, mf.imag / zfDenom);
          final margin = math.min(eq.real.abs(), eq.imag.abs());
          if (margin < minMargin) minMargin = margin;
          final nearest = Complex(
            eq.real >= 0.0 ? OfdmConfig.invSqrt2 : -OfdmConfig.invSqrt2,
            eq.imag >= 0.0 ? OfdmConfig.invSqrt2 : -OfdmConfig.invSqrt2,
          );
          sumEvmSq += (eq - nearest).absSquared;
        }
      }

      final softDeint = interleaver.deinterleaveSoft(softGrid);
      for (final w in candidates) {
        try {
          final wireRx = ConvolutionalFecCodec.instance.decodeSoftToBytes(
            softDeint,
            w,
          );
          final pkt = decodePacket(wireRx);
          final cleanCoded = ConvolutionalFecCodec.instance.encodeBytes(wireRx);
          int diffs = 0;
          for (int i = 0; i < cleanCoded.length; i++) {
            final hard = softGrid[interleaver.permutation[i]] >= 0.0 ? 0 : 1;
            if (hard != cleanCoded[i]) diffs++;
          }
          final evmRms = math.sqrt(sumEvmSq / (symbolCount * OfdmConfig.numDataCarriers));
          final evmDb = evmRms > 0.0 ? 20.0 * math.log(evmRms) / math.ln10 : double.negativeInfinity;
          return IntegratedFrameDecodeResult(
            packet: pkt,
            wireBytes: wireRx,
            symbolCount: symbolCount,
            sampleRate: sampleRate,
            cpBackoff: cpBackoff,
            detectedChirpIndex: chirpHit.sampleIndex,
            detectionConfidence: chirpHit.confidence,
            detectedTimeSeconds: chirpHit.timeSeconds,
            cfoResult: CfoResult(
              estimatedCfoHz: est.totalCfoHz,
              residualCfoHz: est.residualCfoHz,
              phaseDiffBeforeRad: 0.0,
              phaseDiffAfterRad: 0.0,
              ltfRelErrorBefore: est.ltfRelErrorBefore,
              ltfRelErrorAfter: est.ltfRelErrorAfter,
            ),
            channelEstimate: chEst,
            meanPilotGainRatio: sumGain / symbolCount,
            meanResidualCpeRad: sumCpe / symbolCount,
            payloadInbandEnergyRatio: sumInband / symbolCount,
            constellationEvmRms: evmRms,
            constellationEvmDb: evmDb,
            minConstellationMargin: minMargin,
            rawHardBitErrorsEstimated: diffs,
            usedPilotChannelFallback: usedFallback,
          );
        } catch (_) {}
      }
      throw OfdmStageDecodeException(
        'FEC/CRC failure across candidate lengths.',
        stage: OfdmDecodeFailureStage.fecOrCrc,
        chirpConfidence: chirpHit.confidence,
        cfoHz: est.totalCfoHz,
        residualCfoHz: est.residualCfoHz,
        estimatedSnrDb: chEst.estimatedSnrDb,
        ltfInbandRatio: chEst.inbandEnergyRatio,
        payloadInbandRatio: sumInband / symbolCount,
        symbolCount: symbolCount,
        isCrcFailure: true,
      );
    }

    try {
      return (
        decodeResult: attemptGrid(List<List<Complex>>.filled(symbolCount, hData), false),
        cfoEstimate: est,
      );
    } catch (_) {
      final fallbackGrid = List<List<Complex>>.generate(
        symbolCount,
        (m) => helper.blendLtfAndPilotChannel(hData, hPilotPerSym[m]),
      );
      return (
        decodeResult: attemptGrid(fallbackGrid, true),
        cfoEstimate: est,
      );
    }
  }

  /// Convenience helper running a matched [OfdmPacketTrialResult] trial using the
  /// same simulator + ground-truth evaluator as [OfdmChannelBenchmark].
  OfdmPacketTrialResult measureSinglePacket({
    required OfdmIntegratedModem encoderModem,
    required DeterministicChannelSimulator simulator,
    required ChannelSimulationConfig config,
    required List<int> payload,
    required int packetId,
    required int trialIndex,
  }) {
    final tx = encoderModem.encodeFrame(payload, packetId: packetId);
    final sim = simulator.apply(
      tx.waveform,
      config,
      trialSeedOffset: trialIndex * 7919,
    );
    try {
      final res = decodeFrame(sim.samples);
      final rx = res.decodeResult;
      final diff = ChannelQualityAggregator.countByteBitErrors(payload, rx.payload);
      final ok = diff.bitErrors == 0 && rx.packetId == packetId;
      return OfdmPacketTrialResult(
        conditionName: config.name,
        trialIndex: trialIndex,
        packetId: packetId,
        payloadBytes: payload.length,
        wireBytes: tx.wireLength,
        codedBits: tx.codedBitCount,
        symbolCount: tx.symbolCount,
        waveformDurationSeconds: tx.durationSeconds,
        delivered: ok,
        failureStage: ok ? null : OfdmDecodeFailureStage.fecOrCrc,
        isSyncFailure: false,
        isCrcFailure: !ok,
        measuredPayloadBitErrors: diff.bitErrors,
        measuredPayloadBitsEvaluated: diff.bitsEvaluated,
        measuredTrueChannelSnrDb: sim.measuredAppliedSnrDb,
        estimatedSnrDb: rx.channelEstimate.estimatedSnrDb,
        estimatedCfoHz: rx.cfoResult.estimatedCfoHz,
        estimatedResidualCfoHz: rx.cfoResult.residualCfoHz,
        estimatedChirpConfidence: rx.detectionConfidence,
        estimatedEvmDb: rx.constellationEvmDb,
        estimatedRawCodedBitErrors: rx.rawHardBitErrorsEstimated,
        usedPilotChannelFallback: rx.usedPilotChannelFallback,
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
        isCrcFailure: e.isCrcFailure || e.stage == OfdmDecodeFailureStage.fecOrCrc,
        measuredPayloadBitErrors: 0,
        measuredPayloadBitsEvaluated: 0,
        measuredTrueChannelSnrDb: sim.measuredAppliedSnrDb,
        estimatedSnrDb: e.estimatedSnrDb,
        estimatedCfoHz: e.cfoHz,
        estimatedResidualCfoHz: e.residualCfoHz,
        estimatedChirpConfidence: e.chirpConfidence,
        usedPilotChannelFallback: false,
        failureMessage: e.message,
      );
    }
  }
}
