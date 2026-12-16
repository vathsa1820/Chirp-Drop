import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_device_selection.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/platform/platform.dart';
import 'package:chirpdrop/services/release/release.dart';
import 'package:chirpdrop/services/src/android_audio_backend.dart';
import 'package:chirpdrop/widgets/audio_device_dialog.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeDeniedAudioService implements AudioIoService {
  _FakeDeniedAudioService({required this.permissionGranted});

  final bool permissionGranted;
  bool _disposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => false;

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<void> dispose() async {
    _disposed = true;
  }

  @override
  Future<bool> hasMicrophonePermission() async => permissionGranted;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [
    AudioDeviceInfo(
      id: '1',
      name: 'Built-in Mic',
      isInput: true,
      isOutput: false,
      maxChannels: 1,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [
    AudioDeviceInfo(
      id: '2',
      name: 'Speaker',
      isInput: false,
      isOutput: true,
      maxChannels: 2,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    return AudioPlaybackResult(
      samplesPlayed: samples.length,
      sampleRate: 48000,
      channels: 1,
      duration: Duration(microseconds: (samples.length * 1e6 / 48000).round()),
    );
  }

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) {
    throw UnimplementedError();
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) {
    throw UnimplementedError();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Task 1: Centralized Metadata & Release Config Validation', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('chirpdrop_release_cfg_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('exposes centralized version and safe build metadata', () {
      expect(ChirpDropBuildMetadata.appName, 'ChirpDrop');
      expect(ChirpDropBuildMetadata.companyName, 'ChirpDrop');
      expect(ChirpDropBuildMetadata.packageId, 'com.chirpdrop.app');
      expect(ChirpDropBuildMetadata.appVersion, '1.0.0');
      expect(ChirpDropBuildMetadata.buildNumber, greaterThanOrEqualTo(1));
      expect(
        ChirpDropBuildMetadata.fullVersion,
        '${ChirpDropBuildMetadata.appVersion}+${ChirpDropBuildMetadata.buildNumber}',
      );
      final map = ChirpDropBuildMetadata.toSafeMap();
      expect(map['appName'], 'ChirpDrop');
      expect(map['companyName'], 'ChirpDrop');
      expect(map['packageId'], 'com.chirpdrop.app');
      expect(map['version'], ChirpDropBuildMetadata.appVersion);
      expect(map['buildNumber'], ChirpDropBuildMetadata.buildNumber);
      expect(
        ChirpLogSanitizer.containsPotentialSecret(map.toString()),
        isFalse,
      );
    });

    test('enforces permanent com.chirpdrop.app identity and release hardening across platforms', () {
      final root = Directory.current;
      final gradle = File('${root.path}/android/app/build.gradle.kts').readAsStringSync();
      expect(gradle, contains('namespace = "com.chirpdrop.app"'));
      expect(gradle, contains('applicationId = "com.chirpdrop.app"'));
      expect(gradle, contains('isDebuggable = false'));
      expect(gradle, contains('isJniDebuggable = false'));
      expect(gradle, contains('isMinifyEnabled = true'));
      expect(gradle, contains('isShrinkResources = true'));
      expect(gradle, isNot(contains('CHIRPDROP_ALLOW_VERIFICATION_KEYSTORE')));

      final manifest =
          File('${root.path}/android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(manifest, contains('android:label="ChirpDrop"'));
      expect(manifest, contains('android:allowBackup="false"'));
      expect(manifest, contains('android:usesCleartextTraffic="false"'));
      expect(
        File('${root.path}/android/app/proguard-rules.pro').existsSync(),
        isTrue,
      );
      expect(
        File('${root.path}/android/app/src/main/kotlin/com/chirpdrop/app/MainActivity.kt')
            .readAsStringSync(),
        contains('package com.chirpdrop.app'),
      );

      final winRc = File('${root.path}/windows/runner/Runner.rc').readAsStringSync();
      expect(winRc, contains('"CompanyName", "ChirpDrop"'));
      expect(winRc, contains('"ProductName", "ChirpDrop"'));
      expect(winRc, isNot(contains('com.example')));
      final winMain = File('${root.path}/windows/runner/main.cpp').readAsStringSync();
      expect(winMain, contains('L"ChirpDrop"'));

      final macConfig =
          File('${root.path}/macos/Runner/Configs/AppInfo.xcconfig').readAsStringSync();
      expect(macConfig, contains('PRODUCT_NAME = ChirpDrop'));
      expect(macConfig, contains('PRODUCT_BUNDLE_IDENTIFIER = com.chirpdrop.app'));
      final iosPlist = File('${root.path}/ios/Runner/Info.plist').readAsStringSync();
      expect(iosPlist, contains('<string>ChirpDrop</string>'));
      final iosPbx =
          File('${root.path}/ios/Runner.xcodeproj/project.pbxproj').readAsStringSync();
      expect(iosPbx, contains('PRODUCT_BUNDLE_IDENTIFIER = com.chirpdrop.app;'));
      expect(iosPbx, isNot(contains('com.example.chirpdrop')));
    });

    test('rejects debug configurations and unencrypted staging in release builds', () {
      final invalidReport = ReleaseConfigValidator.validateConfiguration(
        isReleaseModeOverride: true,
        platformOverride: ChirpHostPlatform.windows,
        releaseChannelOverride: 'debug',
        debugOverridesEnabled: true,
        encryptStagingAtRest: false,
        verifyWindowsBundleFiles: false,
      );
      expect(invalidReport.isValid, isFalse);
      final codes = invalidReport.errors.map((e) => e.code).toSet();
      expect(codes, contains('DEBUG_CONFIG_IN_RELEASE'));
      expect(codes, contains('UNENCRYPTED_STAGING_IN_RELEASE'));
      expect(codes, contains('DEBUG_CHANNEL_IN_RELEASE'));
    });

    test('verifies required Windows release binaries and ICU/AOT assets', () {
      final missingBundle = ReleaseConfigValidator.validateConfiguration(
        isReleaseModeOverride: true,
        platformOverride: ChirpHostPlatform.windows,
        executableDirectoryOverride: tempDir,
        verifyWindowsBundleFiles: true,
      );
      expect(missingBundle.isValid, isFalse);
      expect(
        missingBundle.errors.map((e) => e.code),
        containsAll([
          'MISSING_WINDOWS_NATIVE_BINARY',
          'MISSING_FLUTTER_ICU_DATA',
          'MISSING_WINDOWS_AOT_SNAPSHOT',
        ]),
      );

      for (final bin in [
        'chirpdrop.exe',
        'flutter_windows.dll',
        'ggwave.dll',
      ]) {
        File('${tempDir.path}${Platform.pathSeparator}$bin')
            .writeAsBytesSync(const [1]);
      }
      final dataDir = Directory('${tempDir.path}${Platform.pathSeparator}data')
        ..createSync();
      File('${dataDir.path}${Platform.pathSeparator}icudtl.dat')
          .writeAsBytesSync(const [1]);
      File('${dataDir.path}${Platform.pathSeparator}app.so')
          .writeAsBytesSync(const [1]);

      final validWin = ReleaseConfigValidator.validateConfiguration(
        isReleaseModeOverride: true,
        platformOverride: ChirpHostPlatform.windows,
        executableDirectoryOverride: tempDir,
        verifyWindowsBundleFiles: true,
      );
      expect(validWin.isValid, isTrue);
      expect(validWin.verifiedItems, contains('windows:ggwave.dll'));
      expect(validWin.verifiedItems, contains('windows:data/app.so'));
    });

    test('rejects missing Android libggwave.so, missing signing, and temp keystores', () {
      final invalidAndroid = ReleaseConfigValidator.validateConfiguration(
        isReleaseModeOverride: true,
        platformOverride: ChirpHostPlatform.android,
        hasReleaseSigningConfig: false,
        keystoreIdentifierHint: 'E:/temp/chirpdrop-verify-keystore.jks',
        nativeLibraryChecker: (_) => false,
      );
      expect(invalidAndroid.isValid, isFalse);
      expect(
        invalidAndroid.errors.map((e) => e.code),
        containsAll([
          'MISSING_ANDROID_GGWAVE_LIB',
          'MISSING_ANDROID_SIGNING',
          'DISALLOWED_VERIFICATION_OR_DEBUG_KEYSTORE',
        ]),
      );

      final validAndroid = ReleaseConfigValidator.validateConfiguration(
        isReleaseModeOverride: true,
        platformOverride: ChirpHostPlatform.android,
        hasReleaseSigningConfig: true,
        keystoreIdentifierHint: 'E:/keys/prod-release.jks',
        nativeLibraryChecker: (lib) => lib == 'libggwave.so',
      );
      expect(validAndroid.isValid, isTrue);
      expect(validAndroid.verifiedItems, contains('android:libggwave.so'));
      expect(
        validAndroid.verifiedItems,
        contains('android:externalSigningConfigured'),
      );
    });
  });

  group('Task 1: Privacy Disclosures, Log Redaction & Android Permission Handling', () {
    const channel = MethodChannel('chirpdrop/android_audio');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('disclosures explain acoustic audio, offline operation, local storage & encryption', () {
      final text = ChirpPrivacyDisclosures.formatPlainText().toLowerCase();
      expect(text, contains('microphone'));
      expect(text, contains('speaker'));
      expect(text, contains('without internet'));
      expect(text, contains('wi-fi'));
      expect(text, contains('bluetooth'));
      expect(text, contains('local storage'));
      expect(text, contains('x25519'));
      expect(text, contains('chacha20'));
      expect(text, contains('aes-256-gcm'));
      expect(ChirpPrivacyDisclosures.items.length, 4);
    });

    test('log sanitizer and safe logger redact private keys, session keys, pairing bundles & plaintext', () {
      final logger = ChirpSafeLogger();
      logger.error(
        'Pairing',
        'Failed bundle=CDP2:abcDEF1234567890_secret sessionKey=0123456789abcdef0123456789abcdef masterKey=topsecretkey fileContent="HELLO_WORLD" token=deadbeefcafebabe0123456789abcdef',
      );
      final line = logger.entries.single.formatLine();
      expect(line, isNot(contains('abcDEF1234567890_secret')));
      expect(line, isNot(contains('topsecretkey')));
      expect(line, isNot(contains('HELLO_WORLD')));
      expect(line, isNot(contains('deadbeefcafebabe')));
      expect(line, contains('[REDACTED]'));
      expect(ChirpLogSanitizer.containsPotentialSecret(line), isFalse);

      final sanitizedMap = ChirpLogSanitizer.sanitizeMap(<String, Object?>{
        'transferId': 42,
        'privateKey': 'secret-priv',
        'sessionKey': 'secret-sess',
        'fileBytes': 'raw-data',
        'note': 'bundle CDP2:xyzSecret9876543210',
      });
      expect(sanitizedMap.containsKey('privateKey'), isFalse);
      expect(sanitizedMap.containsKey('sessionKey'), isFalse);
      expect(sanitizedMap.containsKey('fileBytes'), isFalse);
      expect(sanitizedMap['note'], 'bundle CDP2:[REDACTED]');
    });

    test('Android audio channel handles runtime permission denial and opens app settings', () async {
      var openedSettings = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            switch (call.method) {
              case 'hasMicrophonePermission':
                return false;
              case 'getMicrophonePermissionState':
                return <String, Object?>{
                  'granted': false,
                  'shouldShowRationale': true,
                  'canOpenSettings': true,
                };
              case 'openAppSettings':
                openedSettings = true;
                return true;
              default:
                return null;
            }
          });

      final transport = MethodChannelAndroidAudioTransport();
      expect(await transport.hasMicrophonePermission(), isFalse);
      final state = await transport.getMicrophonePermissionState();
      expect(state.granted, isFalse);
      expect(state.shouldShowRationale, isTrue);
      expect(state.canOpenSettings, isTrue);
      expect(await transport.openAppSettings(), isTrue);
      expect(openedSettings, isTrue);
    });

    testWidgets('AudioDeviceDialog displays permission denial guidance & opens Privacy Notice', (tester) async {
      final selection = AudioDeviceSelection(
        audioServiceFactory: () => _FakeDeniedAudioService(
          permissionGranted: false,
        ),
      );
      await selection.refreshDevices();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => showAudioDeviceDialog(
                  context,
                  selection: selection,
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Enable Microphone permission in OS settings'),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('audio_privacy_info_button')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('privacy_disclosure_dialog')),
        findsOneWidget,
      );
      expect(find.textContaining('Offline-Only Transmission'), findsOneWidget);
      expect(find.textContaining('Encryption, Pairing & Audit Scope'), findsOneWidget);
    });
  });
}
