import 'dart:math' as math;
import 'dart:typed_data';

import 'channel_quality_metrics.dart';
import 'channel_simulator.dart';
import 'convolutional_fec.dart';
import 'experimental_wide_cfo_modem.dart';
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

/// Isolated experimental robust OFDM receiver prototype testing staged noise
/// and multipath resistance improvements without modifying production defaults.
class ExperimentalRobustOfdmReceiver {
  ExperimentalRobustOfdmReceiver({
    this.sync = const OfdmSynchronizer(),
    this.cfo = const OfdmCfoEstimator(),
    this.ltf = const OfdmLtfEstimator(),
    this.rx = const OfdmReceiver(),
    this.enableBandpassFrontEnd = true,
    this.enableAdaptiveInbandGate = true,
    this.enableCausalLtfDenoising = true,
    this.enablePilotChannelFallback = true,
    this.enableDecisionDirectedFallback = true,
    this.enableWideCfoFallback = true,
    this.enableListViterbiFallback = true,
  });

  final OfdmSynchronizer sync;
  final OfdmCfoEstimator cfo;
  final OfdmLtfEstimator ltf;
  final OfdmReceiver rx;

  final bool enableBandpassFrontEnd;
  final bool enableAdaptiveInbandGate;
  final bool enableCausalLtfDenoising;
  final bool enablePilotChannelFallback;
  final bool enableDecisionDirectedFallback;
  final bool enableWideCfoFallback;
  final bool enableListViterbiFallback;

  static const double _regEps = 1e-18;
  static final List<int> _pilotPosInActive = List<int>.unmodifiable(
    OfdmConfig.pilotBins.map((b) => OfdmConfig.activeBins.indexOf(b)),
  );
  static final List<int> _dataPosInActive = List<int>.unmodifiable(
    OfdmConfig.dataBins.map((b) => OfdmConfig.activeBins.indexOf(b)),
  );

  // Lazy-initialized 96x96 causal delay-subspace denoising projector P = A (A^H A + lam*I)^-1 A^H
  static List<List<Complex>>? _cachedCausalProjector;

  static List<List<Complex>> _getCausalProjector() {
    final cached = _cachedCausalProjector;
    if (cached != null) return cached;

    const numActive = OfdmConfig.numActiveCarriers; // 96
    // Uniform delay basis spanning [0 .. cpLen] (0..1024 samples @ step 16 => 65 taps).
    final delays = <int>[
      for (int d = 0; d <= OfdmConfig.cpLen; d += 16) d,
    ];
    final numDelays = delays.length;
    const reg = 1e-2;

    // Build A (96 x numDelays): A[m, r] = exp(-j * 2*pi * bin[m] * d[r] / N)
    final aMat = List<List<Complex>>.generate(numActive, (m) {
      final k = OfdmConfig.activeBins[m];
      return List<Complex>.generate(numDelays, (r) {
        final angle = -2.0 * math.pi * k * delays[r] / OfdmConfig.fftSize;
        return Complex(math.cos(angle), math.sin(angle));
      }, growable: false);
    }, growable: false);

    // G = A^H * A + reg * I (numDelays x numDelays Hermitian PD)
    final gMat = List<List<Complex>>.generate(numDelays, (i) {
      return List<Complex>.generate(numDelays, (j) {
        double re = 0.0;
        double im = 0.0;
        for (int m = 0; m < numActive; m++) {
          final prod = aMat[m][i].conj * aMat[m][j];
          re += prod.real;
          im += prod.imag;
        }
        if (i == j) re += reg;
        return Complex(re, im);
      }, growable: false);
    }, growable: false);

    // Invert G via Gauss-Jordan elimination on [G | I]
    final aug = List<List<Complex>>.generate(numDelays, (i) {
      return <Complex>[
        ...gMat[i],
        for (int j = 0; j < numDelays; j++)
          i == j ? Complex.one : Complex.zero,
      ];
    }, growable: false);

    for (int col = 0; col < numDelays; col++) {
      int pivot = col;
      double bestAbs = aug[col][col].abs;
      for (int row = col + 1; row < numDelays; row++) {
        final v = aug[row][col].abs;
        if (v > bestAbs) {
          bestAbs = v;
          pivot = row;
        }
      }
      if (pivot != col) {
        final tmp = aug[col];
        aug[col] = aug[pivot];
        aug[pivot] = tmp;
      }
      final div = aug[col][col];
      for (int j = col; j < 2 * numDelays; j++) {
        aug[col][j] = aug[col][j] / div;
      }
      for (int row = 0; row < numDelays; row++) {
        if (row == col) continue;
        final factor = aug[row][col];
        if (factor.absSquared == 0.0) continue;
        for (int j = col; j < 2 * numDelays; j++) {
          aug[row][j] = aug[row][j] - factor * aug[col][j];
        }
      }
    }

    final gInv = List<List<Complex>>.generate(
      numDelays,
      (i) => aug[i].sublist(numDelays),
      growable: false,
    );

    // Temp = gInv * A^H (numDelays x 96)
    final temp = List<List<Complex>>.generate(numDelays, (r) {
      return List<Complex>.generate(numActive, (n) {
        double re = 0.0;
        double im = 0.0;
        for (int c = 0; c < numDelays; c++) {
          final prod = gInv[r][c] * aMat[n][c].conj;
          re += prod.real;
          im += prod.imag;
        }
        return Complex(re, im);
      }, growable: false);
    }, growable: false);

    // P = A * Temp (96 x 96)
    final projector = List<List<Complex>>.generate(numActive, (m) {
      return List<Complex>.generate(numActive, (n) {
        double re = 0.0;
        double im = 0.0;
        for (int r = 0; r < numDelays; r++) {
          final prod = aMat[m][r] * temp[r][n];
          re += prod.real;
          im += prod.imag;
        }
        return Complex(re, im);
      }, growable: false);
    }, growable: false);

    _cachedCausalProjector = projector;
    return projector;
  }

