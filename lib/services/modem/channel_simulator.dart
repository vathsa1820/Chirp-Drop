import 'dart:math' as math;
import 'dart:typed_data';

import 'ofdm_cfo.dart';
import 'ofdm_config.dart';

/// Deterministic seedable PRNG (Mulberry32 + Box-Muller Gaussian) ensuring
/// bit-exact reproducible noise across platforms and Dart SDK updates.
class DeterministicPrng {
  DeterministicPrng(int seed) : _state = seed & 0xFFFFFFFF;

  int _state;
  double? _spareGaussian;

  /// Returns an unsigned 32-bit pseudo-random integer.
  int nextUint32() {
    _state = (_state + 0x6D2B79F5) & 0xFFFFFFFF;
    int t = _mul32(_state ^ (_state >>> 15), _state | 1);
    t = (t ^ (t + _mul32(t ^ (t >>> 7), t | 61))) & 0xFFFFFFFF;
    return (t ^ (t >>> 14)) & 0xFFFFFFFF;
  }

  /// Returns a uniform double in `[0.0, 1.0)`.
  double nextDouble() => nextUint32() / 4294967296.0;

  /// Returns a deterministic zero-mean, unit-variance Gaussian sample `N(0, 1)`.
  double nextGaussian() {
    final cached = _spareGaussian;
    if (cached != null) {
      _spareGaussian = null;
      return cached;
    }
    // Clamp u1 away from 0.0 so log(u1) stays finite.
    final u1 = math.max(1e-15, nextDouble());
    final u2 = nextDouble();
    final mag = math.sqrt(-2.0 * math.log(u1));
    final theta = 2.0 * math.pi * u2;
    _spareGaussian = mag * math.sin(theta);
    return mag * math.cos(theta);
  }

  static int _mul32(int a, int b) {
    final aLo = a & 0xFFFF;
    final aHi = (a >>> 16) & 0xFFFF;
    final bLo = b & 0xFFFF;
    final bHi = (b >>> 16) & 0xFFFF;
    final low = aLo * bLo;
    final mid = ((aHi * bLo + aLo * bHi) & 0xFFFF) << 16;
    return (low + mid) & 0xFFFFFFFF;
  }
}

/// One linear time-invariant acoustic propagation path (`delaySamples` >= 0).
class MultipathTap {
  const MultipathTap({required this.delaySamples, required this.gain});

  final int delaySamples;
  final double gain;

  Map<String, Object?> toJson() => <String, Object?>{
    'delaySamples': delaySamples,
    'gain': gain,
  };
}

/// Controlled software acoustic channel parameters applied deterministically.
class ChannelSimulationConfig {
  const ChannelSimulationConfig({
    required this.name,
    this.description = '',
    this.snrDb,
    this.cfoHz = 0.0,
    this.amplitudeGain = 1.0,
    this.multipathTaps = const <MultipathTap>[
      MultipathTap(delaySamples: 0, gain: 1.0),
    ],
    this.leadingOffsetSamples = 0,
    this.trailingSilenceSamples = OfdmConfig.symbolSamples,
    this.clipLimit,
    this.sampleRate = OfdmConfig.sampleRate,
    this.seed = 20261213,
  });

  final String name;
  final String description;

  /// Target AWGN SNR in dB measured over the active post-multipath frame region;
  /// `null` disables additive Gaussian noise.
  final double? snrDb;

  /// Carrier frequency offset in Hz applied via analytic Hilbert mixing.
  final double cfoHz;

  /// Overall linear amplitude scaling applied before multipath taps.
  final double amplitudeGain;

  /// Discrete multipath impulse response taps (`h[delaySamples] += gain`).
  final List<MultipathTap> multipathTaps;

  /// Number of leading silence/noise samples prepended before frame start.
  final int leadingOffsetSamples;

  /// Number of trailing silence/noise samples appended after multipath tail.
  final int trailingSilenceSamples;

  /// Optional symmetric hard-clipping limit (for example `1.0`); `null` leaves
  /// full float32 range intact without artificial clipping.
  final double? clipLimit;

  final int sampleRate;
  final int seed;

