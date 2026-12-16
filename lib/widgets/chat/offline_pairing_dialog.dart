import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/security/security.dart';
import '../../theme/chirpdrop_theme.dart';

/// Shows an offline ECDH + SAS pairing, key-rotation, and encryption settings
/// dialog for a [OfflinePairingManager] instance.
Future<PeerSecuritySession?> showOfflinePairingDialog(
  BuildContext context, {
  required OfflinePairingManager manager,
  PeerSecuritySession? activeSession,
}) {
  return showDialog<PeerSecuritySession?>(
    context: context,
    builder: (context) => _OfflinePairingDialog(
      manager: manager,
      activeSession: activeSession,
    ),
  );
}

class _OfflinePairingDialog extends StatefulWidget {
  const _OfflinePairingDialog({
    required this.manager,
    required this.activeSession,
  });

  final OfflinePairingManager manager;
  final PeerSecuritySession? activeSession;

  @override
  State<_OfflinePairingDialog> createState() => _OfflinePairingDialogState();
}

class _OfflinePairingDialogState extends State<_OfflinePairingDialog> {
  final TextEditingController _remoteCodeController = TextEditingController();
  PairingBundle? _localOffer;
  PairingBundle? _responseToSend;
  PairedPeerRecord? _pendingPeer;
  ChirpCipherSuite _selectedCipher = ChirpCipherSuite.chaCha20Poly1305;
  bool _loading = true;
  String? _error;
  String? _status;

  @override
  void initState() {
    super.initState();
    unawaited(_initManager());
  }

  @override
  void dispose() {
    _remoteCodeController.dispose();
    super.dispose();
  }

