import 'dart:typed_data';

import '../modem/ofdm_config.dart';
import '../security/chirp_crypto.dart';
import '../security/offline_pairing_service.dart';
import 'transfer_models.dart';

/// Reliable ARQ transfer mode negotiated between sender and receiver.
enum TransferMode {
  stopAndWait(0x01, 'Stop-and-Wait'),
  selectiveRepeat(0x02, 'Selective-Repeat');

  const TransferMode(this.wireCode, this.label);

  final int wireCode;
  final String label;

  static TransferMode fromWireCode(int code) {
    for (final mode in TransferMode.values) {
      if (mode.wireCode == code) return mode;
    }
    throw FileTransferProtocolException(
      'Unsupported transfer mode wire code 0x${code.toRadixString(16).padLeft(2, '0')}.',
    );
  }
}

/// Local configurable transfer policy governing modulation modes, discrete
/// chunk geometry, ACK windows, and capability negotiation opt-in.
///
/// Conservative production defaults (`TransferPolicy.conservative`):
/// - Modulation: `{QPSK}` only
/// - Chunk sizes: `32..256` bytes (`maxChunkSize = 256`)
/// - ACK windows: `{1}` (`Stop-and-Wait`)
/// - Experimental/high-throughput negotiation disabled by default.
class TransferPolicy {
  TransferPolicy({
    List<OfdmModulation> supportedModulations = const <OfdmModulation>[
      OfdmModulation.qpsk,
    ],
    OfdmModulation? preferredModulation,
    List<int> supportedChunkSizes = conservativeChunkSizes,
    int? maxChunkSize,
    int? preferredChunkSize,
    List<int> supportedAckWindows = const <int>[1],
    int? preferredAckWindow,
    this.enableSelectiveRepeat = false,
    this.enableCapabilityNegotiation = false,
  }) : supportedModulations = List<OfdmModulation>.unmodifiable(
         _validateModulations(supportedModulations),
       ),
       preferredModulation =
           preferredModulation ??
           (supportedModulations.contains(OfdmModulation.qpsk)
               ? OfdmModulation.qpsk
               : supportedModulations.first),
       supportedChunkSizes = List<int>.unmodifiable(
         _validateChunkSizes(supportedChunkSizes),
       ),
       maxChunkSize =
           maxChunkSize ?? _validateChunkSizes(supportedChunkSizes).last,
       preferredChunkSize =
           preferredChunkSize ?? _validateChunkSizes(supportedChunkSizes).last,
       supportedAckWindows = List<int>.unmodifiable(
         _validateAckWindows(supportedAckWindows),
       ),
       preferredAckWindow =
           preferredAckWindow ??
           (enableSelectiveRepeat
               ? _validateAckWindows(supportedAckWindows).last
               : 1) {
    if (!this.supportedModulations.contains(this.preferredModulation)) {
      throw FileTransferProtocolException(
        'preferredModulation (${this.preferredModulation.label}) must be in supportedModulations.',
      );
    }
    if (!this.supportedChunkSizes.contains(this.maxChunkSize)) {
      throw FileTransferProtocolException(
        'maxChunkSize (${this.maxChunkSize}) must be in supportedChunkSizes (${this.supportedChunkSizes}).',
      );
    }
    if (!this.supportedChunkSizes.contains(this.preferredChunkSize) ||
        this.preferredChunkSize > this.maxChunkSize) {
      throw FileTransferProtocolException(
        'preferredChunkSize (${this.preferredChunkSize}) must be in '
        'supportedChunkSizes and <= maxChunkSize (${this.maxChunkSize}).',
      );
    }
    if (!this.supportedAckWindows.contains(this.preferredAckWindow)) {
      throw FileTransferProtocolException(
        'preferredAckWindow (${this.preferredAckWindow}) must be in supportedAckWindows (${this.supportedAckWindows}).',
      );
    }
    if (!enableSelectiveRepeat && this.preferredAckWindow != 1) {
      throw const FileTransferProtocolException(
        'preferredAckWindow > 1 requires enableSelectiveRepeat = true.',
      );
    }
    if (enableSelectiveRepeat &&
        !this.supportedAckWindows.any((w) => w > 1)) {
      throw const FileTransferProtocolException(
        'enableSelectiveRepeat requires a supported ACK window of 4 or 8.',
      );
    }
  }

