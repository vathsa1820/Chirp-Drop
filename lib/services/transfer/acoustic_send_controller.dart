import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../attachment_picker.dart';
import '../audio_models.dart';
import '../audio_service.dart';
import '../diagnostics/transfer_diagnostics.dart';
import '../live_ofdm_receiver_coordinator.dart';
import '../modem/ofdm_config.dart';
import '../modem/ofdm_integrated_modem.dart';
import '../security/chirp_crypto.dart';
import '../security/encrypted_packet_codec.dart';
import '../security/offline_pairing_service.dart';
import 'adaptive_chunk_selector.dart';
import 'file_transfer_codec.dart';
import 'file_transfer_session.dart';
import 'sha256.dart';
import 'transfer_models.dart';
import 'transfer_policy.dart';
import 'transfer_resume_store.dart';

/// Lifecycle states for live acoustic file transmission.
enum AcousticSendPhase {
  idle,
  picking,
  preparing,
  transmitting,
  resuming,
  waitingForAck,
  retransmitting,
  completed,
  cancelled,
  error,
}

/// Manages acoustic file selection, packetization (`META` + `CHUNK`s),
/// OFDM modulation, non-clipping speaker playback with configurable inter-frame
/// silence, bidirectional ARQ (`requireAck: true`), progress telemetry,
/// cancellation, and cleanup.
class AcousticSendController extends ChangeNotifier {
  AcousticSendController({
    AudioIoService Function()? audioServiceFactory,
    OfdmIntegratedModem? modem,
    Future<String?> Function()? filePicker,
    this.isExternalTxBusy,
    this.isExternalRxBusy,
    this.requireAck = true,
    this.maxRetries = 4,
    this.ackTimeout = const Duration(seconds: 6),
    this.echoGuardSeconds = 0.08,
    int? chunkSize,
    int minChunkSize = TransferProtocolConstants.defaultChunkSize,
    int maxChunkSize = 256,
    bool? useAdaptiveChunkSize,
    AdaptiveChunkSelector? chunkSelector,
    this.amplitude = OfdmConfig.defaultAmplitude,
    this.preSilenceSeconds = 0.60,
    this.chunkLeadSilenceSeconds = 0.30,
    this.interFrameSilenceSeconds = 0.22,
    this.postSilenceSeconds = 0.22,
    this.inputDeviceId,
    this.outputDeviceId,
    this.senderResumeStore,
    this.securitySession,
    this.requireEncryption = false,
    TransferPolicy? transferPolicy,
    this.capabilityTimeout,
    TransferDiagnosticsCollector? diagnosticsCollector,
  }) : transferPolicy = transferPolicy ?? TransferPolicy.conservative,
       _diagnostics = diagnosticsCollector ?? TransferDiagnosticsCollector(),
       _audioServiceFactory =
           audioServiceFactory ??
           (() => createPlatformAudioService(format: AudioFormat.ofdmDefault)),
       _modem = modem ?? OfdmIntegratedModem(),
       _filePicker = filePicker ?? AttachmentPickerService.pickDefaultFilePath,
       _pinnedChunkSize = chunkSize,
       _useAdaptiveChunkSize = useAdaptiveChunkSize ?? (chunkSize == null),
       _chunkSelector =
           chunkSelector ??
           AdaptiveChunkSelector(
             minChunkSize: minChunkSize,
             maxChunkSize: maxChunkSize,
             initialChunkSize:
                 chunkSize ?? TransferProtocolConstants.defaultChunkSize,
           ) {
    if (chunkSize != null && chunkSize < 1) {
      throw ArgumentError.value(chunkSize, 'chunkSize', 'Must be >= 1.');
    }
    if (chunkSize != null &&
        chunkSize > TransferPolicy.conservativeMaxChunkSize &&
        !this.transferPolicy.enableCapabilityNegotiation) {
      throw ArgumentError.value(
        chunkSize,
        'chunkSize',
        'Chunk sizes above ${TransferPolicy.conservativeMaxChunkSize} bytes require capability negotiation via TransferPolicy.',
      );
    }
    if (maxRetries < 0) {
      throw ArgumentError.value(maxRetries, 'maxRetries', 'Must be >= 0.');
    }
    if (ackTimeout <= Duration.zero) {
      throw ArgumentError.value(ackTimeout, 'ackTimeout', 'Must be positive.');
    }
    if (capabilityTimeout != null && capabilityTimeout! <= Duration.zero) {
      throw ArgumentError.value(
        capabilityTimeout,
        'capabilityTimeout',
        'Must be positive.',
      );
    }
    if (!amplitude.isFinite || amplitude <= 0.0 || amplitude > 1.0) {
      throw ArgumentError.value(
        amplitude,
        'amplitude',
        'Must be in (0.0, 1.0] to prevent audio clipping.',
      );
    }
    if (preSilenceSeconds < 0.0 ||
        chunkLeadSilenceSeconds < 0.0 ||
        interFrameSilenceSeconds < 0.0 ||
        postSilenceSeconds < 0.0 ||
        echoGuardSeconds < 0.0) {
      throw ArgumentError('Silence and guard durations must be non-negative.');
    }
    _selectedChunkSize = _useAdaptiveChunkSize
        ? _chunkSelector.selectChunkSizeForTransfer()
        : (_pinnedChunkSize ?? TransferProtocolConstants.defaultChunkSize);
    _activeProfile = NegotiatedTransferProfile.legacyFallback(
      requestedChunkSize: _selectedChunkSize,
      reason: 'Default conservative profile.',
    );
  }

  final AudioIoService Function() _audioServiceFactory;
  final OfdmIntegratedModem _modem;
  final Future<String?> Function() _filePicker;
  final bool Function()? isExternalTxBusy;
  final bool Function()? isExternalRxBusy;

  final bool requireAck;
  final int maxRetries;
  final Duration ackTimeout;
  final double echoGuardSeconds;
  final int? _pinnedChunkSize;
  final bool _useAdaptiveChunkSize;
  final AdaptiveChunkSelector _chunkSelector;
  final double amplitude;
  final double preSilenceSeconds;
  final double chunkLeadSilenceSeconds;
  final double interFrameSilenceSeconds;
  final double postSilenceSeconds;
  String? inputDeviceId;
  String? outputDeviceId;
  final SenderResumeStore? senderResumeStore;
  bool requireEncryption;
  PeerSecuritySession? securitySession;
  final TransferPolicy transferPolicy;
  final Duration? capabilityTimeout;
  final TransferDiagnosticsCollector _diagnostics;

  TransferDiagnosticsCollector get diagnosticsCollector => _diagnostics;
  TransferDiagnosticsSession? get sessionDiagnostics =>
      _diagnostics.currentSession;
  String? exportDiagnosticsJson({bool pretty = true}) =>
      _diagnostics.exportCurrentJson(pretty: pretty);
  String? exportDiagnosticsCsv({bool includeHeader = true}) =>
      _diagnostics.exportCurrentCsv(includeHeader: includeHeader);

  bool get isEncrypted => securitySession != null || requireEncryption;

  late NegotiatedTransferProfile _activeProfile;
  OfdmModulation get activeModulation => _activeProfile.modulation;
  TransferMode get activeTransferMode => _activeProfile.transferMode;
  int get activeAckWindow => _activeProfile.ackWindowSize;
  NegotiatedTransferProfile get activeTransferProfile => _activeProfile;

  AcousticSendPhase _phase = AcousticSendPhase.idle;
  String _statusMessage = 'Select a file to send acoustically';
  String? _fileName;
  String? _sourcePath;
  int? _activeFileId;
  int _selectedChunkSize = TransferProtocolConstants.defaultChunkSize;
  int _bytesTransmitted = 0;
  int _bytesConfirmed = 0;
  int _totalBytes = 0;
  int _sentChunks = 0;
  int _ackedChunksCount = 0;
  int _totalChunks = 0;
  int _retransmissionCount = 0;
  bool _metaSent = false;
  bool _metaAcknowledged = false;
  bool _receiverSha256Confirmed = false;
  bool _isResuming = false;
  int _resumedBaselineBytes = 0;
  String? _sha256Hex;
  String? _sessionSaltHex;
  String? _protocolMessageKey;
  String? _errorMessage;
  double _encodingDurationMs = 0.0;
  double _acousticPlaybackSeconds = 0.0;
  double _ackWaitSeconds = 0.0;
  double _retransmissionOverheadSeconds = 0.0;
  int _retransmissionOverheadBytes = 0;
  final Stopwatch _transferStopwatch = Stopwatch();
  double _finalTransferElapsedSeconds = 0.0;

  int _generation = 0;
  bool _cancelRequested = false;
  bool _disposed = false;
  AudioIoService? _activeAudioService;
  Future<void>? _activePlayFuture;
  FileTransferSenderSession? _activeSenderSession;

  AudioIoService? _ackRxAudioService;
  AudioCaptureSession? _ackCaptureSession;
  LiveOfdmReceiverCoordinator? _ackCoordinator;
  StreamSubscription<LiveOfdmReceiverEvent>? _ackSub;
  final Queue<_AckFeedback> _pendingAcks = Queue<_AckFeedback>();
  Completer<_AckFeedback?>? _ackWaiter;
  Completer<CapabilityAcceptPdu?>? _capAcceptWaiter;
  Uint8List? _pendingCapOfferNonce;
  TransferEncryptionContext? _activeCapCrypto;
  FileTransferSenderSession? _activeAckTargetSender;

