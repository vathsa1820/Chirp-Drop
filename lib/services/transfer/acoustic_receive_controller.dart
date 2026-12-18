import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../attachment_picker.dart';
import '../audio_models.dart';
import '../audio_service.dart';
import '../diagnostics/transfer_diagnostics.dart';
import '../live_ofdm_receiver_coordinator.dart';
import '../modem/ofdm_config.dart';
import '../modem/ofdm_integrated_modem.dart';
import '../modem/ofdm_sync.dart';
import '../security/chirp_crypto.dart';
import '../security/encrypted_packet_codec.dart';
import '../security/offline_pairing_service.dart';
import '../security/secure_key_storage.dart';
import 'file_transfer_codec.dart';
import 'file_transfer_session.dart';
import 'staging_crypto.dart';
import 'transfer_models.dart';
import 'transfer_policy.dart';
import 'transfer_resume_store.dart';

/// Structured PHY/MAC diagnostics exposed by [AcousticReceiveController].
class AcousticReceiveDiagnostics {
  const AcousticReceiveDiagnostics({
    required this.phy,
    required this.decodedMetaCount,
    required this.decodedChunkCount,
    required this.inputDeviceName,
    required this.inputDeviceId,
    required this.sampleRate,
  });

  final LiveOfdmDiagnosticsSnapshot phy;
  final int decodedMetaCount;
  final int decodedChunkCount;
  final String? inputDeviceName;
  final String? inputDeviceId;
  final int sampleRate;

  int get detectedChirpCount => phy.detectedChirpCount;
  int get rejectedChirpCount => phy.rejectedChirpCount;
  double? get avgChirpConfidence => phy.avgChirpConfidence;
  double? get minChirpConfidence => phy.minChirpConfidence;
  double? get maxChirpConfidence => phy.maxChirpConfidence;
  double? get maxRejectedChirpConfidence => phy.maxRejectedChirpConfidence;
  double get inputRms => phy.inputRms;
  double get inputPeak => phy.inputPeak;
  int get clippedSampleCount => phy.clippedSampleCount;
  OfdmDecodeFailureStage? get lastFailureStage => phy.lastFailureStage;
  String? get lastFailureMessage => phy.lastFailureMessage;
  Map<OfdmDecodeFailureStage, int> get failureCountsByStage =>
      phy.failureCountsByStage;
  double? get lastCfoHz => phy.lastCfoHz;
  double? get lastEstimatedSnrDb => phy.lastEstimatedSnrDb;
  double? get lastLtfInbandRatio => phy.lastLtfInbandRatio;
  double? get lastEvmDb => phy.lastEvmDb;
  int get crcFailureCount => phy.crcFailureCount;
}

/// Completed, SHA-256 verified file persisted to local storage by [AcousticReceiveController].
@immutable
class ReceivedFileRecord {
  const ReceivedFileRecord({
    required this.fileName,
    required this.savedFilePath,
    required this.totalBytes,
    required this.sha256Hex,
    required this.completedAtUtc,
    this.sessionSaltHex,
    this.protocolMessageKey,
  });

  final String fileName;
  final String savedFilePath;
  final int totalBytes;
  final String sha256Hex;
  final DateTime completedAtUtc;
  final String? sessionSaltHex;
  final String? protocolMessageKey;
}

/// High-level UI lifecycle states for acoustic file reception.
enum AcousticReceivePhase {
  idle,
  starting,
  listening,
  receiving,
  recovering,
  resuming,
  verifying,
  interrupted,
  completed,
  recoveryFailed,
  error,
}

/// Manages the live acoustic file-reception workflow by bridging:
/// - [AudioIoService.startCapture] (48 kHz mono float32 continuous PCM)
/// - [LiveOfdmReceiverCoordinator] (blind variable-length OFDM framing)
/// - [FileTransferReceiverSession] (ordered chunk assembly + SHA-256 verification)
/// - Local disk persistence of the verified reconstructed file.
class AcousticReceiveController extends ChangeNotifier {
  AcousticReceiveController({
    AudioIoService Function()? audioServiceFactory,
    OfdmIntegratedModem? modem,
    this.synchronizer,
    this.isExternalRxBusy,
    this.isExternalTxBusy,
    this.inputDeviceId,
    this.outputDeviceId,
    this.sendAcks = true,
    this.finalAckTransmissions = 2,
    this.ackAmplitude = OfdmConfig.defaultAmplitude,
    this.ackPreSilenceSeconds = 0.30,
    this.ackPostSilenceSeconds = 0.20,
    this.ackEchoGuardSeconds = 0.08,
    Future<Directory> Function()? saveDirectoryResolver,
    this.resumeStore,
    this.maxBlindPayloadLength =
        LiveOfdmReceiverCoordinator.defaultMaxBlindPayloadLength,
    this.securitySession,
    this.requireEncryption = false,
    TransferPolicy? transferPolicy,
    this.batchAckCoalesceDelay = const Duration(milliseconds: 1800),
    TransferDiagnosticsCollector? diagnosticsCollector,
  }) : _audioServiceFactory =
           audioServiceFactory ??
           (() => createPlatformAudioService(format: AudioFormat.ofdmDefault)),
       _modem = modem ?? OfdmIntegratedModem(),
       _transferPolicy = transferPolicy ?? TransferPolicy.conservative,
       _diagnostics = diagnosticsCollector ?? TransferDiagnosticsCollector(),
       _saveDirectoryResolver =
           saveDirectoryResolver ?? defaultSaveDirectoryResolver;

  final AudioIoService Function() _audioServiceFactory;
  final OfdmIntegratedModem _modem;
  final OfdmSynchronizer? synchronizer;
  final bool Function()? isExternalRxBusy;
  final bool Function()? isExternalTxBusy;
  String? inputDeviceId;
  String? outputDeviceId;
  final bool sendAcks;
  final int finalAckTransmissions;
  final double ackAmplitude;
  final double ackPreSilenceSeconds;
  final double ackPostSilenceSeconds;
  final double ackEchoGuardSeconds;
  final Future<Directory> Function() _saveDirectoryResolver;
  final TransferResumeStore? resumeStore;
  final int maxBlindPayloadLength;
  bool requireEncryption;
  final TransferPolicy _transferPolicy;
  final Duration batchAckCoalesceDelay;
  final TransferDiagnosticsCollector _diagnostics;
  PeerSecuritySession? securitySession;

  TransferDiagnosticsCollector get diagnosticsCollector => _diagnostics;
  TransferDiagnosticsSession? get sessionDiagnostics =>
      _diagnostics.currentSession;
  String? exportDiagnosticsJson({bool pretty = true}) =>
      _diagnostics.exportCurrentJson(pretty: pretty);
  String? exportDiagnosticsCsv({bool includeHeader = true}) =>
      _diagnostics.exportCurrentCsv(includeHeader: includeHeader);

  TransferPolicy get transferPolicy => _transferPolicy;
  bool get isEncrypted => securitySession != null || requireEncryption;
  int _unauthenticatedPacketsCount = 0;
  int get unauthenticatedPacketsCount => _unauthenticatedPacketsCount;

  NegotiatedTransferProfile? _negotiatedProfile;
  NegotiatedTransferProfile? get negotiatedProfile => _negotiatedProfile;
  OfdmModulation get activeModulation =>
      _negotiatedProfile?.modulation ?? OfdmModulation.qpsk;
  TransferMode get activeTransferMode =>
      _negotiatedProfile?.transferMode ?? TransferMode.stopAndWait;
  int get activeAckWindow =>
      _negotiatedProfile?.ackWindowSize ?? TransferPolicy.conservativeAckWindow;

  AcousticReceivePhase _phase = AcousticReceivePhase.idle;
  String _statusMessage = 'Ready to listen for incoming offline files';
  String? _inputDeviceName;

  FileTransferReceiverSession? _transferSession;
  Directory? _ephemeralStagingDir;
  AudioIoService? _audioService;
  AudioIoService? _ackAudioService;
  AudioCaptureSession? _captureSession;
  LiveOfdmReceiverCoordinator? _coordinator;
  StreamSubscription<LiveOfdmReceiverEvent>? _eventSubscription;
  Future<void>? _ackWorkerFuture;
  Future<void> _ingestQueue = Future<void>.value();
  ({
    Uint8List wire,
    String kindLabel,
    int gen,
    OfdmModulation modulation,
    OfdmModulation? switchRxModulationAfter,
  })? _pendingAckJob;
  Timer? _batchAckTimer;
  int _chunksSinceLastAck = 0;
  Future<void>? _activeAckPlayFuture;
  bool _isSendingAck = false;
  int _acksSentCount = 0;
  int _ackFailuresCount = 0;
  String? _lastAckKindLabel;