  /// All discrete OFDM payload chunk sizes supported by ChirpDrop 2.0.
  static const List<int> allSupportedChunkSizes = <int>[
    32,
    64,
    128,
    256,
    512,
    960,
  ];

  /// Conservative production chunk sizes capped at 256 bytes.
  static const List<int> conservativeChunkSizes = <int>[32, 64, 128, 256];

  /// Conservative production maximum chunk size (bytes).
  static const int conservativeMaxChunkSize = 256;

  /// Conservative production ACK window size (`1` = Stop-and-Wait).
  static const int conservativeAckWindow = 1;

  /// Supported ACK window sizes (`1` = Stop-and-Wait; `4`, `8` = Selective-Repeat).
  static const List<int> allSupportedAckWindows = <int>[1, 4, 8];

  /// Conservative default production policy (QPSK, <= 256 B, Stop-and-Wait W=1).
  static final TransferPolicy conservative = TransferPolicy();

  /// Opt-in policy supporting BPSK/QPSK/16-QAM, chunks up to 960 B, and Selective-Repeat W=1,4,8.
  factory TransferPolicy.negotiable({
    List<OfdmModulation> supportedModulations = const <OfdmModulation>[
      OfdmModulation.bpsk,
      OfdmModulation.qpsk,
      OfdmModulation.qam16,
    ],
    OfdmModulation preferredModulation = OfdmModulation.qpsk,
    List<int> supportedChunkSizes = allSupportedChunkSizes,
    int maxChunkSize = 960,
    int preferredChunkSize = 256,
    List<int> supportedAckWindows = allSupportedAckWindows,
    int preferredAckWindow = 4,
    bool enableSelectiveRepeat = true,
  }) {
    return TransferPolicy(
      supportedModulations: supportedModulations,
      preferredModulation: preferredModulation,
      supportedChunkSizes: supportedChunkSizes,
      maxChunkSize: maxChunkSize,
      preferredChunkSize: preferredChunkSize,
      supportedAckWindows: supportedAckWindows,
      preferredAckWindow: preferredAckWindow,
      enableSelectiveRepeat: enableSelectiveRepeat,
      enableCapabilityNegotiation: true,
    );
  }

  final List<OfdmModulation> supportedModulations;
  final OfdmModulation preferredModulation;
  final List<int> supportedChunkSizes;
  final int maxChunkSize;
  final int preferredChunkSize;
  final List<int> supportedAckWindows;
  final int preferredAckWindow;
  final bool enableSelectiveRepeat;
  final bool enableCapabilityNegotiation;

  bool supportsModulation(OfdmModulation mode) =>
      supportedModulations.contains(mode);

  bool supportsChunkSize(int chunkSize) =>
      chunkSize <= maxChunkSize && supportedChunkSizes.contains(chunkSize);

  bool supportsAckWindow(int windowSize) =>
      supportedAckWindows.contains(windowSize);

  TransferCapabilityOffer toOffer({
    Uint8List? sessionNonce,
    int? overridePreferredChunkSize,
  }) {
    final prefChunk = overridePreferredChunkSize ?? preferredChunkSize;
    return TransferCapabilityOffer(
      capabilityVersion: TransferProtocolConstants.capabilityProtocolVersion,
      supportedModulations: supportedModulations,
      preferredModulation: preferredModulation,
      supportedChunkSizes: supportedChunkSizes,
      maxChunkSize: maxChunkSize,
      preferredChunkSize: supportsChunkSize(prefChunk) ? prefChunk : maxChunkSize,
      supportedAckWindows: supportedAckWindows,
      preferredAckWindow: preferredAckWindow,
      supportsSelectiveRepeat: enableSelectiveRepeat,
      sessionNonce: sessionNonce ?? ChirpCryptoUtils.randomBytes(16),
    );
  }

