import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../release/app_build_metadata.dart';
import '../release/safe_logger.dart';

enum TransferDirection { send, receive }

enum TransferOutcome {
  inProgress,
  completed,
  cancelled,
  interrupted,
  failed,
}

/// Immutable, sanitized summary of an acoustic file-transfer session.
/// Contains protocol, reliability, and PHY signal telemetry with zero file
/// contents, encryption keys, paths, or pairing secrets.
@immutable
class TransferDiagnosticsSession {
  const TransferDiagnosticsSession({
    required this.direction,
    required this.startedAtUtc,
    required this.endedAtUtc,
    required this.durationMs,
    required this.totalBytesTransferred,
    required this.expectedTotalBytes,
    required this.effectiveThroughputBytesPerSecond,
    required this.packetsSent,
    required this.packetsReceived,
    required this.packetLossCount,
    required this.packetLossRate,
    required this.decodeFailureCount,
    required this.retransmissionCount,
    required this.crcFailureCount,
    required this.selectedModulation,
    required this.chunkSize,
    required this.ackWindow,
    required this.transferMode,
    required this.estimatedSnrDb,
    required this.evmDb,
    required this.lastCfoHz,
    required this.avgCfoHz,
    required this.isEncrypted,
    required this.outcome,
    required this.outcomeReason,
    required this.transferId,
    this.appVersion = '1.0.0+1',
  });

  final int? transferId;
  final TransferDirection direction;
  final DateTime startedAtUtc;
  final DateTime? endedAtUtc;
  final int durationMs;
  final int totalBytesTransferred;
  final int? expectedTotalBytes;
  final double effectiveThroughputBytesPerSecond;
  final int packetsSent;
  final int packetsReceived;
  final int packetLossCount;
  final double? packetLossRate;
  final int decodeFailureCount;
  final int retransmissionCount;
  final int crcFailureCount;
  final String? selectedModulation;
  final int? chunkSize;
  final int? ackWindow;
  final String? transferMode;
  final double? estimatedSnrDb;
  final double? evmDb;
  final double? lastCfoHz;
  final double? avgCfoHz;
  final bool isEncrypted;
  final TransferOutcome outcome;
  final String? outcomeReason;
  final String appVersion;

  String? get completionReason =>
      outcome == TransferOutcome.completed ? outcomeReason : null;
  String? get cancellationReason =>
      outcome == TransferOutcome.cancelled ? outcomeReason : null;
  String? get failureReason =>
      (outcome == TransferOutcome.failed ||
          outcome == TransferOutcome.interrupted)
      ? outcomeReason
      : null;

  static const List<String> csvColumns = <String>[
    'transfer_id',
    'direction',
    'outcome',
    'outcome_reason',
    'started_at_utc',
    'ended_at_utc',
    'duration_ms',
    'total_bytes_transferred',
    'expected_total_bytes',
    'effective_throughput_bps',
    'packets_sent',
    'packets_received',
    'packet_loss_count',
    'packet_loss_rate',
    'decode_failure_count',
    'retransmission_count',
    'crc_failure_count',
    'selected_modulation',
    'chunk_size',
    'ack_window',
    'transfer_mode',
    'estimated_snr_db',
    'evm_db',
    'last_cfo_hz',
    'avg_cfo_hz',
    'is_encrypted',
    'app_version',
  ];

  Map<String, Object?> toJsonMap() {
    return ChirpLogSanitizer.sanitizeMap(<String, Object?>{
      'transfer_id': transferId,
      'direction': direction.name,
      'outcome': outcome.name,
      'outcome_reason': outcomeReason,
      'completion_reason': completionReason,
      'cancellation_reason': cancellationReason,
      'failure_reason': failureReason,
      'started_at_utc': startedAtUtc.toIso8601String(),
      'ended_at_utc': endedAtUtc?.toIso8601String(),
      'duration_ms': durationMs,
      'total_bytes_transferred': totalBytesTransferred,
      'expected_total_bytes': expectedTotalBytes,
      'effective_throughput_bps': _roundNullable(
        effectiveThroughputBytesPerSecond,
        3,
      ),
      'packets_sent': packetsSent,
      'packets_received': packetsReceived,
      'packet_loss_count': packetLossCount,
      'packet_loss_rate': _roundNullable(packetLossRate, 6),
      'decode_failure_count': decodeFailureCount,
      'retransmission_count': retransmissionCount,
      'crc_failure_count': crcFailureCount,
      'selected_modulation': selectedModulation,
      'chunk_size': chunkSize,
      'ack_window': ackWindow,
      'transfer_mode': transferMode,
      'estimated_snr_db': _roundNullable(estimatedSnrDb, 3),
      'evm_db': _roundNullable(evmDb, 3),
      'last_cfo_hz': _roundNullable(lastCfoHz, 4),
      'avg_cfo_hz': _roundNullable(avgCfoHz, 4),
      'is_encrypted': isEncrypted,
      'app_version': appVersion,
    });
  }