  Future<void> _initManager() async {
    try {
      await widget.manager.initialize();
      final offer = await widget.manager.createPairingOffer(
        cipherSuite: _selectedCipher,
      );
      if (!mounted) return;
      setState(() {
        _localOffer = offer;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _regenerateOffer() async {
    setState(() {
      _error = null;
      _status = null;
    });
    final offer = await widget.manager.createPairingOffer(
      cipherSuite: _selectedCipher,
    );
    if (!mounted) return;
    setState(() {
      _localOffer = offer;
      _responseToSend = null;
      _pendingPeer = null;
    });
  }

  Future<void> _processRemoteCode() async {
    final code = _remoteCodeController.text.trim();
    if (code.isEmpty) {
      setState(() => _error = 'Paste a peer CDP2 pairing code.');
      return;
    }
    setState(() {
      _error = null;
      _status = null;
    });
    try {
      final remote = PairingBundle.fromShareableCode(code);
      if (_localOffer != null && _responseToSend == null) {
        // Responder path if user wants to generate response, or Initiator completing:
        final accepted = await widget.manager.acceptPairingOffer(remote);
        if (!mounted) return;
        setState(() {
          _pendingPeer = accepted.peer;
          _responseToSend = accepted.responseBundle;
          _status =
              'Verify 6-digit SAS ${accepted.sasCode} matches peer screen before confirming.';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    }
  }

  Future<void> _completeAsInitiator() async {
    final code = _remoteCodeController.text.trim();
    final offer = _localOffer;
    if (offer == null || code.isEmpty) {
      setState(() => _error = 'Enter the remote peer response code first.');
      return;
    }
    setState(() {
      _error = null;
      _status = null;
    });
    try {
      final remoteResp = PairingBundle.fromShareableCode(code);
      final done = await widget.manager.completePairingWithResponse(
        localOffer: offer,
        remoteResponse: remoteResp,
      );
      if (!mounted) return;
      setState(() {
        _pendingPeer = done.peer;
        _status =
            'Verify 6-digit SAS ${done.sasCode} matches peer screen before confirming.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    }
  }

  Future<void> _confirmTrust(PairedPeerRecord peer) async {
    await widget.manager.confirmPeerTrust(peer.pairId);
    final session = await widget.manager.openVerifiedSession(peer.pairId);
    if (!mounted) return;
    Navigator.of(context).pop(session);
  }

  Future<void> _selectExistingPeer(PairedPeerRecord peer) async {
    if (!peer.isVerified) {
      await _confirmTrust(peer);
      return;
    }
    final session = await widget.manager.openVerifiedSession(peer.pairId);
    if (!mounted) return;
    Navigator.of(context).pop(session);
  }

  Future<void> _rotatePeerKey(PairedPeerRecord peer) async {
    final salt = ChirpCryptoUtils.randomBytes(16);
    final rotated = await widget.manager.rotatePeerKey(
      peer.pairId,
      rotationSalt: salt,
      newCipherSuite: _selectedCipher,
    );
    if (!mounted) return;
    setState(() {
      _pendingPeer = rotated;
      _status =
          'Rotated ${rotated.peerName} to epoch ${rotated.keyEpoch} (${rotated.cipherSuite.displayName}).';
    });
  }

  Future<void> _unpairPeer(int pairId) async {
    await widget.manager.unpairPeer(pairId);
    if (!mounted) return;
    setState(() {
      if (_pendingPeer?.pairId == pairId) _pendingPeer = null;
      _status = 'Removed pairing and wiped stored keys.';
    });
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.activeSession;
    return AlertDialog(
      backgroundColor: ChirpColors.cardSurface,
      title: Row(
        children: [
          const Icon(
            Icons.verified_user_rounded,
            color: ChirpColors.headerPeriwinkle,
            size: 20,
          ),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              'Offline Encryption & Pairing',
              style: TextStyle(
                color: ChirpColors.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          if (active != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: ChirpColors.onlineGreen.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                'E2EE v2 • Epoch ${active.keyEpoch}',
                style: const TextStyle(
                  color: ChirpColors.onlineGreen,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: _loading
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              )
            : SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Local Fingerprint: ${widget.manager.localFingerprint}',
                      style: const TextStyle(
                        color: ChirpColors.textSecondary,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Keystore: ${widget.manager.storage.backendName}',
                      style: const TextStyle(
                        color: ChirpColors.textMuted,
                        fontSize: 11,
                      ),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<ChirpCipherSuite>(
                      initialValue: _selectedCipher,
                      dropdownColor: ChirpColors.cardElevated,
                      decoration: const InputDecoration(
                        labelText: 'AEAD Cipher Suite (v2)',
                        labelStyle: TextStyle(color: ChirpColors.textSecondary),
                      ),
                      items: ChirpCipherSuite.values
                          .map(
                            (c) => DropdownMenuItem<ChirpCipherSuite>(
                              value: c,
                              child: Text(
                                c.displayName,
                                style: const TextStyle(
                                  color: ChirpColors.textPrimary,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          )
                          .toList(growable: false),
                      onChanged: (next) {
                        if (next == null) return;
                        setState(() => _selectedCipher = next);
                        unawaited(_regenerateOffer());
                      },
                    ),
                    const SizedBox(height: 12),
                    if (_localOffer != null) ...[
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'Your Public X25519 Offer Code',
                              style: TextStyle(
                                color: ChirpColors.textSecondary,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: () {
                              Clipboard.setData(
                                ClipboardData(
                                  text: (_responseToSend ?? _localOffer!)
                                      .toShareableCode(),
                                ),
                              );
                              setState(() {
                                _status = 'Copied public pairing bundle to clipboard.';
                              });
                            },
                            icon: const Icon(Icons.copy_rounded, size: 14),
                            label: const Text('Copy Code'),
                          ),
                        ],
                      ),
                      SelectableText(
                        (_responseToSend ?? _localOffer!).toShareableCode(),
                        style: const TextStyle(
                          color: ChirpColors.headerMint,
                          fontSize: 11,
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      controller: _remoteCodeController,
                      style: const TextStyle(
                        color: ChirpColors.textPrimary,
                        fontSize: 12,
                      ),
                      decoration: const InputDecoration(
                        labelText: 'Paste Peer CDP2 Offer or Response Code',
                        labelStyle: TextStyle(color: ChirpColors.textSecondary),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton(
                          onPressed: _processRemoteCode,
                          child: const Text('Accept Offer'),
                        ),
                        OutlinedButton(
                          onPressed: _completeAsInitiator,
                          child: const Text('Complete w/ Response'),
                        ),
                      ],
                    ),
                    if (_pendingPeer != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: ChirpColors.cardElevated,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: ChirpColors.headerPeriwinkle.withValues(alpha: 0.45),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Peer: ${_pendingPeer!.peerName} • SAS Code: ${_pendingPeer!.sasCode}',
                              style: const TextStyle(
                                color: ChirpColors.textPrimary,
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 6),
                            ElevatedButton.icon(
                              onPressed: () => _confirmTrust(_pendingPeer!),
                              icon: const Icon(Icons.check_circle_outline, size: 16),
                              label: const Text('Confirm SAS & Activate E2EE'),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (widget.manager.pairedPeers.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      const Text(
                        'Paired Peers',
                        style: TextStyle(
                          color: ChirpColors.textSecondary,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 6),
                      for (final peer in widget.manager.pairedPeers)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            '${peer.peerName} (SAS ${peer.sasCode} • Epoch ${peer.keyEpoch})',
                            style: const TextStyle(
                              color: ChirpColors.textPrimary,
                              fontSize: 12,
                            ),
                          ),
                          subtitle: Text(
                            '${peer.peerFingerprint} • ${peer.cipherSuite.displayName}',
                            style: const TextStyle(
                              color: ChirpColors.textMuted,
                              fontSize: 11,
                            ),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: 'Rotate Epoch Key',
                                onPressed: () => _rotatePeerKey(peer),
                                icon: const Icon(
                                  Icons.refresh_rounded,
                                  size: 16,
                                  color: ChirpColors.headerPeriwinkle,
                                ),
                              ),
                              IconButton(
                                tooltip: 'Unpair & Wipe Keys',
                                onPressed: () => _unpairPeer(peer.pairId),
                                icon: const Icon(
                                  Icons.delete_outline_rounded,
                                  size: 16,
                                  color: Color(0xFFFF6B6B),
                                ),
                              ),
                              TextButton(
                                onPressed: () => _selectExistingPeer(peer),
                                child: Text(
                                  peer.isVerified ? 'Use' : 'Verify',
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        _error!,
                        style: const TextStyle(
                          color: Color(0xFFFF6B6B),
                          fontSize: 12,
                        ),
                      ),
                    ],
                    if (_status != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        _status!,
                        style: const TextStyle(
                          color: ChirpColors.headerMint,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
      ),
      actions: [
        if (active != null)
          TextButton(
            onPressed: () => Navigator.of(context).pop(null),
            child: const Text('Switch to Legacy v1'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(active),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