  /// Applies a zero-phase FFT active-band filter retaining `1078..3586 Hz`
  /// (`~bins 46..153` with raised-cosine skirts) to reject ~90% of wideband or
  /// out-of-band acoustic noise without introducing group delay or ISI.
  Float64List applyZeroPhaseActiveBandpass(
    List<double> samples, {
    int sampleRate = OfdmConfig.sampleRate,
  }) {
    final len = samples.length;
    int nfft = 1;
    while (nfft < len) {
      nfft <<= 1;
    }
    final fft = Radix2Fft.forSize(nfft);
    final re = Float64List(nfft);
    final im = Float64List(nfft);
    for (int i = 0; i < len; i++) {
      re[i] = samples[i];
    }
    fft.transformInPlace(re, im, inverse: false);

    // Passband covers 1218.75..3445.31 Hz with ~150 Hz raised-cosine transition bands.
    final df = sampleRate / nfft;
    const fPassLo = 1175.0;
    const fStopLo = 980.0;
    const fPassHi = 3500.0;
    const fStopHi = 3720.0;

    final half = nfft ~/ 2;
    for (int k = 0; k <= half; k++) {
      final f = k * df;
      final double w;
      if (f <= fStopLo || f >= fStopHi) {
        w = 0.0;
      } else if (f < fPassLo) {
        final t = (f - fStopLo) / (fPassLo - fStopLo);
        w = 0.5 * (1.0 - math.cos(math.pi * t));
      } else if (f > fPassHi) {
        final t = (fStopHi - f) / (fStopHi - fPassHi);
        w = 0.5 * (1.0 - math.cos(math.pi * t));
      } else {
        w = 1.0;
      }

      re[k] *= w;
      im[k] *= w;
      if (k > 0 && k < half) {
        re[nfft - k] *= w;
        im[nfft - k] *= w;
      }
    }

    fft.transformInPlace(re, im, inverse: true);
    final out = Float64List(len);
    for (int i = 0; i < len; i++) {
      out[i] = re[i];
    }
    return out;
  }

  /// Applies the precomputed causal-delay denoising projection to 96 active H bins.
  List<Complex> denoiseChannelCausal(List<Complex> hActive) {
    final proj = _getCausalProjector();
    const numActive = OfdmConfig.numActiveCarriers;
    return List<Complex>.generate(numActive, (m) {
      final row = proj[m];
      double re = 0.0;
      double im = 0.0;
      for (int n = 0; n < numActive; n++) {
        final prod = row[n] * hActive[n];
        re += prod.real;
        im += prod.imag;
      }
      return Complex(re, im);
    }, growable: false);
  }