  String toJson({bool pretty = true}) {
    final encoder = pretty
        ? const JsonEncoder.withIndent('  ')
        : const JsonEncoder();
    return encoder.convert(toJsonMap());
  }

  static String csvHeader() => csvColumns.join(',');

  String toCsvRow() {
    final sanitizedReason =
        outcomeReason == null ? null : ChirpLogSanitizer.redactText(outcomeReason!);
    final fields = <Object?>[
      transferId,
      direction.name,
      outcome.name,
      sanitizedReason,
      startedAtUtc.toIso8601String(),
      endedAtUtc?.toIso8601String(),
      durationMs,
      totalBytesTransferred,
      expectedTotalBytes,
      _roundNullable(effectiveThroughputBytesPerSecond, 3),
      packetsSent,
      packetsReceived,
      packetLossCount,
      _roundNullable(packetLossRate, 6),
      decodeFailureCount,
      retransmissionCount,
      crcFailureCount,
      selectedModulation,
      chunkSize,
      ackWindow,
      transferMode,
      _roundNullable(estimatedSnrDb, 3),
      _roundNullable(evmDb, 3),
      _roundNullable(lastCfoHz, 4),
      _roundNullable(avgCfoHz, 4),
      isEncrypted,
      appVersion,
    ];
    return fields.map(_escapeCsvField).join(',');
  }

  String toCsv({bool includeHeader = true}) {
    if (!includeHeader) {
      return toCsvRow();
    }
    return '${csvHeader()}\n${toCsvRow()}';
  }

  static double? _roundNullable(double? value, int decimals) {
    if (value == null || !value.isFinite) return null;
    return double.parse(value.toStringAsFixed(decimals));
  }

  static String _escapeCsvField(Object? value) {
    if (value == null) return '';
    final str = value.toString();
    if (str.contains(',') ||
        str.contains('"') ||
        str.contains('\n') ||
        str.contains('\r')) {
      return '"${str.replaceAll('"', '""')}"';
    }
    return str;
  }
}

/// Batch exporter formatting diagnostic session lists as JSON or CSV.
class TransferDiagnosticsExporter {
  const TransferDiagnosticsExporter._();

  static String exportSessionsJson(
    List<TransferDiagnosticsSession> sessions, {
    bool pretty = true,
  }) {
    final encoder = pretty
        ? const JsonEncoder.withIndent('  ')
        : const JsonEncoder();
    return encoder.convert(
      sessions.map((s) => s.toJsonMap()).toList(growable: false),
    );
  }

  static String exportSessionsCsv(List<TransferDiagnosticsSession> sessions) {
    final buf = StringBuffer(TransferDiagnosticsSession.csvHeader());
    for (final session in sessions) {
      buf.write('\n');
      buf.write(session.toCsvRow());
    }
    return buf.toString();
  }
}