  static List<OfdmModulation> _validateModulations(List<OfdmModulation> raw) {
    if (raw.isEmpty) {
      throw const FileTransferProtocolException(
        'supportedModulations must not be empty.',
      );
    }
    return raw.toSet().toList(growable: false)
      ..sort((a, b) => a.wireId.compareTo(b.wireId));
  }

  static List<int> _validateChunkSizes(List<int> raw) {
    if (raw.isEmpty) {
      throw const FileTransferProtocolException(
        'supportedChunkSizes must not be empty.',
      );
    }
    final distinct = raw.toSet().toList(growable: false)..sort();
    for (final c in distinct) {
      if (!allSupportedChunkSizes.contains(c)) {
        throw FileTransferProtocolException(
          'Unsupported chunk size $c; allowed sizes are $allSupportedChunkSizes.',
        );
      }
    }
    return distinct;
  }

  static List<int> _validateAckWindows(List<int> raw) {
    if (raw.isEmpty) {
      throw const FileTransferProtocolException(
        'supportedAckWindows must not be empty.',
      );
    }
    final distinct = raw.toSet().toList(growable: false)..sort();
    for (final w in distinct) {
      if (!allSupportedAckWindows.contains(w)) {
        throw FileTransferProtocolException(
          'Unsupported ACK window size $w; allowed windows are $allSupportedAckWindows.',
        );
      }
    }
    return distinct;
  }
}

/// Versioned capability offer sent prior to `META` in QPSK baseline mode.
class TransferCapabilityOffer {
  TransferCapabilityOffer({
    this.capabilityVersion = TransferProtocolConstants.capabilityProtocolVersion,
    required List<OfdmModulation> supportedModulations,
    required this.preferredModulation,
    required List<int> supportedChunkSizes,
    required this.maxChunkSize,
    int? preferredChunkSize,
    required List<int> supportedAckWindows,
    required this.preferredAckWindow,
    required this.supportsSelectiveRepeat,
    Uint8List? sessionNonce,
  }) : supportedModulations = List<OfdmModulation>.unmodifiable(
         TransferPolicy._validateModulations(supportedModulations),
       ),
       supportedChunkSizes = List<int>.unmodifiable(
         TransferPolicy._validateChunkSizes(supportedChunkSizes),
       ),
       preferredChunkSize = preferredChunkSize ?? maxChunkSize,
       supportedAckWindows = List<int>.unmodifiable(
         TransferPolicy._validateAckWindows(supportedAckWindows),
       ),
       sessionNonce = Uint8List.fromList(
         sessionNonce ?? ChirpCryptoUtils.randomBytes(16),
       ) {
    if (capabilityVersion != TransferProtocolConstants.capabilityProtocolVersion) {
      throw FileTransferProtocolException(
        'Unsupported capability version $capabilityVersion '
        '(supported: ${TransferProtocolConstants.capabilityProtocolVersion}).',
      );
    }
    if (!this.supportedModulations.contains(preferredModulation)) {
      throw FileTransferProtocolException(
        'Offer preferredModulation (${preferredModulation.label}) is not listed in supportedModulations.',
      );
    }
    if (!this.supportedChunkSizes.contains(maxChunkSize)) {
      throw FileTransferProtocolException(
        'Offer maxChunkSize ($maxChunkSize) is not in supportedChunkSizes.',
      );
    }
    if (!this.supportedChunkSizes.contains(this.preferredChunkSize) ||
        this.preferredChunkSize > maxChunkSize) {
      throw FileTransferProtocolException(
        'Offer preferredChunkSize (${this.preferredChunkSize}) exceeds maxChunkSize ($maxChunkSize).',
      );
    }
    if (!this.supportedAckWindows.contains(preferredAckWindow)) {
      throw FileTransferProtocolException(
        'Offer preferredAckWindow ($preferredAckWindow) is not in supportedAckWindows.',
      );
    }
    if (!supportsSelectiveRepeat && preferredAckWindow > 1) {
      throw const FileTransferProtocolException(
        'Offer sets preferredAckWindow > 1 without supportsSelectiveRepeat.',
      );
    }
    if (this.sessionNonce.length != 16) {
      throw FileTransferProtocolException(
        'Offer sessionNonce must be 16 bytes, got ${this.sessionNonce.length}.',
      );
    }
  }