  int _sessionGeneration = 0;
  bool _disposed = false;
  bool _isFinalizing = false;

  int _receivedChunks = 0;
  int _acceptedChunkBytes = 0;
  int _framesDecoded = 0;
  int _framesFailed = 0;
  int _duplicatePacketsCount = 0;
  int _corruptedPacketsCount = 0;
  int _decodedMetaCount = 0;
  int _decodedChunkCount = 0;
  int? _negotiatedChunkSize;
  final Stopwatch _receiveStopwatch = Stopwatch();
  double _finalReceiveElapsedSeconds = 0.0;
  LiveOfdmDiagnosticsSnapshot _phyDiagnostics =
      LiveOfdmDiagnosticsSnapshot.empty;

  String? _savedFilePath;
  String? _verifiedSha256Hex;
  final List<ReceivedFileRecord> _completedFiles = <ReceivedFileRecord>[];
  String? _lastErrorMessage;
  Object? _lastFrameDecodeError;
  PersistedTransferSummary? _pendingResumeSummary;
  List<PersistedTransferSummary> _recoverableTransfers =
      const <PersistedTransferSummary>[];
  bool _isResuming = false;
  bool _isCompletedFromResume = false;

  AcousticReceivePhase get phase => _phase;
  bool get isListening =>
      _phase == AcousticReceivePhase.starting ||
      _phase == AcousticReceivePhase.listening ||
      _phase == AcousticReceivePhase.receiving ||
      _phase == AcousticReceivePhase.recovering ||
      _phase == AcousticReceivePhase.resuming ||
      _phase == AcousticReceivePhase.verifying;

  String get statusMessage => _statusMessage;
  String? get inputDeviceName => _inputDeviceName;
  String? get incomingFileName =>
      _transferSession?.metadata?.fileName ??
      _pendingResumeSummary?.metadata.fileName;
  int get receivedBytes => _acceptedChunkBytes;
  int? get totalBytes =>
      _transferSession?.metadata?.totalSize ??
      _pendingResumeSummary?.metadata.totalSize;
  int get receivedChunks => _receivedChunks;
  int? get expectedChunks =>
      _transferSession?.metadata?.chunkCount ??
      _pendingResumeSummary?.metadata.chunkCount;
  int? get remainingChunksCount {
    final total = expectedChunks;
    if (total == null) return null;
    final rem = total - _receivedChunks;
    return rem < 0 ? 0 : rem;
  }
  bool get isResuming => _isResuming;
  bool get isCompletedFromResume => _isCompletedFromResume;
  List<PersistedTransferSummary> get recoverableTransfers =>
      List<PersistedTransferSummary>.unmodifiable(_recoverableTransfers);
  bool get hasResumableTransfer =>
      _recoverableTransfers.isNotEmpty ||
      _pendingResumeSummary != null ||
      (_transferSession?.metadata != null &&
          !(_transferSession?.isCompleteAndVerified ?? false) &&
          _receivedChunks > 0);
  bool get canDiscardPartialTransfer =>
      _phase == AcousticReceivePhase.interrupted ||
      _phase == AcousticReceivePhase.resuming ||
      _phase == AcousticReceivePhase.recoveryFailed ||
      (_phase != AcousticReceivePhase.completed &&
          _pendingResumeSummary != null);
  int get framesDecoded => _framesDecoded;
  int get framesFailed => _framesFailed;
  int get duplicatePacketsCount => _duplicatePacketsCount;
  int get corruptedPacketsCount => _corruptedPacketsCount;
  int get decodedMetaCount => _decodedMetaCount;
  int get decodedChunkCount => _decodedChunkCount;
  int? get negotiatedChunkSize =>
      _transferSession?.metadata?.chunkSize ?? _negotiatedChunkSize;
  int get acksSentCount => _acksSentCount;
  int get ackFailuresCount => _ackFailuresCount;
  String? get lastAckKindLabel => _lastAckKindLabel;
  bool get isSendingAck => _isSendingAck;
  double get confirmedGoodputBytesPerSecond {
    if (_acceptedChunkBytes <= 0) return 0.0;
    final elapsedSec = _receiveStopwatch.isRunning
        ? _receiveStopwatch.elapsedMicroseconds / 1e6
        : _finalReceiveElapsedSeconds;
    if (elapsedSec <= 0.0) return 0.0;
    return _acceptedChunkBytes / elapsedSec;
  }
  AcousticReceiveDiagnostics get diagnostics {
    final livePhy = _coordinator?.diagnosticsSnapshot ?? _phyDiagnostics;
    return AcousticReceiveDiagnostics(
      phy: livePhy,
      decodedMetaCount: _decodedMetaCount,
      decodedChunkCount: _decodedChunkCount,
      inputDeviceName: _inputDeviceName,
      inputDeviceId: inputDeviceId,
      sampleRate: _coordinator?.sampleRate ?? OfdmConfig.sampleRate,
    );
  }

  /// Concise multi-line diagnostic report for side-by-side PC A / PC B triage.
  String formatDiagnosticsReport() {
    final d = diagnostics;
    final phy = d.phy;
    final minConf = d.minChirpConfidence?.toStringAsFixed(3) ?? '-';
    final avgConf = d.avgChirpConfidence?.toStringAsFixed(3) ?? '-';
    final maxRej = d.maxRejectedChirpConfidence?.toStringAsFixed(3) ?? '-';
    final cfo = d.lastCfoHz != null ? '${d.lastCfoHz!.toStringAsFixed(2)} Hz' : '-';
    final snr = d.lastEstimatedSnrDb != null
        ? '${d.lastEstimatedSnrDb!.toStringAsFixed(1)} dB'
        : '-';
    final inband = d.lastLtfInbandRatio?.toStringAsFixed(3) ?? '-';
    return 'RX Device: ${d.inputDeviceName ?? "Default"} (id=${d.inputDeviceId ?? "auto"}, ${d.sampleRate} Hz mono float32)\n'
        'Input RMS/Peak: ${d.inputRms.toStringAsFixed(5)} / ${d.inputPeak.toStringAsFixed(5)} (clipped=${d.clippedSampleCount})\n'
        'Chirps: detected=${d.detectedChirpCount} (min=$minConf, avg=$avgConf), rejected=${d.rejectedChirpCount} (maxRej=$maxRej)\n'
        'Decoded PDUs: META=${d.decodedMetaCount}, CHUNK=${d.decodedChunkCount} | Bad frames=${phy.framesFailed}, CRC fails=${d.crcFailureCount}\n'
        'Signal Metrics: CFO=$cfo, SNR=$snr, LTF inband=$inband\n'
        'Last Failure: ${d.lastFailureStage?.name ?? "none"}${d.lastFailureMessage != null ? " -> ${d.lastFailureMessage}" : ""}';
  }
  String? get savedFilePath => _savedFilePath;
  String? get verifiedSha256Hex => _verifiedSha256Hex;
  List<ReceivedFileRecord> get completedFiles =>
      List<ReceivedFileRecord>.unmodifiable(_completedFiles);
  String? get lastErrorMessage => _lastErrorMessage;
  Object? get lastFrameDecodeError => _lastFrameDecodeError;

  double get progress {
    if (_phase == AcousticReceivePhase.completed) {
      return 1.0;
    }
    final total = totalBytes;
    if (total != null) {
      if (total == 0) {
        return _transferSession?.isCompleteAndVerified == true ? 1.0 : 0.0;
      }
      final raw = (_acceptedChunkBytes / total).clamp(0.0, 1.0);
      if (raw >= 1.0 && !(_transferSession?.isCompleteAndVerified ?? false)) {
        return 0.95;
      }
      return raw.clamp(0.0, 0.95);
    }
    final expChunks = expectedChunks;
    if (expChunks != null && expChunks > 0) {
      return (_receivedChunks / expChunks).clamp(0.0, 0.95);
    }
    return 0.0;
  }

  /// Resolves the default local download directory under `Downloads/ChirpDrop`
  /// on desktop hosts or app-scoped storage on Android.
  static Future<Directory> defaultSaveDirectoryResolver() async {
    if (Platform.isAndroid) {
      return PlatformStoragePaths.getAndroidReceiveDirectory();
    }
    if (Platform.isIOS || Platform.isMacOS) {
      return PlatformStoragePaths.getAppleReceiveDirectory();
    }
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    final baseDir = (home != null && home.trim().isNotEmpty)
        ? Directory('$home${Platform.pathSeparator}Downloads')
        : Directory.systemTemp;
    final target = Directory(
      '${baseDir.path}${Platform.pathSeparator}ChirpDrop',
    );
    if (!await target.exists()) {
      await target.create(recursive: true);
    }
    return target;
  }