  IntegratedFrameDecodeResult decodeFrame(
    List<double> rawSamples, {
    int? expectedPayloadLength,
    int cpBackoff = OfdmCfoEstimator.defaultCpBackoff,
    int sampleRate = OfdmConfig.sampleRate,
    double detectionThreshold = OfdmSynchronizer.defaultDetectionThreshold,
    double referenceAmplitude = OfdmConfig.defaultAmplitude,
    double minInbandRatio = OfdmLtfEstimator.minInbandEnergyRatio,
  }) {
    final workSamples = enableBandpassFrontEnd
        ? applyZeroPhaseActiveBandpass(rawSamples, sampleRate: sampleRate)
        : rawSamples;

    final chirpHit = sync.detectChirp(workSamples, threshold: detectionThreshold);
    if (chirpHit == null) {
      throw OfdmStageDecodeException(
        'No synchronization chirp detected (threshold=$detectionThreshold).',
        stage: OfdmDecodeFailureStage.sync,
      );
    }

    final effectiveMinInband = enableAdaptiveInbandGate && !enableBandpassFrontEnd
        ? math.min(minInbandRatio, 0.15)
        : minInbandRatio;

    final cfoOut = cfo.estimateAndCorrectCfo(
      workSamples,
      chirpIndex: chirpHit.sampleIndex,
      cpBackoff: cpBackoff,
      sampleRate: sampleRate,
    );

    try {
      return _decodePostCfo(
        corrected: cfoOut.corrected,
        cfoResult: cfoOut.result,
        chirpHit: chirpHit,
        expectedPayloadLength: expectedPayloadLength,
        cpBackoff: cpBackoff,
        sampleRate: sampleRate,
        referenceAmplitude: referenceAmplitude,
        minInbandRatio: effectiveMinInband,
        usedWideCfoFallback: false,
      );
    } on OfdmStageDecodeException {
      if (!enableWideCfoFallback) rethrow;
      final wideResolver = ExperimentalWideCfoEstimator(cfo: cfo);
      final binEst = wideResolver.resolveIntegerBinOffsetFromFracCorrected(
        cfoOut.corrected,
        chirpIndex: chirpHit.sampleIndex,
        cpBackoff: cpBackoff,
        referenceAmplitude: referenceAmplitude,
      );
      if (binEst.selectedBinOffset == 0) rethrow;

      final totalCfoHz =
          cfoOut.result.estimatedCfoHz +
          binEst.selectedBinOffset * (sampleRate / OfdmConfig.fftSize);
      final widerCorrected = cfo.correctCfo(
        workSamples,
        totalCfoHz,
        sampleRate: sampleRate,
      );
      final afterWide = cfo.extractLtfSymbols(
        widerCorrected,
        chirpIndex: chirpHit.sampleIndex,
        cpBackoff: cpBackoff,
      );
      final wideRes = cfo.estimateCfo(
        afterWide.ltf1,
        afterWide.ltf2,
        sampleRate: sampleRate,
      );
      return _decodePostCfo(
        corrected: widerCorrected,
        cfoResult: CfoResult(
          estimatedCfoHz: totalCfoHz,
          residualCfoHz: wideRes.cfoHz,
          phaseDiffBeforeRad: cfoOut.result.phaseDiffBeforeRad,
          phaseDiffAfterRad: wideRes.phaseDiffRad,
          ltfRelErrorBefore: cfoOut.result.ltfRelErrorBefore,
          ltfRelErrorAfter: cfo.measureLtfRelativeError(
            afterWide.ltf1,
            afterWide.ltf2,
          ),
        ),
        chirpHit: chirpHit,
        expectedPayloadLength: expectedPayloadLength,
        cpBackoff: cpBackoff,
        sampleRate: sampleRate,
        referenceAmplitude: referenceAmplitude,
        minInbandRatio: effectiveMinInband,
        usedWideCfoFallback: true,
      );
    }
  }