  final int capabilityVersion;
  final List<OfdmModulation> supportedModulations;
  final OfdmModulation preferredModulation;
  final List<int> supportedChunkSizes;
  final int maxChunkSize;
  final int preferredChunkSize;
  final List<int> supportedAckWindows;
  final int preferredAckWindow;
  final bool supportsSelectiveRepeat;
  final Uint8List sessionNonce;

  int get modulationMask {
    int mask = 0;
    for (final m in supportedModulations) {
      mask |= 1 << (m.wireId - 1);
    }
    return mask;
  }

  int get chunkSizeMask {
    int mask = 0;
    for (int i = 0; i < TransferPolicy.allSupportedChunkSizes.length; i++) {
      if (supportedChunkSizes.contains(TransferPolicy.allSupportedChunkSizes[i])) {
        mask |= 1 << i;
      }
    }
    return mask;
  }

  int get ackWindowMask {
    int mask = 0;
    for (int i = 0; i < TransferPolicy.allSupportedAckWindows.length; i++) {
      if (supportedAckWindows.contains(TransferPolicy.allSupportedAckWindows[i])) {
        mask |= 1 << i;
      }
    }
    return mask;
  }

  static List<OfdmModulation> modulationsFromMask(int mask) {
    if (mask == 0 || (mask & ~0x07) != 0) {
      throw FileTransferProtocolException(
        'Invalid modulation capability mask 0x${mask.toRadixString(16)}.',
      );
    }
    final out = <OfdmModulation>[];
    for (final m in OfdmModulation.values) {
      if ((mask & (1 << (m.wireId - 1))) != 0) {
        out.add(m);
      }
    }
    return out;
  }

  static List<int> chunkSizesFromMask(int mask) {
    if (mask == 0 || (mask & ~0x3F) != 0) {
      throw FileTransferProtocolException(
        'Invalid chunk-size capability mask 0x${mask.toRadixString(16)}.',
      );
    }
    final out = <int>[];
    for (int i = 0; i < TransferPolicy.allSupportedChunkSizes.length; i++) {
      if ((mask & (1 << i)) != 0) {
        out.add(TransferPolicy.allSupportedChunkSizes[i]);
      }
    }
    return out;
  }

  static List<int> ackWindowsFromMask(int mask) {
    if (mask == 0 || (mask & ~0x07) != 0) {
      throw FileTransferProtocolException(
        'Invalid ACK window capability mask 0x${mask.toRadixString(16)}.',
      );
    }
    final out = <int>[];
    for (int i = 0; i < TransferPolicy.allSupportedAckWindows.length; i++) {
      if ((mask & (1 << i)) != 0) {
        out.add(TransferPolicy.allSupportedAckWindows[i]);
      }
    }
    return out;
  }
}

