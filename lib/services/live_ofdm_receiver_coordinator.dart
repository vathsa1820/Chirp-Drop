import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'audio_models.dart';
import 'modem/convolutional_fec.dart';
import 'modem/fft.dart';
import 'modem/frequency_interleaver.dart';
import 'modem/ofdm_cfo.dart';
import 'modem/ofdm_config.dart';
import 'modem/ofdm_integrated_modem.dart';
import 'modem/ofdm_preamble.dart';
import 'modem/ofdm_sync.dart';
import 'modem/packet_framing.dart';

/// Base event emitted by [LiveOfdmReceiverCoordinator].
sealed class LiveOfdmReceiverEvent {
  const LiveOfdmReceiverEvent();
}

/// Emitted once when a synchronization chirp is first detected in the live PCM
/// stream (before full payload completion if more chunks are still needed).
class OfdmChirpDetectedEvent extends LiveOfdmReceiverEvent {
  const OfdmChirpDetectedEvent({
    required this.globalSampleIndex,
    required this.detection,
  });

  /// Zero-based sample index relative to the start of the active capture stream.
  final int globalSampleIndex;

  /// Raw matched-filter chirp detection metadata within the search window.
  final ChirpDetection detection;
}

/// Emitted when a complete OFDM frame is extracted and passes FEC + IEEE CRC-32.
class OfdmFrameDecodedEvent extends LiveOfdmReceiverEvent {
  const OfdmFrameDecodedEvent({
    required this.globalChirpIndex,
    required this.result,
    required this.decodedCount,
  });

  final int globalChirpIndex;
  final IntegratedFrameDecodeResult result;
  final int decodedCount;
}

/// Emitted when a complete frame slice fails synchronization verification,
/// CFO/channel estimation, FEC decoding, or CRC-32 validation.
class OfdmFrameDecodeFailedEvent extends LiveOfdmReceiverEvent {
  const OfdmFrameDecodeFailedEvent({
    required this.globalChirpIndex,
    required this.error,
    required this.stackTrace,
    required this.failedCount,
    this.stage = OfdmDecodeFailureStage.unknown,
    this.chirpConfidence,
    this.cfoHz,
    this.residualCfoHz,
    this.estimatedSnrDb,
    this.ltfInbandRatio,
    this.payloadInbandRatio,
    this.isCrcFailure = false,
  });

  final int globalChirpIndex;
  final Object error;
  final StackTrace stackTrace;
  final int failedCount;
  final OfdmDecodeFailureStage stage;
  final double? chirpConfidence;
  final double? cfoHz;
  final double? residualCfoHz;
  final double? estimatedSnrDb;
  final double? ltfInbandRatio;
  final double? payloadInbandRatio;
  final bool isCrcFailure;
}

/// Periodic throttled receiver signal-level & chirp telemetry snapshot (~4 Hz).
class OfdmSignalTelemetryEvent extends LiveOfdmReceiverEvent {
  const OfdmSignalTelemetryEvent({required this.snapshot});

  final LiveOfdmDiagnosticsSnapshot snapshot;
}

/// Immutable PHY/MAC diagnostic telemetry snapshot from [LiveOfdmReceiverCoordinator].
class LiveOfdmDiagnosticsSnapshot {
  const LiveOfdmDiagnosticsSnapshot({
    required this.detectedChirpCount,
    required this.rejectedChirpCount,
    required this.avgChirpConfidence,
    required this.minChirpConfidence,
    required this.maxChirpConfidence,
    required this.maxRejectedChirpConfidence,
    required this.inputRms,
    required this.inputPeak,
    required this.lastChunkRms,
    required this.lastChunkPeak,
    required this.clippedSampleCount,
    required this.framesDecoded,
    required this.framesFailed,
    required this.crcFailureCount,
    required this.lastFailureStage,
    required this.lastFailureMessage,
    required this.failureCountsByStage,
    required this.lastCfoHz,
    required this.lastResidualCfoHz,
    required this.lastEstimatedSnrDb,
    required this.lastLtfInbandRatio,
    required this.lastEvmDb,
  });

  static const LiveOfdmDiagnosticsSnapshot empty = LiveOfdmDiagnosticsSnapshot(
    detectedChirpCount: 0,
    rejectedChirpCount: 0,
    avgChirpConfidence: null,
    minChirpConfidence: null,
    maxChirpConfidence: null,
    maxRejectedChirpConfidence: null,
    inputRms: 0.0,
    inputPeak: 0.0,
    lastChunkRms: 0.0,
    lastChunkPeak: 0.0,
    clippedSampleCount: 0,
    framesDecoded: 0,
    framesFailed: 0,
    crcFailureCount: 0,
    lastFailureStage: null,
    lastFailureMessage: null,
    failureCountsByStage: {},
    lastCfoHz: null,
    lastResidualCfoHz: null,
    lastEstimatedSnrDb: null,
    lastLtfInbandRatio: null,
    lastEvmDb: null,
  );