  AcousticSendPhase get phase => _phase;
  bool get isBusy =>
      _phase == AcousticSendPhase.picking ||
      _phase == AcousticSendPhase.preparing ||
      _phase == AcousticSendPhase.transmitting ||
      _phase == AcousticSendPhase.resuming ||
      _phase == AcousticSendPhase.waitingForAck ||
      _phase == AcousticSendPhase.retransmitting;
  bool get isListeningForAck =>
      _ackCaptureSession != null && !(_ackCaptureSession?.isClosed ?? true);
  String get statusMessage => _statusMessage;
  String? get fileName => _fileName;
  String? get sourcePath => _sourcePath;
  int? get activeFileId => _activeFileId;
  int get chunkSize => _selectedChunkSize;
  int get selectedChunkSize => _selectedChunkSize;
  int get minChunkSize => _chunkSelector.minChunkSize;
  int get maxChunkSize => _chunkSelector.maxChunkSize;
  bool get usesAdaptiveChunkSize => _useAdaptiveChunkSize;
  AdaptiveChunkSelector get chunkSelector => _chunkSelector;
  bool get isResuming => _isResuming;
  int get remainingChunksCount =>
      (_totalChunks - _ackedChunksCount).clamp(0, _totalChunks);
  int get bytesSent => _bytesTransmitted;
  int get bytesTransmitted => _bytesTransmitted;
  int get bytesConfirmed => _bytesConfirmed;
  int get totalBytes => _totalBytes;
  int get sentChunks => _sentChunks;
  int get ackedChunksCount => _ackedChunksCount;
  int get totalChunks => _totalChunks;
  int get retransmissionCount => _retransmissionCount;
  bool get metaSent => _metaSent;
  bool get metaAcknowledged => _metaAcknowledged;
  bool get receiverSha256Confirmed => _receiverSha256Confirmed;
  String? get sha256Hex => _sha256Hex;
  String? get sessionSaltHex => _sessionSaltHex;
  String? get protocolMessageKey => _protocolMessageKey;
  String? get errorMessage => _errorMessage;
  double get encodingDurationMs => _encodingDurationMs;
  double get acousticPlaybackSeconds => _acousticPlaybackSeconds;
  double get ackWaitSeconds => _ackWaitSeconds;
  double get retransmissionOverheadSeconds => _retransmissionOverheadSeconds;
  int get retransmissionOverheadBytes => _retransmissionOverheadBytes;
  double? get estimatedChannelSnrDb => _chunkSelector.estimatedSnrDb;
  int get crcFailuresObserved => _chunkSelector.crcFailures;
  int get successfulPacketsObserved => _chunkSelector.successfulPackets;
  double get confirmedGoodputBytesPerSecond {
    final confirmed = requireAck
        ? (_isResuming
              ? (_bytesConfirmed - _resumedBaselineBytes).clamp(0, _totalBytes)
              : _bytesConfirmed)
        : _bytesTransmitted;
    if (confirmed <= 0) return 0.0;
    final elapsedSec = _transferStopwatch.isRunning
        ? _transferStopwatch.elapsedMicroseconds / 1e6
        : _finalTransferElapsedSeconds;
    if (elapsedSec <= 0.0) return 0.0;
    return confirmed / elapsedSec;
  }

  double get progress {
    if (!requireAck) {
      if (_phase == AcousticSendPhase.completed) {
        return 1.0;
      }
      if (_totalBytes <= 0) {
        return _metaSent ? 1.0 : 0.0;
      }
      return (_bytesTransmitted / _totalBytes).clamp(0.0, 1.0);
    }

    if (_phase == AcousticSendPhase.completed && _receiverSha256Confirmed) {
      return 1.0;
    }
    if (_totalBytes <= 0) {
      return _metaAcknowledged ? 0.5 : 0.0;
    }
    // Cap confirmed chunk progress at 95% until receiver confirms SHA-256.
    return ((_bytesConfirmed / _totalBytes) * 0.95).clamp(0.0, 0.95);
  }

  /// Opens the configured file picker and transmits the selected file if any.
  Future<bool> pickAndSendFile() async {
    if (_disposed || isBusy) {
      return false;
    }
    if (isExternalTxBusy?.call() ?? false) {
      _phase = AcousticSendPhase.error;
      _errorMessage = 'Wait for active GGWave text transmission to finish.';
      _statusMessage = _errorMessage!;
      _notifySafely();
      return false;
    }

    final gen = ++_generation;
    _cancelRequested = false;
    _errorMessage = null;
    _phase = AcousticSendPhase.picking;
    _statusMessage = 'Choosing a file to transmit...';
    _notifySafely();

    final String? selectedPath;
    try {
      selectedPath = await _filePicker();
    } catch (e) {
      if (_disposed || gen != _generation) return false;
      _phase = AcousticSendPhase.error;
      _errorMessage = 'File selection failed: $e';
      _statusMessage = _errorMessage!;
      _notifySafely();
      return false;
    }

    if (_disposed || gen != _generation) return false;
    if (selectedPath == null || selectedPath.trim().isEmpty) {
      _phase = AcousticSendPhase.idle;
      _statusMessage = 'File selection canceled';
      _notifySafely();
      return false;
    }

    final file = File(selectedPath);
    if (!await file.exists()) {
      if (_disposed || gen != _generation) return false;
      _phase = AcousticSendPhase.error;
      _errorMessage = 'Selected file does not exist: $selectedPath';
      _statusMessage = _errorMessage!;
      _notifySafely();
      return false;
    }

    try {
      return await _transmitFileInternal(file: file, generation: gen);
    } finally {
      if ((Platform.isAndroid || Platform.isIOS || Platform.isMacOS) &&
          file.path.contains(
            '${Platform.pathSeparator}chirpdrop_picked${Platform.pathSeparator}',
          )) {
        unawaited(AttachmentPickerService.cleanupTemporaryPath(file.path));
      }
    }
  }

  /// Streams [file] from disk and transmits its `META` + `CHUNK` frames
  /// acoustically through the speaker without buffering the entire file.
  Future<bool> sendFile(File file) async {
    if (_disposed || isBusy) {
      return false;
    }
    if (isExternalTxBusy?.call() ?? false) {
      _phase = AcousticSendPhase.error;
      _errorMessage = 'Wait for active GGWave text transmission to finish.';
      _statusMessage = _errorMessage!;
      _notifySafely();
      return false;
    }
    final gen = ++_generation;
    _cancelRequested = false;

    if (!await file.exists()) {
      if (_disposed || gen != _generation) return false;
      _phase = AcousticSendPhase.error;
      _errorMessage = 'File not found: ${file.path}';
      _statusMessage = _errorMessage!;
      _notifySafely();
      return false;
    }

    return _transmitFileInternal(file: file, generation: gen);
  }

  /// Transmits in-memory [bytes] with metadata [fileName] acoustically.
  Future<bool> sendBytes({
    required String fileName,
    required Uint8List bytes,
    int? fileId,
  }) {
    if (_disposed || isBusy) {
      return Future<bool>.value(false);
    }
    if (isExternalTxBusy?.call() ?? false) {
      _phase = AcousticSendPhase.error;
      _errorMessage = 'Wait for active GGWave text transmission to finish.';
      _statusMessage = _errorMessage!;
      _notifySafely();
      return Future<bool>.value(false);
    }
    final gen = ++_generation;
    _cancelRequested = false;
    return _transmitBytesInternal(
      fileName: fileName,
      bytes: bytes,
      fileId: fileId,
      generation: gen,
    );
  }

  /// Requests cancellation of any active transmission cleanly.
  Future<void> cancel() async {
    if (_disposed || !isBusy) {
      return;
    }
    _cancelRequested = true;
    _generation++;
    if (_transferStopwatch.isRunning) {
      _transferStopwatch.stop();
      _finalTransferElapsedSeconds =
          _transferStopwatch.elapsedMicroseconds / 1e6;
    }
    _diagnostics.markCancelled(reason: 'Transmission cancelled by caller');
    _phase = AcousticSendPhase.cancelled;
    _statusMessage =
        'Transmission cancelled ($_ackedChunksCount/$_totalChunks confirmed, $_bytesConfirmed B verified)';
    _completeAckWaiter(null);
    _notifySafely();

    final playFut = _activePlayFuture;
    if (playFut != null) {
      try {
        await playFut;
      } catch (_) {}
    }
    await _disposeActiveResources();
  }

  /// Resets state back to [AcousticSendPhase.idle] when not transmitting.
  void reset() {
    if (_disposed || isBusy) return;
    _phase = AcousticSendPhase.idle;
    _statusMessage = 'Select a file to send acoustically';
    _fileName = null;
    _sourcePath = null;
    _activeFileId = null;
    _sessionSaltHex = null;
    _protocolMessageKey = null;
    _bytesTransmitted = 0;
    _bytesConfirmed = 0;
    _totalBytes = 0;
    _sentChunks = 0;
    _ackedChunksCount = 0;
    _totalChunks = 0;
    _retransmissionCount = 0;
    _metaSent = false;
    _metaAcknowledged = false;
    _receiverSha256Confirmed = false;
    _isResuming = false;
    _resumedBaselineBytes = 0;
    _sha256Hex = null;
    _errorMessage = null;
    _encodingDurationMs = 0.0;
    _acousticPlaybackSeconds = 0.0;
    _ackWaitSeconds = 0.0;
    _retransmissionOverheadSeconds = 0.0;
    _retransmissionOverheadBytes = 0;
    _transferStopwatch
      ..stop()
      ..reset();
    _finalTransferElapsedSeconds = 0.0;
    _selectedChunkSize = _useAdaptiveChunkSize
        ? _chunkSelector.selectChunkSizeForTransfer()
        : (_pinnedChunkSize ?? TransferProtocolConstants.defaultChunkSize);
    _activeProfile = NegotiatedTransferProfile.legacyFallback(
      requestedChunkSize: _selectedChunkSize,
      reason: 'Default conservative profile.',
    );
    _notifySafely();
  }