  /// Inspects [TransferResumeStore] on startup/reopen for interrupted transfers.
  Future<void> checkForResumableTransfer() async {
    final store = resumeStore;
    if (store == null || _disposed || isListening) {
      return;
    }

    _phase = AcousticReceivePhase.recovering;
    _statusMessage = 'Checking saved partial transfers...';
    _notifySafely();

    try {
      if (store.keyStorage is! SyncSecureKeyStorage) {
        await store.prepareAllStagingKeysAsync();
      }
      final summaries = store.listRecoverableSummaries();
      if (_disposed) return;
      _resetTransferTelemetry();
      _recoverableTransfers = summaries;
      if (summaries.isEmpty) {
        _pendingResumeSummary = null;
        _phase = AcousticReceivePhase.idle;
        _statusMessage = 'Ready to listen for incoming offline files';
        _notifySafely();
        return;
      }

      final summary = summaries.first;
      _pendingResumeSummary = summary;
      _receivedChunks = summary.verifiedChunkCount;
      _acceptedChunkBytes = summary.verifiedBytes;
      _negotiatedChunkSize = summary.metadata.chunkSize;
      _lastErrorMessage = null;
      _phase = AcousticReceivePhase.interrupted;
      final multiNote = summaries.length > 1
          ? '; ${summaries.length} saved transfers'
          : '';
      final corruptNote = summary.corruptedChunkSequences.isNotEmpty
          ? ' (${summary.corruptedChunkSequences.length} corrupt chunk(s) will be re-requested)'
          : '';
      _statusMessage =
          'Interrupted "${summary.metadata.fileName}" (${summary.remainingChunkCount} remaining chunks$multiNote)$corruptNote';
      _notifySafely();
    } catch (e) {
      if (_disposed) return;
      _recoverableTransfers = const <PersistedTransferSummary>[];
      _phase = AcousticReceivePhase.recoveryFailed;
      _lastErrorMessage = e.toString();
      _statusMessage = 'Recovery failed: $_lastErrorMessage';
      _notifySafely();
    }
  }

  /// Discards an interrupted/incomplete partial transfer (or all saved partial
  /// transfers if [discardAll] is `true`) and deletes temporary files from disk.
  Future<void> discardPartialTransfer({
    PersistedTransferSummary? target,
    bool discardAll = false,
  }) async {
    if (_disposed) return;
    if (isListening || _captureSession != null) {
      _sessionGeneration++;
      await _teardownActiveSession();
    }
    final activeMeta =
        target?.metadata ??
        _transferSession?.metadata ??
        _pendingResumeSummary?.metadata;
    final store = resumeStore;
    var remaining = const <PersistedTransferSummary>[];
    if (store != null) {
      try {
        if (store.keyStorage is SyncSecureKeyStorage) {
          if (discardAll || activeMeta == null) {
            store.deleteAllCheckpoints();
          } else {
            store.deleteCheckpoint(
              fileId: activeMeta.fileId,
              sha256Hex: activeMeta.sha256Hex,
            );
            remaining = store.listRecoverableSummaries();
          }
        } else {
          if (discardAll || activeMeta == null) {
            await store.deleteAllCheckpointsAsync();
          } else {
            await store.deleteCheckpointAsync(
              fileId: activeMeta.fileId,
              sha256Hex: activeMeta.sha256Hex,
            );
            await store.prepareAllStagingKeysAsync();
            remaining = store.listRecoverableSummaries();
          }
        }
      } catch (_) {}
    }
    _resetTransferTelemetry();
    _recoverableTransfers = remaining;
    if (remaining.isNotEmpty) {
      final next = remaining.first;
      _pendingResumeSummary = next;
      _receivedChunks = next.verifiedChunkCount;
      _acceptedChunkBytes = next.verifiedBytes;
      _negotiatedChunkSize = next.metadata.chunkSize;
      _phase = AcousticReceivePhase.interrupted;
      _statusMessage =
          'Discarded previous partial transfer; "${next.metadata.fileName}" still pending (${next.remainingChunkCount} remaining chunks)';
    } else {
      _pendingResumeSummary = null;
      _phase = AcousticReceivePhase.idle;
      _statusMessage = 'Discarded incomplete transfer and temporary data';
    }
    _notifySafely();
  }