  final int detectedChirpCount;
  final int rejectedChirpCount;
  final double? avgChirpConfidence;
  final double? minChirpConfidence;
  final double? maxChirpConfidence;
  final double? maxRejectedChirpConfidence;
  final double inputRms;
  final double inputPeak;
  final double lastChunkRms;
  final double lastChunkPeak;
  final int clippedSampleCount;
  final int framesDecoded;
  final int framesFailed;
  final int crcFailureCount;
  final OfdmDecodeFailureStage? lastFailureStage;
  final String? lastFailureMessage;
  final Map<OfdmDecodeFailureStage, int> failureCountsByStage;
  final double? lastCfoHz;
  final double? lastResidualCfoHz;
  final double? lastEstimatedSnrDb;
  final double? lastLtfInbandRatio;
  final double? lastEvmDb;
}

/// Emitted once when [LiveOfdmReceiverCoordinator] stops, completes, or aborts
/// due to an upstream audio stream error.
class OfdmReceiverStoppedEvent extends LiveOfdmReceiverEvent {
  const OfdmReceiverStoppedEvent({
    required this.stoppedByCaller,
    required this.totalSamplesProcessed,
    required this.framesDecoded,
    required this.framesFailed,
    this.error,
  });

  final bool stoppedByCaller;
  final int totalSamplesProcessed;
  final int framesDecoded;
  final int framesFailed;
  final Object? error;
}

/// Coordinates live continuous PCM reception from an [AudioCaptureSession],
/// maintaining a bounded sliding ring-style PCM buffer, advancing sample cursor,
/// multi-chirp synchronization ([OfdmSynchronizer]), and CRC-validated frame
/// decoding ([OfdmIntegratedModem]) without accumulating full recordings.
///
/// Supports both fixed-length frames (when [expectedPayloadLength] is provided)
/// and automatic variable-length blind detection (when [expectedPayloadLength]
/// is `null`) using post-burst silence energy and/or subsequent chirp framing.
class LiveOfdmReceiverCoordinator {
  LiveOfdmReceiverCoordinator({
    this.expectedPayloadLength,
    this.maxBlindPayloadLength = defaultMaxBlindPayloadLength,
    OfdmIntegratedModem? modem,
    OfdmSynchronizer? synchronizer,
    this.detectionThreshold = OfdmSynchronizer.defaultDetectionThreshold,
    this.cpBackoff = OfdmCfoEstimator.defaultCpBackoff,
    this.sampleRate = OfdmConfig.sampleRate,
    this.averageLtf = true,
    this.referenceAmplitude = OfdmConfig.defaultAmplitude,
    this.minInbandRatio = 0.45,
    this.trackPilotPhase = true,
    this.enablePilotChannelFallback = true,
    this.preChirpMargin = 256,
    OfdmModulation initialModulation = OfdmModulation.qpsk,
    bool allowAdaptiveModulation = false,
    int? maxBufferSamples,
  }) : _modem = modem ?? OfdmIntegratedModem(),
       _sync = synchronizer ?? const OfdmSynchronizer(),
       _activeModulation = initialModulation,
       allowAdaptiveModulation = allowAdaptiveModulation,
       requiredFrameSamples = expectedPayloadLength != null
           ? computeRequiredFrameSamples(
               expectedPayloadLength,
               modulation: initialModulation,
             )
           : null,
       maxFrameSamples = expectedPayloadLength != null
           ? computeRequiredFrameSamples(
               expectedPayloadLength,
               modulation: initialModulation,
             )
           : computeRequiredFrameSamples(
               maxBlindPayloadLength,
               modulation: initialModulation,
             ),
       maxBufferSamples =
           maxBufferSamples ??
           math.max(
             (expectedPayloadLength != null
                     ? computeRequiredFrameSamples(
                             expectedPayloadLength,
                             modulation: allowAdaptiveModulation
                                 ? OfdmModulation.bpsk
                                 : initialModulation,
                           ) *
                           2
                     : computeRequiredFrameSamples(
                         maxBlindPayloadLength,
                         modulation: allowAdaptiveModulation
                             ? OfdmModulation.bpsk
                             : initialModulation,
                       )) +
                 16384,
             OfdmConfig.sampleRate * 5,
           ) {
    if (maxBlindPayloadLength < 0 || maxBlindPayloadLength > maxPayloadBytes) {
      throw ArgumentError.value(
        maxBlindPayloadLength,
        'maxBlindPayloadLength',
        'Must be in 0..$maxPayloadBytes.',
      );
    }
    if (preChirpMargin < 0) {
      throw ArgumentError.value(
        preChirpMargin,
        'preChirpMargin',
        'Must be >= 0.',
      );
    }
    if (cpBackoff < 0 || cpBackoff > OfdmConfig.cpLen ~/ 2) {
      throw ArgumentError.value(
        cpBackoff,
        'cpBackoff',
        'Must be in [0, ${OfdmConfig.cpLen ~/ 2}].',
      );
    }
    final minRequiredCap =
        maxFrameSamples +
        preChirpMargin +
        OfdmPreamble.chirpSamples +
        OfdmSynchronizer.defaultMultipathWindow;
    if (this.maxBufferSamples < minRequiredCap) {
      throw ArgumentError.value(
        this.maxBufferSamples,
        'maxBufferSamples',
        'Must be at least $minRequiredCap samples to hold one complete frame '
            'plus synchronization margins.',
      );
    }
    _buffer = Float32List(this.maxBufferSamples);
  }

