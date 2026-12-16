import 'transfer_models.dart';

/// Tracks link-layer outcomes (successful packets, CRC failures, ARQ
/// retransmissions) and physical-layer SNR/EVM estimates to adaptively select a
/// chunk size across ChirpDrop's verified discrete sizes (`32, 64, 128, 256` B).
///
/// Defaults strictly preserve [TransferProtocolConstants.defaultChunkSize]
/// (`32` bytes) until sustained clean link performance justifies larger chunks,
/// and step back down immediately when channel quality degrades.
class AdaptiveChunkSelector {
  AdaptiveChunkSelector({
    this.minChunkSize = TransferProtocolConstants.defaultChunkSize,
    this.maxChunkSize = 256,
    int initialChunkSize = TransferProtocolConstants.defaultChunkSize,
    this.stepUpCleanStreak = 4,
    this.minSnrDbForStepUp = 16.0,
    this.degradeSnrDbThreshold = 11.0,
    this.maxEvmDbForStepUp = -9.0,
    this.degradeEvmDbThreshold = -5.5,
    this.snrSmoothingAlpha = 0.35,
  }) : _initialChunkSize = _resolveInitialChunkSize(
         initialChunkSize,
         minChunkSize: minChunkSize,
         maxChunkSize: maxChunkSize,
       ) {
    if (!supportedChunkSizes.contains(minChunkSize)) {
      throw ArgumentError.value(
        minChunkSize,
        'minChunkSize',
        'Must be one of $supportedChunkSizes.',
      );
    }
    if (!supportedChunkSizes.contains(maxChunkSize)) {
      throw ArgumentError.value(
        maxChunkSize,
        'maxChunkSize',
        'Must be one of $supportedChunkSizes.',
      );
    }
    if (minChunkSize > maxChunkSize) {
      throw ArgumentError(
        'minChunkSize ($minChunkSize) must be <= maxChunkSize ($maxChunkSize).',
      );
    }
    if (stepUpCleanStreak < 1) {
      throw ArgumentError.value(
        stepUpCleanStreak,
        'stepUpCleanStreak',
        'Must be >= 1.',
      );
    }
    if (degradeSnrDbThreshold > minSnrDbForStepUp) {
      throw ArgumentError(
        'degradeSnrDbThreshold ($degradeSnrDbThreshold) must be <= '
        'minSnrDbForStepUp ($minSnrDbForStepUp).',
      );
    }
    if (snrSmoothingAlpha <= 0.0 || snrSmoothingAlpha > 1.0) {
      throw ArgumentError.value(
        snrSmoothingAlpha,
        'snrSmoothingAlpha',
        'Must be in (0.0, 1.0].',
      );
    }
    _currentChunkSize = _initialChunkSize;
    _selectionHistory.add(_currentChunkSize);
  }

  /// Verified discrete OFDM chunk sizes supported by ChirpDrop 2.0
  /// (default maxChunkSize remains 256 B unless configured higher).
  static const List<int> supportedChunkSizes = <int>[
    32,
    64,
    128,
    256,
    512,
    960,
  ];

  final int minChunkSize;
  final int maxChunkSize;
  final int _initialChunkSize;
  final int stepUpCleanStreak;
  final double minSnrDbForStepUp;
  final double degradeSnrDbThreshold;
  final double maxEvmDbForStepUp;
  final double degradeEvmDbThreshold;
  final double snrSmoothingAlpha;

  late int _currentChunkSize;
  int _successfulPackets = 0;
  int _crcFailures = 0;
  int _retransmissions = 0;
  int _consecutiveCleanPackets = 0;
  double? _estimatedSnrDb;
  double? _estimatedEvmDb;
  final List<int> _selectionHistory = <int>[];

  static int _resolveInitialChunkSize(
    int initialChunkSize, {
    required int minChunkSize,
    required int maxChunkSize,
  }) {
    if (!supportedChunkSizes.contains(initialChunkSize)) {
      throw ArgumentError.value(
        initialChunkSize,
        'initialChunkSize',
        'Must be one of $supportedChunkSizes.',
      );
    }
    if (initialChunkSize < minChunkSize) return minChunkSize;
    if (initialChunkSize > maxChunkSize) return maxChunkSize;
    return initialChunkSize;
  }

  int get currentChunkSize => _currentChunkSize;
  int get successfulPackets => _successfulPackets;
  int get crcFailures => _crcFailures;
  int get retransmissions => _retransmissions;
  int get consecutiveCleanPackets => _consecutiveCleanPackets;
  double? get estimatedSnrDb => _estimatedSnrDb;
  double? get estimatedEvmDb => _estimatedEvmDb;
  List<int> get selectionHistory => List<int>.unmodifiable(_selectionHistory);

  /// Normalized link quality estimate in `[0.0, 1.0]`.
  double get channelQualityScore {
    final totalFailures = _crcFailures + _retransmissions;
    final packetScore =
        (_successfulPackets + 1.0) /
        (_successfulPackets + totalFailures * 2.5 + 1.0);
    final snr = _estimatedSnrDb;
    if (snr == null) {
      return packetScore.clamp(0.0, 1.0);
    }
    final snrScore = ((snr - 6.0) / 22.0).clamp(0.0, 1.0);
    return (0.55 * packetScore + 0.45 * snrScore).clamp(0.0, 1.0);
  }

