import 'package:material_ui/material_ui.dart';

import '../../services/security/automatic_pairing_service.dart';
import '../../theme/chirpdrop_theme.dart';

/// Displays a simplified first-time trust confirmation prompt retaining
/// out-of-band 6-digit SAS security without exposing raw key codes.
Future<bool?> showTrustConfirmationDialog(
  BuildContext context, {
  required PendingTrustConfirmation confirmation,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => _TrustConfirmationDialog(
      confirmation: confirmation,
    ),
  );
}

class _TrustConfirmationDialog extends StatelessWidget {
  const _TrustConfirmationDialog({required this.confirmation});

  final PendingTrustConfirmation confirmation;

  String _formatSas(String code) {
    if (code.length == 6) {
      return '${code.substring(0, 3)} ${code.substring(3)}';
    }
    return code;
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const ValueKey('trust_confirmation_dialog'),
      backgroundColor: ChirpColors.cardSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: const BorderSide(color: ChirpColors.cardBorder),
      ),
      title: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: ChirpColors.headerMint.withValues(alpha: 0.14),
              border: Border.all(
                color: ChirpColors.headerMint.withValues(alpha: 0.45),
              ),
            ),
            child: const Icon(
              Icons.verified_user_outlined,
              size: 19,
              color: ChirpColors.headerMint,
            ),
          ),
          const SizedBox(width: 10),
          const Expanded(
            child: Text(
              'First-Time Trust Confirmation',
              style: TextStyle(
                color: ChirpColors.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 390,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: ChirpColors.cardElevated,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: ChirpColors.cardBorder),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    confirmation.peerName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: ChirpColors.textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    'Platform: ${confirmation.peerPlatform}',
                    style: const TextStyle(
                      color: ChirpColors.textSecondary,
                      fontSize: 12.5,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Confirm that both devices display the exact same 6-digit security number before trusting this connection:',
              style: TextStyle(
                color: ChirpColors.textSecondary,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
              decoration: BoxDecoration(
                color: ChirpColors.canvas,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: ChirpColors.headerMint.withValues(alpha: 0.48),
                ),
              ),
              child: Center(
                child: Text(
                  _formatSas(confirmation.sasCode),
                  key: const ValueKey('trust_confirmation_sas_code'),
                  style: const TextStyle(
                    color: ChirpColors.headerMint,
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 3.0,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              'Only confirm if you recognize this nearby device. Encrypted sessions remain inactive until confirmed.',
              style: TextStyle(
                color: ChirpColors.textMuted,
                fontSize: 11.5,
                height: 1.35,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('trust_cancel_connection_button'),
          onPressed: () => Navigator.of(context).pop(false),
          style: TextButton.styleFrom(
            foregroundColor: const Color(0xFFFF8F9B),
          ),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          key: const ValueKey('trust_confirm_connection_button'),
          onPressed: () => Navigator.of(context).pop(true),
          style: ElevatedButton.styleFrom(
            backgroundColor: ChirpColors.pillLight,
            foregroundColor: ChirpColors.pillDarkText,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(999),
            ),
          ),
          child: const Text(
            'Confirm Connection',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      ],
    );
  }
}