  /// Default maximum payload size (bytes) supported in automatic blind mode,
  /// safely within [maxPayloadBytes] (16 MiB) while keeping live RAM bounded.
  static const int defaultMaxBlindPayloadLength = 1024;

  /// Minimum acoustic duration of a valid framed OFDM packet (preamble + 2 symbols).
  static const int minFrameSamples =
      OfdmPreamble.preambleSamples + 2 * OfdmConfig.symbolSamples;

  static const int _compactionThreshold = 16384;
  static const int _telemetryEmitIntervalSamples = 12000; // ~250 ms at 48 kHz
  static const double _hardSilenceRatio = 0.05;
  static const double _reverbCandidateRatio = 0.25;
  static const double _minActiveEnergy = 1e-12;

  /// Optional fixed expected payload length; `null` enables automatic variable-length detection.
  final int? expectedPayloadLength;

  /// Configured maximum blind payload length (bounded by [maxPayloadBytes]).
  final int maxBlindPayloadLength;

  /// Exact acoustic frame sample length when [expectedPayloadLength] is fixed, else `null`.
  int? requiredFrameSamples;

  /// Upper sample bound for a single incoming frame (fixed or blind).
  int maxFrameSamples;

  /// Whether buffer allocation reserves worst-case BPSK length for dynamic mode selection.
  final bool allowAdaptiveModulation;

  OfdmModulation _activeModulation;
  OfdmModulation get activeModulation => _activeModulation;
  set activeModulation(OfdmModulation mode) {
    if (_activeModulation == mode) return;
    _activeModulation = mode;
    _clearBlindCache();
    final newReq = expectedPayloadLength != null
        ? computeRequiredFrameSamples(expectedPayloadLength!, modulation: mode)
        : null;
    final newMax = expectedPayloadLength != null
        ? newReq!
        : computeRequiredFrameSamples(maxBlindPayloadLength, modulation: mode);
    requiredFrameSamples = newReq;
    maxFrameSamples = math.min(
      newMax,
      maxBufferSamples -
          preChirpMargin -
          OfdmPreamble.chirpSamples -
          OfdmSynchronizer.defaultMultipathWindow,
    );
  }

  /// Upper bound on retained PCM samples in memory at any instant.
  final int maxBufferSamples;

  /// Leading samples retained ahead of detected chirp starts when available.
  final int preChirpMargin;

  final double detectionThreshold;
  final int cpBackoff;
  final int sampleRate;
  final bool averageLtf;
  final double referenceAmplitude;
  final double minInbandRatio;
  final bool trackPilotPhase;
  final bool enablePilotChannelFallback;

  final OfdmIntegratedModem _modem;
  final OfdmSynchronizer _sync;

  final StreamController<LiveOfdmReceiverEvent> _eventController =
      StreamController<LiveOfdmReceiverEvent>.broadcast();

  late Float32List _buffer;
  int _baseGlobalOffset = 0;
  int _writePos = 0;
  int _searchCursorGlobal = 0;

  int? _announcedChirpGlobal;
  int? _lastProcessedChirpGlobal;

  int? _cachedBlindChirpGlobal;
  final List<double> _cachedBlindSymbolEnergies = <double>[];

  AudioCaptureSession? _captureSession;
  StreamSubscription<Float32List>? _subscription;
  bool _isRunning = false;
  bool _hasTerminated = false;
  bool inputMuted = false;

  int _totalSamplesProcessed = 0;
  int _framesDecoded = 0;
  int _framesFailed = 0;

  // Structured diagnostics accumulators
  int _detectedChirpCount = 0;
  int _rejectedChirpCount = 0;
  double _chirpConfidenceSum = 0.0;
  double? _minChirpConfidence;
  double? _maxChirpConfidence;
  double? _maxRejectedChirpConfidence;
  double _inputEnergySum = 0.0;
  double _inputPeak = 0.0;
  double _lastChunkRms = 0.0;
  double _lastChunkPeak = 0.0;
  int _clippedSampleCount = 0;
  int _samplesSinceTelemetryEmit = 0;
  int _crcFailureCount = 0;
  OfdmDecodeFailureStage? _lastFailureStage;
  String? _lastFailureMessage;
  final Map<OfdmDecodeFailureStage, int> _failureCountsByStage =
      <OfdmDecodeFailureStage, int>{};
  double? _lastCfoHz;
  double? _lastResidualCfoHz;
  double? _lastEstimatedSnrDb;
  double? _lastLtfInbandRatio;
  double? _lastEvmDb;