  void validate() {
    if (name.trim().isEmpty) {
      throw ArgumentError.value(name, 'name', 'Channel name must not be empty.');
    }
    if (sampleRate <= 0) {
      throw ArgumentError.value(sampleRate, 'sampleRate', 'Must be positive.');
    }
    if (!amplitudeGain.isFinite || amplitudeGain < 0.0) {
      throw ArgumentError.value(
        amplitudeGain,
        'amplitudeGain',
        'Must be finite and >= 0.0.',
      );
    }
    if (snrDb != null && !snrDb!.isFinite) {
      throw ArgumentError.value(snrDb, 'snrDb', 'Must be finite when non-null.');
    }
    if (!cfoHz.isFinite) {
      throw ArgumentError.value(cfoHz, 'cfoHz', 'Must be finite.');
    }
    if (leadingOffsetSamples < 0 || trailingSilenceSamples < 0) {
      throw ArgumentError('Sample offsets and trailing lengths must be >= 0.');
    }
    if (multipathTaps.isEmpty) {
      throw ArgumentError.value(
        multipathTaps,
        'multipathTaps',
        'Must contain at least one propagation tap.',
      );
    }
    for (int i = 0; i < multipathTaps.length; i++) {
      final tap = multipathTaps[i];
      if (tap.delaySamples < 0) {
        throw ArgumentError.value(
          tap.delaySamples,
          'multipathTaps[$i].delaySamples',
          'Must be >= 0.',
        );
      }
      if (!tap.gain.isFinite) {
        throw ArgumentError.value(
          tap.gain,
          'multipathTaps[$i].gain',
          'Must be finite.',
        );
      }
    }
    if (clipLimit != null && (!clipLimit!.isFinite || clipLimit! <= 0.0)) {
      throw ArgumentError.value(
        clipLimit,
        'clipLimit',
        'Must be finite and > 0.0 when specified.',
      );
    }
  }

  ChannelSimulationConfig copyWith({
    String? name,
    String? description,
    double? snrDb,
    bool clearSnr = false,
    double? cfoHz,
    double? amplitudeGain,
    List<MultipathTap>? multipathTaps,
    int? leadingOffsetSamples,
    int? trailingSilenceSamples,
    double? clipLimit,
    int? sampleRate,
    int? seed,
  }) {
    return ChannelSimulationConfig(
      name: name ?? this.name,
      description: description ?? this.description,
      snrDb: clearSnr ? null : (snrDb ?? this.snrDb),
      cfoHz: cfoHz ?? this.cfoHz,
      amplitudeGain: amplitudeGain ?? this.amplitudeGain,
      multipathTaps: multipathTaps ?? this.multipathTaps,
      leadingOffsetSamples: leadingOffsetSamples ?? this.leadingOffsetSamples,
      trailingSilenceSamples:
          trailingSilenceSamples ?? this.trailingSilenceSamples,
      clipLimit: clipLimit ?? this.clipLimit,
      sampleRate: sampleRate ?? this.sampleRate,
      seed: seed ?? this.seed,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'description': description,
    'snrDb': snrDb,
    'cfoHz': cfoHz,
    'amplitudeGain': amplitudeGain,
    'multipathTaps': multipathTaps.map((t) => t.toJson()).toList(),
    'leadingOffsetSamples': leadingOffsetSamples,
    'trailingSilenceSamples': trailingSilenceSamples,
    'clipLimit': clipLimit,
    'sampleRate': sampleRate,
    'seed': seed,
  };
}

/// Output waveform and ground-truth channel telemetry produced by
/// [DeterministicChannelSimulator.apply].
class ChannelSimulationResult {
  const ChannelSimulationResult({
    required this.samples,
    required this.signalStartIndex,
    required this.signalSampleCount,
    required this.signalRms,
    required this.noiseSigma,
    required this.measuredAppliedSnrDb,
    required this.peakAmplitude,
    required this.clippedSampleCount,
  });

  final Float32List samples;
  final int signalStartIndex;
  final int signalSampleCount;
  final double signalRms;
  final double noiseSigma;