/// Versioned capability negotiation response binding selected modulation,
/// chunk geometry, ACK window, and transfer mode.
class TransferCapabilityAccept {
  TransferCapabilityAccept({
    this.capabilityVersion = TransferProtocolConstants.capabilityProtocolVersion,
    required this.accepted,
    required this.selectedModulation,
    required this.selectedChunkSize,
    required this.selectedAckWindow,
    required this.selectedMode,
    required Uint8List echoedSessionNonce,
    Uint8List? authenticatedBindingTag,
    this.rejectionReason,
  }) : echoedSessionNonce = Uint8List.fromList(echoedSessionNonce),
       authenticatedBindingTag = authenticatedBindingTag != null
           ? Uint8List.fromList(authenticatedBindingTag)
           : null {
    if (capabilityVersion != TransferProtocolConstants.capabilityProtocolVersion) {
      throw FileTransferProtocolException(
        'Unsupported capability accept version $capabilityVersion.',
      );
    }
    if (!TransferPolicy.allSupportedChunkSizes.contains(selectedChunkSize)) {
      throw FileTransferProtocolException(
        'Unsupported selectedChunkSize $selectedChunkSize.',
      );
    }
    if (!TransferPolicy.allSupportedAckWindows.contains(selectedAckWindow)) {
      throw FileTransferProtocolException(
        'Unsupported selectedAckWindow $selectedAckWindow.',
      );
    }
    if ((selectedMode == TransferMode.stopAndWait && selectedAckWindow != 1) ||
        (selectedMode == TransferMode.selectiveRepeat && selectedAckWindow <= 1)) {
      throw FileTransferProtocolException(
        'Inconsistent transferMode (${selectedMode.label}) with ackWindow=$selectedAckWindow.',
      );
    }
    if (this.echoedSessionNonce.length != 16) {
      throw FileTransferProtocolException(
        'echoedSessionNonce must be 16 bytes, got ${this.echoedSessionNonce.length}.',
      );
    }
    if (this.authenticatedBindingTag != null &&
        this.authenticatedBindingTag!.length != 32) {
      throw FileTransferProtocolException(
        'authenticatedBindingTag must be 32 bytes, got ${this.authenticatedBindingTag!.length}.',
      );
    }
  }

  final int capabilityVersion;
  final bool accepted;
  final OfdmModulation selectedModulation;
  final int selectedChunkSize;
  final int selectedAckWindow;
  final TransferMode selectedMode;
  final Uint8List echoedSessionNonce;
  final Uint8List? authenticatedBindingTag;
  final String? rejectionReason;
}

/// Mutually agreed (or safely fallen-back) session parameters shared by sender
/// and receiver for the lifetime of a transfer.
class NegotiatedTransferProfile {
  NegotiatedTransferProfile({
    required this.negotiationVersion,
    required this.modulation,
    required this.chunkSize,
    required this.ackWindowSize,
    required this.transferMode,
    this.usedSafeFallback = false,
    this.fallbackReason,
    Uint8List? authenticatedBindingTag,
  }) : authenticatedBindingTag = authenticatedBindingTag != null
           ? Uint8List.fromList(authenticatedBindingTag)
           : null {
    if (!TransferPolicy.allSupportedChunkSizes.contains(chunkSize)) {
      throw FileTransferProtocolException('Unsupported chunkSize=$chunkSize.');
    }
    if (!TransferPolicy.allSupportedAckWindows.contains(ackWindowSize)) {
      throw FileTransferProtocolException(
        'Unsupported ackWindowSize=$ackWindowSize.',
      );
    }
    if ((transferMode == TransferMode.stopAndWait && ackWindowSize != 1) ||
        (transferMode == TransferMode.selectiveRepeat && ackWindowSize <= 1)) {
      throw FileTransferProtocolException(
        'TransferMode ${transferMode.label} disagrees with ackWindowSize=$ackWindowSize.',
      );
    }
  }

  /// Safe conservative v1 fallback profile (`QPSK`, `<= 256 B`, `Stop-and-Wait`, `W=1`).
  factory NegotiatedTransferProfile.legacyFallback({
    int requestedChunkSize = TransferProtocolConstants.defaultChunkSize,
    String? reason,
  }) {
    final safeChunk = TransferPolicy.conservativeChunkSizes.contains(
          requestedChunkSize,
        )
        ? requestedChunkSize
        : (requestedChunkSize > TransferPolicy.conservativeMaxChunkSize
              ? TransferPolicy.conservativeMaxChunkSize
              : TransferProtocolConstants.defaultChunkSize);
    return NegotiatedTransferProfile(
      negotiationVersion: TransferProtocolConstants.wireProtocolVersionV1,
      modulation: OfdmModulation.qpsk,
      chunkSize: safeChunk,
      ackWindowSize: TransferPolicy.conservativeAckWindow,
      transferMode: TransferMode.stopAndWait,
      usedSafeFallback: true,
      fallbackReason: reason,
    );
  }