  /// Stream of live detection, decode, error, and shutdown events.
  Stream<LiveOfdmReceiverEvent> get events => _eventController.stream;

  bool get isRunning => _isRunning;
  bool get hasTerminated => _hasTerminated;
  int get totalSamplesProcessed => _totalSamplesProcessed;
  int get bufferedSamplesCount => _writePos;
  int get searchCursorGlobal => _searchCursorGlobal;
  int get framesDecoded => _framesDecoded;
  int get framesFailed => _framesFailed;

  /// Current immutable receiver PHY/MAC diagnostic telemetry snapshot.
  LiveOfdmDiagnosticsSnapshot get diagnosticsSnapshot {
    final totalSamples = _totalSamplesProcessed;
    final overallRms =
        totalSamples > 0 ? math.sqrt(_inputEnergySum / totalSamples) : 0.0;
    final avgConf = _detectedChirpCount > 0
        ? _chirpConfidenceSum / _detectedChirpCount
        : null;
    return LiveOfdmDiagnosticsSnapshot(
      detectedChirpCount: _detectedChirpCount,
      rejectedChirpCount: _rejectedChirpCount,
      avgChirpConfidence: avgConf,
      minChirpConfidence: _minChirpConfidence,
      maxChirpConfidence: _maxChirpConfidence,
      maxRejectedChirpConfidence: _maxRejectedChirpConfidence,
      inputRms: overallRms,
      inputPeak: _inputPeak,
      lastChunkRms: _lastChunkRms,
      lastChunkPeak: _lastChunkPeak,
      clippedSampleCount: _clippedSampleCount,
      framesDecoded: _framesDecoded,
      framesFailed: _framesFailed,
      crcFailureCount: _crcFailureCount,
      lastFailureStage: _lastFailureStage,
      lastFailureMessage: _lastFailureMessage,
      failureCountsByStage: Map<OfdmDecodeFailureStage, int>.unmodifiable(
        _failureCountsByStage,
      ),
      lastCfoHz: _lastCfoHz,
      lastResidualCfoHz: _lastResidualCfoHz,
      lastEstimatedSnrDb: _lastEstimatedSnrDb,
      lastLtfInbandRatio: _lastLtfInbandRatio,
      lastEvmDb: _lastEvmDb,
    );
  }

  /// Calculates the exact number of PCM samples spanned by one integrated OFDM
  /// frame carrying [expectedPayloadLength] bytes inside outer CRC-32 framing.
  static int computeRequiredFrameSamples(
    int expectedPayloadLength, {
    OfdmModulation modulation = OfdmModulation.qpsk,
  }) {
    if (expectedPayloadLength < 0 || expectedPayloadLength > maxPayloadBytes) {
      throw ArgumentError.value(
        expectedPayloadLength,
        'expectedPayloadLength',
        'Must be in 0..$maxPayloadBytes.',
      );
    }
    final wireLen = overheadSize + expectedPayloadLength;
    final codedBits = ConvolutionalFecCodec.encodedBitCount(wireLen * 8);
    final symbolCount = FrequencyInterleaver.symbolsRequiredForBits(
      codedBits,
      numCarriers: OfdmConfig.numDataCarriers,
      bitsPerSymbol: modulation.bitsPerSymbol,
    );
    return OfdmPreamble.preambleSamples + symbolCount * OfdmConfig.symbolSamples;
  }

  /// Subscribes to [captureSession.stream] and begins continuous bounded frame
  /// synchronization and decoding.
  Future<void> start(AudioCaptureSession captureSession) async {
    if (_hasTerminated) {
      throw StateError(
        'Cannot restart a terminated LiveOfdmReceiverCoordinator.',
      );
    }
    if (_isRunning) {
      throw StateError('LiveOfdmReceiverCoordinator is already running.');
    }
    if (captureSession.isClosed) {
      throw StateError('Cannot start coordinator on a closed AudioCaptureSession.');
    }

    _captureSession = captureSession;
    _isRunning = true;

    _subscription = captureSession.stream.listen(
      _onChunk,
      onError: (Object error, StackTrace _) {
        _terminate(stoppedByCaller: false, error: error);
      },
      onDone: () {
        if (_isRunning && !_hasTerminated) {
          _processAvailable(flushEndOfStream: true);
        }
        _terminate(stoppedByCaller: false);
      },
      cancelOnError: true,
    );
  }

  /// Stops listening to [AudioCaptureSession.stream], releases buffered PCM
  /// memory, and optionally stops the underlying [AudioCaptureSession].
  Future<void> stop({bool stopCaptureSession = false}) async {
    if (_hasTerminated && !_isRunning) {
      return;
    }

    await _subscription?.cancel();
    _subscription = null;

    if (stopCaptureSession &&
        _captureSession != null &&
        !_captureSession!.isClosed) {
      await _captureSession!.stop();
    }

    await _terminate(stoppedByCaller: true);
  }

