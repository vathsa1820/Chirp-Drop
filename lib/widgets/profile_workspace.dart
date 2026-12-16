import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../models/home_models.dart';
import '../services/profile/user_profile_service.dart';
import '../theme/chirpdrop_theme.dart';
import 'peer_avatar.dart';

/// Responsive local user profile page keeping user identity, ChirpDrop ID,
/// and cryptographic device identity strictly separated.
class ProfileWorkspace extends StatefulWidget {
  const ProfileWorkspace({
    super.key,
    required this.profile,
    required this.trustedPeerCount,
    required this.connectedPeerCount,
    required this.securityStatusSummary,
    required this.onSaveDetails,
    required this.onPickPhoto,
    required this.onRemovePhoto,
    this.activePeerName,
    this.onShareProfileWithActivePeer,
    this.isBusy = false,
    this.errorMessage,
  });

  final LocalProfile profile;
  final int trustedPeerCount;
  final int connectedPeerCount;
  final String securityStatusSummary;
  final Future<void> Function(String displayName, String about) onSaveDetails;
  final Future<void> Function() onPickPhoto;
  final Future<void> Function() onRemovePhoto;
  final String? activePeerName;
  final Future<void> Function()? onShareProfileWithActivePeer;
  final bool isBusy;
  final String? errorMessage;

  @override
  State<ProfileWorkspace> createState() => _ProfileWorkspaceState();
}

class _ProfileWorkspaceState extends State<ProfileWorkspace> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _aboutController = TextEditingController();

  bool _isEditing = false;
  bool _saving = false;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    _syncControllers();
  }

  @override
  void didUpdateWidget(covariant ProfileWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_isEditing &&
        (oldWidget.profile.displayName != widget.profile.displayName ||
            oldWidget.profile.about != widget.profile.about)) {
      _syncControllers();
    }
  }

  void _syncControllers() {
    _nameController.text = widget.profile.displayName;
    _aboutController.text = widget.profile.about;
  }

  @override
  void dispose() {
    _nameController.dispose();
    _aboutController.dispose();
    super.dispose();
  }

  Future<void> _submitEdit() async {
    if (_saving) return;
    setState(() {
      _validationError = null;
      _saving = true;
    });
    try {
      final validName = UserProfileValidator.validateDisplayNameOrThrow(
        _nameController.text,
      );
      final validAbout = UserProfileValidator.validateAboutOrThrow(
        _aboutController.text,
      );
      await widget.onSaveDetails(validName, validAbout);
      if (!mounted) return;
      setState(() {
        _isEditing = false;
      });
    } on FormatException catch (e) {
      if (!mounted) return;
      setState(() {
        _validationError = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _validationError = 'Could not save profile: $e';
      });
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
        });
      }
    }
  }

  void _copyChirpId() {
    Clipboard.setData(ClipboardData(text: widget.profile.chirpDropId));
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          backgroundColor: ChirpColors.cardElevated,
          content: Text(
            'Copied ChirpDrop ID ${widget.profile.chirpDropId}',
            style: const TextStyle(color: ChirpColors.textPrimary),
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final profile = widget.profile;
    final hasPhoto =
        profile.photoPath != null && profile.photoPath!.trim().isNotEmpty;
    final busy = widget.isBusy || _saving;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 720;
        final isCompact = constraints.maxWidth < 460;
        final outerPad = isCompact ? 14.0 : 20.0;
        final bottomPad = isWide ? 28.0 : 108.0;

        return ListView(
          padding: EdgeInsets.fromLTRB(outerPad, 8, outerPad, bottomPad),
          children: [
            _ProfileHeroCard(
              profile: profile,
              hasPhoto: hasPhoto,
              isCompact: isCompact,
              isEditing: _isEditing,
              busy: busy,
              onToggleEdit: () {
                setState(() {
                  _validationError = null;
                  _syncControllers();
                  _isEditing = !_isEditing;
                });
              },
              onPickPhoto: busy ? null : widget.onPickPhoto,
              onRemovePhoto: hasPhoto ? widget.onRemovePhoto : null,
              onCopyId: _copyChirpId,
              onShareWithPeer:
                  widget.onShareProfileWithActivePeer != null && !busy
                      ? widget.onShareProfileWithActivePeer
                      : null,
              activePeerName: widget.activePeerName,
            ),
            if (widget.errorMessage != null) ...[
              const SizedBox(height: 12),
              _ProfileAlertBanner(message: widget.errorMessage!),
            ],
            if (_isEditing) ...[
              const SizedBox(height: 14),
              _ProfileEditorCard(
                nameController: _nameController,
                aboutController: _aboutController,
                validationError: _validationError,
                saving: _saving,
                onSave: _submitEdit,
                onCancel: () {
                  setState(() {
                    _validationError = null;
                    _isEditing = false;
                    _syncControllers();
                  });
                },
              ),
            ],
            const SizedBox(height: 14),
            if (isWide)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: _UserIdentityCard(
                      profile: profile,
                      hasPhoto: hasPhoto,
                      busy: busy,
                      onPickPhoto: widget.onPickPhoto,
                      onRemovePhoto: hasPhoto ? widget.onRemovePhoto : null,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: _DeviceIdentityCard(
                      profile: profile,
                      trustedPeerCount: widget.trustedPeerCount,
                      connectedPeerCount: widget.connectedPeerCount,
                      securityStatusSummary: widget.securityStatusSummary,
                    ),
                  ),
                ],
              )
            else ...[
              _UserIdentityCard(
                profile: profile,
                hasPhoto: hasPhoto,
                busy: busy,
                onPickPhoto: widget.onPickPhoto,
                onRemovePhoto: hasPhoto ? widget.onRemovePhoto : null,
              ),
              const SizedBox(height: 12),
              _DeviceIdentityCard(
                profile: profile,
                trustedPeerCount: widget.trustedPeerCount,
                connectedPeerCount: widget.connectedPeerCount,
                securityStatusSummary: widget.securityStatusSummary,
              ),
            ],
          ],
        );
      },
    );
  }
}