  void _prepareTransferState({
    required String fileName,
    required String? sourcePath,
    required int totalBytes,
    required String sha256Hex,
    required int chunkSize,
    required String statusMessage,
  }) {
    _phase = AcousticSendPhase.preparing;
    _fileName = fileName;
    _sourcePath = sourcePath;
    _selectedChunkSize = chunkSize;
    _bytesTransmitted = 0;
    _bytesConfirmed = 0;
    _totalBytes = totalBytes;
    _sentChunks = 0;
    _ackedChunksCount = 0;
    _totalChunks = 0;
    _retransmissionCount = 0;
    _metaSent = false;
    _metaAcknowledged = false;
    _receiverSha256Confirmed = false;
    _isResuming = false;
    _resumedBaselineBytes = 0;
    _errorMessage = null;
    _encodingDurationMs = 0.0;
    _acousticPlaybackSeconds = 0.0;
    _ackWaitSeconds = 0.0;
    _retransmissionOverheadSeconds = 0.0;
    _retransmissionOverheadBytes = 0;
    _finalTransferElapsedSeconds = 0.0;
    _transferStopwatch
      ..stop()
      ..reset();
    _sha256Hex = sha256Hex;
    _sessionSaltHex = null;
    _protocolMessageKey = null;
    _statusMessage = statusMessage;
    _notifySafely();
  }

  ({int? effectiveFileId, int chunkSize}) _resolveTransferIdentity({
    required SenderTransferRecord? savedRecord,
    required int? requestedFileId,
  }) {
    final useSavedRecord =
        savedRecord != null &&
        (requestedFileId == null ||
            requestedFileId == savedRecord.metadata.fileId);
    final chunkSize = useSavedRecord
        ? (_pinnedChunkSize ?? savedRecord.metadata.chunkSize)
        : (_useAdaptiveChunkSize
              ? _chunkSelector.selectChunkSizeForTransfer()
              : (_pinnedChunkSize ?? TransferProtocolConstants.defaultChunkSize));
    final effectiveFileId =
        useSavedRecord ? savedRecord.metadata.fileId : requestedFileId;
    return (effectiveFileId: effectiveFileId, chunkSize: chunkSize);
  }

  Future<bool> _runSendSession({
    required FileTransferSenderSession sender,
    required String? sourcePath,
    required int generation,
    _OpenSendChannel? channel,
    bool alreadySentPreSilence = false,
  }) async {
    _activeSenderSession = sender;
    _fileName = sender.metadata.fileName;
    _activeFileId = sender.metadata.fileId;
    final salt = sender.encryptionContext?.sessionSalt;
    if (salt != null && salt.length >= 8) {
      _sessionSaltHex = ProtocolMessageKey.saltBytesToHex(salt);
      _protocolMessageKey = ProtocolMessageKey.fileFromSaltBytes(salt);
    } else {
      _sessionSaltHex = null;
      _protocolMessageKey = null;
    }
    _totalChunks = sender.metadata.chunkCount;
    try {
      senderResumeStore?.saveOutgoingMetadata(
        sender.metadata,
        sourcePath: sourcePath,
      );
    } catch (_) {}
    _diagnostics.beginSession(
      direction: TransferDirection.send,
      transferId: sender.metadata.fileId,
      expectedTotalBytes: sender.metadata.totalSize,
      selectedModulation: _activeProfile.modulation.name,
      chunkSize: sender.metadata.chunkSize,
      ackWindow: requireAck ? _activeProfile.ackWindowSize : 0,
      transferMode: requireAck
          ? _activeProfile.transferMode.name
          : 'oneWayUnacknowledged',
      isEncrypted:
          sender.encryptionContext != null ||
          requireEncryption ||
          securitySession != null,
    );
    _transferStopwatch.start();

    if (requireAck) {
      return await _transmitReliableSession(
        sender: sender,
        generation: generation,
        preopenedChannel: channel,
        alreadySentPreSilence: alreadySentPreSilence,
      );
    }
    return await _transmitOneWayLegacy(
      sender: sender,
      generation: generation,
    );
  }

  Future<bool> _handleTransferFailure(Object error, int generation) async {
    if (_transferStopwatch.isRunning) {
      _transferStopwatch.stop();
      _finalTransferElapsedSeconds =
          _transferStopwatch.elapsedMicroseconds / 1e6;
    }
    await _disposeActiveResources();
    if (_disposed || _cancelRequested || generation != _generation) {
      _diagnostics.markCancelled(reason: 'Cancelled before completion');
      return false;
    }
    _phase = AcousticSendPhase.error;
    _errorMessage = error is AudioException ? error.message : error.toString();
    if (_diagnostics.currentSession == null ||
        _diagnostics.currentSession!.outcome != TransferOutcome.inProgress) {
      _diagnostics.beginSession(
        direction: TransferDirection.send,
        transferId: _activeFileId,
        expectedTotalBytes: _totalBytes > 0 ? _totalBytes : null,
        selectedModulation: _activeProfile.modulation.name,
        chunkSize: _selectedChunkSize,
        ackWindow: requireAck ? _activeProfile.ackWindowSize : 0,
        transferMode: requireAck
            ? _activeProfile.transferMode.name
            : 'oneWayUnacknowledged',
        isEncrypted: requireEncryption || securitySession != null,
      );
    }
    _diagnostics.markFailed(reason: _errorMessage);
    _statusMessage = 'Send failed: $_errorMessage';
    _notifySafely();
    return false;
  }

  Future<bool> _transmitFileInternal({
    required File file,
    int? fileId,
    required int generation,
  }) async {
    final sanitizedName = _extractBaseName(file.path);
    _prepareTransferState(
      fileName: sanitizedName,
      sourcePath: file.path,
      totalBytes: 0,
      sha256Hex: '',
      chunkSize:
          _pinnedChunkSize ?? TransferProtocolConstants.defaultChunkSize,
      statusMessage: 'Hashing "$sanitizedName" incrementally...',
    );

    FileTransferSenderSession? sender;
    TransferEncryptionContext? txCrypto;
    try {
      if (requireEncryption && securitySession == null) {
        throw StateError(
          'Encryption requires a verified paired device session before sending.',
        );
      }
      final hashResult = await computeFileSha256Streaming(file);
      if (_disposed || _cancelRequested || generation != _generation) {
        return false;
      }
      final shaHex = formatDigestHex(hashResult.digest);
      final savedRecord = senderResumeStore?.findMatchingRecordByStats(
        fileName: sanitizedName,
        fileSize: hashResult.fileSize,
        sha256Hex: shaHex,
      );

      _OpenSendChannel? channel;
      bool negotiatedAlreadySentPreSilence = false;
      if (requireAck && transferPolicy.enableCapabilityNegotiation) {
        channel = await _openSendChannel(generation);
        if (_disposed || _cancelRequested || generation != _generation) {
          await _disposeActiveResources();
          return false;
        }
        final preferredChunk = _resolvePreferredOfferChunkSize(savedRecord);
        final negotiated = await _negotiateCapabilitiesBeforeSession(
          channel: channel,
          preferredChunkSize: preferredChunk,
          generation: generation,
        );
        if (negotiated == null ||
            _disposed ||
            _cancelRequested ||
            generation != _generation) {
          await _disposeActiveResources();
          return false;
        }
        _activeProfile = negotiated;
        channel.coord.activeModulation = _activeProfile.modulation;
        negotiatedAlreadySentPreSilence = true;
      } else {
        final fallbackIdentity = _resolveTransferIdentity(
          savedRecord: savedRecord,
          requestedFileId: fileId,
        );
        _activeProfile = NegotiatedTransferProfile.legacyFallback(
          requestedChunkSize: fallbackIdentity.chunkSize,
          reason: requireAck
              ? 'Default conservative profile.'
              : 'One-way legacy mode.',
        );
      }

      final useSavedForGeometry =
          savedRecord != null &&
          (fileId == null || fileId == savedRecord.metadata.fileId) &&
          savedRecord.metadata.chunkSize == _activeProfile.chunkSize;
      final effectiveFileId = useSavedForGeometry
          ? savedRecord.metadata.fileId
          : fileId;

      _prepareTransferState(
        fileName: sanitizedName,
        sourcePath: file.path,
        totalBytes: hashResult.fileSize,
        sha256Hex: shaHex,
        chunkSize: _activeProfile.chunkSize,
        statusMessage:
            'Packetizing "$sanitizedName" (${hashResult.fileSize} B, ${_activeProfile.chunkSize} B chunks, ${_activeProfile.modulation.label})...',
      );
      txCrypto = securitySession?.createFileTransferContext(
        requireEncrypted: requireEncryption || securitySession != null,
      );
      sender = await FileTransferSenderSession.fromFile(
        file,
        fileName: sanitizedName,
        fileId: effectiveFileId,
        chunkSize: _activeProfile.chunkSize,
        precomputedSha256Digest: hashResult.digest,
        preverifiedFileSize: hashResult.fileSize,
        preverifiedModifiedUtc: hashResult.modifiedUtc,
        encryptionContext: txCrypto,
        allowLegacyPlaintext: !requireEncryption && txCrypto == null,
      );
      return await _runSendSession(
        sender: sender,
        sourcePath: file.path,
        generation: generation,
        channel: channel,
        alreadySentPreSilence: negotiatedAlreadySentPreSilence,
      );
    } catch (e) {
      return await _handleTransferFailure(e, generation);
    } finally {
      if (identical(_activeSenderSession, sender)) {
        _activeSenderSession = null;
      }
      await sender?.close();
      txCrypto?.dispose();
    }
  }