  final int negotiationVersion;
  final OfdmModulation modulation;
  final int chunkSize;
  final int ackWindowSize;
  final TransferMode transferMode;
  final bool usedSafeFallback;
  final String? fallbackReason;
  final Uint8List? authenticatedBindingTag;

  bool get isBoundToAuthenticatedSession => authenticatedBindingTag != null;
}

/// Deterministic capability negotiator with downgrade protection and safe
/// v1 fallback handling.
abstract final class TransferNegotiator {
  /// Builds canonical transcript bytes bound into HMAC-SHA256 when a verified
  /// [PeerSecuritySession] is active.
  static Uint8List buildCanonicalTranscript({
    required TransferCapabilityOffer offer,
    required bool accepted,
    required OfdmModulation selectedModulation,
    required int selectedChunkSize,
    required int selectedAckWindow,
    required TransferMode selectedMode,
  }) {
    final out = Uint8List(31);
    final view = ByteData.sublistView(out);
    out[0] = offer.capabilityVersion;
    out[1] = offer.modulationMask;
    out[2] = offer.preferredModulation.wireId;
    out[3] = offer.chunkSizeMask;
    view.setUint16(4, offer.maxChunkSize, Endian.big);
    out[6] = offer.ackWindowMask;
    out[7] = offer.preferredAckWindow;
    out[8] = offer.supportsSelectiveRepeat ? 1 : 0;
    out.setAll(9, offer.sessionNonce); // 9..24
    out[25] = accepted ? 1 : 0;
    out[26] = selectedModulation.wireId;
    view.setUint16(27, selectedChunkSize, Endian.big);
    out[29] = selectedAckWindow;
    out[30] = selectedMode.wireCode;
    return out;
  }