/// Separate observer collecting transfer session diagnostics without adding
/// protocol overhead or storing file contents, keys, or pairing secrets.
class TransferDiagnosticsCollector {
  TransferDiagnosticsCollector({
    this.maxHistory = 50,
    DateTime Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().toUtc());

  final int maxHistory;
  final DateTime Function() _clock;
  final List<TransferDiagnosticsSession> _history = <TransferDiagnosticsSession>[];

  _MutableSessionState? _active;

  TransferDiagnosticsSession? get currentSession => _active?.freeze(_clock());

  List<TransferDiagnosticsSession> get history =>
      List<TransferDiagnosticsSession>.unmodifiable(_history);

  List<TransferDiagnosticsSession> get allSessions {
    final cur = currentSession;
    if (cur == null) return history;
    return List<TransferDiagnosticsSession>.unmodifiable(<TransferDiagnosticsSession>[
      ..._history,
      cur,
    ]);
  }

  void beginSession({
    required TransferDirection direction,
    int? transferId,
    int? expectedTotalBytes,
    String? selectedModulation,
    int? chunkSize,
    int? ackWindow,
    String? transferMode,
    bool isEncrypted = false,
  }) {
    _archiveActiveIfPresent();
    _active = _MutableSessionState(
      direction: direction,
      startedAtUtc: _clock(),
      transferId: transferId,
      expectedTotalBytes: expectedTotalBytes,
      selectedModulation: selectedModulation,
      chunkSize: chunkSize,
      ackWindow: ackWindow,
      transferMode: transferMode,
      isEncrypted: isEncrypted,
    );
  }

  void updateConfiguration({
    int? transferId,
    int? expectedTotalBytes,
    String? selectedModulation,
    int? chunkSize,
    int? ackWindow,
    String? transferMode,
    bool? isEncrypted,
  }) {
    final active = _active;
    if (active == null) return;
    if (transferId != null) active.transferId = transferId;
    if (expectedTotalBytes != null) {
      active.expectedTotalBytes = expectedTotalBytes;
    }
    if (selectedModulation != null) {
      active.selectedModulation = selectedModulation;
    }
    if (chunkSize != null) active.chunkSize = chunkSize;
    if (ackWindow != null) active.ackWindow = ackWindow;
    if (transferMode != null) active.transferMode = transferMode;
    if (isEncrypted != null) active.isEncrypted = isEncrypted;
  }

  void recordPacketSent({bool isRetransmission = false}) {
    final active = _active;
    if (active == null || active.isTerminal) return;
    active.packetsSent++;
    if (isRetransmission) {
      active.retransmissionCount++;
    }
  }

  void recordPacketReceived({int? acceptedPayloadBytes}) {
    final active = _active;
    if (active == null || active.isTerminal) return;
    active.packetsReceived++;
    if (acceptedPayloadBytes != null && acceptedPayloadBytes > 0) {
      active.totalBytesTransferred += acceptedPayloadBytes;
    }
  }

  void setBytesTransferred(int bytes) {
    final active = _active;
    if (active == null || active.isTerminal || bytes < 0) return;
    active.totalBytesTransferred = bytes;
  }

  void recordPacketLoss([int count = 1]) {
    final active = _active;
    if (active == null || active.isTerminal || count <= 0) return;
    active.packetLossCount += count;
  }

  void recordDecodeFailure({bool isCrcFailure = false}) {
    final active = _active;
    if (active == null || active.isTerminal) return;
    active.decodeFailureCount++;
    if (isCrcFailure) {
      active.crcFailureCount++;
    }
  }

  void recordCrcFailure([int count = 1]) {
    final active = _active;
    if (active == null || active.isTerminal || count <= 0) return;
    active.crcFailureCount += count;
  }

  void recordSignalMetrics({
    double? estimatedSnrDb,
    double? evmDb,
    double? cfoHz,
  }) {
    final active = _active;
    if (active == null) return;
    if (estimatedSnrDb != null && estimatedSnrDb.isFinite) {
      active.estimatedSnrDb = estimatedSnrDb;
    }
    if (evmDb != null && evmDb.isFinite) {
      active.evmDb = evmDb;
    }
    if (cfoHz != null && cfoHz.isFinite) {
      active.lastCfoHz = cfoHz;
      active.cfoSumHz += cfoHz;
      active.cfoCount++;
    }
  }

  void markCompleted({
    int? finalBytesTransferred,
    String? reason,
  }) {
    final active = _active;
    if (active == null || active.isTerminal) return;
    if (finalBytesTransferred != null && finalBytesTransferred >= 0) {
      active.totalBytesTransferred = finalBytesTransferred;
    }
    active.outcome = TransferOutcome.completed;
    active.outcomeReason = ChirpLogSanitizer.redactText(
      reason ?? 'Completed and SHA-256 verified',
    );
    active.endedAtUtc = _clock();
  }

  void markCancelled({String? reason}) {
    final active = _active;
    if (active == null || active.isTerminal) return;
    active.outcome = TransferOutcome.cancelled;
    active.outcomeReason = ChirpLogSanitizer.redactText(
      reason ?? 'Cancelled by caller',
    );
    active.endedAtUtc = _clock();
  }

  void markInterrupted({String? reason}) {
    final active = _active;
    if (active == null || active.isTerminal) return;
    active.outcome = TransferOutcome.interrupted;
    active.outcomeReason = ChirpLogSanitizer.redactText(
      reason ?? 'Interrupted before completion',
    );
    active.endedAtUtc = _clock();
  }

  void markFailed({String? reason}) {
    final active = _active;
    if (active == null || active.isTerminal) return;
    active.outcome = TransferOutcome.failed;
    active.outcomeReason = ChirpLogSanitizer.redactText(
      reason ?? 'Transfer failed',
    );
    active.endedAtUtc = _clock();
  }

  String? exportCurrentJson({bool pretty = true}) =>
      currentSession?.toJson(pretty: pretty);

  String? exportCurrentCsv({bool includeHeader = true}) =>
      currentSession?.toCsv(includeHeader: includeHeader);

  void clear() {
    _active = null;
    _history.clear();
  }

  void _archiveActiveIfPresent() {
    final active = _active;
    if (active == null) return;
    if (!active.isTerminal) {
      active.outcome = TransferOutcome.interrupted;
      active.outcomeReason ??= 'Superseded by a new session';
      active.endedAtUtc = _clock();
    }
    if (_history.length >= maxHistory) {
      _history.removeAt(0);
    }
    _history.add(active.freeze(_clock()));
    _active = null;
  }
}

class _MutableSessionState {
  _MutableSessionState({
    required this.direction,
    required this.startedAtUtc,
    this.transferId,
    this.expectedTotalBytes,
    this.selectedModulation,
    this.chunkSize,
    this.ackWindow,
    this.transferMode,
    this.isEncrypted = false,
  });