  /// Starts continuous blind acoustic reception on the platform microphone.
  Future<void> startListening({String? inputDeviceId}) async {
    if (_disposed || isListening) {
      return;
    }

    if (requireEncryption && securitySession == null) {
      _phase = AcousticReceivePhase.error;
      _lastErrorMessage =
          'Encryption is required; select or verify a paired device before listening.';
      _statusMessage = _lastErrorMessage!;
      _notifySafely();
      return;
    }

    if (isExternalRxBusy?.call() ?? false) {
      _phase = AcousticReceivePhase.error;
      _lastErrorMessage =
          'Microphone is currently busy with GGWave text listener. Stop text listening first.';
      _statusMessage = _lastErrorMessage!;
      _notifySafely();
      return;
    }

    final effectiveDeviceId = inputDeviceId ?? this.inputDeviceId;
    final gen = ++_sessionGeneration;
    _resetTransferTelemetry();
    _phase = AcousticReceivePhase.starting;
    _statusMessage = 'Initializing 48 kHz microphone capture...';
    _notifySafely();

    AudioIoService? createdAudio;
    AudioCaptureSession? startedCapture;
    LiveOfdmReceiverCoordinator? createdCoordinator;

    try {
      if (resumeStore != null &&
          resumeStore!.keyStorage is! SyncSecureKeyStorage) {
        await resumeStore!.prepareAllStagingKeysAsync();
      }
      createdAudio = _audioServiceFactory();
      final hasPermission = await createdAudio.hasMicrophonePermission();
      if (!hasPermission) {
        throw const AudioPermissionException(
          'Microphone permission is denied or no capture device is available.',
        );
      }
      if (_disposed || gen != _sessionGeneration) {
        await createdAudio.dispose();
        return;
      }

      startedCapture = await createdAudio.startCapture(
        inputDeviceId: effectiveDeviceId,
      );
      if (_disposed || gen != _sessionGeneration) {
        await startedCapture.stop();
        await createdAudio.dispose();
        return;
      }

      createdCoordinator = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: null,
        maxBlindPayloadLength: maxBlindPayloadLength,
        modem: _modem,
        synchronizer: synchronizer,
        initialModulation: OfdmModulation.qpsk,
        allowAdaptiveModulation:
            _transferPolicy.enableCapabilityNegotiation ||
            _transferPolicy.supportedModulations.contains(OfdmModulation.bpsk),
      );

      _audioService = createdAudio;
      _captureSession = startedCapture;
      _coordinator = createdCoordinator;
      _transferSession = _createReceiverSession();
      _inputDeviceName = startedCapture.device?.name;

      _eventSubscription = createdCoordinator.events.listen(
        (event) => _handleCoordinatorEvent(event, gen),
      );

      await createdCoordinator.start(startedCapture);
      if (_disposed || gen != _sessionGeneration) {
        await _teardownActiveSession();
        return;
      }

      _phase = AcousticReceivePhase.listening;
      _diagnostics.beginSession(
        direction: TransferDirection.receive,
        selectedModulation: activeModulation.name,
        ackWindow: activeAckWindow,
        transferMode: activeTransferMode.name,
        isEncrypted: requireEncryption || securitySession != null,
      );
      _statusMessage = _inputDeviceName == null
          ? 'Listening at 48 kHz mono for incoming packets...'
          : 'Listening on $_inputDeviceName (48 kHz)';
      _notifySafely();
    } catch (e) {
      await _safeCleanupStartupFailure(
        createdCoordinator,
        startedCapture,
        createdAudio,
      );
      if (_disposed || gen != _sessionGeneration) {
        return;
      }
      _phase = AcousticReceivePhase.error;
      _lastErrorMessage = _formatAudioError(e);
      _diagnostics.beginSession(
        direction: TransferDirection.receive,
        selectedModulation: activeModulation.name,
        ackWindow: activeAckWindow,
        transferMode: activeTransferMode.name,
        isEncrypted: requireEncryption || securitySession != null,
      );
      _diagnostics.markFailed(reason: _lastErrorMessage);
      _statusMessage = _lastErrorMessage!;
      _notifySafely();
    }
  }

  /// Stops active listening, stops microphone capture, and cleans up resources.
  Future<void> stopListening() async {
    if (_disposed || (!isListening && _captureSession == null)) {
      return;
    }

    _sessionGeneration++;
    final session = _transferSession;
    session?.flushAndCloseHandleSync();
    resumeStore?.flushAndCloseLogs();

    final incomplete =
        session != null &&
        !session.isCompleteAndVerified &&
        (session.metadata != null || _receivedChunks > 0);
    final store = resumeStore;
    final hasPersistedChunks =
        store != null &&
        session != null &&
        !session.isCompleteAndVerified &&
        session.metadata != null &&
        _receivedChunks > 0;

    if (hasPersistedChunks) {
      try {
        final summaries = store.listRecoverableSummaries();
        _recoverableTransfers = summaries;
        _pendingResumeSummary = summaries.isNotEmpty ? summaries.first : null;
      } catch (_) {}
    }

    if (_phase != AcousticReceivePhase.completed &&
        _phase != AcousticReceivePhase.error &&
        _phase != AcousticReceivePhase.recoveryFailed) {
      if (hasPersistedChunks) {
        final rem = session.remainingChunkCount ?? 0;
        _phase = AcousticReceivePhase.interrupted;
        _statusMessage =
            'Interrupted "${session.metadata!.fileName}" ($rem remaining chunks)';
        _diagnostics.markInterrupted(
          reason: 'Listening stopped with $rem remaining chunks',
        );
      } else {
        _phase = AcousticReceivePhase.idle;
        _statusMessage = incomplete
            ? 'Stopped incomplete transfer ($_receivedChunks/${expectedChunks ?? "?"} chunks received)'
            : 'Stopped listening';
        _diagnostics.markCancelled(
          reason: incomplete
              ? 'Stopped incomplete transfer'
              : 'Stopped listening',
        );
      }
      _notifySafely();
    }

    if (!hasPersistedChunks && !(session?.isCompleteAndVerified ?? false)) {
      session?.discardStagingSync();
    }
    await _teardownActiveSession();
    _cleanupEphemeralStagingDirSync();
  }

  FileTransferReceiverSession _createReceiverSession() {
    final store = resumeStore;
    final strictEncrypted = requireEncryption || securitySession != null;
    return FileTransferReceiverSession.diskBacked(
      autoFinalizeOnLastChunk: false,
      onEarlyChunkPromoted: store?.recordStagedChunk,
      peerSession: securitySession,
      allowLegacyPlaintext: !strictEncrypted,
      stagingEncryptionResolver: (meta) => store != null
          ? store.createSinkStagingContext(meta)
          : StagingEncryptionContext.ephemeral(metadata: meta),
      stagingFileResolver: (meta) {
        if (store != null) {
          return store.stagingPayloadFileFor(meta);
        }
        final stageDir =
            _ephemeralStagingDir ??= Directory.systemTemp.createTempSync(
              'chirpdrop_rx_stage_',
            );
        return File(
          '${stageDir.path}${Platform.pathSeparator}${TransferResumeStore.stagingPayloadFileName}',
        );
      },
    );
  }

  void _cleanupEphemeralStagingDirSync() {
    final dir = _ephemeralStagingDir;
    _ephemeralStagingDir = null;
    if (dir != null) {
      try {
        if (dir.existsSync()) {
          dir.deleteSync(recursive: true);
        }
      } catch (_) {}
    }
  }

  void _resetTransferTelemetry() {
    _transferSession?.flushAndCloseHandleSync();
    _transferSession = null;
    _cleanupEphemeralStagingDirSync();
    _isFinalizing = false;
    _receivedChunks = 0;
    _acceptedChunkBytes = 0;
    _framesDecoded = 0;
    _framesFailed = 0;
    _duplicatePacketsCount = 0;
    _corruptedPacketsCount = 0;
    _unauthenticatedPacketsCount = 0;
    _decodedMetaCount = 0;
    _decodedChunkCount = 0;
    _negotiatedChunkSize = null;
    _receiveStopwatch
      ..stop()
      ..reset();
    _finalReceiveElapsedSeconds = 0.0;
    _acksSentCount = 0;
    _ackFailuresCount = 0;
    _lastAckKindLabel = null;
    _batchAckTimer?.cancel();
    _batchAckTimer = null;
    _chunksSinceLastAck = 0;
    _negotiatedProfile = null;
    _phyDiagnostics = LiveOfdmDiagnosticsSnapshot.empty;
    _savedFilePath = null;
    _verifiedSha256Hex = null;
    _lastErrorMessage = null;
    _lastFrameDecodeError = null;
    _inputDeviceName = null;
    _isResuming = false;
    _isCompletedFromResume = false;
  }

  Future<void> _safeCleanupStartupFailure(
    LiveOfdmReceiverCoordinator? coordinator,
    AudioCaptureSession? capture,
    AudioIoService? audio,
  ) async {
    await _eventSubscription?.cancel();
    _eventSubscription = null;
    try {
      await coordinator?.stop(stopCaptureSession: true);
    } catch (_) {}
    try {
      if (capture != null && !capture.isClosed) {
        await capture.stop();
      }
    } catch (_) {}
    try {
      if (audio != null && !audio.isDisposed) {
        await audio.dispose();
      }
    } catch (_) {}
    _coordinator = null;
    _captureSession = null;
    _audioService = null;
  }

  Future<void> _teardownActiveSession() async {
    if (_receiveStopwatch.isRunning) {
      _receiveStopwatch.stop();
      _finalReceiveElapsedSeconds =
          _receiveStopwatch.elapsedMicroseconds / 1e6;
    }
    final sub = _eventSubscription;
    final coord = _coordinator;
    final cap = _captureSession;
    final audio = _audioService;
    final pendingAckPlay = _activeAckPlayFuture;
    final ackAudio = _ackAudioService;

    _eventSubscription = null;
    _coordinator = null;
    _captureSession = null;
    _audioService = null;
    _ackAudioService = null;
    _pendingAckJob = null;
    _batchAckTimer?.cancel();
    _batchAckTimer = null;
    _chunksSinceLastAck = 0;
    coord?.activeModulation = OfdmModulation.qpsk;

    await sub?.cancel();
    resumeStore?.wipeCachedSecrets();
    if (coord != null) {
      _phyDiagnostics = coord.diagnosticsSnapshot;
      try {
        await coord.stop(stopCaptureSession: true);
      } catch (_) {}
    }
    if (cap != null && !cap.isClosed) {
      try {
        await cap.stop();
      } catch (_) {}
    }
    if (audio != null && !audio.isDisposed) {
      try {
        await audio.dispose();
      } catch (_) {}
    }
    final session = _transferSession;
    if (session != null) {
      try {
        await session.flushAndCloseHandle();
      } catch (_) {}
    }
    resumeStore?.flushAndCloseLogs();
    if (pendingAckPlay != null) {
      try {
        await pendingAckPlay;
      } catch (_) {}
    }
    if (ackAudio != null && !ackAudio.isDisposed) {
      try {
        await ackAudio.dispose();
      } catch (_) {}
    }
  }

  void _handleCoordinatorEvent(LiveOfdmReceiverEvent event, int gen) {
    if (_disposed || gen != _sessionGeneration || _isFinalizing) {
      return;
    }

    final coord = _coordinator;
    if (coord != null) {
      _phyDiagnostics = coord.diagnosticsSnapshot;
    }

    switch (event) {
      case OfdmChirpDetectedEvent():
        if (_phase == AcousticReceivePhase.listening) {
          _phase = AcousticReceivePhase.receiving;
          _statusMessage = incomingFileName == null
              ? 'Detected acoustic chirp (${event.detection.confidence.toStringAsFixed(2)}); decoding...'
              : 'Receiving "$incomingFileName"...';
        }
        _notifySafely();
        return;

      case OfdmFrameDecodedEvent():
        _framesDecoded = event.decodedCount;
        _diagnostics.recordSignalMetrics(
          estimatedSnrDb: event.result.channelEstimate.estimatedSnrDb,
          evmDb: event.result.constellationEvmDb,
          cfoHz: event.result.cfoResult.estimatedCfoHz,
        );
        final payloadCopy = Uint8List.fromList(event.result.wireBytes);
        final store = resumeStore;
        if (store == null || store.keyStorage is SyncSecureKeyStorage) {
          _ingestDecodedWirePacketSync(payloadCopy, gen);
        } else {
          _ingestQueue = _ingestQueue.then(
            (_) => _ingestDecodedWirePacketAsync(payloadCopy, gen),
          );
        }
        return;

      case OfdmFrameDecodeFailedEvent():
        _framesFailed = event.failedCount;
        _lastFrameDecodeError = event.error;
        _diagnostics.recordDecodeFailure(isCrcFailure: event.isCrcFailure);
        _diagnostics.recordSignalMetrics(
          estimatedSnrDb: event.estimatedSnrDb,
          cfoHz: event.cfoHz,
        );
        final stageLabel = event.stage.name;
        if (_transferSession?.metadata == null && _receivedChunks == 0) {
          _phase = AcousticReceivePhase.listening;
          _statusMessage =
              'Bad frame #$_framesFailed [$stageLabel]; still listening...';
        } else {
          _statusMessage =
              'Bad frame #$_framesFailed [$stageLabel]; awaiting packets ($_receivedChunks/${expectedChunks ?? "?"})';
        }
        _notifySafely();
        return;

      case OfdmSignalTelemetryEvent():
        _phyDiagnostics = event.snapshot;
        _notifySafely();
        return;

      case OfdmReceiverStoppedEvent():
        if (event.error != null) {
          unawaited(_handleStreamFailure(event.error!, gen));
        } else if (isListening) {
          unawaited(_handleUnexpectedStreamEnd(gen));
        }
        return;
    }
  }

  Future<void> _ingestDecodedWirePacketAsync(Uint8List wireBytes, int gen) async {
    if (_disposed || gen != _sessionGeneration || _isFinalizing) {
      return;
    }
    final session = _transferSession;
    if (session == null) return;
    final store = resumeStore;
    if (store != null) {
      try {
        final decoded = FileTransferCodec.decodeTransferWirePacket(
          wireBytes,
          decryption: session.activeEncryptionContext,
          allowLegacyPlaintext: session.allowLegacyPlaintext,
        );
        if (decoded is MetaTransferPdu) {
          await store.prepareStagingKeyAsync(decoded.metadata);
        }
      } catch (_) {}
    }
    _ingestDecodedWirePacketSync(wireBytes, gen);
  }

  void _ingestDecodedWirePacketSync(Uint8List wireBytes, int gen) {
    if (_disposed || gen != _sessionGeneration || _isFinalizing) {
      return;
    }
    final session = _transferSession;
    if (session == null) return;

    final TransferPdu pdu;
    TransferEncryptionContext? resolvedCtx;
    try {
      resolvedCtx = session.activeEncryptionContext;
      if (session.peerSession != null && wireBytes.length > 16) {
        if (wireBytes[12] == TransferProtocolConstants.pduTypeEncryptedEnvelope) {
          resolvedCtx = session.peerSession!.resolveIncomingTransferContext(
            wireBytes,
            requireEncrypted: !session.allowLegacyPlaintext,
          );
        }
      }
      pdu = FileTransferCodec.decodeTransferWirePacket(
        wireBytes,
        decryption: resolvedCtx,
        allowLegacyPlaintext: session.allowLegacyPlaintext,
      );
      if (resolvedCtx != null &&
          pdu.isEncrypted &&
          pdu is! CapabilityOfferPdu &&
          pdu is! CapabilityAcceptPdu) {
        session.attachEncryptionContext(resolvedCtx);
      }
    } on ChirpSecurityException catch (e) {
      _corruptedPacketsCount++;
      _unauthenticatedPacketsCount++;
      _diagnostics.recordPacketLoss();
      _statusMessage =
          'Rejected unauthenticated packet (rejected=$_unauthenticatedPacketsCount): ${e.message}';
      _notifySafely();
      return;
    } catch (e) {
      _corruptedPacketsCount++;
      _diagnostics.recordDecodeFailure();
      _statusMessage =
          'Rejected corrupted transfer PDU (corrupted=$_corruptedPacketsCount)';
      _notifySafely();
      return;
    }

    if (pdu is CapabilityOfferPdu) {
      _handleCapabilityOffer(
        pdu,
        session: session,
        capCtx: pdu.isEncrypted ? resolvedCtx : null,
        gen: gen,
      );
      return;
    }
    if (pdu is CapabilityAcceptPdu) {
      // Receiver listens for incoming offers; ignore stray capability accept PDUs.
      return;
    }

    if (pdu is MetaTransferPdu) {
      final negotiated = _negotiatedProfile;
      final incomingChunk = pdu.metadata.chunkSize;
      if ((negotiated != null && incomingChunk != negotiated.chunkSize) ||
          (negotiated == null && !_transferPolicy.supportsChunkSize(incomingChunk))) {
        _corruptedPacketsCount++;
        final msg = negotiated != null
            ? 'Chunk geometry mismatch: incoming $incomingChunk B != negotiated ${negotiated.chunkSize} B.'
            : 'Unsupported unnegotiated chunk size $incomingChunk B (policy max ${_transferPolicy.maxChunkSize} B).';
        if (sendAcks) {
          final rejectAck = FileTransferCodec.encodeAckWirePacket(
            TransferAck(
              fileId: pdu.metadata.fileId,
              kind: AckKind.hashMismatchReject,
              highestContiguousSeq: TransferProtocolConstants.noContiguousSequence,
              missingSequences: const <int>[],
            ),
            encryption: session.activeEncryptionContext,
          );
          _enqueueExplicitAck(
            rejectAck,
            kindLabel: AckKind.hashMismatchReject.name,
            gen: gen,
            modulation: activeModulation,
          );
        }
        _statusMessage = msg;
        _lastErrorMessage = msg;
        _notifySafely();
        return;
      }
    }

    final res = pdu is MetaTransferPdu &&
            resumeStore != null &&
            session.metadata == null
        ? _handleIncomingMetaWithResume(session, pdu.metadata, gen)
        : session.ingestValidatedPdu(pdu);
    if (res == null) {
      return;
    }
    _duplicatePacketsCount = session.duplicatePacketsCount;
    _corruptedPacketsCount = session.corruptedPacketsCount;

    switch (res.status) {
      case PacketIngestStatus.accepted:
        if (!_receiveStopwatch.isRunning) {
          _receiveStopwatch.start();
        }
        if (pdu is MetaTransferPdu) {
          _decodedMetaCount++;
          _negotiatedChunkSize = pdu.metadata.chunkSize;
          _diagnostics.recordPacketReceived();
          _diagnostics.updateConfiguration(
            transferId: pdu.metadata.fileId,
            expectedTotalBytes: pdu.metadata.totalSize,
            chunkSize: pdu.metadata.chunkSize,
            isEncrypted:
                session.isEncrypted || requireEncryption || securitySession != null,
          );
          if (resumeStore != null) {
            try {
              resumeStore!.saveMetadata(pdu.metadata);
            } catch (_) {}
          }
        } else if (pdu is ChunkTransferPdu) {
          _decodedChunkCount++;
          _acceptedChunkBytes += pdu.chunk.data.length;
          _diagnostics.recordPacketReceived(
            acceptedPayloadBytes: pdu.chunk.data.length,
          );
          final store = resumeStore;
          if (store != null && session.metadata != null) {
            try {
              store.recordStagedChunk(session.metadata!, pdu.chunk);
            } catch (_) {}
          }
        }
        if (session.metadata != null) {
          _negotiatedChunkSize = session.metadata!.chunkSize;
        }
        _receivedChunks = res.receivedChunks;
        _phase = _isResuming
            ? AcousticReceivePhase.resuming
            : AcousticReceivePhase.receiving;

        if (session.hasAllChunks) {
          _batchAckTimer?.cancel();
          _batchAckTimer = null;
          _chunksSinceLastAck = 0;
          _isFinalizing = true;
          _phase = AcousticReceivePhase.verifying;
          _statusMessage =
              'All chunks received; verifying SHA-256 and saving file...';
          _notifySafely();
          unawaited(_finalizeDiskTransfer(session, gen));
          return;
        }

        final meta = session.metadata;
        if (meta != null) {
          final pct = (progress * 100).round().clamp(0, 100);
          final rem = session.remainingChunkCount ?? 0;
          _statusMessage = _isResuming
              ? 'Resuming "${meta.fileName}" ($rem remaining chunks, $pct%)'
              : 'Receiving "${meta.fileName}" ($_receivedChunks/${meta.chunkCount} chunks, $pct%)';
        } else {
          _statusMessage =
              'Buffered chunk #${res.sequenceNumber ?? _receivedChunks} ($_acceptedChunkBytes B); waiting for metadata...';
        }
        _notifySafely();
        if (meta != null && sendAcks) {
          if (pdu is ChunkTransferPdu && activeAckWindow > 1) {
            _chunksSinceLastAck++;
            if (_chunksSinceLastAck >= activeAckWindow) {
              _batchAckTimer?.cancel();
              _batchAckTimer = null;
              _chunksSinceLastAck = 0;
              _scheduleAckTransmission(session, gen);
            } else {
              _armBatchAckTimer(session, gen);
            }
          } else {
            _batchAckTimer?.cancel();
            _batchAckTimer = null;
            _chunksSinceLastAck = 0;
            _scheduleAckTransmission(session, gen);
          }
        }
        return;

      case PacketIngestStatus.duplicate:
        _diagnostics.recordPacketReceived();
        _statusMessage =
            'Ignored duplicate packet ($_duplicatePacketsCount dup)';
        _notifySafely();
        if (session.metadata != null && sendAcks) {
          if (pdu is ChunkTransferPdu && activeAckWindow > 1) {
            _armBatchAckTimer(session, gen);
          } else {
            _scheduleAckTransmission(session, gen);
          }
        }
        return;

      case PacketIngestStatus.corrupted:
        _diagnostics.recordDecodeFailure();
        _statusMessage =
            'Rejected corrupted packet ($_corruptedPacketsCount corrupted)';
        _notifySafely();
        return;

      case PacketIngestStatus.wrongFileId:
      case PacketIngestStatus.unexpectedPdu:
        _statusMessage = res.diagnosticMessage ?? 'Ignored unrelated packet';
        _notifySafely();
        return;

      case PacketIngestStatus.integrityFailed:
        _acceptedChunkBytes = 0;
        _receivedChunks = 0;
        final store = resumeStore;
        if (store != null && session.metadata != null) {
          try {
            if (store.keyStorage is SyncSecureKeyStorage) {
              store.deleteCheckpoint(
                fileId: session.metadata!.fileId,
                sha256Hex: session.metadata!.sha256Hex,
              );
            } else {
              unawaited(
                store.deleteCheckpointAsync(
                  fileId: session.metadata!.fileId,
                  sha256Hex: session.metadata!.sha256Hex,
                ),
              );
            }
          } catch (_) {}
        }
        _pendingResumeSummary = null;
        if (session.metadata != null && sendAcks) {
          _scheduleAckTransmission(session, gen);
        }
        unawaited(
          _handleFatalTransferError(
            res.diagnosticMessage ?? 'SHA-256 integrity verification failed.',
            gen,
          ),
        );
        return;
    }
  }

  Future<void> _finalizeDiskTransfer(
    FileTransferReceiverSession session,
    int gen,
  ) async {
    try {
      final meta = session.metadata;
      final useAsyncStreaming =
          meta != null && meta.totalSize > 1024 * 1024;
      final result = useAsyncStreaming
          ? await session.finalizeDiskTransferAsync()
          : session.finalizeDiskTransferSync();
      final completed = result.completedTransfer;
      if (!result.isCompleteAndVerified || completed == null) {
        _acceptedChunkBytes = 0;
        _receivedChunks = 0;
        final store = resumeStore;
        if (store != null && meta != null) {
          try {
            await store.deleteCheckpointAsync(
              fileId: meta.fileId,
              sha256Hex: meta.sha256Hex,
            );
          } catch (_) {}
        }
        _pendingResumeSummary = null;
        _cleanupEphemeralStagingDirSync();
        if (meta != null && sendAcks) {
          _scheduleAckTransmission(session, gen);
        }
        await _handleFatalTransferError(
          result.diagnosticMessage ?? 'SHA-256 integrity verification failed.',
          gen,
        );
        return;
      }

      if (_disposed || gen != _sessionGeneration) {
        await session.discardStaging();
        _cleanupEphemeralStagingDirSync();
        return;
      }

      final dir = await _saveDirectoryResolver();
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final targetFile = await _resolveUniqueOutputFile(
        dir,
        completed.metadata.fileName,
      );

      final stagingPath = completed.stagingFilePath;
      if (stagingPath != null) {
        await _moveFileAtomically(File(stagingPath), targetFile);
      } else {
        await targetFile.writeAsBytes(completed.bytes, flush: true);
      }

      try {
        final store = resumeStore;
        if (store != null) {
          await store.deleteCheckpointAsync(
            fileId: completed.metadata.fileId,
            sha256Hex: completed.metadata.sha256Hex,
          );
          await store.prepareAllStagingKeysAsync();
          _recoverableTransfers = store.listRecoverableSummaries();
        }
      } catch (_) {}
      _cleanupEphemeralStagingDirSync();
      _pendingResumeSummary =
          _recoverableTransfers.isNotEmpty ? _recoverableTransfers.first : null;

      final shaHex = completed.sha256Hex;
      if (sendAcks && _transferSession != null) {
        _batchAckTimer?.cancel();
        _batchAckTimer = null;
        _pendingAckJob = null;
        if (_ackWorkerFuture != null) {
          try {
            await _ackWorkerFuture;
          } catch (_) {}
        }
        final repeats = finalAckTransmissions < 1 ? 1 : finalAckTransmissions;
        final ackMod = activeModulation;
        for (int r = 0; r < repeats; r++) {
          if (_disposed || gen != _sessionGeneration) break;
          final finalWire = _transferSession!.buildAckWirePacket();
          final finalKind = _transferSession!.buildAck().kind.name;
          final sentOk = await _sendAckWireSync(
            finalWire,
            ackKindLabel: finalKind,
            gen: gen,
            modulation: ackMod,
          );
          if (!sentOk) break;
          if (r + 1 < repeats && !_disposed && gen == _sessionGeneration) {
            await Future<void>.delayed(const Duration(milliseconds: 120));
          }
        }
      }
      final activeSalt = session.activeEncryptionContext?.sessionSalt;
      await _teardownActiveSession();
      if (activeSalt != null) {
        await session.peerSession?.retireTransferSaltPersisted(activeSalt);
      }
      if (_disposed || gen != _sessionGeneration) return;

      if (_receiveStopwatch.isRunning) {
        _receiveStopwatch.stop();
        _finalReceiveElapsedSeconds =
            _receiveStopwatch.elapsedMicroseconds / 1e6;
      }
      _savedFilePath = targetFile.path;
      _verifiedSha256Hex = shaHex;
      final String? saltHex =
          (activeSalt != null && activeSalt.isNotEmpty)
              ? ProtocolMessageKey.saltBytesToHex(activeSalt)
              : null;
      final String? protoMsgKey =
          (activeSalt != null && activeSalt.length >= 8)
              ? ProtocolMessageKey.fileFromSaltBytes(activeSalt)
              : null;
      _completedFiles.add(
        ReceivedFileRecord(
          fileName: completed.metadata.fileName,
          savedFilePath: targetFile.path,
          totalBytes: completed.totalBytes,
          sha256Hex: shaHex,
          completedAtUtc: DateTime.now().toUtc(),
          sessionSaltHex: saltHex,
          protocolMessageKey: protoMsgKey,
        ),
      );
      _acceptedChunkBytes = completed.totalBytes;
      _receivedChunks = completed.metadata.chunkCount;
      _negotiatedChunkSize = completed.metadata.chunkSize;
      _diagnostics.markCompleted(
        finalBytesTransferred: completed.totalBytes,
        reason: 'Completed and SHA-256 verified',
      );
      _phase = AcousticReceivePhase.completed;
      _lastErrorMessage = null;
      _statusMessage =
          'Verified SHA-256 & saved "${completed.metadata.fileName}" (${completed.totalBytes} B)';
      _notifySafely();
    } catch (e) {
      await session.discardStaging();
      _cleanupEphemeralStagingDirSync();
      await _handleFatalTransferError(e.toString(), gen);
    }
  }

  /// Atomically renames [source] to [target] on same filesystem, or falls back
  /// to streaming 64 KiB copy into a hidden `.part` file + atomic rename when
  /// moving across different volumes/filesystems.
  Future<void> _moveFileAtomically(File source, File target) async {
    try {
      source.renameSync(target.path);
      return;
    } on FileSystemException {
      // Cross-device/volume rename failed; stream without full RAM copy.
    }
    final tmpTarget = File('${target.path}.part');
    const bufSize = 65536;
    final buf = Uint8List(bufSize);
    final inRaf = await source.open(mode: FileMode.read);
    RandomAccessFile? outRaf;
    try {
      outRaf = await tmpTarget.open(mode: FileMode.write);
      while (true) {
        final read = await inRaf.readInto(buf);
        if (read <= 0) break;
        await outRaf.writeFrom(buf, 0, read);
      }
      await outRaf.flush();
      await outRaf.close();
      outRaf = null;
    } catch (_) {
      try {
        await outRaf?.close();
      } catch (_) {}
      try {
        if (await tmpTarget.exists()) await tmpTarget.delete();
      } catch (_) {}
      rethrow;
    } finally {
      await inRaf.close();
    }
    await tmpTarget.rename(target.path);
    try {
      if (await source.exists()) await source.delete();
    } catch (_) {}
  }

  PacketIngestResult? _handleIncomingMetaWithResume(
    FileTransferReceiverSession session,
    FileTransferMetadata incomingMeta,
    int gen,
  ) {
    final store = resumeStore!;
    final lookup = store.loadForDiskResume(
      incomingMeta,
      onPrepareSink: (savedMeta, hasPriorChunks) {
        session.beginCheckpointRestore(
          metadata: savedMeta,
          markAsResumed: hasPriorChunks,
        );
      },
      onSeedChunk: (seq, chunkBytes) {
        session.restoreCheckpointChunk(seq, chunkBytes);
      },
    );
    switch (lookup.status) {
      case ResumeLookupStatus.none:
        return session.ingestValidatedPdu(
          MetaTransferPdu(
            metadata: incomingMeta,
            transportPacketId: incomingMeta.fileId,
            crc32: 0,
          ),
        );

      case ResumeLookupStatus.incompatible:
      case ResumeLookupStatus.corrupted:
        final errMsg =
            lookup.errorMessage ??
            'Incompatible or corrupted saved checkpoint for transfer #${incomingMeta.fileId}.';
        if (sendAcks) {
          final rejectAck = FileTransferCodec.encodeAckWirePacket(
            TransferAck(
              fileId: incomingMeta.fileId,
              kind: AckKind.hashMismatchReject,
              highestContiguousSeq: TransferProtocolConstants.noContiguousSequence,
              missingSequences: incomingMeta.chunkCount <= 65535
                  ? List<int>.generate(incomingMeta.chunkCount, (i) => i)
                  : const <int>[],
            ),
            encryption: session.activeEncryptionContext,
          );
          unawaited(
            _sendRejectionAndFailRecovery(rejectAck, errMsg, gen),
          );
        } else {
          unawaited(_handleRecoveryFailure(errMsg, gen));
        }
        return null;

      case ResumeLookupStatus.matched:
        _phase = AcousticReceivePhase.recovering;
        _statusMessage =
            'Recovering "${incomingMeta.fileName}" (${lookup.verifiedChunkCount}/${incomingMeta.chunkCount} verified chunks)...';
        _notifySafely();

        session.finishCheckpointRestore(finalizeNow: false);
        _decodedMetaCount++;
        _negotiatedChunkSize = incomingMeta.chunkSize;
        _acceptedChunkBytes = session.verifiedBytes;
        _receivedChunks = session.receivedChunkCount;
        _isResuming = lookup.verifiedChunkCount > 0;
        _isCompletedFromResume = lookup.verifiedChunkCount > 0;
        _pendingResumeSummary = null;
        _diagnostics.recordPacketReceived();
        _diagnostics.updateConfiguration(
          transferId: incomingMeta.fileId,
          expectedTotalBytes: incomingMeta.totalSize,
          chunkSize: incomingMeta.chunkSize,
          transferMode: _isResuming ? 'resume' : activeTransferMode.name,
          isEncrypted:
              session.isEncrypted || requireEncryption || securitySession != null,
        );
        _diagnostics.setBytesTransferred(_acceptedChunkBytes);

        if (!_receiveStopwatch.isRunning) {
          _receiveStopwatch.start();
        }
        if (session.hasAllChunks) {
          _isFinalizing = true;
          _phase = AcousticReceivePhase.verifying;
          _statusMessage =
              'All chunks recovered; verifying SHA-256 and saving file...';
          _notifySafely();
          unawaited(_finalizeDiskTransfer(session, gen));
          return null;
        }
        final rem = session.remainingChunkCount ?? 0;
        _phase = _isResuming
            ? AcousticReceivePhase.resuming
            : AcousticReceivePhase.receiving;
        _statusMessage = _isResuming
            ? 'Resuming "${incomingMeta.fileName}" ($rem remaining chunks)'
            : 'Receiving "${incomingMeta.fileName}" ($_receivedChunks/${incomingMeta.chunkCount} chunks)';
        _notifySafely();
        if (sendAcks) {
          _scheduleAckTransmission(session, gen);
        }
        return null;
    }
  }

  Future<void> _sendRejectionAndFailRecovery(
    Uint8List rejectAckWire,
    String errMsg,
    int gen,
  ) async {
    try {
      await _sendAckWireSync(
        rejectAckWire,
        ackKindLabel: AckKind.hashMismatchReject.name,
        gen: gen,
      );
    } catch (_) {}
    await _handleRecoveryFailure(errMsg, gen);
  }

  Future<void> _handleRecoveryFailure(String message, int gen) async {
    _sessionGeneration++;
    await _teardownActiveSession();
    if (_disposed) return;
    _phase = AcousticReceivePhase.recoveryFailed;
    _lastErrorMessage = message;
    _statusMessage = 'Recovery failed: $message';
    _notifySafely();
  }

  void _handleCapabilityOffer(
    CapabilityOfferPdu pdu, {
    required FileTransferReceiverSession session,
    required TransferEncryptionContext? capCtx,
    required int gen,
  }) {
    if (requireEncryption && securitySession != null && !pdu.isEncrypted) {
      _corruptedPacketsCount++;
      _unauthenticatedPacketsCount++;
      return;
    }

    final negotiated = TransferNegotiator.negotiateOffer(
      offer: pdu.offer,
      localPolicy: _transferPolicy,
      authenticatedSession: securitySession,
    );
    _negotiatedProfile = negotiated.profile;
    _chunksSinceLastAck = 0;
    _batchAckTimer?.cancel();
    _batchAckTimer = null;
    _diagnostics.recordPacketReceived();
    _diagnostics.updateConfiguration(
      selectedModulation: negotiated.profile.modulation.name,
      chunkSize: negotiated.profile.chunkSize,
      ackWindow: negotiated.profile.ackWindowSize,
      transferMode: negotiated.profile.transferMode.name,
      isEncrypted:
          pdu.isEncrypted || requireEncryption || securitySession != null,
    );

    _statusMessage =
        'Negotiated ${negotiated.profile.modulation.label} • '
        '${negotiated.profile.chunkSize} B • ${negotiated.profile.transferMode.label} '
        '(W=${negotiated.profile.ackWindowSize})';
    _notifySafely();

    if (sendAcks) {
      final acceptWire = FileTransferCodec.encodeCapabilityAcceptWirePacket(
        negotiated.accept,
        encryption: capCtx,
      );
      _enqueueExplicitAck(
        acceptWire,
        kindLabel: 'capabilityAccept',
        gen: gen,
        modulation: OfdmModulation.qpsk,
        switchRxModulationAfter: negotiated.profile.modulation,
      );
    } else {
      _coordinator?.activeModulation = negotiated.profile.modulation;
    }
  }

  void _armBatchAckTimer(FileTransferReceiverSession session, int gen) {
    _batchAckTimer?.cancel();
    _batchAckTimer = Timer(batchAckCoalesceDelay, () {
      _batchAckTimer = null;
      if (_disposed || gen != _sessionGeneration || _isFinalizing) return;
      if (!sendAcks || !identical(_transferSession, session)) return;
      _chunksSinceLastAck = 0;
      _scheduleAckTransmission(session, gen);
    });
  }

  void _enqueueExplicitAck(
    Uint8List wire, {
    required String kindLabel,
    required int gen,
    OfdmModulation? modulation,
    OfdmModulation? switchRxModulationAfter,
  }) {
    _pendingAckJob = (
      wire: wire,
      kindLabel: kindLabel,
      gen: gen,
      modulation: modulation ?? activeModulation,
      switchRxModulationAfter: switchRxModulationAfter,
    );
    _ackWorkerFuture ??= _drainAckQueue();
  }

  void _scheduleAckTransmission(FileTransferReceiverSession session, int gen) {
    final ack = session.buildAck();
    final wire = FileTransferCodec.encodeAckWirePacket(
      ack,
      encryption: session.activeEncryptionContext,
    );
    final kindLabel = ack.kind.name;
    _enqueueExplicitAck(
      wire,
      kindLabel: kindLabel,
      gen: gen,
      modulation: activeModulation,
    );
  }

  Future<void> _drainAckQueue() async {
    try {
      while (_pendingAckJob != null && !_disposed) {
        final job = _pendingAckJob!;
        _pendingAckJob = null;
        await _sendAckWireSync(
          job.wire,
          ackKindLabel: job.kindLabel,
          gen: job.gen,
          modulation: job.modulation,
          switchRxModulationAfter: job.switchRxModulationAfter,
        );
      }
    } finally {
      _ackWorkerFuture = null;
    }
  }

  Future<bool> _sendAckWireSync(
    Uint8List ackWirePacket, {
    required String ackKindLabel,
    required int gen,
    OfdmModulation modulation = OfdmModulation.qpsk,
    OfdmModulation? switchRxModulationAfter,
  }) async {
    if (_disposed || gen != _sessionGeneration || !sendAcks) return false;
    if (isExternalTxBusy?.call() ?? false) return false;

    _isSendingAck = true;
    final coord = _coordinator;
    coord?.inputMuted = true;

    final existingSessionAudio = _audioService;
    final bool ownsTempAudio =
        existingSessionAudio == null || existingSessionAudio.isDisposed;
    AudioIoService? tempAudio;
    try {
      final tx = FileTransferCodec.encodeWirePacketToOfdmFrame(
        ackWirePacket,
        modem: _modem,
        amplitude: ackAmplitude,
        modulation: modulation,
      );
      final leadSamples = (ackPreSilenceSeconds * OfdmConfig.sampleRate).round();
      final tailSamples = (ackPostSilenceSeconds * OfdmConfig.sampleRate).round();
      final buf = Float32List(leadSamples + tx.waveform.length + tailSamples);
      for (int i = 0; i < tx.waveform.length; i++) {
        final v = tx.waveform[i];
        buf[leadSamples + i] = v < -1.0 ? -1.0 : (v > 1.0 ? 1.0 : v);
      }

      if (switchRxModulationAfter != null &&
          !_disposed &&
          gen == _sessionGeneration &&
          coord != null) {
        coord.activeModulation = switchRxModulationAfter;
      }

      final txAudio = ownsTempAudio
          ? (tempAudio = _audioServiceFactory())
          : existingSessionAudio;
      _ackAudioService = ownsTempAudio ? txAudio : null;
      final playFut = txAudio.play(buf, outputDeviceId: outputDeviceId);
      _activeAckPlayFuture = playFut.then<void>((_) {}, onError: (_) {});
      await playFut;
      _activeAckPlayFuture = null;

      if (!_disposed && gen == _sessionGeneration) {
        _acksSentCount++;
        _diagnostics.recordPacketSent();
        _lastAckKindLabel = ackKindLabel;
        _notifySafely();
      }
      if (ackEchoGuardSeconds > 0.0 && !_disposed && gen == _sessionGeneration) {
        await Future<void>.delayed(
          Duration(microseconds: (ackEchoGuardSeconds * 1e6).round()),
        );
      }
      return true;
    } catch (_) {
      _ackFailuresCount++;
      return false;
    } finally {
      _activeAckPlayFuture = null;
      _isSendingAck = false;
      if (!_disposed && gen == _sessionGeneration) {
        coord?.inputMuted = false;
      }
      if (identical(_ackAudioService, tempAudio)) {
        _ackAudioService = null;
      }
      if (ownsTempAudio && tempAudio != null && !tempAudio.isDisposed) {
        try {
          await tempAudio.dispose();
        } catch (_) {}
      }
    }
  }

  Future<File> _resolveUniqueOutputFile(Directory dir, String fileName) async {
    var safeName = fileName
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .trim()
        .replaceAll(RegExp(r'\.+$'), '')
        .trim();
    if (safeName.isEmpty || safeName == '.' || safeName == '..') {
      safeName = 'received_file';
    }
    final firstDot = safeName.indexOf('.');
    final baseUpper =
        (firstDot > 0 ? safeName.substring(0, firstDot) : safeName)
            .toUpperCase();
    const windowsReserved = <String>{
      'CON',
      'PRN',
      'AUX',
      'NUL',
      'COM1',
      'COM2',
      'COM3',
      'COM4',
      'COM5',
      'COM6',
      'COM7',
      'COM8',
      'COM9',
      'LPT1',
      'LPT2',
      'LPT3',
      'LPT4',
      'LPT5',
      'LPT6',
      'LPT7',
      'LPT8',
      'LPT9',
    };
    if (windowsReserved.contains(baseUpper)) {
      safeName = '_$safeName';
    }

    var candidate = File('${dir.path}${Platform.pathSeparator}$safeName');
    if (!await candidate.exists()) {
      return candidate;
    }
    final dot = safeName.lastIndexOf('.');
    final stem = dot > 0 ? safeName.substring(0, dot) : safeName;
    final ext = dot > 0 ? safeName.substring(dot) : '';
    for (int i = 1; i < 10000; i++) {
      candidate = File('${dir.path}${Platform.pathSeparator}$stem ($i)$ext');
      if (!await candidate.exists()) {
        return candidate;
      }
    }
    return File(
      '${dir.path}${Platform.pathSeparator}${DateTime.now().millisecondsSinceEpoch}_$safeName',
    );
  }

  Future<void> _handleFatalTransferError(String message, int gen) async {
    if (_disposed || gen != _sessionGeneration) return;
    _sessionGeneration++;
    _transferSession?.discardStagingSync();
    _phase = AcousticReceivePhase.error;
    _lastErrorMessage = message;
    _diagnostics.markFailed(reason: message);
    _statusMessage = message;
    _notifySafely();
    await _teardownActiveSession();
    _cleanupEphemeralStagingDirSync();
  }

  Future<void> _handleStreamFailure(Object error, int gen) async {
    if (_disposed || gen != _sessionGeneration) return;
    _sessionGeneration++;
    await _transferSession?.flushAndCloseHandle();
    _phase = AcousticReceivePhase.error;
    _lastErrorMessage = _formatAudioError(error);
    _diagnostics.markFailed(reason: _lastErrorMessage);
    _statusMessage = _lastErrorMessage!;
    _notifySafely();
    await _teardownActiveSession();
    if (resumeStore == null) {
      _cleanupEphemeralStagingDirSync();
    }
  }

  Future<void> _handleUnexpectedStreamEnd(int gen) async {
    if (_disposed || gen != _sessionGeneration) return;
    _sessionGeneration++;
    final session = _transferSession;
    await session?.flushAndCloseHandle();
    final store = resumeStore;
    final hasPersistedChunks =
        store != null &&
        session != null &&
        !session.isCompleteAndVerified &&
        session.metadata != null &&
        _receivedChunks > 0;
    final incomplete =
        session != null &&
        !session.isCompleteAndVerified &&
        (session.metadata != null || _receivedChunks > 0);
    if (hasPersistedChunks) {
      try {
        resumeStore?.flushAndCloseLogs();
        final summaries = store.listRecoverableSummaries();
        _recoverableTransfers = summaries;
        _pendingResumeSummary = summaries.isNotEmpty ? summaries.first : null;
      } catch (_) {}
      final rem = session.remainingChunkCount ?? 0;
      _phase = AcousticReceivePhase.interrupted;
      _lastErrorMessage =
          'Microphone stream ended early; $rem remaining chunk(s) saved for resume.';
      _statusMessage =
          'Interrupted "${session.metadata!.fileName}" ($rem remaining chunks)';
      _diagnostics.markInterrupted(reason: _lastErrorMessage);
    } else {
      _phase = incomplete
          ? AcousticReceivePhase.error
          : AcousticReceivePhase.idle;
      _lastErrorMessage = incomplete
          ? 'Microphone stream ended before transfer completed'
          : null;
      if (incomplete) {
        _diagnostics.markFailed(reason: _lastErrorMessage);
      } else {
        _diagnostics.markInterrupted(reason: 'Microphone stream ended');
      }
      _statusMessage = _lastErrorMessage ?? 'Microphone stream ended';
    }
    _notifySafely();
    if (!hasPersistedChunks && !(session?.isCompleteAndVerified ?? false)) {
      session?.discardStagingSync();
    }
    await _teardownActiveSession();
    if (!hasPersistedChunks) {
      _cleanupEphemeralStagingDirSync();
    }
  }

  String _formatAudioError(Object error) {
    if (error is AudioException) {
      return error.message;
    }
    return error.toString();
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
    _sessionGeneration++;
    final session = _transferSession;
    if (session != null) {
      if (resumeStore == null && !session.isCompleteAndVerified) {
        session.discardStagingSync();
      } else {
        session.flushAndCloseHandleSync();
      }
    }
    _cleanupEphemeralStagingDirSync();
    resumeStore?.wipeCachedSecrets();
    unawaited(_teardownActiveSession());
    super.dispose();
  }
}