  void _onChunk(Float32List chunk) {
    if (!_isRunning || _hasTerminated || chunk.isEmpty || inputMuted) {
      return;
    }

    _recordChunkLevelMetrics(chunk);

    // Drop any obsolete samples ahead of the active search window before appending.
    final minKeep = math.max(
      _baseGlobalOffset,
      _searchCursorGlobal - preChirpMargin,
    );
    _compactBuffer(keepFromGlobal: minKeep, force: false);

    // Process arbitrarily large incoming chunks sequentially if larger than free tail.
    var offset = 0;
    while (offset < chunk.length && _isRunning && !_hasTerminated) {
      var freeTail = _buffer.length - _writePos;
      if (freeTail == 0) {
        final keepNow = math.max(
          _baseGlobalOffset,
          _searchCursorGlobal - preChirpMargin,
        );
        _compactBuffer(keepFromGlobal: keepNow, force: true);
        freeTail = _buffer.length - _writePos;
        if (freeTail == 0) {
          final emergencyKeep = math.min(
            _writePos,
            maxFrameSamples + preChirpMargin,
          );
          final drop = _writePos - emergencyKeep;
          if (drop > 0) {
            _compactBuffer(
              keepFromGlobal: _baseGlobalOffset + drop,
              force: true,
            );
            if (_searchCursorGlobal < _baseGlobalOffset) {
              _searchCursorGlobal = _baseGlobalOffset;
            }
          } else {
            final skipped = chunk.length - _buffer.length;
            offset = skipped;
            _writePos = 0;
            _baseGlobalOffset += skipped;
            _searchCursorGlobal = _baseGlobalOffset;
            _totalSamplesProcessed += skipped;
            _clearBlindCache();
          }
          freeTail = _buffer.length - _writePos;
        }
      }

      final toCopy = math.min(freeTail, chunk.length - offset);
      _buffer.setRange(_writePos, _writePos + toCopy, chunk, offset);
      _writePos += toCopy;
      offset += toCopy;
      _totalSamplesProcessed += toCopy;

      _processAvailable(flushEndOfStream: false);
    }

    if (_samplesSinceTelemetryEmit >= _telemetryEmitIntervalSamples &&
        !_eventController.isClosed) {
      _samplesSinceTelemetryEmit = 0;
      _eventController.add(
        OfdmSignalTelemetryEvent(snapshot: diagnosticsSnapshot),
      );
    }
  }

  void _recordChunkLevelMetrics(Float32List chunk) {
    double chunkSq = 0.0;
    double chunkPeak = 0.0;
    for (int i = 0; i < chunk.length; i++) {
      final v = chunk[i].toDouble();
      if (!v.isFinite) continue;
      final absV = v < 0.0 ? -v : v;
      if (absV > chunkPeak) chunkPeak = absV;
      if (absV > _inputPeak) _inputPeak = absV;
      if (absV >= 0.999) _clippedSampleCount++;
      chunkSq += v * v;
    }
    _inputEnergySum += chunkSq;
    _lastChunkRms = math.sqrt(chunkSq / chunk.length);
    _lastChunkPeak = chunkPeak;
    _samplesSinceTelemetryEmit += chunk.length;
  }

  void _clearBlindCache() {
    _cachedBlindChirpGlobal = null;
    _cachedBlindSymbolEnergies.clear();
  }

  double _computeSymbolActiveEnergy(int windowStartGlobal) {
    final localStart = windowStartGlobal - _baseGlobalOffset;
    final useful = Float64List(OfdmConfig.fftSize);
    for (int i = 0; i < OfdmConfig.fftSize; i++) {
      useful[i] = _buffer[localStart + i];
    }
    final spec = Radix2Fft.forSize(OfdmConfig.fftSize).fftReal(useful);
    double energy = 0.0;
    for (final bin in OfdmConfig.activeBins) {
      energy += spec[bin].absSquared;
    }
    return energy;
  }