  IntegratedFrameDecodeResult _decodePostCfo({
    required Float64List corrected,
    required CfoResult cfoResult,
    required ChirpDetection chirpHit,
    required int? expectedPayloadLength,
    required int cpBackoff,
    required int sampleRate,
    required double referenceAmplitude,
    required double minInbandRatio,
    required bool usedWideCfoFallback,
  }) {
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
        cfoHz: cfoResult.estimatedCfoHz,
        residualCfoHz: cfoResult.residualCfoHz,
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
        cfoHz: cfoResult.estimatedCfoHz,
        residualCfoHz: cfoResult.residualCfoHz,
        estimatedSnrDb: chEst.estimatedSnrDb,
        ltfInbandRatio: chEst.inbandEnergyRatio,
      );
    }

    final phaseComp = List<Complex>.generate(OfdmConfig.numActiveCarriers, (m) {
      final bin = OfdmConfig.activeBins[m];
      final angle = 2.0 * math.pi * bin * cpBackoff / OfdmConfig.fftSize;
      return Complex(math.cos(angle), math.sin(angle));
    });

    final hRawActive = chEst.hComplex;
    final hDataRaw = List<Complex>.generate(
      OfdmConfig.numDataCarriers,
      (k) => hRawActive[_dataPosInActive[k]],
    );

    final predPilots = List<Complex>.generate(
      OfdmConfig.numPilotCarriers,
      (p) => hRawActive[_pilotPosInActive[p]] * OfdmConfig.defaultPilots[p],
    );
    double pilotDenom = _regEps;
    for (final p in predPilots) {
      pilotDenom += p.absSquared;
    }

    final yNormPerSym = <List<Complex>>[];
    final hPilotPerSym = <List<Complex>>[];
    final pilotCoherences = <double>[];
    final symPilotGainRatios = <double>[];
    final symResidualCpes = <double>[];
    final symInbands = <double>[];
    final symActiveEnergies = <double>[];
    double refSymActiveEnergy = 0.0;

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

      double dotRe = 0.0;
      double dotIm = 0.0;
      double rxPilotEnergy = _regEps;
      for (int p = 0; p < OfdmConfig.numPilotCarriers; p++) {
        final yP = yAct[_pilotPosInActive[p]];
        rxPilotEnergy += yP.absSquared;
        final prod = predPilots[p].conj * yP;
        dotRe += prod.real;
        dotIm += prod.imag;
      }
      final dotMagSq = dotRe * dotRe + dotIm * dotIm;
      final pilotCoherence =
          (dotMagSq / (pilotDenom * rxPilotEnergy)).clamp(0.0, 1.0);

      // In blind mode, detect silence/noise tail robustly even at low SNR where
      // filtered active-band noise has ~8-15% energy of the payload symbol: real
      // OFDM payload symbols maintain strong pilot coherence, whereas noise does not!
      if (expectedPayloadLength == null && m >= 1) {
        final isLowEnergyTail = symEnergy < 0.05 * refSymActiveEnergy;
        final isNoiseTail =
            enableAdaptiveInbandGate &&
            symEnergy < 0.35 * refSymActiveEnergy &&
            pilotCoherence < 0.25;
        if (symInband < minInbandRatio || isLowEnergyTail || isNoiseTail) {
          break;
        }
      }
      if (m == 0) {
        refSymActiveEnergy = symEnergy;
      }
      if (symInband < minInbandRatio) {
        throw OfdmStageDecodeException(
          'Payload symbol $m failed in-band energy ratio check '
          '($symInband < $minInbandRatio).',
          stage: OfdmDecodeFailureStage.payloadSymbol,
          chirpConfidence: chirpHit.confidence,
          cfoHz: cfoResult.estimatedCfoHz,
          residualCfoHz: cfoResult.residualCfoHz,
          estimatedSnrDb: chEst.estimatedSnrDb,
          ltfInbandRatio: chEst.inbandEnergyRatio,
          payloadInbandRatio: symInband,
          symbolCount: m,
        );
      }

      final alpha = Complex(dotRe / pilotDenom, dotIm / pilotDenom);
      if (alpha.abs <= 1e-12) {
        throw OfdmStageDecodeException(
          'Near-zero pilot gain at symbol $m.',
          stage: OfdmDecodeFailureStage.payloadSymbol,
          chirpConfidence: chirpHit.confidence,
          cfoHz: cfoResult.estimatedCfoHz,
          residualCfoHz: cfoResult.residualCfoHz,
          estimatedSnrDb: chEst.estimatedSnrDb,
          ltfInbandRatio: chEst.inbandEnergyRatio,
          payloadInbandRatio: symInband,
          symbolCount: m,
        );
      }

      pilotCoherences.add(pilotCoherence);
      symPilotGainRatios.add(alpha.abs);
      symResidualCpes.add(math.atan2(alpha.imag, alpha.real).abs());
      symInbands.add(symInband);
      symActiveEnergies.add(symEnergy);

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
        cfoHz: cfoResult.estimatedCfoHz,
        residualCfoHz: cfoResult.residualCfoHz,
        estimatedSnrDb: chEst.estimatedSnrDb,
        ltfInbandRatio: chEst.inbandEnergyRatio,
      );
    }

    final List<Complex>? hDataCausal = enableCausalLtfDenoising
        ? List<Complex>.generate(
            OfdmConfig.numDataCarriers,
            (k) => denoiseChannelCausal(hRawActive)[_dataPosInActive[k]],
          )
        : null;

    // Candidate symbol counts: detected [symbolCount], plus trimming weak noise tail
    // (or +1 if adaptive pilot coherence flagged an uncertain boundary).
    final countsToTry = <int>[symbolCount];
    if (expectedPayloadLength == null && symbolCount >= 3) {
      final lastCoh = pilotCoherences[symbolCount - 1];
      if (symActiveEnergies[symbolCount - 1] < 0.40 * refSymActiveEnergy ||
          lastCoh < 0.40) {
        countsToTry.add(symbolCount - 1);
      }
    }

    Object? lastErr;
    for (final targetSyms in countsToTry) {
      try {
        return _decodeTargetSyms(
          targetSyms: targetSyms,
          yNormPerSym: yNormPerSym,
          hPilotPerSym: hPilotPerSym,
          hDataRaw: hDataRaw,
          hDataCausal: hDataCausal,
          symPilotGainRatios: symPilotGainRatios,
          symResidualCpes: symResidualCpes,
          symInbands: symInbands,
          expectedPayloadLength: expectedPayloadLength,
          sampleRate: sampleRate,
          cpBackoff: cpBackoff,
          chirpHit: chirpHit,
          cfoResult: cfoResult,
          chEst: chEst,
          usedWideCfoFallback: usedWideCfoFallback,
        );
      } catch (e) {
        lastErr = e;
      }
    }

    if (lastErr is OfdmStageDecodeException) throw lastErr;
    throw OfdmStageDecodeException(
      lastErr?.toString() ?? 'Decoding failed.',
      stage: OfdmDecodeFailureStage.fecOrCrc,
      cause: lastErr,
      chirpConfidence: chirpHit.confidence,
      cfoHz: cfoResult.estimatedCfoHz,
      residualCfoHz: cfoResult.residualCfoHz,
      estimatedSnrDb: chEst.estimatedSnrDb,
      ltfInbandRatio: chEst.inbandEnergyRatio,
      symbolCount: symbolCount,
      isCrcFailure: true,
    );
  }

  IntegratedFrameDecodeResult _decodeTargetSyms({
    required int targetSyms,
    required List<List<Complex>> yNormPerSym,
    required List<List<Complex>> hPilotPerSym,
    required List<Complex> hDataRaw,
    required List<Complex>? hDataCausal,
    required List<double> symPilotGainRatios,
    required List<double> symResidualCpes,
    required List<double> symInbands,
    required int? expectedPayloadLength,
    required int sampleRate,
    required int cpBackoff,
    required ChirpDetection chirpHit,
    required CfoResult cfoResult,
    required LtfChannelEstimate chEst,
    required bool usedWideCfoFallback,
  }) {
    final ySlice = targetSyms == yNormPerSym.length
        ? yNormPerSym
        : yNormPerSym.sublist(0, targetSyms);
    final interleaver = FrequencyInterleaver(
      numCarriers: OfdmConfig.numDataCarriers,
      numSymbols: targetSyms,
    );

    final prevCap = (targetSyms - 1) * OfdmConfig.dataBitsPerOfdmSymbol;
    final curCap = targetSyms * OfdmConfig.dataBitsPerOfdmSymbol;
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
                  targetSyms)
                w,
          ];

    double sumGain = 0.0;
    double sumCpe = 0.0;
    double sumInband = 0.0;
    for (int i = 0; i < targetSyms; i++) {
      sumGain += symPilotGainRatios[i];
      sumCpe += symResidualCpes[i];
      sumInband += symInbands[i];
    }

    final helper = OfdmIntegratedModem();

    ({Float64List softGrid, double evmRms, double minMargin}) buildSoft(
      List<List<Complex>> hGrid,
    ) {
      double hPowSum = 0.0;
      for (final row in hGrid) {
        for (final h in row) {
          hPowSum += h.absSquared;
        }
      }
      final llrScale =
          ((hPowSum / (targetSyms * OfdmConfig.numDataCarriers)) + _regEps) *
          OfdmConfig.invSqrt2;
      final softGrid = Float64List(
        targetSyms * OfdmConfig.dataBitsPerOfdmSymbol,
      );
      double sumEvmSq = 0.0;
      double minMargin = double.infinity;

      for (int m = 0; m < targetSyms; m++) {
        final base = m * OfdmConfig.dataBitsPerOfdmSymbol;
        for (int k = 0; k < OfdmConfig.numDataCarriers; k++) {
          final yNorm = ySlice[m][k];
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
      return (
        softGrid: softGrid,
        evmRms: math.sqrt(sumEvmSq / (targetSyms * OfdmConfig.numDataCarriers)),
        minMargin: minMargin,
      );
    }

    IntegratedFrameDecodeResult? trySoftDecode(
      List<List<Complex>> hGrid, {
      required bool usedPilotFallback,
      bool allowListViterbi = false,
    }) {
      final soft = buildSoft(hGrid);
      final softDeint = interleaver.deinterleaveSoft(soft.softGrid);

      for (final w in candidates) {
        try {
          Uint8List wireRx;
          DecodedPacket pkt;
          var usedListFallback = false;

          if (allowListViterbi &&
              enableListViterbiFallback &&
              enablePilotChannelFallback) {
            final slva = ConvolutionalFecCodec.instance
                .decodeSoftBytesWithCrcFallback(
                  softDeint,
                  w,
                  maxListSize: 16,
                );
            if (slva == null) continue;
            wireRx = slva.wireBytes;
            pkt = slva.packet;
            usedListFallback = slva.listRank > 1;
          } else {
            wireRx = ConvolutionalFecCodec.instance.decodeSoftToBytes(
              softDeint,
              w,
            );
            pkt = decodePacket(wireRx);
          }

          final cleanCoded = ConvolutionalFecCodec.instance.encodeBytes(wireRx);
          int diffs = 0;
          for (int i = 0; i < cleanCoded.length; i++) {
            final hard = soft.softGrid[interleaver.permutation[i]] >= 0.0 ? 0 : 1;
            if (hard != cleanCoded[i]) diffs++;
          }
          final evmDb = soft.evmRms > 0.0
              ? 20.0 * math.log(soft.evmRms) / math.ln10
              : double.negativeInfinity;
          return IntegratedFrameDecodeResult(
            packet: pkt,
            wireBytes: wireRx,
            symbolCount: targetSyms,
            sampleRate: sampleRate,
            cpBackoff: cpBackoff,
            detectedChirpIndex: chirpHit.sampleIndex,
            detectionConfidence: chirpHit.confidence,
            detectedTimeSeconds: chirpHit.timeSeconds,
            cfoResult: cfoResult,
            channelEstimate: chEst,
            meanPilotGainRatio: sumGain / targetSyms,
            meanResidualCpeRad: sumCpe / targetSyms,
            payloadInbandEnergyRatio: sumInband / targetSyms,
            constellationEvmRms: soft.evmRms,
            constellationEvmDb: evmDb,
            minConstellationMargin: soft.minMargin,
            rawHardBitErrorsEstimated: diffs,
            usedPilotChannelFallback: usedPilotFallback,
            usedWideCfoFallback: usedWideCfoFallback,
            usedRobustNoiseFallback: true,
            usedListViterbiFallback: usedListFallback,
          );
        } catch (_) {}
      }
      return null;
    }

    // Pass 1: Primary raw LTF (exact legacy parity) -> Causal denoised LTF -> Pilot-blended fallback.
    final rawPass = trySoftDecode(
      List<List<Complex>>.filled(targetSyms, hDataRaw),
      usedPilotFallback: false,
    );
    if (rawPass != null) return rawPass;

    if (hDataCausal != null) {
      final causalPass = trySoftDecode(
        List<List<Complex>>.filled(targetSyms, hDataCausal),
        usedPilotFallback: false,
        allowListViterbi: targetSyms == yNormPerSym.length,
      );
      if (causalPass != null) return causalPass;
    }

    if (enablePilotChannelFallback) {
      final pilotGrid = List<List<Complex>>.generate(
        targetSyms,
        (m) => helper.blendLtfAndPilotChannel(
          hDataCausal ?? hDataRaw,
          hPilotPerSym[m],
        ),
      );
      final pilotPass = trySoftDecode(pilotGrid, usedPilotFallback: true);
      if (pilotPass != null) return pilotPass;
    }

    // Pass 4 (CRC-gated Decision-Directed Refinement): use Viterbi pass-1 hard bits to
    // average H[k] across all targetSyms + LTF, reducing channel estimation variance at very low SNR.
    if (enableDecisionDirectedFallback &&
        enablePilotChannelFallback &&
        candidates.isNotEmpty) {
      final baseSoft = buildSoft(
        List<List<Complex>>.filled(targetSyms, hDataCausal ?? hDataRaw),
      );
      final baseDeint = interleaver.deinterleaveSoft(baseSoft.softGrid);

      for (final w in candidates) {
        final ddWire = ConvolutionalFecCodec.instance.decodeSoftToBytes(
          baseDeint,
          w,
        );
        final ddCoded = ConvolutionalFecCodec.instance.encodeBytes(ddWire);
        final ddInterleaved = interleaver.interleaveBits(ddCoded);
        final padLen =
            targetSyms * OfdmConfig.dataBitsPerOfdmSymbol - ddInterleaved.length;
        final padBits = buildOfdmPadBits(padLen);
        final fullBits = Uint8List(targetSyms * OfdmConfig.dataBitsPerOfdmSymbol)
          ..setAll(0, ddInterleaved)
          ..setAll(ddInterleaved.length, padBits);
        final qpskSyms = QpskModem.modulate(fullBits);

        final hDd = List<Complex>.generate(OfdmConfig.numDataCarriers, (k) {
          final hBase = (hDataCausal ?? hDataRaw)[k];
          double sumRe = 2.0 * hBase.real;
          double sumIm = 2.0 * hBase.imag;
          for (int m = 0; m < targetSyms; m++) {
            final txSym = qpskSyms[m * OfdmConfig.numDataCarriers + k];
            final hObs = ySlice[m][k] / txSym;
            sumRe += hObs.real;
            sumIm += hObs.imag;
          }
          final denom = 2.0 + targetSyms;
          return Complex(sumRe / denom, sumIm / denom);
        }, growable: false);

        final ddPass = trySoftDecode(
          List<List<Complex>>.filled(targetSyms, hDd),
          usedPilotFallback: false,
        );
        if (ddPass != null) return ddPass;
      }
    }

    throw OfdmStageDecodeException(
      'Failed to recover a CRC-valid OFDM packet from $targetSyms symbol(s)',
      stage: OfdmDecodeFailureStage.fecOrCrc,
      chirpConfidence: chirpHit.confidence,
      cfoHz: cfoResult.estimatedCfoHz,
      residualCfoHz: cfoResult.residualCfoHz,
      estimatedSnrDb: chEst.estimatedSnrDb,
      ltfInbandRatio: chEst.inbandEnergyRatio,
      payloadInbandRatio: sumInband / targetSyms,
      symbolCount: targetSyms,
      isCrcFailure: true,
    );
  }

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
      final rxRes = decodeFrame(sim.samples);
      final diff = ChannelQualityAggregator.countByteBitErrors(
        payload,
        rxRes.payload,
      );
      final ok = diff.bitErrors == 0 && rxRes.packetId == packetId;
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
        estimatedSnrDb: rxRes.channelEstimate.estimatedSnrDb,
        estimatedCfoHz: rxRes.cfoResult.estimatedCfoHz,
        estimatedResidualCfoHz: rxRes.cfoResult.residualCfoHz,
        estimatedChirpConfidence: rxRes.detectionConfidence,
        estimatedEvmDb: rxRes.constellationEvmDb,
        estimatedRawCodedBitErrors: rxRes.rawHardBitErrorsEstimated,
        usedPilotChannelFallback: rxRes.usedPilotChannelFallback,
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
        usedPilotChannelFallback: false,
        failureMessage: e.message,
      );
    }
  }
}
