import 'package:material_ui/material_ui.dart';

import '../../models/chat_models.dart';
import '../../models/home_models.dart';
import '../../services/profile/contact_exchange_codec.dart';
import '../../theme/chirpdrop_theme.dart';
import '../peer_avatar.dart';

/// Compact preview card rendered inside a [ChatMessageBubble] for `CDC1`
/// acoustic contact cards. Never auto-saves or confers cryptographic trust.
class ContactCardPreview extends StatelessWidget {
  const ContactCardPreview({
    super.key,
    required this.card,
    required this.isSent,
    this.savedContact,
    this.onSaveContact,
  });

  final ChatContactCardData card;
  final bool isSent;
  final SavedContactRecord? savedContact;
  final VoidCallback? onSaveContact;

  bool get _hasChanges =>
      savedContact != null &&
      (savedContact!.displayName != card.displayName ||
          savedContact!.about != card.about);

  bool get _isExactSaved => savedContact != null && !_hasChanges;

  @override
  Widget build(BuildContext context) {
    final trimmedAbout = card.about.trim();

    return Container(
      key: ValueKey('contact_card_preview_${card.chirpDropId}'),
      constraints: const BoxConstraints(minWidth: 220, maxWidth: 300),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color:
            isSent
                ? Colors.black.withValues(alpha: 0.24)
                : ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color:
              isSent
                  ? Colors.white.withValues(alpha: 0.14)
                  : ChirpColors.cardBorder,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(
                Icons.contact_page_rounded,
                size: 14,
                color: ChirpColors.headerMint,
              ),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Contact Card',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: ChirpColors.headerMint,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: ChirpColors.cardElevated,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: ChirpColors.cardBorder),
                ),
                child: const Text(
                  'Not paired',
                  style: TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              PeerAvatar(
                initials: initialsFromName(card.displayName),
                gradientColors: avatarGradientForSeed(card.chirpDropId),
                size: 40,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      card.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ChirpColors.textPrimary,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      card.chirpDropId,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ChirpColors.textSecondary,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.3,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (trimmedAbout.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              trimmedAbout,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: ChirpColors.textSecondary,
                fontSize: 12,
                height: 1.32,
              ),
            ),
          ],
          if (!isSent && onSaveContact != null) ...[
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child:
                  _isExactSaved
                      ? OutlinedButton.icon(
                        key: ValueKey('save_contact_button_${card.chirpDropId}'),
                        onPressed: null,
                        style: OutlinedButton.styleFrom(
                          disabledForegroundColor: ChirpColors.headerMint,
                          side: BorderSide(
                            color: ChirpColors.headerMint.withValues(alpha: 0.4),
                          ),
                          padding: const EdgeInsets.symmetric(vertical: 7),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        icon: const Icon(Icons.check_rounded, size: 15),
                        label: const Text(
                          'Saved',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      )
                      : ElevatedButton.icon(
                        key: ValueKey('save_contact_button_${card.chirpDropId}'),
                        onPressed: onSaveContact,
                        style: ElevatedButton.styleFrom(
                          backgroundColor:
                              _hasChanges
                                  ? ChirpColors.headerMint
                                  : ChirpColors.pillLight,
                          foregroundColor: ChirpColors.pillDarkText,
                          padding: const EdgeInsets.symmetric(vertical: 7),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        icon: Icon(
                          _hasChanges
                              ? Icons.sync_rounded
                              : Icons.person_add_alt_1_rounded,
                          size: 15,
                        ),
                        label: Text(
                          _hasChanges ? 'Update Contact' : 'Save Contact',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
            ),
          ],
        ],
      ),
    );
  }
}
