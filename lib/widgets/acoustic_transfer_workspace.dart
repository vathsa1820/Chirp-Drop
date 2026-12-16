import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../services/audio_device_selection.dart';
import '../services/security/offline_pairing_service.dart';
import '../services/transfer/acoustic_receive_controller.dart';
import '../services/transfer/acoustic_send_controller.dart';
import '../theme/chirpdrop_theme.dart';
import 'acoustic_receive_card.dart';
import 'audio_device_dialog.dart';
import 'chat/acoustic_send_card.dart';

/// Dedicated Acoustic File Transfer workspace housing real OFDM sender,
/// receiver, progress telemetry, target-peer E2E encryption selector,
/// and expandable PHY/link diagnostics.
class AcousticTransferWorkspace extends StatefulWidget {
  const AcousticTransferWorkspace({
    super.key,
    required this.sendController,
    required this.receiveController,
    required this.deviceSelection,
    this.trustedPeers = const <PairedPeerRecord>[],
    this.selectedPeerId,
    this.onSelectPeerId,
    this.onOpenPairDialog,
  });

  final AcousticSendController sendController;
  final AcousticReceiveController receiveController;
  final AudioDeviceSelection deviceSelection;
  final List<PairedPeerRecord> trustedPeers;
  final int? selectedPeerId;
  final ValueChanged<int?>? onSelectPeerId;
  final VoidCallback? onOpenPairDialog;

  @override
  State<AcousticTransferWorkspace> createState() =>
      _AcousticTransferWorkspaceState();
}

class _AcousticTransferWorkspaceState extends State<AcousticTransferWorkspace> {
  bool _showDiagnostics = false;