class _ProfileHeroCard extends StatelessWidget {
  const _ProfileHeroCard({
    required this.profile,
    required this.hasPhoto,
    required this.isCompact,
    required this.isEditing,
    required this.busy,
    required this.onToggleEdit,
    required this.onCopyId,
    this.onPickPhoto,
    this.onRemovePhoto,
    this.onShareWithPeer,
    this.activePeerName,
  });

  final LocalProfile profile;
  final bool hasPhoto;
  final bool isCompact;
  final bool isEditing;
  final bool busy;
  final VoidCallback onToggleEdit;
  final VoidCallback onCopyId;
  final VoidCallback? onPickPhoto;
  final VoidCallback? onRemovePhoto;
  final Future<void> Function()? onShareWithPeer;
  final String? activePeerName;

  @override
  Widget build(BuildContext context) {
    final coverHeight = isCompact ? 112.0 : 126.0;
    final avatarSize = isCompact ? 80.0 : 90.0;

    return Container(
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(26),
        border: Border.all(color: ChirpColors.cardBorder),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.3),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Teal / cyan gradient cover header.
              Container(
                height: coverHeight,
                width: double.infinity,
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color(0xFF0A434B),
                      Color(0xFF137680),
                      Color(0xFF28A3A4),
                    ],
                  ),
                ),
                child: Stack(
                  children: [
                    Positioned(
                      right: -28,
                      top: -36,
                      child: Container(
                        width: 150,
                        height: 150,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            colors: [
                              Colors.white.withValues(alpha: 0.18),
                              Colors.transparent,
                            ],
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      right: 16,
                      top: 14,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.28),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.2),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.graphic_eq_rounded,
                              size: 13,
                              color: Colors.white,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              profile.platformLabel,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  18,
                  avatarSize * 0.48 + 10,
                  18,
                  18,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Text(
                        profile.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: ChirpColors.textPrimary,
                          fontSize: 22,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.35,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      key: const ValueKey('profile_edit_button'),
                      onPressed: busy ? null : onToggleEdit,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: ChirpColors.textPrimary,
                        side: const BorderSide(color: ChirpColors.cardBorder),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      icon: Icon(
                        isEditing ? Icons.close_rounded : Icons.edit_outlined,
                        size: 15,
                      ),
                      label: Text(
                        isEditing ? 'Close' : 'Edit Profile',
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    InkWell(
                      key: const ValueKey('profile_copy_id_button'),
                      onTap: onCopyId,
                      borderRadius: BorderRadius.circular(999),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFF11292C),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: ChirpColors.headerMint.withValues(
                              alpha: 0.45,
                            ),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.badge_outlined,
                              size: 13.5,
                              color: ChirpColors.headerMint,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              profile.chirpDropId,
                              style: const TextStyle(
                                color: ChirpColors.headerMint,
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 0.4,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Icon(
                              Icons.copy_rounded,
                              size: 12,
                              color: ChirpColors.headerMint.withValues(
                                alpha: 0.85,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (hasPhoto && onRemovePhoto != null)
                      TextButton.icon(
                        key: const ValueKey('profile_remove_photo_button'),
                        onPressed: busy ? null : onRemovePhoto,
                        style: TextButton.styleFrom(
                          foregroundColor: const Color(0xFFF3B7BC),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        icon: const Icon(Icons.delete_outline_rounded, size: 15),
                        label: const Text(
                          'Remove Photo',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                    if (onShareWithPeer != null && activePeerName != null)
                      ElevatedButton.icon(
                        key: const ValueKey('profile_share_active_peer_button'),
                        onPressed: () => onShareWithPeer!(),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF157F87),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 7,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                        icon: const Icon(Icons.send_rounded, size: 14),
                        label: Text(
                          'Share to $activePeerName',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  profile.about.trim().isEmpty
                      ? UserProfileRecord.defaultAbout
                      : profile.about,
                  style: const TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 13.5,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
            ],
          ),
          Positioned(
            left: 18,
            top: coverHeight - avatarSize * 0.58,
            child: SizedBox(
              width: avatarSize + 6,
              height: avatarSize + 6,
              child: Stack(
                children: [
                  PeerAvatar(
                    initials: profile.initials,
                    gradientColors: profile.gradientColors,
                    imagePath: profile.photoPath,
                    size: avatarSize,
                    borderRadius: 26,
                    ringColor: ChirpColors.cardSurface,
                    ringWidth: 4,
                  ),
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: Tooltip(
                      message: 'Select profile photo',
                      child: Material(
                        color: const Color(0xFF157F87),
                        shape: const CircleBorder(),
                        elevation: 3,
                        child: InkWell(
                          key: const ValueKey('profile_change_photo_button'),
                          customBorder: const CircleBorder(),
                          onTap: onPickPhoto,
                          child: Container(
                            width: 30,
                            height: 30,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: ChirpColors.cardSurface,
                                width: 2,
                              ),
                            ),
                            child:
                                busy
                                    ? const Padding(
                                      padding: EdgeInsets.all(6),
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                    : const Icon(
                                      Icons.photo_camera_outlined,
                                      size: 14.5,
                                      color: Colors.white,
                                    ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProfileEditorCard extends StatelessWidget {
  const _ProfileEditorCard({
    required this.nameController,
    required this.aboutController,
    required this.validationError,
    required this.saving,
    required this.onSave,
    required this.onCancel,
  });

  final TextEditingController nameController;
  final TextEditingController aboutController;
  final String? validationError;
  final bool saving;
  final VoidCallback onSave;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: ChirpColors.headerMint.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Edit Profile',
            style: TextStyle(
              color: ChirpColors.textPrimary,
              fontSize: 15.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            'Your display name and About text update locally without changing your ChirpDrop ID or pairing keys.',
            style: TextStyle(
              color: ChirpColors.textSecondary,
              fontSize: 12,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('profile_name_input'),
            controller: nameController,
            maxLength: UserProfileValidator.maxDisplayNameChars,
            style: const TextStyle(color: ChirpColors.textPrimary, fontSize: 14),
            decoration: InputDecoration(
              labelText: 'Display name',
              labelStyle: const TextStyle(color: ChirpColors.textSecondary),
              filled: true,
              fillColor: ChirpColors.cardElevated,
              counterStyle: const TextStyle(
                color: ChirpColors.textMuted,
                fontSize: 11,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: ChirpColors.cardBorder),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: ChirpColors.cardBorder),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: ChirpColors.headerMint),
              ),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('profile_about_input'),
            controller: aboutController,
            maxLength: UserProfileValidator.maxAboutChars,
            maxLines: 2,
            minLines: 1,
            style: const TextStyle(color: ChirpColors.textPrimary, fontSize: 13.5),
            decoration: InputDecoration(
              labelText: 'About / status',
              labelStyle: const TextStyle(color: ChirpColors.textSecondary),
              filled: true,
              fillColor: ChirpColors.cardElevated,
              counterStyle: const TextStyle(
                color: ChirpColors.textMuted,
                fontSize: 11,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: ChirpColors.cardBorder),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: ChirpColors.cardBorder),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: ChirpColors.headerMint),
              ),
            ),
          ),
          if (validationError != null) ...[
            const SizedBox(height: 6),
            Text(
              validationError!,
              style: const TextStyle(color: Color(0xFFFF8F9B), fontSize: 12),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                key: const ValueKey('profile_cancel_edit_button'),
                onPressed: saving ? null : onCancel,
                child: const Text('Cancel'),
              ),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                key: const ValueKey('profile_save_button'),
                onPressed: saving ? null : onSave,
                style: ElevatedButton.styleFrom(
                  backgroundColor: ChirpColors.pillLight,
                  foregroundColor: ChirpColors.pillDarkText,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
                icon:
                    saving
                        ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                        : const Icon(Icons.check_rounded, size: 16),
                label: const Text(
                  'Save Changes',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _UserIdentityCard extends StatelessWidget {
  const _UserIdentityCard({
    required this.profile,
    required this.hasPhoto,
    required this.busy,
    required this.onPickPhoto,
    this.onRemovePhoto,
  });

  final LocalProfile profile;
  final bool hasPhoto;
  final bool busy;
  final VoidCallback onPickPhoto;
  final VoidCallback? onRemovePhoto;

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
          const Row(
            children: [
              Icon(
                Icons.person_outline_rounded,
                size: 17,
                color: ChirpColors.headerMint,
              ),
              SizedBox(width: 7),
              Expanded(
                child: Text(
                  'User Identity',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _InfoRow(
            icon: Icons.badge_outlined,
            label: 'Display Name',
            value: profile.displayName,
          ),
          const Divider(color: ChirpColors.divider, height: 18),
          _InfoRow(
            icon: Icons.fingerprint_rounded,
            label: 'ChirpDrop ID',
            value: '${profile.chirpDropId} (Stable across restarts)',
          ),
          const Divider(color: ChirpColors.divider, height: 18),
          _InfoRow(
            icon: Icons.notes_rounded,
            label: 'About',
            value:
                profile.about.trim().isEmpty
                    ? UserProfileRecord.defaultAbout
                    : profile.about,
          ),
          const Divider(color: ChirpColors.divider, height: 18),
          _InfoRow(
            icon: Icons.photo_outlined,
            label: 'Profile Photo',
            value: hasPhoto ? 'Custom local image set' : 'Default avatar monogram',
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: busy ? null : onPickPhoto,
                style: OutlinedButton.styleFrom(
                  foregroundColor: ChirpColors.textPrimary,
                  side: const BorderSide(color: ChirpColors.cardBorder),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
                icon: const Icon(Icons.photo_library_outlined, size: 15),
                label: Text(
                  hasPhoto ? 'Change Photo' : 'Choose Photo',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              if (onRemovePhoto != null)
                TextButton(
                  onPressed: busy ? null : onRemovePhoto,
                  child: const Text(
                    'Use Default Avatar',
                    style: TextStyle(color: ChirpColors.textSecondary, fontSize: 12),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _DeviceIdentityCard extends StatelessWidget {
  const _DeviceIdentityCard({
    required this.profile,
    required this.trustedPeerCount,
    required this.connectedPeerCount,
    required this.securityStatusSummary,
  });

  final LocalProfile profile;
  final int trustedPeerCount;
  final int connectedPeerCount;
  final String securityStatusSummary;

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
          const Row(
            children: [
              Icon(
                Icons.verified_user_outlined,
                size: 17,
                color: ChirpColors.onlineGreen,
              ),
              SizedBox(width: 7),
              Expanded(
                child: Text(
                  'Device & Security Identity',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _InfoRow(
            icon: Icons.devices_rounded,
            label: 'Device Name',
            value: profile.deviceName,
          ),
          const Divider(color: ChirpColors.divider, height: 18),
          _InfoRow(
            icon: Icons.computer_rounded,
            label: 'Platform',
            value: profile.platformLabel,
          ),
          const Divider(color: ChirpColors.divider, height: 18),
          _InfoRow(
            icon: Icons.lock_outline_rounded,
            label: 'Security Status',
            value: securityStatusSummary,
          ),
          const Divider(color: ChirpColors.divider, height: 18),
          _InfoRow(
            icon: Icons.hub_outlined,
            label: 'Trusted Peers',
            value:
                '$trustedPeerCount remembered • $connectedPeerCount connected',
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: ChirpColors.cardElevated,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: ChirpColors.cardBorder),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.shield_outlined,
                  size: 15,
                  color: ChirpColors.headerMint,
                ),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Cryptographic X25519 keys stay isolated from display name and photo edits. Stored locally with zero cloud or account registration.',
                    style: TextStyle(
                      color: ChirpColors.textSecondary,
                      fontSize: 11.5,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 16, color: ChirpColors.textMuted),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: const TextStyle(
                  color: ChirpColors.textMuted,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                value,
                style: const TextStyle(
                  color: ChirpColors.textPrimary,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ProfileAlertBanner extends StatelessWidget {
  const _ProfileAlertBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF351920),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFF8C3946)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.error_outline_rounded,
            size: 16,
            color: Color(0xFFF3B7BC),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(color: Color(0xFFF3B7BC), fontSize: 12.5),
            ),
          ),
        ],
      ),
    );
  }
}