  /// Selects the chunk size to place into outgoing `META` within configured
  /// `[minChunkSize, maxChunkSize]` bounds.
  int selectChunkSizeForTransfer() {
    return _currentChunkSize.clamp(minChunkSize, maxChunkSize);
  }

  /// Records cleanly acknowledged/decoded packet(s) with optional PHY estimates
  /// and steps up one tier when link quality is consistently strong.
  int recordSuccess({
    int count = 1,
    double? estimatedSnrDb,
    double? evmDb,
  }) {
    if (count < 1) {
      throw ArgumentError.value(count, 'count', 'Must be >= 1.');
    }
    _successfulPackets += count;
    _updatePhyEstimates(estimatedSnrDb: estimatedSnrDb, evmDb: evmDb);

    final snrDegraded =
        _estimatedSnrDb != null && _estimatedSnrDb! < degradeSnrDbThreshold;
    final evmDegraded =
        _estimatedEvmDb != null && _estimatedEvmDb! > degradeEvmDbThreshold;

    if (snrDegraded || evmDegraded) {
      _consecutiveCleanPackets = 0;
      _stepDown();
      return _currentChunkSize;
    }

    final snrHealthy =
        _estimatedSnrDb == null || _estimatedSnrDb! >= minSnrDbForStepUp;
    final evmHealthy =
        _estimatedEvmDb == null || _estimatedEvmDb! <= maxEvmDbForStepUp;

    if (!snrHealthy || !evmHealthy) {
      // Marginal channel: hold current tier without promoting.
      _consecutiveCleanPackets = 0;
      return _currentChunkSize;
    }

    _consecutiveCleanPackets += count;
    while (_consecutiveCleanPackets >= stepUpCleanStreak) {
      if (!_stepUp()) {
        _consecutiveCleanPackets = stepUpCleanStreak;
        break;
      }
      _consecutiveCleanPackets -= stepUpCleanStreak;
    }
    return _currentChunkSize;
  }

  /// Records CRC/framing/integrity failure(s) and backs off toward smaller chunks.
  int recordCrcFailure({
    int count = 1,
    double? estimatedSnrDb,
    double? evmDb,
  }) {
    if (count < 1) {
      throw ArgumentError.value(count, 'count', 'Must be >= 1.');
    }
    _crcFailures += count;
    _consecutiveCleanPackets = 0;
    _updatePhyEstimates(estimatedSnrDb: estimatedSnrDb, evmDb: evmDb);
    final steps = count > 2 ? 2 : count;
    for (int i = 0; i < steps; i++) {
      _stepDown();
    }
    return _currentChunkSize;
  }

  /// Records ARQ timeout or packet retransmission(s) and reduces chunk size.
  int recordRetransmission({
    int count = 1,
    double? estimatedSnrDb,
    double? evmDb,
  }) {
    if (count < 1) {
      throw ArgumentError.value(count, 'count', 'Must be >= 1.');
    }
    _retransmissions += count;
    _consecutiveCleanPackets = 0;
    _updatePhyEstimates(estimatedSnrDb: estimatedSnrDb, evmDb: evmDb);
    _stepDown();
    return _currentChunkSize;
  }

  /// Resets accumulated link telemetry back to initial conservative state.
  void reset() {
    _currentChunkSize = _initialChunkSize;
    _successfulPackets = 0;
    _crcFailures = 0;
    _retransmissions = 0;
    _consecutiveCleanPackets = 0;
    _estimatedSnrDb = null;
    _estimatedEvmDb = null;
    _selectionHistory
      ..clear()
      ..add(_currentChunkSize);
  }

  void _updatePhyEstimates({
    double? estimatedSnrDb,
    double? evmDb,
  }) {
    if (estimatedSnrDb != null && estimatedSnrDb.isFinite) {
      _estimatedSnrDb = _estimatedSnrDb == null
          ? estimatedSnrDb
          : snrSmoothingAlpha * estimatedSnrDb +
                (1.0 - snrSmoothingAlpha) * _estimatedSnrDb!;
    }
    if (evmDb != null && evmDb.isFinite) {
      _estimatedEvmDb = _estimatedEvmDb == null
          ? evmDb
          : snrSmoothingAlpha * evmDb +
                (1.0 - snrSmoothingAlpha) * _estimatedEvmDb!;
    }
  }

  List<int> get _allowedSizes => <int>[
    for (final s in supportedChunkSizes)
      if (s >= minChunkSize && s <= maxChunkSize) s,
  ];

  bool _stepUp() {
    final allowed = _allowedSizes;
    final idx = allowed.indexOf(_currentChunkSize);
    if (idx < 0 || idx + 1 >= allowed.length) {
      return false;
    }
    _currentChunkSize = allowed[idx + 1];
    _selectionHistory.add(_currentChunkSize);
    return true;
  }

  bool _stepDown() {
    final allowed = _allowedSizes;
    final idx = allowed.indexOf(_currentChunkSize);
    if (idx <= 0) {
      return false;
    }
    _currentChunkSize = allowed[idx - 1];
    _selectionHistory.add(_currentChunkSize);
    return true;
  }
}
