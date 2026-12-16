import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../services/audio_device_selection.dart';
import '../services/audio_models.dart';
import '../services/release/privacy_disclosures.dart';
import '../theme/chirpdrop_theme.dart';

/// Opens a dark modal dialog letting the user inspect 48 kHz readiness and
/// pick explicit microphone & speaker devices for multi-computer transfers.
Future<void> showAudioDeviceDialog(
  BuildContext context, {
  required AudioDeviceSelection selection,
  bool lockInputSelection = false,
  bool lockOutputSelection = false,
}) async {
  unawaited(selection.refreshDevices());
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => _AudioDeviceDialog(
      selection: selection,
      lockInputSelection: lockInputSelection,
      lockOutputSelection: lockOutputSelection,
    ),
  );
}

class _AudioDeviceDialog extends StatelessWidget {
  const _AudioDeviceDialog({
    required this.selection,
    required this.lockInputSelection,
    required this.lockOutputSelection,
  });

  final AudioDeviceSelection selection;
  final bool lockInputSelection;
  final bool lockOutputSelection;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: selection,
      builder: (context, _) {
        final perm = selection.micPermissionGranted;
        return AlertDialog(
          backgroundColor: ChirpColors.cardSurface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: const BorderSide(color: ChirpColors.cardBorder),
          ),
          titlePadding: const EdgeInsets.fromLTRB(20, 18, 16, 8),
          contentPadding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
          actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
          title: Row(
            children: [
              const Icon(
                Icons.tune_rounded,
                color: ChirpColors.headerMint,
                size: 20,
              ),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  'Acoustic Audio Devices (48 kHz)',
                  style: TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('audio_privacy_info_button'),
                onPressed: () => unawaited(showPrivacyDisclosureDialog(context)),
                tooltip: 'Privacy & offline transmission notice',
                icon: const Icon(
                  Icons.privacy_tip_outlined,
                  color: ChirpColors.textSecondary,
                  size: 19,
                ),
              ),
              IconButton(
                onPressed: selection.isRefreshing
                    ? null
                    : () => unawaited(selection.refreshDevices()),
                tooltip: 'Refresh device list',
                icon: const Icon(
                  Icons.refresh_rounded,
                  color: ChirpColors.textSecondary,
                  size: 19,
                ),
              ),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440, maxHeight: 540),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (perm != null)
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: perm
                            ? ChirpColors.onlineGreen.withValues(alpha: 0.12)
                            : const Color(0xFFE05263).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: perm
                              ? ChirpColors.onlineGreen.withValues(alpha: 0.35)
                              : const Color(0xFFE05263).withValues(alpha: 0.45),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            perm
                                ? Icons.verified_rounded
                                : Icons.mic_off_rounded,
                            size: 16,
                            color: perm
                                ? ChirpColors.onlineGreen
                                : const Color(0xFFFF8F9B),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              perm
                                  ? 'Microphone permission granted'
                                  : 'Microphone access denied. Enable Microphone permission in OS settings or choose an input device.',
                              style: const TextStyle(
                                color: ChirpColors.textPrimary,
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (selection.lastError != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        selection.lastError!,
                        style: const TextStyle(
                          color: Color(0xFFFF8F9B),
                          fontSize: 12,
                        ),
                      ),
                    ),
                  _DeviceSection(
                    title: 'Speaker Output (Transmission)',
                    icon: Icons.volume_up_rounded,
                    selectedId: selection.outputDeviceId,
                    defaultLabel: 'System Default Speaker (WAVE_MAPPER)',
                    devices: selection.outputDevices,
                    locked: lockOutputSelection,
                    lockedHint: 'Stop active transmission to change speaker.',
                    onSelect: selection.setOutputDeviceId,
                  ),
                  const SizedBox(height: 14),
                  _DeviceSection(
                    title: 'Microphone Input (Reception)',
                    icon: Icons.mic_rounded,
                    selectedId: selection.inputDeviceId,
                    defaultLabel: 'System Default Microphone (WAVE_MAPPER)',
                    devices: selection.inputDevices,
                    locked: lockInputSelection,
                    lockedHint: 'Stop listening to change microphone.',
                    onSelect: selection.setInputDeviceId,
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Two-PC Tip: Turn Windows Audio Enhancements / Noise Suppression OFF in Sound settings and set speaker volume cleanly (~60-80%).',
                    style: TextStyle(
                      color: ChirpColors.textMuted,
                      fontSize: 11,
                      height: 1.35,
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text(
                'Done',
                style: TextStyle(
                  color: ChirpColors.headerMint,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _DeviceSection extends StatelessWidget {
  const _DeviceSection({
    required this.title,
    required this.icon,
    required this.selectedId,
    required this.defaultLabel,
    required this.devices,
    required this.locked,
    required this.lockedHint,
    required this.onSelect,
  });

  final String title;
  final IconData icon;
  final String? selectedId;
  final String defaultLabel;
  final List<AudioDeviceInfo> devices;
  final bool locked;
  final String lockedHint;
  final ValueChanged<String?> onSelect;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 15, color: ChirpColors.headerPeriwinkle),
            const SizedBox(width: 6),
            Text(
              title,
              style: const TextStyle(
                color: ChirpColors.textPrimary,
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        if (locked)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              lockedHint,
              style: const TextStyle(
                color: ChirpColors.textSecondary,
                fontSize: 11,
              ),
            ),
          ),
        const SizedBox(height: 8),
        _DeviceOptionTile(
          label: defaultLabel,
          subtitle: 'Follows active Windows Sound default',
          selected: selectedId == null,
          enabled: !locked,
          badgeText: 'Auto',
          badgeOk: true,
          onTap: () => onSelect(null),
        ),
        for (final dev in devices)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: _DeviceOptionTile(
              label: '[${dev.id}] ${dev.name}',
              subtitle:
                  '${dev.maxChannels} ch • ${dev.supportsTargetFormat ? '48 kHz Float32 ready' : 'Format warning'}',
              selected: selectedId == dev.id,
              enabled: !locked,
              badgeText: dev.supportsTargetFormat ? '48k OK' : 'Check',
              badgeOk: dev.supportsTargetFormat,
              onTap: () => onSelect(dev.id),
            ),
          ),
      ],
    );
  }
}

class _DeviceOptionTile extends StatelessWidget {
  const _DeviceOptionTile({
    required this.label,
    required this.subtitle,
    required this.selected,
    required this.enabled,
    required this.badgeText,
    required this.badgeOk,
    required this.onTap,
  });

  final String label;
  final String subtitle;
  final bool selected;
  final bool enabled;
  final String badgeText;
  final bool badgeOk;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
        decoration: BoxDecoration(
          color: selected
              ? ChirpColors.indigoPillFill.withValues(alpha: 0.72)
              : ChirpColors.cardElevated,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected
                ? ChirpColors.headerMint.withValues(alpha: 0.7)
                : ChirpColors.cardBorder,
          ),
        ),
        child: Row(
          children: [
            Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_unchecked_rounded,
              size: 17,
              color: selected ? ChirpColors.headerMint : ChirpColors.textMuted,
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: enabled
                          ? ChirpColors.textPrimary
                          : ChirpColors.textMuted,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: ChirpColors.textSecondary,
                      fontSize: 10.5,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: (badgeOk
                        ? ChirpColors.onlineGreen
                        : const Color(0xFFFFB020))
                    .withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                badgeText,
                style: TextStyle(
                  color: badgeOk
                      ? ChirpColors.onlineGreen
                      : const Color(0xFFFFC857),
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