  Future<bool> _transmitBytesInternal({
    required String fileName,
    required Uint8List bytes,
    int? fileId,
    String? sourcePath,
    required int generation,
  }) async {
    final sanitizedName = _extractBaseName(fileName);
    final shaHex = computeSha256Hex(bytes);
    final savedRecord = senderResumeStore?.findMatchingRecord(
      fileName: sanitizedName,
      fileBytes: bytes,
      sha256Hex: shaHex,
    );

    FileTransferSenderSession? sender;
    TransferEncryptionContext? txCrypto;
    try {
      if (requireEncryption && securitySession == null) {
        throw StateError(
          'Encryption requires a verified paired device session before sending.',
        );
      }

      _OpenSendChannel? channel;
      bool negotiatedAlreadySentPreSilence = false;
      if (requireAck && transferPolicy.enableCapabilityNegotiation) {
        channel = await _openSendChannel(generation);
        if (_disposed || _cancelRequested || generation != _generation) {
          await _disposeActiveResources();
          return false;
        }
        final preferredChunk = _resolvePreferredOfferChunkSize(savedRecord);
        final negotiated = await _negotiateCapabilitiesBeforeSession(
          channel: channel,
          preferredChunkSize: preferredChunk,
          generation: generation,
        );
        if (negotiated == null ||
            _disposed ||
            _cancelRequested ||
            generation != _generation) {
          await _disposeActiveResources();
          return false;
        }
        _activeProfile = negotiated;
        channel.coord.activeModulation = _activeProfile.modulation;
        negotiatedAlreadySentPreSilence = true;
      } else {
        final fallbackIdentity = _resolveTransferIdentity(
          savedRecord: savedRecord,
          requestedFileId: fileId,
        );
        _activeProfile = NegotiatedTransferProfile.legacyFallback(
          requestedChunkSize: fallbackIdentity.chunkSize,
          reason: requireAck
              ? 'Default conservative profile.'
              : 'One-way legacy mode.',
        );
      }

      final useSavedForGeometry =
          savedRecord != null &&
          (fileId == null || fileId == savedRecord.metadata.fileId) &&
          savedRecord.metadata.chunkSize == _activeProfile.chunkSize;
      final effectiveFileId = useSavedForGeometry
          ? savedRecord.metadata.fileId
          : fileId;

      _prepareTransferState(
        fileName: sanitizedName,
        sourcePath: sourcePath,
        totalBytes: bytes.length,
        sha256Hex: shaHex,
        chunkSize: _activeProfile.chunkSize,
        statusMessage:
            'Packetizing "$sanitizedName" (${bytes.length} B, ${_activeProfile.chunkSize} B chunks, ${_activeProfile.modulation.label})...',
      );

      txCrypto = securitySession?.createFileTransferContext(
        requireEncrypted: requireEncryption || securitySession != null,
      );
      sender = FileTransferSenderSession.fromFileBytes(
        fileName: sanitizedName,
        fileBytes: bytes,
        fileId: effectiveFileId,
        chunkSize: _activeProfile.chunkSize,
        encryptionContext: txCrypto,
        allowLegacyPlaintext: !requireEncryption && txCrypto == null,
      );
      return await _runSendSession(
        sender: sender,
        sourcePath: sourcePath,
        generation: generation,
        channel: channel,
        alreadySentPreSilence: negotiatedAlreadySentPreSilence,
      );
    } catch (e) {
      return await _handleTransferFailure(e, generation);
    } finally {
      if (identical(_activeSenderSession, sender)) {
        _activeSenderSession = null;
      }
      await sender?.close();
      txCrypto?.dispose();
    }
  }

  Future<bool> _transmitOneWayLegacy({
    required FileTransferSenderSession sender,
    required int generation,
  }) async {
    final metaWire = await sender.nextOutgoingWirePacketAsync();
    if (metaWire == null) {
      throw const FileTransferProtocolException(
        'Sender session produced no packets.',
      );
    }

    final swMetaEncode = Stopwatch()..start();
    final metaFrame = FileTransferCodec.encodeWirePacketToOfdmFrame(
      metaWire,
      modem: _modem,
      amplitude: amplitude,
    );
    swMetaEncode.stop();
    _encodingDurationMs += swMetaEncode.elapsedMicroseconds / 1000.0;

    if (_disposed || _cancelRequested || generation != _generation) {
      await _disposeActiveResources();
      return false;
    }

    final audio = _audioServiceFactory();
    _activeAudioService = audio;

    final preSamples = (preSilenceSeconds * OfdmConfig.sampleRate).round();
    final gapSamples =
        (interFrameSilenceSeconds * OfdmConfig.sampleRate).round();
    final postSamples = (postSilenceSeconds * OfdmConfig.sampleRate).round();
    final leadSamples =
        (chunkLeadSilenceSeconds * OfdmConfig.sampleRate).round();

    _phase = AcousticSendPhase.transmitting;
    _statusMessage =
        'Transmitting metadata for "$_fileName" (${sender.metadata.chunkCount} chunks)...';
    _notifySafely();

    final totalChunks = sender.metadata.chunkCount;
    final metaTail = totalChunks == 0 ? postSamples : gapSamples;
    final metaBuffer = _buildSafePlaybackBuffer(
      metaFrame.waveform,
      leadingSilenceSamples: preSamples,
      trailingSilenceSamples: metaTail,
    );
    await _playAndAwait(audio, metaBuffer);

    if (_disposed || _cancelRequested || generation != _generation) {
      await _disposeActiveResources();
      return false;
    }

    _metaSent = true;
    _diagnostics.recordPacketSent();
    _statusMessage = totalChunks == 0
        ? 'Sent metadata for empty file "$_fileName"'
        : 'Sent metadata; transmitting chunks (0/$totalChunks)...';
    _notifySafely();

    for (int i = 0; i < totalChunks; i++) {
      if (_disposed || _cancelRequested || generation != _generation) {
        await _disposeActiveResources();
        return false;
      }

      final chunkWire = await sender.nextOutgoingWirePacketAsync();
      if (chunkWire == null) {
        throw FileTransferProtocolException(
          'Sender session ended unexpectedly at chunk $i/$totalChunks.',
        );
      }
      final chunkLength = sender.metadata.expectedChunkLength(i);
      final swChunkEncode = Stopwatch()..start();
      final chunkFrame = FileTransferCodec.encodeWirePacketToOfdmFrame(
        chunkWire,
        modem: _modem,
        amplitude: amplitude,
      );
      swChunkEncode.stop();
      _encodingDurationMs += swChunkEncode.elapsedMicroseconds / 1000.0;

      final isLast = i == totalChunks - 1;
      final trailing = isLast ? postSamples : gapSamples;
      final chunkBuf = _buildSafePlaybackBuffer(
        chunkFrame.waveform,
        leadingSilenceSamples: leadSamples,
        trailingSilenceSamples: trailing,
      );

      _statusMessage =
          'Transmitting chunk ${i + 1}/$totalChunks ($_bytesTransmitted / $_totalBytes B)...';
      _notifySafely();

      await _playAndAwait(audio, chunkBuf);

      if (_disposed || _cancelRequested || generation != _generation) {
        await _disposeActiveResources();
        _diagnostics.markCancelled(reason: 'Cancelled during one-way send');
        return false;
      }

      _sentChunks = i + 1;
      _bytesTransmitted += chunkLength;
      _diagnostics.recordPacketSent();
      _diagnostics.setBytesTransferred(_bytesTransmitted);
      final pct = (progress * 100).round().clamp(0, 100);
      _statusMessage =
          'Sent chunk $_sentChunks/$_totalChunks ($_bytesTransmitted / $_totalBytes B, $pct%)';
      _notifySafely();
    }

    await _disposeActiveResources();
    if (_disposed || _cancelRequested || generation != _generation) {
      _diagnostics.markCancelled(reason: 'Cancelled before completion');
      return false;
    }

    if (_transferStopwatch.isRunning) {
      _transferStopwatch.stop();
      _finalTransferElapsedSeconds =
          _transferStopwatch.elapsedMicroseconds / 1e6;
    }
    _diagnostics.markCompleted(
      finalBytesTransferred: _bytesTransmitted,
      reason: 'Completed playback (one-way unacknowledged)',
    );
    _phase = AcousticSendPhase.completed;
    _statusMessage =
        'Played "$_fileName" ($_bytesTransmitted B, one-way mode)';
    _notifySafely();
    return true;
  }

  int _resolvePreferredOfferChunkSize(SenderTransferRecord? savedRecord) {
    if (savedRecord != null &&
        transferPolicy.supportsChunkSize(savedRecord.metadata.chunkSize)) {
      return savedRecord.metadata.chunkSize;
    }
    if (_pinnedChunkSize != null &&
        transferPolicy.supportsChunkSize(_pinnedChunkSize)) {
      return _pinnedChunkSize;
    }
    if (_useAdaptiveChunkSize) {
      final candidate = _chunkSelector.selectChunkSizeForTransfer();
      if (transferPolicy.supportsChunkSize(candidate)) {
        return candidate;
      }
    }
    return transferPolicy.preferredChunkSize;
  }