  /// Receiver-side evaluation of a peer [offer] against [localPolicy].
  static ({
    TransferCapabilityAccept accept,
    NegotiatedTransferProfile profile,
  }) negotiateOffer({
    required TransferCapabilityOffer offer,
    required TransferPolicy localPolicy,
    PeerSecuritySession? authenticatedSession,
  }) {
    if (!localPolicy.enableCapabilityNegotiation) {
      final fallback = NegotiatedTransferProfile.legacyFallback(
        requestedChunkSize: offer.preferredChunkSize,
        reason: 'Capability negotiation disabled by local conservative policy.',
      );
      final transcript = buildCanonicalTranscript(
        offer: offer,
        accepted: false,
        selectedModulation: fallback.modulation,
        selectedChunkSize: fallback.chunkSize,
        selectedAckWindow: fallback.ackWindowSize,
        selectedMode: fallback.transferMode,
      );
      final tag = authenticatedSession?.computeCapabilityBindingTag(transcript);
      final accept = TransferCapabilityAccept(
        accepted: false,
        selectedModulation: fallback.modulation,
        selectedChunkSize: fallback.chunkSize,
        selectedAckWindow: fallback.ackWindowSize,
        selectedMode: fallback.transferMode,
        echoedSessionNonce: offer.sessionNonce,
        authenticatedBindingTag: tag,
        rejectionReason: fallback.fallbackReason,
      );
      return (accept: accept, profile: fallback);
    }

    final mutualMods = offer.supportedModulations
        .where(localPolicy.supportedModulations.contains)
        .toList(growable: false);
    if (mutualMods.isEmpty) {
      final fallback = NegotiatedTransferProfile.legacyFallback(
        reason: 'No mutually supported OFDM modulation mode.',
      );
      final transcript = buildCanonicalTranscript(
        offer: offer,
        accepted: false,
        selectedModulation: fallback.modulation,
        selectedChunkSize: fallback.chunkSize,
        selectedAckWindow: fallback.ackWindowSize,
        selectedMode: fallback.transferMode,
      );
      final tag = authenticatedSession?.computeCapabilityBindingTag(transcript);
      final accept = TransferCapabilityAccept(
        accepted: false,
        selectedModulation: fallback.modulation,
        selectedChunkSize: fallback.chunkSize,
        selectedAckWindow: fallback.ackWindowSize,
        selectedMode: fallback.transferMode,
        echoedSessionNonce: offer.sessionNonce,
        authenticatedBindingTag: tag,
        rejectionReason: fallback.fallbackReason,
      );
      return (accept: accept, profile: fallback);
    }

    final OfdmModulation selectedMod;
    if (mutualMods.contains(offer.preferredModulation)) {
      selectedMod = offer.preferredModulation;
    } else if (mutualMods.contains(localPolicy.preferredModulation)) {
      selectedMod = localPolicy.preferredModulation;
    } else if (mutualMods.contains(OfdmModulation.qpsk)) {
      selectedMod = OfdmModulation.qpsk;
    } else {
      selectedMod = mutualMods.last;
    }

    final maxCap = offer.maxChunkSize < localPolicy.maxChunkSize
        ? offer.maxChunkSize
        : localPolicy.maxChunkSize;
    final mutualChunks = offer.supportedChunkSizes
        .where(
          (c) => c <= maxCap && localPolicy.supportedChunkSizes.contains(c),
        )
        .toList(growable: false)
      ..sort();
    if (mutualChunks.isEmpty) {
      final fallback = NegotiatedTransferProfile.legacyFallback(
        reason: 'No mutually supported chunk size within bounds.',
      );
      final transcript = buildCanonicalTranscript(
        offer: offer,
        accepted: false,
        selectedModulation: fallback.modulation,
        selectedChunkSize: fallback.chunkSize,
        selectedAckWindow: fallback.ackWindowSize,
        selectedMode: fallback.transferMode,
      );
      final tag = authenticatedSession?.computeCapabilityBindingTag(transcript);
      final accept = TransferCapabilityAccept(
        accepted: false,
        selectedModulation: fallback.modulation,
        selectedChunkSize: fallback.chunkSize,
        selectedAckWindow: fallback.ackWindowSize,
        selectedMode: fallback.transferMode,
        echoedSessionNonce: offer.sessionNonce,
        authenticatedBindingTag: tag,
        rejectionReason: fallback.fallbackReason,
      );
      return (accept: accept, profile: fallback);
    }

    final int selectedChunk = mutualChunks.contains(offer.preferredChunkSize)
        ? offer.preferredChunkSize
        : mutualChunks.last;

    final allowSelectiveRepeat =
        offer.supportsSelectiveRepeat && localPolicy.enableSelectiveRepeat;
    final mutualWindows = offer.supportedAckWindows
        .where(localPolicy.supportedAckWindows.contains)
        .toList(growable: false)
      ..sort();

    final int selectedWindow;
    final TransferMode selectedMode;
    if (allowSelectiveRepeat && mutualWindows.any((w) => w > 1)) {
      selectedWindow = mutualWindows.contains(offer.preferredAckWindow) &&
              offer.preferredAckWindow > 1
          ? offer.preferredAckWindow
          : mutualWindows.last;
      selectedMode = TransferMode.selectiveRepeat;
    } else {
      selectedWindow = TransferPolicy.conservativeAckWindow;
      selectedMode = TransferMode.stopAndWait;
    }

    final transcript = buildCanonicalTranscript(
      offer: offer,
      accepted: true,
      selectedModulation: selectedMod,
      selectedChunkSize: selectedChunk,
      selectedAckWindow: selectedWindow,
      selectedMode: selectedMode,
    );
    final tag = authenticatedSession?.computeCapabilityBindingTag(transcript);

    final accept = TransferCapabilityAccept(
      accepted: true,
      selectedModulation: selectedMod,
      selectedChunkSize: selectedChunk,
      selectedAckWindow: selectedWindow,
      selectedMode: selectedMode,
      echoedSessionNonce: offer.sessionNonce,
      authenticatedBindingTag: tag,
    );
    final profile = NegotiatedTransferProfile(
      negotiationVersion: TransferProtocolConstants.wireProtocolVersionV2,
      modulation: selectedMod,
      chunkSize: selectedChunk,
      ackWindowSize: selectedWindow,
      transferMode: selectedMode,
      authenticatedBindingTag: tag,
    );
    return (accept: accept, profile: profile);
  }

