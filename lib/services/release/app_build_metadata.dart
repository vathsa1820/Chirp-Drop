import 'package:flutter/foundation.dart';

/// Centralized application version, package identity, and build metadata.
class ChirpDropBuildMetadata {
  const ChirpDropBuildMetadata._();

  static const String appName = 'ChirpDrop';
  static const String companyName = 'ChirpDrop';
  static const String packageId = 'com.chirpdrop.app';
  static const String copyrightNotice =
      'Copyright (C) 2026 ChirpDrop. All rights reserved.';
  static const String protocolVersionLabel = 'CD-OFDM-v1/v2 + GGWave';

  static const String appVersion = String.fromEnvironment(
    'CHIRPDROP_VERSION',
    defaultValue: '1.0.0',
  );

  static const int buildNumber = int.fromEnvironment(
    'CHIRPDROP_BUILD_NUMBER',
    defaultValue: 1,
  );

  static const String releaseChannel = String.fromEnvironment(
    'CHIRPDROP_RELEASE_CHANNEL',
    defaultValue: 'controlled-release',
  );

  static String get fullVersion => '$appVersion+$buildNumber';

  static bool get isReleaseBuild => kReleaseMode;
  static bool get isProfileBuild => kProfileMode;
  static bool get isDebugBuild => kDebugMode;

  static String get buildModeLabel {
    if (kReleaseMode) return 'release';
    if (kProfileMode) return 'profile';
    return 'debug';
  }

  /// Safe, secret-free build metadata map suitable for diagnostics & support info.
  static Map<String, Object?> toSafeMap() => <String, Object?>{
    'appName': appName,
    'companyName': companyName,
    'packageId': packageId,
    'version': appVersion,
    'buildNumber': buildNumber,
    'fullVersion': fullVersion,
    'buildMode': buildModeLabel,
    'releaseChannel': releaseChannel,
    'protocol': protocolVersionLabel,
  };
}