  Future<_OpenSendChannel> _openSendChannel(int generation) async {
    if (isExternalRxBusy?.call() ?? false) {
      throw const AudioStreamBusyException(
        'Microphone is currently busy with an active listener. Stop listening before sending with ACK.',
      );
    }

    final rxAudio = _audioServiceFactory();
    _ackRxAudioService = rxAudio;
    final hasPerm = await rxAudio.hasMicrophonePermission();
    if (!hasPerm) {
      throw const AudioPermissionException(
        'Microphone permission is required to listen for receiver ACKs.',
      );
    }
    if (_disposed || _cancelRequested || generation != _generation) {
      throw StateError('Transfer cancelled before audio capture opened.');
    }

    final capture = await rxAudio.startCapture(inputDeviceId: inputDeviceId);
    _ackCaptureSession = capture;
    if (_disposed || _cancelRequested || generation != _generation) {
      throw StateError('Transfer cancelled while opening audio capture.');
    }

    final coord = LiveOfdmReceiverCoordinator(
      expectedPayloadLength: null,
      maxBlindPayloadLength: 4096,
      modem: _modem,
      initialModulation: OfdmModulation.qpsk,
      allowAdaptiveModulation: true,
    )..inputMuted = true;
    _ackCoordinator = coord;

    _pendingAcks.clear();
    _ackSub = coord.events.listen((event) {
      if (event is OfdmFrameDecodedEvent) {
        _diagnostics.recordSignalMetrics(
          estimatedSnrDb: event.result.channelEstimate.estimatedSnrDb,
          evmDb: event.result.constellationEvmDb,
          cfoHz: event.result.cfoResult.estimatedCfoHz,
        );
        final capWaiter = _capAcceptWaiter;
        final capNonce = _pendingCapOfferNonce;
        if (capWaiter != null && !capWaiter.isCompleted && capNonce != null) {
          try {
            final pdu = FileTransferCodec.decodeTransferWirePacket(
              event.result.wireBytes,
              decryption: _activeCapCrypto,
              allowLegacyPlaintext:
                  !requireEncryption && _activeCapCrypto == null,
            );
            if (pdu is CapabilityAcceptPdu &&
                ChirpCryptoUtils.constantTimeEquals(
                  pdu.accept.echoedSessionNonce,
                  capNonce,
                )) {
              _diagnostics.recordPacketReceived();
              _capAcceptWaiter = null;
              capWaiter.complete(pdu);
              return;
            }
          } catch (_) {
            // Fall through in case this was another control frame.
          }
        }

        final targetSender = _activeAckTargetSender;
        if (targetSender == null) {
          return;
        }
        try {
          final pdu = FileTransferCodec.decodeTransferWirePacket(
            event.result.wireBytes,
            decryption: targetSender.encryptionContext,
            allowLegacyPlaintext: targetSender.allowLegacyPlaintext,
          );
          if (pdu is AckTransferPdu &&
              pdu.ack.fileId == targetSender.metadata.fileId) {
            _diagnostics.recordPacketReceived();
            _enqueueIncomingAck(
              _AckFeedback(
                ack: pdu.ack,
                estimatedSnrDb: event.result.channelEstimate.estimatedSnrDb,
                evmDb: event.result.constellationEvmDb,
              ),
            );
          }
        } catch (_) {
          // Ignore unrelated/malformed PDUs on the return channel.
        }
      } else if (event is OfdmFrameDecodeFailedEvent) {
        _diagnostics.recordDecodeFailure(isCrcFailure: event.isCrcFailure);
        _diagnostics.recordSignalMetrics(
          estimatedSnrDb: event.estimatedSnrDb,
          cfoHz: event.cfoHz,
        );
        if (event.isCrcFailure && _useAdaptiveChunkSize) {
          _chunkSelector.recordCrcFailure(
            estimatedSnrDb: event.estimatedSnrDb,
          );
        }
      }
    });
    await coord.start(capture);

    final txAudio = _audioServiceFactory();
    _activeAudioService = txAudio;
    return _OpenSendChannel(
      rxAudio: rxAudio,
      capture: capture,
      coord: coord,
      txAudio: txAudio,
    );
  }

  Future<NegotiatedTransferProfile?> _negotiateCapabilitiesBeforeSession({
    required _OpenSendChannel channel,
    required int preferredChunkSize,
    required int generation,
  }) async {
    final capCrypto = securitySession?.createFileTransferContext(
      requireEncrypted: requireEncryption || securitySession != null,
    );
    _activeCapCrypto = capCrypto;
    final offer = transferPolicy.toOffer(
      overridePreferredChunkSize: preferredChunkSize,
    );
    _pendingCapOfferNonce = offer.sessionNonce;
    final waiter = Completer<CapabilityAcceptPdu?>();
    _capAcceptWaiter = waiter;

    try {
      final offerWire = FileTransferCodec.encodeCapabilityOfferWirePacket(
        offer,
        encryption: capCrypto,
      );
      final swEncode = Stopwatch()..start();
      final offerFrame = FileTransferCodec.encodeWirePacketToOfdmFrame(
        offerWire,
        modem: _modem,
        amplitude: amplitude,
        modulation: OfdmModulation.qpsk,
      );
      swEncode.stop();
      _encodingDurationMs += swEncode.elapsedMicroseconds / 1000.0;

      final preSamples = (preSilenceSeconds * OfdmConfig.sampleRate).round();
      final tailSamples = (postSilenceSeconds * OfdmConfig.sampleRate).round();
      final buf = _buildSafePlaybackBuffer(
        offerFrame.waveform,
        leadingSilenceSamples: preSamples,
        trailingSilenceSamples: tailSamples,
      );

      _phase = AcousticSendPhase.preparing;
      _statusMessage = 'Negotiating OFDM modulation & transfer policy...';
      channel.coord.inputMuted = true;
      _notifySafely();

      final swPlay = Stopwatch()..start();
      await _playAndAwait(channel.txAudio, buf);
      swPlay.stop();
      _acousticPlaybackSeconds += swPlay.elapsedMicroseconds / 1e6;
      if (_disposed || _cancelRequested || generation != _generation) {
        return null;
      }

      if (echoGuardSeconds > 0.0) {
        await Future<void>.delayed(
          Duration(microseconds: (echoGuardSeconds * 1e6).round()),
        );
      }
      if (_disposed || _cancelRequested || generation != _generation) {
        return null;
      }

      channel.coord.inputMuted = false;
      final timeout = capabilityTimeout ?? ackTimeout;
      final swWait = Stopwatch()..start();
      final acceptPdu = await waiter.future.timeout(
        timeout,
        onTimeout: () => null,
      );
      swWait.stop();
      _ackWaitSeconds += swWait.elapsedMicroseconds / 1e6;
      channel.coord.inputMuted = true;

      if (_disposed || _cancelRequested || generation != _generation) {
        return null;
      }

      if (acceptPdu == null) {
        return NegotiatedTransferProfile.legacyFallback(
          requestedChunkSize: preferredChunkSize,
          reason:
              'Peer did not respond to CAPABILITY_OFFER; using v1 conservative profile.',
        );
      }

      return TransferNegotiator.finalizeNegotiation(
        localOffer: offer,
        remoteAccept: acceptPdu.accept,
        localPolicy: transferPolicy,
        authenticatedSession: securitySession,
      );
    } finally {
      if (identical(_capAcceptWaiter, waiter)) {
        _capAcceptWaiter = null;
      }
      _pendingCapOfferNonce = null;
      _activeCapCrypto = null;
      capCrypto?.dispose();
    }
  }

