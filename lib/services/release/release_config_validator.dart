import 'dart:io';

import 'package:flutter/foundation.dart';

import '../platform/platform_interfaces.dart';
import 'app_build_metadata.dart';

enum ReleaseValidationSeverity { warning, error }

@immutable
class ReleaseValidationIssue {
  const ReleaseValidationIssue({
    required this.severity,
    required this.code,
    required this.message,
  });

  final ReleaseValidationSeverity severity;
  final String code;
  final String message;
}

@immutable
class ReleaseValidationReport {
  const ReleaseValidationReport({
    required this.isReleaseMode,
    required this.platform,
    required this.metadata,
    required this.issues,
    required this.verifiedItems,
  });

  final bool isReleaseMode;
  final ChirpHostPlatform platform;
  final Map<String, Object?> metadata;
  final List<ReleaseValidationIssue> issues;
  final List<String> verifiedItems;

  bool get isValid =>
      !issues.any((i) => i.severity == ReleaseValidationSeverity.error);

  List<ReleaseValidationIssue> get errors => issues
      .where((i) => i.severity == ReleaseValidationSeverity.error)
      .toList(growable: false);
}

/// Validates runtime release metadata, rejects debug-only overrides in release,
/// verifies required native libraries/assets, and validates signing preconditions.
class ReleaseConfigValidator {
  const ReleaseConfigValidator._();

  static final RegExp _semverPattern = RegExp(r'^\d+\.\d+\.\d+$');
  static final RegExp _disallowedChannelInRelease = RegExp(
    r'^(debug|dev|test|local-verify)$',
    caseSensitive: false,
  );
  static final RegExp _disallowedKeystoreHints = RegExp(
    r'(debug\.keystore|androiddebugkey|verification|verify|temp|tmp|placeholder|change_me|test|sample|mock)',
    caseSensitive: false,
  );
  static final RegExp _placeholderPackagePattern = RegExp(
    r'^(com\.example(\.|$)|.*\.example(\.|$))',
    caseSensitive: false,
  );