  /// Exact SNR measured between the impaired signal before noise injection and
  /// the realized Gaussian noise sequence over `[signalStartIndex .. +signalSampleCount]`;
  /// `null` when AWGN was disabled.
  final double? measuredAppliedSnrDb;
  final double peakAmplitude;
  final int clippedSampleCount;
}

/// Deterministic software acoustic channel applying controlled amplitude
/// scaling, multipath echoes, leading sample offset, CFO, and seeded AWGN.
class DeterministicChannelSimulator {
  const DeterministicChannelSimulator({OfdmCfoEstimator? cfoEstimator})
    : _cfo = cfoEstimator ?? const OfdmCfoEstimator();

  final OfdmCfoEstimator _cfo;

  ChannelSimulationResult apply(
    List<double> transmittedSamples,
    ChannelSimulationConfig config, {
    int trialSeedOffset = 0,
  }) {
    config.validate();
    if (transmittedSamples.isEmpty) {
      throw ArgumentError.value(
        transmittedSamples,
        'transmittedSamples',
        'Transmitted waveform must not be empty.',
      );
    }

    int maxDelay = 0;
    for (final tap in config.multipathTaps) {
      if (tap.delaySamples > maxDelay) {
        maxDelay = tap.delaySamples;
      }
    }

    final frameLen = transmittedSamples.length + maxDelay;
    final cleanMultipath = Float64List(frameLen);

    for (final tap in config.multipathTaps) {
      final combinedGain = config.amplitudeGain * tap.gain;
      if (combinedGain == 0.0) continue;
      final d = tap.delaySamples;
      for (int i = 0; i < transmittedSamples.length; i++) {
        cleanMultipath[i + d] += combinedGain * transmittedSamples[i];
      }
    }

    final totalLen =
        config.leadingOffsetSamples + frameLen + config.trailingSilenceSamples;
    var signalBuf = Float64List(totalLen);
    for (int i = 0; i < frameLen; i++) {
      signalBuf[config.leadingOffsetSamples + i] = cleanMultipath[i];
    }

    if (config.cfoHz != 0.0) {
      signalBuf = _cfo.applyCfo(
        signalBuf,
        config.cfoHz,
        sampleRate: config.sampleRate,
      );
    }

    double activeSigSumSq = 0.0;
    for (int i = 0; i < frameLen; i++) {
      final v = signalBuf[config.leadingOffsetSamples + i];
      activeSigSumSq += v * v;
    }
    final activeSigPower = activeSigSumSq / frameLen;
    final signalRms = math.sqrt(activeSigPower);

    double noiseSigma = 0.0;
    double? measuredAppliedSnrDb;
    if (config.snrDb != null && activeSigPower > 0.0) {
      final snrLinear = math.pow(10.0, config.snrDb! / 10.0).toDouble();
      final noisePower = activeSigPower / snrLinear;
      noiseSigma = math.sqrt(noisePower);

      final prng = DeterministicPrng(config.seed + trialSeedOffset);
      double activeNoiseSumSq = 0.0;
      final sigStart = config.leadingOffsetSamples;
      final sigEnd = sigStart + frameLen;
      for (int i = 0; i < totalLen; i++) {
        final noise = noiseSigma * prng.nextGaussian();
        if (i >= sigStart && i < sigEnd) {
          activeNoiseSumSq += noise * noise;
        }
        signalBuf[i] += noise;
      }
      if (activeNoiseSumSq > 0.0) {
        measuredAppliedSnrDb =
            10.0 * math.log(activeSigSumSq / activeNoiseSumSq) / math.ln10;
      }
    }

    final out = Float32List(totalLen);
    final clipLimit = config.clipLimit;
    double peak = 0.0;
    int clippedCount = 0;
    for (int i = 0; i < totalLen; i++) {
      var v = signalBuf[i];
      if (clipLimit != null) {
        if (v > clipLimit) {
          v = clipLimit;
          clippedCount++;
        } else if (v < -clipLimit) {
          v = -clipLimit;
          clippedCount++;
        }
      }
      final f32 = v.toDouble();
      out[i] = f32;
      final absV = out[i].abs();
      if (absV > peak) peak = absV;
    }

    return ChannelSimulationResult(
      samples: out,
      signalStartIndex: config.leadingOffsetSamples,
      signalSampleCount: frameLen,
      signalRms: signalRms,
      noiseSigma: noiseSigma,
      measuredAppliedSnrDb: measuredAppliedSnrDb,
      peakAmplitude: peak,
      clippedSampleCount: clippedCount,
    );
  }
}