  Future<bool> _transmitReliableSession({
    required FileTransferSenderSession sender,
    required int generation,
    _OpenSendChannel? preopenedChannel,
    bool alreadySentPreSilence = false,
  }) async {
    final channel = preopenedChannel ?? await _openSendChannel(generation);
    if (_disposed || _cancelRequested || generation != _generation) {
      await _disposeActiveResources();
      return false;
    }

    _activeAckTargetSender = sender;
    channel.coord.activeModulation = _activeProfile.modulation;
    final activeMod = _activeProfile.modulation;
    final rxTxAudio = channel.txAudio;
    final coord = channel.coord;

    final preSamples = (preSilenceSeconds * OfdmConfig.sampleRate).round();
    final chunkLeadSamples =
        (chunkLeadSilenceSeconds * OfdmConfig.sampleRate).round();
    final gapSamples = math.max(
      chunkLeadSamples,
      (interFrameSilenceSeconds * OfdmConfig.sampleRate).round(),
    );
    final tailSamples = (postSilenceSeconds * OfdmConfig.sampleRate).round();
    final transmittedSeqs = <int>{};

    Future<_AckFeedback?> sendFrameAndWaitAck({
      required Uint8List wirePacket,
      required int leadingSamples,
      required String label,
      required bool isRetry,
    }) async {
      final swEncode = Stopwatch()..start();
      final frame = FileTransferCodec.encodeWirePacketToOfdmFrame(
        wirePacket,
        modem: _modem,
        amplitude: amplitude,
        modulation: activeMod,
      );
      swEncode.stop();
      _encodingDurationMs += swEncode.elapsedMicroseconds / 1000.0;

      final buf = _buildSafePlaybackBuffer(
        frame.waveform,
        leadingSilenceSamples: leadingSamples,
        trailingSilenceSamples: tailSamples,
      );
      if (isRetry) {
        _retransmissionOverheadBytes += wirePacket.length;
      }

      coord.inputMuted = true;
      _pendingAcks.clear();
      _phase = isRetry
          ? AcousticSendPhase.retransmitting
          : (_isResuming
                ? AcousticSendPhase.resuming
                : AcousticSendPhase.transmitting);
      _statusMessage = label;
      _notifySafely();

      final swPlay = Stopwatch()..start();
      _diagnostics.recordPacketSent(isRetransmission: isRetry);
      await _playAndAwait(rxTxAudio, buf);
      swPlay.stop();
      final playSec = swPlay.elapsedMicroseconds / 1e6;
      _acousticPlaybackSeconds += playSec;
      if (isRetry) {
        _retransmissionOverheadSeconds += playSec;
      }
      if (_disposed || _cancelRequested || generation != _generation) {
        return null;
      }

      if (echoGuardSeconds > 0.0) {
        await Future<void>.delayed(
          Duration(microseconds: (echoGuardSeconds * 1e6).round()),
        );
      }
      if (_disposed || _cancelRequested || generation != _generation) {
        return null;
      }

      _phase = AcousticSendPhase.waitingForAck;
      _statusMessage = 'Waiting for receiver ACK ($label)...';
      coord.inputMuted = false;
      _notifySafely();

      final swAck = Stopwatch()..start();
      final feedback = await _awaitNextAck(ackTimeout, generation);
      swAck.stop();
      final ackSec = swAck.elapsedMicroseconds / 1e6;
      _ackWaitSeconds += ackSec;
      if (isRetry) {
        _retransmissionOverheadSeconds += ackSec;
      }
      coord.inputMuted = true;
      return feedback;
    }

    Future<bool> sendMetaAndAwaitAck() async {
      for (int attempt = 0; attempt <= maxRetries; attempt++) {
        if (_disposed || _cancelRequested || generation != _generation) {
          await _disposeActiveResources();
          return false;
        }
        if (attempt > 0) {
          sender.applyAck(
            TransferAck(
              fileId: sender.metadata.fileId,
              kind: AckKind.metaMissing,
              highestContiguousSeq:
                  TransferProtocolConstants.noContiguousSequence,
              missingSequences: const [],
            ),
          );
          _retransmissionCount = sender.retransmissionCount;
        }
        final metaWire = await sender.nextOutgoingWirePacketAsync();
        if (metaWire == null) {
          throw const FileTransferProtocolException(
            'Sender session failed to emit META packet.',
          );
        }
        _metaSent = true;
        final label = attempt == 0
            ? 'META for "$_fileName" (${sender.metadata.chunkCount} chunks, $_selectedChunkSize B, ${activeMod.label})'
            : 'Retransmitting META ($attempt/$maxRetries)';
        final firstMetaLeading =
            (attempt == 0 && !alreadySentPreSilence) ? preSamples : chunkLeadSamples;
        final feedback = await sendFrameAndWaitAck(
          wirePacket: metaWire,
          leadingSamples: firstMetaLeading,
          label: label,
          isRetry: attempt > 0,
        );
        if (_disposed || _cancelRequested || generation != _generation) {
          await _disposeActiveResources();
          return false;
        }
        final ack = feedback?.ack;
        if (ack == null || ack.kind == AckKind.metaMissing) {
          _diagnostics.recordPacketLoss();
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordRetransmission(
              estimatedSnrDb: feedback?.estimatedSnrDb,
              evmDb: feedback?.evmDb,
            );
          }
          if (attempt == maxRetries) {
            throw StateError(
              'Receiver did not acknowledge META after $maxRetries retries.',
            );
          }
          continue;
        }

        if (ack.kind == AckKind.hashMismatchReject) {
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordCrcFailure(
              estimatedSnrDb: feedback?.estimatedSnrDb,
              evmDb: feedback?.evmDb,
            );
          }
          throw const FileTransferProtocolException(
            'Receiver rejected META/resume attempt due to hash or metadata mismatch.',
          );
        }

        if (_useAdaptiveChunkSize) {
          _chunkSelector.recordSuccess(
            estimatedSnrDb: feedback?.estimatedSnrDb,
            evmDb: feedback?.evmDb,
          );
        }
        sender.applyAck(ack);
        if (sender.isResuming) {
          _isResuming = true;
          _resumedBaselineBytes = sender.ackedBytes;
        }
        _syncProgressFromSender(sender, transmittedSeqs);
        if (_isResuming && !sender.isCompleted) {
          _phase = AcousticSendPhase.resuming;
          _statusMessage =
              'Resuming "$_fileName" (${sender.remainingChunkCount} remaining chunks)...';
          _notifySafely();
        }
        return true;
      }
      return false;
    }

    // 1. Transmit META and wait for META ACK.
    if (!await sendMetaAndAwaitAck()) {
      return false;
    }

    // 2. Transmit chunks using Stop-and-Wait (W=1) or Selective-Repeat (W=4/8).
    final useSelectiveRepeat =
        _activeProfile.transferMode == TransferMode.selectiveRepeat &&
        _activeProfile.ackWindowSize > 1;
    final windowSize = useSelectiveRepeat ? _activeProfile.ackWindowSize : 1;
    final chunkAttempts = <int, int>{};
    int integrityRetries = 0;

    while (!sender.isCompleted) {
      if (_disposed || _cancelRequested || generation != _generation) {
        await _disposeActiveResources();
        return false;
      }

      if (sender.isNextPendingMeta) {
        final metaWire = await sender.nextOutgoingWirePacketAsync();
        if (metaWire == null) {
          throw const FileTransferProtocolException(
            'Sender session failed to re-emit META packet.',
          );
        }
        _retransmissionCount = sender.retransmissionCount;
        final feedback = await sendFrameAndWaitAck(
          wirePacket: metaWire,
          leadingSamples: chunkLeadSamples,
          label: 'Retransmitting META after receiver integrity reset',
          isRetry: true,
        );
        final ack = feedback?.ack;
        if (ack != null) {
          sender.applyAck(ack);
          _syncProgressFromSender(sender, transmittedSeqs);
        }
        continue;
      }

      if (windowSize == 1) {
        int? seq = sender.nextPendingChunkSequence;
        if (seq == null) {
          if (sender.ackedChunkCount < sender.metadata.chunkCount) {
            sender.scheduleRetransmissions();
            seq = sender.nextPendingChunkSequence;
          } else {
            final retryFull = await _awaitFinalVerificationAck(
              sender: sender,
              coord: coord,
              ackTimeout: ackTimeout,
              generation: generation,
              transmittedSeqs: transmittedSeqs,
              chunkAttempts: chunkAttempts,
              onIntegrityRetry: () {
                integrityRetries++;
                if (integrityRetries > maxRetries) {
                  throw StateError(
                    'Receiver rejected file SHA-256 integrity after $maxRetries retries.',
                  );
                }
              },
            );
            if (_disposed || _cancelRequested || generation != _generation) {
              await _disposeActiveResources();
              return false;
            }
            if (retryFull) {
              continue;
            }
            break;
          }
        }

        if (seq == null) {
          throw StateError(
            'No pending chunk available (${sender.ackedChunkCount}/$_totalChunks confirmed) before receiver verification.',
          );
        }
        final wire = await sender.nextOutgoingWirePacketAsync();
        if (wire == null) {
          throw FileTransferProtocolException(
            'Sender session failed to emit chunk $seq.',
          );
        }
        final attempt = chunkAttempts[seq] ?? 0;
        if (transmittedSeqs.add(seq)) {
          _sentChunks = transmittedSeqs.length;
          _bytesTransmitted += sender.metadata.expectedChunkLength(seq);
        }
        _retransmissionCount = sender.retransmissionCount;

        final label = attempt == 0
            ? (_isResuming
                  ? 'Resuming remaining chunk ${seq + 1}/$_totalChunks ($remainingChunksCount left)'
                  : 'Chunk ${seq + 1}/$_totalChunks (${activeMod.label})')
            : 'Retransmitting chunk ${seq + 1}/$_totalChunks ($attempt/$maxRetries)';
        final feedback = await sendFrameAndWaitAck(
          wirePacket: wire,
          leadingSamples: chunkLeadSamples,
          label: label,
          isRetry: attempt > 0,
        );
        if (_disposed || _cancelRequested || generation != _generation) {
          await _disposeActiveResources();
          return false;
        }

        final ack = feedback?.ack;
        if (ack == null) {
          _diagnostics.recordPacketLoss();
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordRetransmission();
          }
          final nextAttempt = attempt + 1;
          if (nextAttempt > maxRetries) {
            throw StateError(
              'Chunk ${seq + 1}/$_totalChunks unacknowledged after $maxRetries retries.',
            );
          }
          chunkAttempts[seq] = nextAttempt;
          sender.scheduleChunkRetransmissionFirst(seq);
          continue;
        }

        sender.applyAck(ack);
        _syncProgressFromSender(sender, transmittedSeqs);

        if (ack.kind == AckKind.hashMismatchReject) {
          _diagnostics.recordCrcFailure();
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordCrcFailure(
              estimatedSnrDb: feedback?.estimatedSnrDb,
              evmDb: feedback?.evmDb,
            );
          }
          integrityRetries++;
          if (integrityRetries > maxRetries) {
            throw StateError(
              'Receiver rejected file SHA-256 integrity after $maxRetries retries.',
            );
          }
          transmittedSeqs.clear();
          chunkAttempts.clear();
          continue;
        }

        if (ack.kind == AckKind.metaMissing) {
          _diagnostics.recordPacketLoss();
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordRetransmission(
              estimatedSnrDb: feedback?.estimatedSnrDb,
              evmDb: feedback?.evmDb,
            );
          }
          sender.scheduleChunkRetransmissionFirst(seq);
          continue;
        }

        if (sender.isCompleted || sender.isChunkAcked(seq)) {
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordSuccess(
              estimatedSnrDb: feedback?.estimatedSnrDb,
              evmDb: feedback?.evmDb,
            );
          }
          continue;
        }

        _diagnostics.recordPacketLoss();

        if (_useAdaptiveChunkSize) {
          _chunkSelector.recordRetransmission(
            estimatedSnrDb: feedback?.estimatedSnrDb,
            evmDb: feedback?.evmDb,
          );
        }
        final nextAttempt = attempt + 1;
        if (nextAttempt > maxRetries) {
          throw StateError(
            'Chunk ${seq + 1}/$_totalChunks remained unacknowledged after $maxRetries retries.',
          );
        }
        chunkAttempts[seq] = nextAttempt;
        sender.scheduleChunkRetransmissionFirst(seq);
      } else {
        // Selective-Repeat pipelined batch of up to windowSize chunks.
        final batch = <({int seq, Uint8List wire, int attempt})>[];
        final seenInBatch = <int>{};
        while (batch.length < windowSize && !sender.isNextPendingMeta) {
          int? seq = sender.nextPendingChunkSequence;
          if (seq == null) {
            if (batch.isNotEmpty) {
              break;
            }
            if (sender.ackedChunkCount < sender.metadata.chunkCount) {
              sender.scheduleRetransmissions();
              seq = sender.nextPendingChunkSequence;
              if (seq == null) break;
            } else {
              break;
            }
          }
          if (!seenInBatch.add(seq)) {
            break;
          }
          final wire = await sender.nextOutgoingWirePacketAsync();
          if (wire == null) {
            throw FileTransferProtocolException(
              'Sender session failed to emit chunk $seq.',
            );
          }
          batch.add((seq: seq, wire: wire, attempt: chunkAttempts[seq] ?? 0));
        }

        if (batch.isEmpty) {
          if (sender.ackedChunkCount >= sender.metadata.chunkCount) {
            final retryFull = await _awaitFinalVerificationAck(
              sender: sender,
              coord: coord,
              ackTimeout: ackTimeout,
              generation: generation,
              transmittedSeqs: transmittedSeqs,
              chunkAttempts: chunkAttempts,
              onIntegrityRetry: () {
                integrityRetries++;
                if (integrityRetries > maxRetries) {
                  throw StateError(
                    'Receiver rejected file SHA-256 integrity after $maxRetries retries.',
                  );
                }
              },
            );
            if (_disposed || _cancelRequested || generation != _generation) {
              await _disposeActiveResources();
              return false;
            }
            if (retryFull) {
              continue;
            }
            break;
          }
          throw StateError(
            'No pending chunk batch available (${sender.ackedChunkCount}/$_totalChunks confirmed) before receiver verification.',
          );
        }

        bool anyRetry = false;
        final waveforms = <Float32List>[];
        for (final item in batch) {
          if (transmittedSeqs.add(item.seq)) {
            _sentChunks = transmittedSeqs.length;
            _bytesTransmitted += sender.metadata.expectedChunkLength(item.seq);
          }
          if (item.attempt > 0) {
            anyRetry = true;
            _retransmissionOverheadBytes += item.wire.length;
          }
          _diagnostics.recordPacketSent(isRetransmission: item.attempt > 0);
          final swEncode = Stopwatch()..start();
          final frame = FileTransferCodec.encodeWirePacketToOfdmFrame(
            item.wire,
            modem: _modem,
            amplitude: amplitude,
            modulation: activeMod,
          );
          swEncode.stop();
          _encodingDurationMs += swEncode.elapsedMicroseconds / 1000.0;
          waveforms.add(frame.waveform);
        }
        _retransmissionCount = sender.retransmissionCount;

        final batchBuf = _buildBatchPlaybackBuffer(
          waveforms,
          leadingSilenceSamples: chunkLeadSamples,
          interFrameGapSamples: gapSamples,
          trailingSilenceSamples: tailSamples,
        );

        final firstSeq = batch.first.seq + 1;
        final lastSeq = batch.last.seq + 1;
        final batchLabel = batch.length == 1
            ? 'Chunk $firstSeq/$_totalChunks (${activeMod.label}, SR W=$windowSize)'
            : 'Chunks $firstSeq-$lastSeq/$_totalChunks (${activeMod.label}, SR W=$windowSize)';

        coord.inputMuted = true;
        _pendingAcks.clear();
        _phase = anyRetry
            ? AcousticSendPhase.retransmitting
            : (_isResuming
                  ? AcousticSendPhase.resuming
                  : AcousticSendPhase.transmitting);
        _statusMessage = batchLabel;
        _notifySafely();

        final swPlay = Stopwatch()..start();
        await _playAndAwait(rxTxAudio, batchBuf);
        swPlay.stop();
        final playSec = swPlay.elapsedMicroseconds / 1e6;
        _acousticPlaybackSeconds += playSec;
        if (anyRetry) {
          _retransmissionOverheadSeconds += playSec;
        }
        if (_disposed || _cancelRequested || generation != _generation) {
          await _disposeActiveResources();
          return false;
        }

        if (echoGuardSeconds > 0.0) {
          await Future<void>.delayed(
            Duration(microseconds: (echoGuardSeconds * 1e6).round()),
          );
        }
        if (_disposed || _cancelRequested || generation != _generation) {
          await _disposeActiveResources();
          return false;
        }

        _phase = AcousticSendPhase.waitingForAck;
        _statusMessage = 'Waiting for batch ACK ($batchLabel)...';
        coord.inputMuted = false;
        _notifySafely();

        final swAck = Stopwatch()..start();
        final feedback = await _awaitNextAck(ackTimeout, generation);
        swAck.stop();
        final ackSec = swAck.elapsedMicroseconds / 1e6;
        _ackWaitSeconds += ackSec;
        if (anyRetry) {
          _retransmissionOverheadSeconds += ackSec;
        }
        coord.inputMuted = true;
        if (_disposed || _cancelRequested || generation != _generation) {
          await _disposeActiveResources();
          return false;
        }

        final ack = feedback?.ack;
        if (ack == null) {
          _diagnostics.recordPacketLoss(batch.length);
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordRetransmission();
          }
          for (final item in batch.reversed) {
            final nextAttempt = item.attempt + 1;
            if (nextAttempt > maxRetries) {
              throw StateError(
                'Chunk ${item.seq + 1}/$_totalChunks unacknowledged after $maxRetries retries.',
              );
            }
            chunkAttempts[item.seq] = nextAttempt;
            sender.scheduleChunkRetransmissionFirst(item.seq);
          }
          continue;
        }

        sender.applyAck(ack);
        _syncProgressFromSender(sender, transmittedSeqs);

        if (ack.kind == AckKind.hashMismatchReject) {
          _diagnostics.recordCrcFailure();
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordCrcFailure(
              estimatedSnrDb: feedback?.estimatedSnrDb,
              evmDb: feedback?.evmDb,
            );
          }
          integrityRetries++;
          if (integrityRetries > maxRetries) {
            throw StateError(
              'Receiver rejected file SHA-256 integrity after $maxRetries retries.',
            );
          }
          transmittedSeqs.clear();
          chunkAttempts.clear();
          continue;
        }

        if (ack.kind == AckKind.metaMissing) {
          _diagnostics.recordPacketLoss(batch.length);
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordRetransmission(
              estimatedSnrDb: feedback?.estimatedSnrDb,
              evmDb: feedback?.evmDb,
            );
          }
          for (final item in batch.reversed) {
            sender.scheduleChunkRetransmissionFirst(item.seq);
          }
          continue;
        }

        if (!sender.isCompleted) {
          for (final item in batch.reversed) {
            if (!sender.isChunkAcked(item.seq)) {
              _diagnostics.recordPacketLoss();
              if (_useAdaptiveChunkSize) {
                _chunkSelector.recordRetransmission(
                  estimatedSnrDb: feedback?.estimatedSnrDb,
                  evmDb: feedback?.evmDb,
                );
              }
              final nextAttempt = item.attempt + 1;
              if (nextAttempt > maxRetries) {
                throw StateError(
                  'Chunk ${item.seq + 1}/$_totalChunks remained unacknowledged after $maxRetries retries.',
                );
              }
              chunkAttempts[item.seq] = nextAttempt;
              sender.scheduleChunkRetransmissionFirst(item.seq);
            } else if (_useAdaptiveChunkSize) {
              _chunkSelector.recordSuccess(
                estimatedSnrDb: feedback?.estimatedSnrDb,
                evmDb: feedback?.evmDb,
              );
            }
          }
        } else if (_useAdaptiveChunkSize) {
          _chunkSelector.recordSuccess(
            estimatedSnrDb: feedback?.estimatedSnrDb,
            evmDb: feedback?.evmDb,
          );
        }
      }
    }

    await _disposeActiveResources();
    if (_disposed || _cancelRequested || generation != _generation) {
      _diagnostics.markCancelled(reason: 'Cancelled before completion');
      return false;
    }
    if (!sender.isCompleted) {
      throw StateError(
        'Transfer stopped before receiver SHA-256 verification (${sender.ackedChunkCount}/$_totalChunks chunks confirmed).',
      );
    }

    if (_transferStopwatch.isRunning) {
      _transferStopwatch.stop();
      _finalTransferElapsedSeconds =
          _transferStopwatch.elapsedMicroseconds / 1e6;
    }
    _receiverSha256Confirmed = true;
    _bytesConfirmed = _totalBytes;
    _ackedChunksCount = _totalChunks;
    _retransmissionCount = sender.retransmissionCount;
    _diagnostics.markCompleted(
      finalBytesTransferred: _bytesConfirmed,
      reason: 'Completed and receiver SHA-256 confirmed',
    );
    try {
      senderResumeStore?.deleteRecord(
        sha256Hex: sender.metadata.sha256Hex,
        fileName: sender.metadata.fileName,
      );
    } catch (_) {}
    _phase = AcousticSendPhase.completed;
    _statusMessage =
        'Receiver verified "$_fileName" ($_bytesConfirmed B, $_retransmissionCount retries, ${activeMod.label})';
    _notifySafely();
    return true;
  }

  void _syncProgressFromSender(
    FileTransferSenderSession sender,
    Set<int> transmittedSeqs,
  ) {
    _metaAcknowledged = sender.metaAcknowledged;
    _bytesConfirmed = sender.isCompleted ? _totalBytes : sender.ackedBytes;
    _ackedChunksCount = sender.ackedChunkCount;
    _retransmissionCount = sender.retransmissionCount;
    _diagnostics.setBytesTransferred(_bytesConfirmed);
    if (sender.isCompleted) {
      _receiverSha256Confirmed = true;
    }
    _notifySafely();
  }

  /// Waits up to a bounded [ackTimeout] for the receiver's final SHA-256
  /// [AckKind.completeVerified] or [AckKind.hashMismatchReject] feedback,
  /// tolerating trailing duplicate selective/meta ACKs queued ahead of it.
  /// Returns `true` if a hash mismatch triggered a full retransmission cycle.
  Future<bool> _awaitFinalVerificationAck({
    required FileTransferSenderSession sender,
    required LiveOfdmReceiverCoordinator coord,
    required Duration ackTimeout,
    required int generation,
    required Set<int> transmittedSeqs,
    required Map<int, int> chunkAttempts,
    required void Function() onIntegrityRetry,
  }) async {
    _phase = AcousticSendPhase.waitingForAck;
    _statusMessage = 'All chunks delivered; awaiting SHA-256 confirmation...';
    coord.inputMuted = false;
    _notifySafely();

    final swFinalAck = Stopwatch()..start();
    try {
      while (!sender.isCompleted) {
        if (_disposed || _cancelRequested || generation != _generation) {
          return false;
        }
        final remaining = ackTimeout - swFinalAck.elapsed;
        if (remaining <= Duration.zero) {
          break;
        }
        final finalFeedback = await _awaitNextAck(remaining, generation);
        if (_disposed || _cancelRequested || generation != _generation) {
          return false;
        }
        if (finalFeedback == null) {
          break;
        }
        final finalAck = finalFeedback.ack;
        sender.applyAck(finalAck);
        _syncProgressFromSender(sender, transmittedSeqs);
        if (finalAck.kind == AckKind.hashMismatchReject) {
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordCrcFailure(
              estimatedSnrDb: finalFeedback.estimatedSnrDb,
              evmDb: finalFeedback.evmDb,
            );
          }
          onIntegrityRetry();
          transmittedSeqs.clear();
          chunkAttempts.clear();
          return true;
        }
        if (sender.isCompleted) {
          if (_useAdaptiveChunkSize) {
            _chunkSelector.recordSuccess(
              estimatedSnrDb: finalFeedback.estimatedSnrDb,
              evmDb: finalFeedback.evmDb,
            );
          }
          return false;
        }
      }
    } finally {
      swFinalAck.stop();
      _ackWaitSeconds += swFinalAck.elapsedMicroseconds / 1e6;
      coord.inputMuted = true;
    }

    if (!sender.isCompleted) {
      throw StateError(
        'Timed out waiting for receiver SHA-256 verification ACK.',
      );
    }
    return false;
  }

  void _enqueueIncomingAck(_AckFeedback feedback) {
    final waiter = _ackWaiter;
    if (waiter != null && !waiter.isCompleted) {
      _ackWaiter = null;
      waiter.complete(feedback);
    } else {
      _pendingAcks.addLast(feedback);
    }
  }

  void _completeAckWaiter(_AckFeedback? value) {
    final waiter = _ackWaiter;
    _ackWaiter = null;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(value);
    }
  }

  Future<_AckFeedback?> _awaitNextAck(Duration timeout, int generation) async {
    if (_pendingAcks.isNotEmpty) {
      return _pendingAcks.removeFirst();
    }
    final completer = Completer<_AckFeedback?>();
    _ackWaiter = completer;
    try {
      return await completer.future.timeout(timeout, onTimeout: () => null);
    } finally {
      if (identical(_ackWaiter, completer)) {
        _ackWaiter = null;
      }
      if (_disposed || generation != _generation) {
        _pendingAcks.clear();
      }
    }
  }

  Float32List _buildSafePlaybackBuffer(
    Float32List waveform, {
    required int leadingSilenceSamples,
    required int trailingSilenceSamples,
  }) {
    final total =
        leadingSilenceSamples + waveform.length + trailingSilenceSamples;
    final out = Float32List(total);
    for (int i = 0; i < waveform.length; i++) {
      final v = waveform[i];
      if (!v.isFinite) {
        throw StateError('Generated TX waveform contains non-finite sample at $i.');
      }
      out[leadingSilenceSamples + i] =
          v < -1.0 ? -1.0 : (v > 1.0 ? 1.0 : v);
    }
    return out;
  }

  Float32List _buildBatchPlaybackBuffer(
    List<Float32List> waveforms, {
    required int leadingSilenceSamples,
    required int interFrameGapSamples,
    required int trailingSilenceSamples,
  }) {
    if (waveforms.isEmpty) {
      return Float32List(leadingSilenceSamples + trailingSilenceSamples);
    }
    int total = leadingSilenceSamples + trailingSilenceSamples;
    for (int w = 0; w < waveforms.length; w++) {
      total += waveforms[w].length;
      if (w + 1 < waveforms.length) {
        total += interFrameGapSamples;
      }
    }
    final out = Float32List(total);
    int cursor = leadingSilenceSamples;
    for (int w = 0; w < waveforms.length; w++) {
      final wf = waveforms[w];
      for (int i = 0; i < wf.length; i++) {
        final v = wf[i];
        if (!v.isFinite) {
          throw StateError(
            'Generated TX waveform contains non-finite sample at $i.',
          );
        }
        out[cursor + i] = v < -1.0 ? -1.0 : (v > 1.0 ? 1.0 : v);
      }
      cursor += wf.length;
      if (w + 1 < waveforms.length) {
        cursor += interFrameGapSamples;
      }
    }
    return out;
  }

  Future<void> _playAndAwait(AudioIoService audio, Float32List buffer) async {
    final sw = Stopwatch()..start();
    final fut = audio.play(buffer, outputDeviceId: outputDeviceId);
    _activePlayFuture = fut.then<void>((_) {}, onError: (_) {});
    try {
      await fut;
    } finally {
      sw.stop();
      if (!requireAck) {
        _acousticPlaybackSeconds += sw.elapsedMicroseconds / 1e6;
      }
      _activePlayFuture = null;
    }
  }

  Future<void> _disposeActiveResources() async {
    _completeAckWaiter(null);
    final capWaiter = _capAcceptWaiter;
    _capAcceptWaiter = null;
    if (capWaiter != null && !capWaiter.isCompleted) {
      capWaiter.complete(null);
    }
    _pendingCapOfferNonce = null;
    _activeCapCrypto = null;
    _activeAckTargetSender = null;
    _pendingAcks.clear();

    final playFut = _activePlayFuture;
    if (playFut != null) {
      try {
        await playFut;
      } catch (_) {}
    }

    final ackSub = _ackSub;
    final ackCoord = _ackCoordinator;
    final ackCap = _ackCaptureSession;
    final ackAudio = _ackRxAudioService;
    final txAudio = _activeAudioService;
    final senderSession = _activeSenderSession;

    _ackSub = null;
    _ackCoordinator = null;
    _ackCaptureSession = null;
    _ackRxAudioService = null;
    _activeAudioService = null;
    _activeSenderSession = null;

    await ackSub?.cancel();
    if (ackCoord != null) {
      try {
        await ackCoord.stop(stopCaptureSession: true);
      } catch (_) {}
    }
    if (ackCap != null && !ackCap.isClosed) {
      try {
        await ackCap.stop();
      } catch (_) {}
    }
    if (ackAudio != null && !ackAudio.isDisposed) {
      try {
        await ackAudio.dispose();
      } catch (_) {}
    }
    if (txAudio != null && !txAudio.isDisposed) {
      try {
        await txAudio.dispose();
      } catch (_) {}
    }
    if (senderSession != null && !senderSession.isClosed) {
      try {
        await senderSession.close();
      } catch (_) {}
    }
  }

  String _extractBaseName(String rawPath) {
    final normalized = rawPath.replaceAll('\\', '/');
    final idx = normalized.lastIndexOf('/');
    final base = idx >= 0 ? normalized.substring(idx + 1) : normalized;
    return base.isEmpty ? 'file.bin' : base;
  }

  void _notifySafely() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelRequested = true;
    _generation++;
    _completeAckWaiter(null);
    _activeSenderSession?.closeSync();
    unawaited(_disposeActiveResources());
    super.dispose();
  }
}

class _OpenSendChannel {
  const _OpenSendChannel({
    required this.rxAudio,
    required this.capture,
    required this.coord,
    required this.txAudio,
  });

  final AudioIoService rxAudio;
  final AudioCaptureSession capture;
  final LiveOfdmReceiverCoordinator coord;
  final AudioIoService txAudio;
}

class _AckFeedback {
  const _AckFeedback({
    required this.ack,
    this.estimatedSnrDb,
    this.evmDb,
  });

  final TransferAck ack;
  final double? estimatedSnrDb;
  final double? evmDb;
}