  /// Determines an isolated frame end index `[sliceEndGlobal]` in blind mode
  /// (`expectedPayloadLength == null`) using:
  /// 1. Earliest subsequent valid chirp (`nextChirpGlobal >= chirpGlobal + minFrameSamples`), OR
  /// 2. Post-burst active-subcarrier energy drop into silence / reverberant tail, OR
  /// 3. Upper bound [maxFrameSamples] / end-of-stream flush.
  ({int sliceEndGlobal, int nextCursorGlobal})? _resolveBlindFrameBoundary({
    required int chirpGlobal,
    required List<ChirpDetection> hits,
    required int bufferEndGlobal,
    required bool flushEndOfStream,
  }) {
    final minRequiredSyms = _activeModulation == OfdmModulation.qam16 ? 1 : 2;
    final activeMinFrameSamples =
        OfdmPreamble.preambleSamples + minRequiredSyms * OfdmConfig.symbolSamples;
    final samplesFromChirp = bufferEndGlobal - chirpGlobal;
    if (samplesFromChirp < activeMinFrameSamples) {
      return null;
    }

    // Check whether an unmistakable subsequent frame chirp has entered the search window.
    // Require high matched-filter confidence (>= 0.50) so normal payload
    // cross-correlation fluctuations (~0.28..0.33) inside an active burst do not
    // prematurely slice a valid frame.
    int? nextFrameChirpGlobal;
    for (int i = 1; i < hits.length; i++) {
      final candidate = _searchCursorGlobal + hits[i].sampleIndex;
      if (candidate >= chirpGlobal + activeMinFrameSamples &&
          hits[i].confidence >= 0.50) {
        nextFrameChirpGlobal = candidate;
        break;
      }
    }
    if (nextFrameChirpGlobal != null) {
      final cappedEnd = math.min(
        nextFrameChirpGlobal,
        chirpGlobal + maxFrameSamples,
      );
      final nextCursor = math.max(
        chirpGlobal + OfdmSynchronizer.defaultMinSeparation,
        nextFrameChirpGlobal - preChirpMargin,
      );
      return (sliceEndGlobal: cappedEnd, nextCursorGlobal: nextCursor);
    }

    // Track completed OFDM payload symbol active-band energies incrementally.
    if (_cachedBlindChirpGlobal != chirpGlobal) {
      _cachedBlindChirpGlobal = chirpGlobal;
      _cachedBlindSymbolEnergies.clear();
    }

    final payloadStartGlobal = chirpGlobal + OfdmPreamble.preambleSamples;
    final availablePayloadSamples = bufferEndGlobal - payloadStartGlobal;
    final completeSymbols = availablePayloadSamples ~/ OfdmConfig.symbolSamples;
    if (completeSymbols < minRequiredSyms) {
      return null;
    }

    final maxBlindSymbols =
        (maxFrameSamples - OfdmPreamble.preambleSamples) ~/
        OfdmConfig.symbolSamples;
    final symLimit = math.min(completeSymbols, maxBlindSymbols);

    while (_cachedBlindSymbolEnergies.length < symLimit) {
      final m = _cachedBlindSymbolEnergies.length;
      final winStartGlobal =
          payloadStartGlobal +
          m * OfdmConfig.symbolSamples +
          OfdmConfig.cpLen -
          cpBackoff;
      if (winStartGlobal + OfdmConfig.fftSize > bufferEndGlobal) {
        break;
      }
      _cachedBlindSymbolEnergies.add(
        _computeSymbolActiveEnergy(winStartGlobal),
      );
    }

    final counted = _cachedBlindSymbolEnergies.length;
    if (counted >= minRequiredSyms) {
      final refEnergy = _cachedBlindSymbolEnergies[0];

      // False-positive chirp with zero-energy payload fails fast after minimal symbols.
      if (refEnergy <= _minActiveEnergy) {
        if (counted >= minRequiredSyms + 1 || flushEndOfStream) {
          final endGlobal =
              payloadStartGlobal + minRequiredSyms * OfdmConfig.symbolSamples;
          return (sliceEndGlobal: endGlobal, nextCursorGlobal: endGlobal);
        }
        return null;
      }

      int lowEnergyRun = 0;
      for (int m = minRequiredSyms; m < counted; m++) {
        final ratio = _cachedBlindSymbolEnergies[m] / refEnergy;
        if (ratio < _hardSilenceRatio) {
          // Confirmed post-burst silence reached; stop here cleanly.
          final endGlobal = payloadStartGlobal + (m + 1) * OfdmConfig.symbolSamples;
          return (sliceEndGlobal: endGlobal, nextCursorGlobal: endGlobal);
        }
        if (ratio < _reverbCandidateRatio) {
          lowEnergyRun++;
          if (lowEnergyRun >= 2) {
            // Two consecutive reverberant/quiet tail symbols after active burst.
            final endGlobal =
                payloadStartGlobal + (m + 1) * OfdmConfig.symbolSamples;
            return (sliceEndGlobal: endGlobal, nextCursorGlobal: endGlobal);
          }
        } else {
          lowEnergyRun = 0;
        }
      }
    }

    if (samplesFromChirp >= maxFrameSamples) {
      final endGlobal = chirpGlobal + maxFrameSamples;
      return (sliceEndGlobal: endGlobal, nextCursorGlobal: endGlobal);
    }

    if (flushEndOfStream) {
      return (sliceEndGlobal: bufferEndGlobal, nextCursorGlobal: bufferEndGlobal);
    }

    return null;
  }