  /// Sender-side validation and finalization of a remote [remoteAccept]
  /// response, verifying nonce freshness, policy intersection, and MAC binding.
  static NegotiatedTransferProfile finalizeNegotiation({
    required TransferCapabilityOffer localOffer,
    required TransferCapabilityAccept remoteAccept,
    required TransferPolicy localPolicy,
    PeerSecuritySession? authenticatedSession,
  }) {
    if (!ChirpCryptoUtils.constantTimeEquals(
      remoteAccept.echoedSessionNonce,
      localOffer.sessionNonce,
    )) {
      throw const AuthenticationFailedException(
        'CAPABILITY_ACCEPT echoedSessionNonce mismatch (possible replay).',
      );
    }

    if (authenticatedSession != null) {
      final tag = remoteAccept.authenticatedBindingTag;
      if (tag == null) {
        throw const SecurityDowngradeException(
          'Rejected unauthenticated CAPABILITY_ACCEPT on paired encrypted session.',
        );
      }
      final transcript = buildCanonicalTranscript(
        offer: localOffer,
        accepted: remoteAccept.accepted,
        selectedModulation: remoteAccept.selectedModulation,
        selectedChunkSize: remoteAccept.selectedChunkSize,
        selectedAckWindow: remoteAccept.selectedAckWindow,
        selectedMode: remoteAccept.selectedMode,
      );
      authenticatedSession.verifyCapabilityBindingTag(transcript, tag);
    }

    if (!remoteAccept.accepted) {
      return NegotiatedTransferProfile.legacyFallback(
        requestedChunkSize: localPolicy.preferredChunkSize,
        reason: remoteAccept.rejectionReason ?? 'Peer rejected optimization offer.',
      );
    }

    if (!localPolicy.supportsModulation(remoteAccept.selectedModulation) ||
        !localOffer.supportedModulations.contains(remoteAccept.selectedModulation)) {
      throw FileTransferProtocolException(
        'Peer selected unsupported/unoffered modulation ${remoteAccept.selectedModulation.label}.',
      );
    }
    if (!localPolicy.supportsChunkSize(remoteAccept.selectedChunkSize) ||
        !localOffer.supportedChunkSizes.contains(remoteAccept.selectedChunkSize) ||
        remoteAccept.selectedChunkSize > localOffer.maxChunkSize) {
      throw FileTransferProtocolException(
        'Peer selected unsupported chunk size ${remoteAccept.selectedChunkSize}.',
      );
    }
    if (!localPolicy.supportsAckWindow(remoteAccept.selectedAckWindow) ||
        !localOffer.supportedAckWindows.contains(remoteAccept.selectedAckWindow)) {
      throw FileTransferProtocolException(
        'Peer selected unsupported ACK window ${remoteAccept.selectedAckWindow}.',
      );
    }
    if (remoteAccept.selectedMode == TransferMode.selectiveRepeat &&
        (!localPolicy.enableSelectiveRepeat || !localOffer.supportsSelectiveRepeat)) {
      throw const FileTransferProtocolException(
        'Peer selected Selective-Repeat when not enabled in policy.',
      );
    }

    return NegotiatedTransferProfile(
      negotiationVersion: TransferProtocolConstants.wireProtocolVersionV2,
      modulation: remoteAccept.selectedModulation,
      chunkSize: remoteAccept.selectedChunkSize,
      ackWindowSize: remoteAccept.selectedAckWindow,
      transferMode: remoteAccept.selectedMode,
      authenticatedBindingTag: remoteAccept.authenticatedBindingTag,
    );
  }
}