  static ReleaseValidationReport validateConfiguration({
    bool? isReleaseModeOverride,
    ChirpHostPlatform? platformOverride,
    String? appVersionOverride,
    int? buildNumberOverride,
    String? releaseChannelOverride,
    bool debugOverridesEnabled = false,
    bool encryptStagingAtRest = true,
    bool? hasReleaseSigningConfig,
    String? keystoreIdentifierHint,
    Directory? executableDirectoryOverride,
    bool Function(String libraryName)? nativeLibraryChecker,
    bool verifyWindowsBundleFiles = false,
  }) {
    final isRelease = isReleaseModeOverride ?? ChirpDropBuildMetadata.isReleaseBuild;
    final platform = platformOverride ?? detectHostPlatform();
    final version = appVersionOverride ?? ChirpDropBuildMetadata.appVersion;
    final buildNum = buildNumberOverride ?? ChirpDropBuildMetadata.buildNumber;
    final channel = releaseChannelOverride ?? ChirpDropBuildMetadata.releaseChannel;

    final issues = <ReleaseValidationIssue>[];
    final verified = <String>[];

    if (!_semverPattern.hasMatch(version)) {
      issues.add(
        ReleaseValidationIssue(
          severity: ReleaseValidationSeverity.error,
          code: 'INVALID_VERSION',
          message: 'Application version "$version" must follow MAJOR.MINOR.PATCH.',
        ),
      );
    } else {
      verified.add('version=$version+$buildNum');
    }

    if (_placeholderPackagePattern.hasMatch(ChirpDropBuildMetadata.packageId)) {
      issues.add(
        ReleaseValidationIssue(
          severity: ReleaseValidationSeverity.error,
          code: 'PLACEHOLDER_PACKAGE_ID',
          message:
              'Application ID "${ChirpDropBuildMetadata.packageId}" must not use a placeholder example domain.',
        ),
      );
    } else {
      verified.add('packageId=${ChirpDropBuildMetadata.packageId}');
    }

    if (buildNum < 1) {
      issues.add(
        ReleaseValidationIssue(
          severity: ReleaseValidationSeverity.error,
          code: 'INVALID_BUILD_NUMBER',
          message: 'Build number ($buildNum) must be >= 1.',
        ),
      );
    }

    if (isRelease) {
      if (debugOverridesEnabled) {
        issues.add(
          const ReleaseValidationIssue(
            severity: ReleaseValidationSeverity.error,
            code: 'DEBUG_CONFIG_IN_RELEASE',
            message: 'Debug overrides are forbidden in release builds.',
          ),
        );
      }
      if (!encryptStagingAtRest) {
        issues.add(
          const ReleaseValidationIssue(
            severity: ReleaseValidationSeverity.error,
            code: 'UNENCRYPTED_STAGING_IN_RELEASE',
            message: 'Staging encryption at rest must remain enabled in release builds.',
          ),
        );
      }
      if (_disallowedChannelInRelease.hasMatch(channel.trim())) {
        issues.add(
          ReleaseValidationIssue(
            severity: ReleaseValidationSeverity.error,
            code: 'DEBUG_CHANNEL_IN_RELEASE',
            message: 'Release channel "$channel" is invalid for production release.',
          ),
        );
      }
    }

    // Native libraries and assets verification
    if (platform == ChirpHostPlatform.windows) {
      final execDir =
          executableDirectoryOverride ?? File(Platform.resolvedExecutable).parent;
      final checkDir = verifyWindowsBundleFiles ? execDir : null;
      if (checkDir != null) {
        const requiredFiles = <String>[
          'chirpdrop.exe',
          'flutter_windows.dll',
          'ggwave.dll',
        ];
        for (final fileName in requiredFiles) {
          final f = File('${checkDir.path}${Platform.pathSeparator}$fileName');
          if (!f.existsSync()) {
            issues.add(
              ReleaseValidationIssue(
                severity: ReleaseValidationSeverity.error,
                code: 'MISSING_WINDOWS_NATIVE_BINARY',
                message: 'Required Windows release binary missing: $fileName',
              ),
            );
          } else {
            verified.add('windows:$fileName');
          }
        }
        final icu = File(
          '${checkDir.path}${Platform.pathSeparator}data${Platform.pathSeparator}icudtl.dat',
        );
        if (!icu.existsSync()) {
          issues.add(
            const ReleaseValidationIssue(
              severity: ReleaseValidationSeverity.error,
              code: 'MISSING_FLUTTER_ICU_DATA',
              message: 'Missing data/icudtl.dat in Windows bundle.',
            ),
          );
        } else {
          verified.add('windows:data/icudtl.dat');
        }
        if (isRelease) {
          final aot = File(
            '${checkDir.path}${Platform.pathSeparator}data${Platform.pathSeparator}app.so',
          );
          if (!aot.existsSync()) {
            issues.add(
              const ReleaseValidationIssue(
                severity: ReleaseValidationSeverity.error,
                code: 'MISSING_WINDOWS_AOT_SNAPSHOT',
                message: 'Missing data/app.so AOT snapshot in Windows release bundle.',
              ),
            );
          } else {
            verified.add('windows:data/app.so');
          }
        }
      }
    } else if (platform == ChirpHostPlatform.android) {
      if (nativeLibraryChecker != null) {
        if (!nativeLibraryChecker('libggwave.so')) {
          issues.add(
            const ReleaseValidationIssue(
              severity: ReleaseValidationSeverity.error,
              code: 'MISSING_ANDROID_GGWAVE_LIB',
              message: 'Required native library libggwave.so could not be resolved.',
            ),
          );
        } else {
          verified.add('android:libggwave.so');
        }
      }
      if (isRelease) {
        if (hasReleaseSigningConfig == false) {
          issues.add(
            const ReleaseValidationIssue(
              severity: ReleaseValidationSeverity.error,
              code: 'MISSING_ANDROID_SIGNING',
              message: 'Android release builds require valid external signing credentials.',
            ),
          );
        } else if (hasReleaseSigningConfig == true) {
          verified.add('android:externalSigningConfigured');
        }
        if (keystoreIdentifierHint != null &&
            _disallowedKeystoreHints.hasMatch(keystoreIdentifierHint)) {
          issues.add(
            const ReleaseValidationIssue(
              severity: ReleaseValidationSeverity.error,
              code: 'DISALLOWED_VERIFICATION_OR_DEBUG_KEYSTORE',
              message:
                  'Release signing must not use debug or temporary verification keystores.',
            ),
          );
        }
      }
    }

    return ReleaseValidationReport(
      isReleaseMode: isRelease,
      platform: platform,
      metadata: <String, Object?>{
        ...ChirpDropBuildMetadata.toSafeMap(),
        'version': version,
        'buildNumber': buildNum,
        'fullVersion': '$version+$buildNum',
        'releaseChannel': channel,
        'buildMode': isRelease ? 'release' : ChirpDropBuildMetadata.buildModeLabel,
      },
      issues: List<ReleaseValidationIssue>.unmodifiable(issues),
      verifiedItems: List<String>.unmodifiable(verified),
    );
  }
}