  void _processAvailable({required bool flushEndOfStream}) {
    while (_isRunning && !_hasTerminated) {
      final bufferEndGlobal = _baseGlobalOffset + _writePos;
      if (_searchCursorGlobal < _baseGlobalOffset) {
        _searchCursorGlobal = _baseGlobalOffset;
      }

      final searchLocalStart = _searchCursorGlobal - _baseGlobalOffset;
      final availableSearch = _writePos - searchLocalStart;
      if (availableSearch < OfdmPreamble.chirpSamples) {
        break;
      }

      final searchView = Float32List.sublistView(
        _buffer,
        searchLocalStart,
        _writePos,
      );
      final safeAdvanceGlobal =
          bufferEndGlobal -
          (OfdmPreamble.chirpSamples + OfdmSynchronizer.defaultMultipathWindow);
      final retiredLocalEnd = math.max(
        0,
        math.min(
          searchView.length - OfdmPreamble.chirpSamples + 1,
          safeAdvanceGlobal - _searchCursorGlobal,
        ),
      );
      final scanDiag = _sync.detectChirpsWithDiagnostics(
        searchView,
        threshold: detectionThreshold,
        rejectedScanEndExclusive: retiredLocalEnd,
      );
      final hits = scanDiag.detections;

      if (hits.isEmpty) {
        if (scanDiag.rejectedSubThresholdScores.isNotEmpty) {
          _rejectedChirpCount += scanDiag.rejectedSubThresholdScores.length;
          for (final score in scanDiag.rejectedSubThresholdScores) {
            if (_maxRejectedChirpConfidence == null ||
                score > _maxRejectedChirpConfidence!) {
              _maxRejectedChirpConfidence = score;
            }
          }
        }
        if (safeAdvanceGlobal > _searchCursorGlobal) {
          _searchCursorGlobal = safeAdvanceGlobal;
        }
        break;
      }

      final hit = hits.first;
      final chirpGlobal = _searchCursorGlobal + hit.sampleIndex;

      if (_lastProcessedChirpGlobal != null &&
          (chirpGlobal - _lastProcessedChirpGlobal!).abs() <
              OfdmSynchronizer.defaultMinSeparation) {
        _rejectedChirpCount++;
        _searchCursorGlobal =
            chirpGlobal + OfdmSynchronizer.defaultMinSeparation;
        continue;
      }

      final isNewChirpAnnouncement =
          _announcedChirpGlobal == null ||
          (chirpGlobal - _announcedChirpGlobal!).abs() >=
              OfdmSynchronizer.defaultMinSeparation;
      if (isNewChirpAnnouncement) {
        _announcedChirpGlobal = chirpGlobal;
        _detectedChirpCount++;
        _chirpConfidenceSum += hit.confidence;
        if (_minChirpConfidence == null ||
            hit.confidence < _minChirpConfidence!) {
          _minChirpConfidence = hit.confidence;
        }
        if (_maxChirpConfidence == null ||
            hit.confidence > _maxChirpConfidence!) {
          _maxChirpConfidence = hit.confidence;
        }
        if (!_eventController.isClosed) {
          _eventController.add(
            OfdmChirpDetectedEvent(
              globalSampleIndex: chirpGlobal,
              detection: hit,
            ),
          );
        }
      }

      late final int sliceEndGlobal;
      late final int successCursorGlobal;

      final fixedSamples = requiredFrameSamples;
      if (fixedSamples != null) {
        final samplesFromChirp = bufferEndGlobal - chirpGlobal;
        if (samplesFromChirp < fixedSamples) {
          final holdFrom = math.max(
            _baseGlobalOffset,
            chirpGlobal - preChirpMargin,
          );
          if (_searchCursorGlobal < holdFrom) {
            _searchCursorGlobal = holdFrom;
          }
          break;
        }
        sliceEndGlobal = chirpGlobal + fixedSamples;
        successCursorGlobal = sliceEndGlobal;
      } else {
        final resolved = _resolveBlindFrameBoundary(
          chirpGlobal: chirpGlobal,
          hits: hits,
          bufferEndGlobal: bufferEndGlobal,
          flushEndOfStream: flushEndOfStream,
        );
        if (resolved == null) {
          final holdFrom = math.max(
            _baseGlobalOffset,
            chirpGlobal - preChirpMargin,
          );
          if (_searchCursorGlobal < holdFrom) {
            _searchCursorGlobal = holdFrom;
          }
          break;
        }
        sliceEndGlobal = resolved.sliceEndGlobal;
        successCursorGlobal = resolved.nextCursorGlobal;
      }

      final sliceStartGlobal = math.max(
        _baseGlobalOffset,
        chirpGlobal - preChirpMargin,
      );
      final slice = Float32List.sublistView(
        _buffer,
        sliceStartGlobal - _baseGlobalOffset,
        sliceEndGlobal - _baseGlobalOffset,
      );

      try {
        final res = _modem.decodeFrame(
          slice,
          expectedPayloadLength: expectedPayloadLength,
          cpBackoff: cpBackoff,
          sampleRate: sampleRate,
          detectionThreshold: detectionThreshold,
          averageLtf: averageLtf,
          referenceAmplitude: referenceAmplitude,
          minInbandRatio: minInbandRatio,
          trackPilotPhase: trackPilotPhase,
          enablePilotChannelFallback: enablePilotChannelFallback,
          modulation: _activeModulation,
        );
        _lastProcessedChirpGlobal = chirpGlobal;
        _announcedChirpGlobal = null;
        _clearBlindCache();
        _framesDecoded++;
        _lastCfoHz = res.cfoResult.estimatedCfoHz;
        _lastResidualCfoHz = res.cfoResult.residualCfoHz;
        _lastEstimatedSnrDb = res.channelEstimate.estimatedSnrDb;
        _lastLtfInbandRatio = res.channelEstimate.inbandEnergyRatio;
        _lastEvmDb = res.constellationEvmDb;
        if (!_eventController.isClosed) {
          _eventController.add(
            OfdmFrameDecodedEvent(
              globalChirpIndex: chirpGlobal,
              result: res,
              decodedCount: _framesDecoded,
            ),
          );
        }
        _searchCursorGlobal = successCursorGlobal;
      } catch (e, st) {
        _lastProcessedChirpGlobal = chirpGlobal;
        _announcedChirpGlobal = null;
        _clearBlindCache();
        _framesFailed++;
        final stage = e is OfdmStageDecodeException
            ? e.stage
            : OfdmDecodeFailureStage.unknown;
        final isCrcFail = e is OfdmStageDecodeException && e.isCrcFailure;
        final cfoHz = e is OfdmStageDecodeException ? e.cfoHz : null;
        final resCfoHz = e is OfdmStageDecodeException ? e.residualCfoHz : null;
        final snrDb = e is OfdmStageDecodeException ? e.estimatedSnrDb : null;
        final ltfInband = e is OfdmStageDecodeException ? e.ltfInbandRatio : null;
        final payInband =
            e is OfdmStageDecodeException ? e.payloadInbandRatio : null;
        final conf = e is OfdmStageDecodeException
            ? e.chirpConfidence
            : hit.confidence;

        _lastFailureStage = stage;
        _lastFailureMessage =
            e is OfdmIntegratedException ? e.message : e.toString();
        _failureCountsByStage[stage] = (_failureCountsByStage[stage] ?? 0) + 1;
        if (isCrcFail) _crcFailureCount++;
        if (cfoHz != null) _lastCfoHz = cfoHz;
        if (resCfoHz != null) _lastResidualCfoHz = resCfoHz;
        if (snrDb != null) _lastEstimatedSnrDb = snrDb;
        if (ltfInband != null) _lastLtfInbandRatio = ltfInband;

        if (!_eventController.isClosed) {
          _eventController.add(
            OfdmFrameDecodeFailedEvent(
              globalChirpIndex: chirpGlobal,
              error: e,
              stackTrace: st,
              failedCount: _framesFailed,
              stage: stage,
              chirpConfidence: conf,
              cfoHz: cfoHz,
              residualCfoHz: resCfoHz,
              estimatedSnrDb: snrDb,
              ltfInbandRatio: ltfInband,
              payloadInbandRatio: payInband,
              isCrcFailure: isCrcFail,
            ),
          );
        }
        _searchCursorGlobal = math.min(
          sliceEndGlobal,
          chirpGlobal + OfdmSynchronizer.defaultMinSeparation,
        );
      }
    }

    final keepFrom = math.max(
      _baseGlobalOffset,
      _searchCursorGlobal - preChirpMargin,
    );
    _compactBuffer(keepFromGlobal: keepFrom, force: false);
  }