  Future<void> _pickAndSendFile() async {
    if (widget.sendController.isBusy) return;
    if (widget.receiveController.isListening) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            backgroundColor: ChirpColors.cardElevated,
            content: Text(
              'Stop File Receiver first before transmitting from this device.',
              style: TextStyle(color: ChirpColors.textPrimary),
            ),
          ),
        );
      return;
    }
    widget.sendController.inputDeviceId =
        widget.deviceSelection.inputDeviceId;
    widget.sendController.outputDeviceId =
        widget.deviceSelection.outputDeviceId;
    await widget.sendController.pickAndSendFile();
  }

  Future<void> _copyText(String label, String? text) async {
    if (text == null || text.trim().isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            backgroundColor: ChirpColors.cardElevated,
            content: Text(
              'No $label data recorded in this session yet.',
              style: const TextStyle(color: ChirpColors.textPrimary),
            ),
          ),
        );
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          backgroundColor: ChirpColors.cardElevated,
          content: Text(
            'Copied $label to clipboard.',
            style: const TextStyle(color: ChirpColors.textPrimary),
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final mergedListenable = Listenable.merge([
      widget.sendController,
      widget.receiveController,
      widget.deviceSelection,
    ]);

    return AnimatedBuilder(
      animation: mergedListenable,
      builder: (context, _) {
        final send = widget.sendController;
        final rx = widget.receiveController;
        final diag = rx.diagnostics;
        final txSession = send.sessionDiagnostics;

        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 110),
          children: [
            _TransferSecurityBanner(
              sendController: send,
              receiveController: rx,
              trustedPeers: widget.trustedPeers,
              selectedPeerId: widget.selectedPeerId,
              onSelectPeerId: widget.onSelectPeerId,
              onOpenPairDialog: widget.onOpenPairDialog,
            ),
            const SizedBox(height: 10),
            _TransferSectionCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: ChirpColors.headerMint.withValues(alpha: 0.16),
                          border: Border.all(
                            color: ChirpColors.headerMint.withValues(alpha: 0.45),
                          ),
                        ),
                        child: const Icon(
                          Icons.upload_file_rounded,
                          size: 19,
                          color: ChirpColors.headerMint,
                        ),
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Acoustic File Sender',
                              style: TextStyle(
                                color: ChirpColors.textPrimary,
                                fontSize: 15.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              send.isEncrypted
                                  ? 'E2E Encrypted OFDM • Chunk ${send.chunkSize} B'
                                  : 'Standard OFDM • Chunk ${send.chunkSize} B • SHA-256 verified',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: ChirpColors.textSecondary,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Audio Hardware Settings',
                        onPressed:
                            () => showAudioDeviceDialog(
                              context,
                              selection: widget.deviceSelection,
                              lockInputSelection: rx.isListening,
                              lockOutputSelection: send.isBusy,
                            ),
                        icon: const Icon(
                          Icons.tune_rounded,
                          color: ChirpColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          send.statusMessage,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: ChirpColors.textSecondary,
                            fontSize: 12.5,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      ElevatedButton.icon(
                        key: const ValueKey('transfer_pick_and_send_button'),
                        onPressed: send.isBusy ? null : _pickAndSendFile,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: ChirpColors.pillLight,
                          foregroundColor: ChirpColors.pillDarkText,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 15,
                            vertical: 10,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                        icon: const Icon(Icons.graphic_eq_rounded, size: 16),
                        label: Text(
                          send.isBusy ? 'Sending...' : 'Send File',
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            AcousticSendCard(controller: send),
            const SizedBox(height: 6),
            AcousticReceiveCard(controller: rx),
            const SizedBox(height: 12),
            _TransferSectionCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  InkWell(
                    key: const ValueKey('transfer_diagnostics_toggle'),
                    onTap: () {
                      setState(() => _showDiagnostics = !_showDiagnostics);
                    },
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.analytics_outlined,
                            size: 19,
                            color: ChirpColors.headerPeriwinkle,
                          ),
                          const SizedBox(width: 9),
                          const Expanded(
                            child: Text(
                              'Acoustic Transfer Diagnostics',
                              style: TextStyle(
                                color: ChirpColors.textPrimary,
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Text(
                            'SNR ${diag.lastEstimatedSnrDb != null ? '${diag.lastEstimatedSnrDb!.toStringAsFixed(1)} dB' : '-'}',
                            style: const TextStyle(
                              color: ChirpColors.textSecondary,
                              fontSize: 11.5,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Icon(
                            _showDiagnostics
                                ? Icons.keyboard_arrow_up_rounded
                                : Icons.keyboard_arrow_down_rounded,
                            color: ChirpColors.textSecondary,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (_showDiagnostics) ...[
                    const SizedBox(height: 12),
                    Container(
                      key: const ValueKey('transfer_diagnostics_panel'),
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: ChirpColors.canvas.withValues(alpha: 0.72),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: ChirpColors.cardBorder),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _DiagRow(
                            label: 'Modulation / Chunk',
                            value:
                                '${send.activeModulation.name.toUpperCase()} • ${send.chunkSize} B (${send.activeTransferMode.name})',
                          ),
                          _DiagRow(
                            label: 'TX Goodput',
                            value:
                                '${send.confirmedGoodputBytesPerSecond.toStringAsFixed(1)} B/s • Retries: ${send.retransmissionCount}',
                          ),
                          _DiagRow(
                            label: 'RX Goodput',
                            value:
                                '${rx.confirmedGoodputBytesPerSecond.toStringAsFixed(1)} B/s • ACKs: ${rx.acksSentCount}',
                          ),
                          _DiagRow(
                            label: 'PHY Signal',
                            value:
                                'CFO: ${diag.lastCfoHz?.toStringAsFixed(2) ?? '-'} Hz • SNR: ${diag.lastEstimatedSnrDb?.toStringAsFixed(1) ?? '-'} dB',
                          ),
                          _DiagRow(
                            label: 'Packets & Errors',
                            value:
                                'META: ${rx.decodedMetaCount}, CHUNK: ${rx.decodedChunkCount}, CRC fails: ${diag.crcFailureCount}',
                          ),
                          if (txSession != null)
                            _DiagRow(
                              label: 'Last TX Session',
                              value:
                                  '${txSession.outcome.name} • ${txSession.totalBytesTransferred} B',
                            ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              OutlinedButton.icon(
                                onPressed:
                                    () => _copyText(
                                      'RX diagnostics report',
                                      rx.formatDiagnosticsReport(),
                                    ),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: ChirpColors.textPrimary,
                                  side: const BorderSide(
                                    color: ChirpColors.cardBorder,
                                  ),
                                ),
                                icon: const Icon(Icons.copy_rounded, size: 15),
                                label: const Text(
                                  'Copy Summary',
                                  style: TextStyle(fontSize: 12),
                                ),
                              ),
                              OutlinedButton.icon(
                                onPressed:
                                    () => _copyText(
                                      'diagnostics JSON',
                                      send.exportDiagnosticsJson() ??
                                          rx.exportDiagnosticsJson(),
                                    ),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: ChirpColors.textPrimary,
                                  side: const BorderSide(
                                    color: ChirpColors.cardBorder,
                                  ),
                                ),
                                icon: const Icon(
                                  Icons.data_object_rounded,
                                  size: 15,
                                ),
                                label: const Text(
                                  'Copy JSON',
                                  style: TextStyle(fontSize: 12),
                                ),
                              ),
                              OutlinedButton.icon(
                                onPressed:
                                    () => _copyText(
                                      'diagnostics CSV',
                                      send.exportDiagnosticsCsv() ??
                                          rx.exportDiagnosticsCsv(),
                                    ),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: ChirpColors.textPrimary,
                                  side: const BorderSide(
                                    color: ChirpColors.cardBorder,
                                  ),
                                ),
                                icon: const Icon(
                                  Icons.table_chart_outlined,
                                  size: 15,
                                ),
                                label: const Text(
                                  'Copy CSV',
                                  style: TextStyle(fontSize: 12),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _TransferSectionCard extends StatelessWidget {
  const _TransferSectionCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 2),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: ChirpColors.cardBorder),
      ),
      child: child,
    );
  }
}

class _DiagRow extends StatelessWidget {
  const _DiagRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 130,
            child: Text(
              label,
              style: const TextStyle(
                color: ChirpColors.textMuted,
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                color: ChirpColors.textPrimary,
                fontSize: 11.5,
                fontFamily: 'monospace',
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TransferSecurityBanner extends StatelessWidget {
  const _TransferSecurityBanner({
    required this.sendController,
    required this.receiveController,
    required this.trustedPeers,
    required this.selectedPeerId,
    required this.onSelectPeerId,
    required this.onOpenPairDialog,
  });

  final AcousticSendController sendController;
  final AcousticReceiveController receiveController;
  final List<PairedPeerRecord> trustedPeers;
  final int? selectedPeerId;
  final ValueChanged<int?>? onSelectPeerId;
  final VoidCallback? onOpenPairDialog;

  @override
  Widget build(BuildContext context) {
    final activeSession = sendController.securitySession;
    final strictBlocked =
        (sendController.requireEncryption ||
            receiveController.requireEncryption) &&
        activeSession == null;
    final isEncrypted = activeSession != null;

    final Color accent =
        strictBlocked
            ? const Color(0xFFE06C75)
            : (isEncrypted
                ? ChirpColors.onlineGreen
                : const Color(0xFFF5B041));

    final String title =
        strictBlocked
            ? 'Encryption Required — Select Verified Peer'
            : (isEncrypted
                ? 'E2E Encrypted with ${activeSession.peerName}'
                : 'Unencrypted Mode (Public Audio)');

    final String subtitle =
        strictBlocked
            ? 'Paired session cleared or missing; plaintext is blocked until you choose a verified peer or switch to Public mode.'
            : (isEncrypted
                ? 'Frames, metadata, and ACKs use authenticated ${activeSession.cipherSuite.displayName} (epoch ${activeSession.keyEpoch}).'
                : 'Anyone within acoustic range can decode unencrypted OFDM file frames.');

    return Container(
      key: const ValueKey('transfer_security_banner'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: accent.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isEncrypted
                    ? Icons.verified_user_rounded
                    : (strictBlocked
                        ? Icons.lock_outline_rounded
                        : Icons.warning_amber_rounded),
                size: 18,
                color: accent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (onOpenPairDialog != null)
                TextButton(
                  onPressed: onOpenPairDialog,
                  child: const Text('Pair Device'),
                ),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            subtitle,
            style: const TextStyle(
              color: ChirpColors.textSecondary,
              fontSize: 11.5,
              height: 1.35,
            ),
          ),
          if (onSelectPeerId != null) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final peer in trustedPeers)
                  ChoiceChip(
                    label: Text('E2E: ${peer.peerName}'),
                    selected: selectedPeerId == peer.pairId && isEncrypted,
                    onSelected:
                        (sendController.isBusy || receiveController.isListening)
                            ? null
                            : (_) => onSelectPeerId!(peer.pairId),
                  ),
                ChoiceChip(
                  label: const Text('Unencrypted (Public)'),
                  selected: !isEncrypted && !strictBlocked,
                  onSelected:
                      (sendController.isBusy || receiveController.isListening)
                          ? null
                          : (_) => onSelectPeerId!(null),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
