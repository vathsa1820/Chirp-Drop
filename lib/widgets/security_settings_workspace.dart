import 'package:material_ui/material_ui.dart';

import '../services/audio_device_selection.dart';
import '../services/release/app_build_metadata.dart';
import '../services/release/privacy_disclosures.dart';
import '../services/security/offline_pairing_service.dart';
import '../theme/chirpdrop_theme.dart';
import 'audio_device_dialog.dart';

/// Dedicated Pairing, Encryption, Audio Hardware & Privacy workspace.
class SecuritySettingsWorkspace extends StatelessWidget {
  const SecuritySettingsWorkspace({
    super.key,
    required this.pairingManager,
    required this.deviceSelection,
    required this.onOpenPairingDialog,
    required this.isAudioInputBusy,
    required this.isAudioOutputBusy,
  });

  final OfflinePairingManager pairingManager;
  final AudioDeviceSelection deviceSelection;
  final VoidCallback onOpenPairingDialog;
  final bool isAudioInputBusy;
  final bool isAudioOutputBusy;

  @override
  Widget build(BuildContext context) {
    final trusted = pairingManager.trustedPeers;
    final pending = pairingManager.pendingUnverifiedPeers;
    final fingerprint =
        pairingManager.isInitialized
            ? pairingManager.localFingerprint
            : 'Initializing device identity...';

    return AnimatedBuilder(
      animation: deviceSelection,
      builder: (context, _) {
        final inputName = deviceSelection.inputDeviceLabel;
        final outputName = deviceSelection.outputDeviceLabel;

        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 110),
          children: [
            _SecurityCard(
              icon: Icons.verified_user_rounded,
              iconColor: ChirpColors.onlineGreen,
              title: 'Offline Pairing & Keys',
              subtitle:
                  'X25519 key agreement with out-of-band SAS confirmation. Zero internet or cloud servers.',
              body: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _InfoRow(label: 'Device Key Fingerprint', value: fingerprint),
                  _InfoRow(
                    label: 'Trusted Devices',
                    value: '${trusted.length} verified (${pending.length} pending SAS)',
                  ),
                  _InfoRow(
                    label: 'Key Storage',
                    value: pairingManager.storage.backendName,
                  ),
                  const SizedBox(height: 10),
                  ElevatedButton.icon(
                    key: const ValueKey('security_manage_pairing_button'),
                    onPressed: onOpenPairingDialog,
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
                    icon: const Icon(Icons.qr_code_2_rounded, size: 17),
                    label: const Text(
                      'Pair or Verify Devices',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            _SecurityCard(
              icon: Icons.settings_voice_rounded,
              iconColor: ChirpColors.headerMint,
              title: 'Audio Hardware (48 kHz Mono)',
              subtitle:
                  'Select exact microphone and speaker devices for ChirpText and OFDM transfers.',
              body: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _InfoRow(label: 'Microphone', value: inputName),
                  _InfoRow(label: 'Speaker', value: outputName),
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    key: const ValueKey('security_audio_settings_button'),
                    onPressed:
                        () => showAudioDeviceDialog(
                          context,
                          selection: deviceSelection,
                          lockInputSelection: isAudioInputBusy,
                          lockOutputSelection: isAudioOutputBusy,
                        ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: ChirpColors.textPrimary,
                      side: const BorderSide(color: ChirpColors.cardBorder),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                    icon: const Icon(Icons.tune_rounded, size: 16),
                    label: const Text('Configure Audio Devices'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            _SecurityCard(
              icon: Icons.privacy_tip_outlined,
              iconColor: ChirpColors.headerPeriwinkle,
              title: 'Privacy & Local Processing',
              subtitle:
                  'All text, pairing beacons, and file transfers stay strictly offline in sound and local storage.',
              body: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _InfoRow(
                    label: 'Version',
                    value:
                        '${ChirpDropBuildMetadata.appName} ${ChirpDropBuildMetadata.fullVersion} (${ChirpDropBuildMetadata.buildModeLabel})',
                  ),
                  _InfoRow(
                    label: 'Protocol',
                    value: ChirpDropBuildMetadata.protocolVersionLabel,
                  ),
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    key: const ValueKey('security_privacy_notice_button'),
                    onPressed: () => showPrivacyDisclosureDialog(context),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: ChirpColors.textPrimary,
                      side: const BorderSide(color: ChirpColors.cardBorder),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                    icon: const Icon(Icons.policy_outlined, size: 16),
                    label: const Text('Read Privacy Disclosure'),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _SecurityCard extends StatelessWidget {
  const _SecurityCard({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.body,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final Widget body;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: ChirpColors.cardBorder),
      ),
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
                  color: iconColor.withValues(alpha: 0.14),
                  border: Border.all(color: iconColor.withValues(alpha: 0.4)),
                ),
                child: Icon(icon, size: 19, color: iconColor),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        color: ChirpColors.textPrimary,
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        color: ChirpColors.textSecondary,
                        fontSize: 12,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          body,
        ],
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 138,
            child: Text(
              label,
              style: const TextStyle(
                color: ChirpColors.textMuted,
                fontSize: 12,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                color: ChirpColors.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
