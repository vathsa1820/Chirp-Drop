import 'package:material_ui/material_ui.dart';

import '../../theme/chirpdrop_theme.dart';
import 'app_build_metadata.dart';

@immutable
class PrivacyDisclosureItem {
  const PrivacyDisclosureItem({
    required this.id,
    required this.title,
    required this.summary,
  });

  final String id;
  final String title;
  final String summary;
}

/// Factual offline privacy & data-handling disclosures for ChirpDrop 2.0.
class ChirpPrivacyDisclosures {
  const ChirpPrivacyDisclosures._();

  static const List<PrivacyDisclosureItem> items = <PrivacyDisclosureItem>[
    PrivacyDisclosureItem(
      id: 'acoustic_audio',
      title: 'Microphone & Speaker Usage',
      summary:
          'Microphone capture and speaker playback are used strictly to modulate and demodulate acoustic OFDM file frames and GGWave text packets. Audio is processed locally in memory and is not recorded for cloud upload or background monitoring.',
    ),
    PrivacyDisclosureItem(
      id: 'offline_transport',
      title: 'Offline-Only Transmission',
      summary:
          'Transmissions operate locally over sound waves using your speaker and microphone without Internet, cellular, Wi-Fi, or Bluetooth connections.',
    ),
    PrivacyDisclosureItem(
      id: 'local_storage',
      title: 'Local File & Checkpoint Storage',
      summary:
          'Verified received files are saved only to local storage (Downloads/ChirpDrop on desktop or app-scoped storage on Android). Resumable partial transfers stay in local temporary staging storage until completed or discarded.',
    ),
    PrivacyDisclosureItem(
      id: 'encryption_and_pairing',
      title: 'Encryption, Pairing & Audit Scope',
      summary:
          'When devices are paired offline via X25519 ECDH with short authentication strings (SAS), transfers use authenticated encryption (ChaCha20-Poly1305 or AES-256-GCM) with keys stored via Windows DPAPI or AndroidKeyStore. Resumable staging files are encrypted at rest with per-transfer keys. ChirpDrop has not undergone an external third-party security audit and does not claim compliance certifications.',
    ),
  ];

  static String formatPlainText() {
    final buf = StringBuffer(
      '${ChirpDropBuildMetadata.appName} ${ChirpDropBuildMetadata.fullVersion} Privacy & Local Processing Notice\n\n',
    );
    for (final item in items) {
      buf.writeln('• ${item.title}: ${item.summary}');
    }
    return buf.toString().trimRight();
  }
}

/// Displays the factual privacy & offline transmission notice without altering app layout.
Future<void> showPrivacyDisclosureDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) {
      return AlertDialog(
        key: const ValueKey('privacy_disclosure_dialog'),
        backgroundColor: ChirpColors.cardSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(
            color: ChirpColors.cardBorder,
          ),
        ),
        title: Row(
          children: [
            const Icon(
              Icons.privacy_tip_outlined,
              color: ChirpColors.textPrimary,
              size: 20,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Privacy & Offline Notice (${ChirpDropBuildMetadata.appVersion})',
                style: const TextStyle(
                  color: ChirpColors.textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460, maxHeight: 460),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final item in ChirpPrivacyDisclosures.items) ...[
                  Text(
                    item.title,
                    style: const TextStyle(
                      color: ChirpColors.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    item.summary,
                    style: const TextStyle(
                      color: ChirpColors.textSecondary,
                      fontSize: 12,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                Text(
                  'Build: ${ChirpDropBuildMetadata.fullVersion} (${ChirpDropBuildMetadata.buildModeLabel})',
                  style: const TextStyle(
                    color: ChirpColors.textMuted,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text(
              'Close',
              style: TextStyle(color: ChirpColors.headerPeriwinkle),
            ),
          ),
        ],
      );
    },
  );
}