  final TransferDirection direction;
  final DateTime startedAtUtc;
  DateTime? endedAtUtc;
  int? transferId;
  int? expectedTotalBytes;
  String? selectedModulation;
  int? chunkSize;
  int? ackWindow;
  String? transferMode;
  bool isEncrypted;

  int totalBytesTransferred = 0;
  int packetsSent = 0;
  int packetsReceived = 0;
  int packetLossCount = 0;
  int decodeFailureCount = 0;
  int retransmissionCount = 0;
  int crcFailureCount = 0;

  double? estimatedSnrDb;
  double? evmDb;
  double? lastCfoHz;
  double cfoSumHz = 0.0;
  int cfoCount = 0;

  TransferOutcome outcome = TransferOutcome.inProgress;
  String? outcomeReason;

  bool get isTerminal => outcome != TransferOutcome.inProgress;

  TransferDiagnosticsSession freeze(DateTime nowUtc) {
    final end = endedAtUtc ?? nowUtc;
    final durMs = end.difference(startedAtUtc).inMilliseconds;
    final safeDurMs = durMs < 0 ? 0 : durMs;
    final throughput = safeDurMs > 0
        ? totalBytesTransferred / (safeDurMs / 1000.0)
        : 0.0;
    final totalTraffic = direction == TransferDirection.send
        ? packetsSent
        : (packetsReceived + packetLossCount + decodeFailureCount);
    final lossRate = totalTraffic > 0
        ? (packetLossCount / totalTraffic).clamp(0.0, 1.0)
        : null;
    final avgCfo = cfoCount > 0 ? (cfoSumHz / cfoCount) : null;

    return TransferDiagnosticsSession(
      transferId: transferId,
      direction: direction,
      startedAtUtc: startedAtUtc,
      endedAtUtc: endedAtUtc,
      durationMs: safeDurMs,
      totalBytesTransferred: totalBytesTransferred,
      expectedTotalBytes: expectedTotalBytes,
      effectiveThroughputBytesPerSecond: throughput,
      packetsSent: packetsSent,
      packetsReceived: packetsReceived,
      packetLossCount: packetLossCount,
      packetLossRate: lossRate,
      decodeFailureCount: decodeFailureCount,
      retransmissionCount: retransmissionCount,
      crcFailureCount: crcFailureCount,
      selectedModulation: selectedModulation,
      chunkSize: chunkSize,
      ackWindow: ackWindow,
      transferMode: transferMode,
      estimatedSnrDb: estimatedSnrDb,
      evmDb: evmDb,
      lastCfoHz: lastCfoHz,
      avgCfoHz: avgCfo,
      isEncrypted: isEncrypted,
      outcome: outcome,
      outcomeReason: outcomeReason,
      appVersion: ChirpDropBuildMetadata.fullVersion,
    );
  }
}