  void _compactBuffer({required int keepFromGlobal, required bool force}) {
    if (keepFromGlobal <= _baseGlobalOffset) return;
    final dropCount = math.min(_writePos, keepFromGlobal - _baseGlobalOffset);
    if (dropCount <= 0) return;
    if (!force && dropCount < _compactionThreshold) return;

    final remaining = _writePos - dropCount;
    if (remaining > 0) {
      _buffer.setRange(0, remaining, _buffer, dropCount);
    }
    _writePos = remaining;
    _baseGlobalOffset += dropCount;
  }

  Future<void> _terminate({
    required bool stoppedByCaller,
    Object? error,
  }) async {
    if (_hasTerminated) return;
    _hasTerminated = true;
    _isRunning = false;
    _clearBlindCache();

    final sub = _subscription;
    _subscription = null;
    await sub?.cancel();

    _writePos = 0;
    _buffer = Float32List(0);

    if (!_eventController.isClosed) {
      _eventController.add(
        OfdmReceiverStoppedEvent(
          stoppedByCaller: stoppedByCaller,
          totalSamplesProcessed: _totalSamplesProcessed,
          framesDecoded: _framesDecoded,
          framesFailed: _framesFailed,
          error: error,
        ),
      );
      await _eventController.close();
    }
  }
}
