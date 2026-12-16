import 'dart:io';

import 'package:chirpdrop/screens/chat_screen.dart';
import 'package:chirpdrop/screens/home_screen.dart';
import 'package:chirpdrop/services/audio_device_selection.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/chat/chat_history_store.dart';
import 'package:chirpdrop/services/discovery/acoustic_discovery_service.dart';
import 'package:chirpdrop/services/ggwave/ggwave_service.dart';
import 'package:chirpdrop/services/security/offline_pairing_service.dart';
import 'package:chirpdrop/services/security/secure_key_storage.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/acoustic_receive_card.dart';
import 'package:chirpdrop/widgets/contacts_devices_workspace.dart';
import 'package:chirpdrop/widgets/security_settings_workspace.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _IdleMockAudioService implements AudioIoService {
  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => false;

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => false;

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) async {
    return AudioCaptureResult(
      samples: Float32List(0),
      sampleRate: 48000,
      channels: 1,
      duration: Duration.zero,
      peak: 0,
      rms: 0,
    );
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    throw const AudioException('No physical mic needed in UI layout test');
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    return AudioPlaybackResult(
      samplesPlayed: samples.length,
      sampleRate: 48000,
      channels: 1,
      duration: Duration.zero,
    );
  }

  @override
  Future<void> dispose() async {}
}

class _StubGgwaveCodec implements GgwaveCodec {
  @override
  Float32List encodeText(
    String text, {
    int protocolId = GgwaveConfig.defaultProtocolId,
    int volume = GgwaveConfig.defaultVolume,
  }) => Float32List(GgwaveConfig.samplesPerFrame);

  @override
  GgwaveReceiverSession createReceiver() => _StubGgwaveRx();
}

class _StubGgwaveRx implements GgwaveReceiverSession {
  bool _closed = false;
  @override
  bool get isClosed => _closed;
  @override
  List<String> feedFloat32(Float32List samples) => const [];
  @override
  String? decodePcmBytes(Uint8List pcmBytes) => null;
  @override
  void close() => _closed = true;
}

Future<({
  Directory tempDir,
  OfflinePairingManager pairing,
  ChatHistoryStore history,
  AcousticDiscoveryService discovery,
  AudioDeviceSelection deviceSelection,
  AcousticSendController sendCtrl,
  AcousticReceiveController rxCtrl,
})> _createIsolatedAppDependencies() async {
  final dir = await Directory.systemTemp.createTemp('chirpdrop_ui_test_');
  final storage = MemorySecureKeyStorage();
  final pairing = OfflinePairingManager(
    storage: storage,
    localDeviceName: 'TestLaptop',
  );
  await pairing.initialize();
  final history = ChatHistoryStore(
    storageDirectory: dir,
    inMemoryOnly: true,
  );
  await history.initialize();
  final deviceSelection = AudioDeviceSelection(
    audioServiceFactory: () => _IdleMockAudioService(),
  );
  final sendCtrl = AcousticSendController(
    audioServiceFactory: () => _IdleMockAudioService(),
    useAdaptiveChunkSize: false,
  );
  final rxCtrl = AcousticReceiveController(
    audioServiceFactory: () => _IdleMockAudioService(),
  );
  final discovery = AcousticDiscoveryService(
    codec: _StubGgwaveCodec(),
    audioServiceFactory: () => _IdleMockAudioService(),
    localDeviceName: 'TestLaptop',
    trustedPeersProvider: () => pairing.trustedPeers,
  );
  return (
    tempDir: dir,
    pairing: pairing,
    history: history,
    discovery: discovery,
    deviceSelection: deviceSelection,
    sendCtrl: sendCtrl,
    rxCtrl: rxCtrl,
  );
}

void main() {
  testWidgets('HomeScreen removes fake sample UI and provides all 4 sections on desktop', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final deps = (await tester.runAsync(_createIsolatedAppDependencies))!;
    addTearDown(() async {
      deps.discovery.dispose();
      deps.sendCtrl.dispose();
      deps.rxCtrl.dispose();
      deps.deviceSelection.dispose();
      if (await deps.tempDir.exists()) {
        await deps.tempDir.delete(recursive: true);
      }
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ChirpDropTheme.dark,
        home: HomeScreen(
          pairingManager: deps.pairing,
          historyStore: deps.history,
          discoveryService: deps.discovery,
          deviceSelection: deps.deviceSelection,
          sendController: deps.sendCtrl,
          receiveController: deps.rxCtrl,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Verify zero fake/placeholder content appears on fresh launch.
    expect(find.text('Adison'), findsNothing);
    expect(find.text('Charlie'), findsNothing);
    expect(find.text('Wi-Fi Direct Ready'), findsNothing);
    expect(find.text('Offline Mesh Ready'), findsNothing);
    expect(find.text('Project Brief.txt'), findsNothing);
    expect(find.text('Empty View'), findsNothing);
    expect(find.text('Show Sample'), findsNothing);

    // Honest empty conversation & discovery prompts are rendered.
    expect(find.text('Recent Chats'), findsOneWidget);
    expect(find.text('No conversations yet'), findsOneWidget);
    expect(find.byKey(const ValueKey('nav_rail_chats')), findsOneWidget);
    expect(find.byKey(const ValueKey('nav_rail_contacts')), findsOneWidget);
    expect(find.byKey(const ValueKey('nav_rail_transfers')), findsOneWidget);
    expect(find.byKey(const ValueKey('nav_rail_security')), findsOneWidget);

    // Switch to dedicated Contacts & Devices section.
    await tester.tap(find.byKey(const ValueKey('nav_rail_contacts')));
    await tester.pumpAndSettle();
    expect(find.byType(ContactsDevicesWorkspace), findsOneWidget);
    expect(find.text('Acoustic Discovery'), findsOneWidget);
    expect(find.text('Trusted Devices'), findsOneWidget);

    // Switch to dedicated Acoustic File Transfer section + inspect collapsible Diagnostics.
    await tester.tap(find.byKey(const ValueKey('nav_rail_transfers')));
    await tester.pumpAndSettle();
    expect(find.text('Acoustic File Sender'), findsOneWidget);
    expect(find.byType(AcousticReceiveCard), findsOneWidget);
    expect(find.byKey(const ValueKey('transfer_diagnostics_toggle')), findsOneWidget);
    expect(find.byKey(const ValueKey('transfer_diagnostics_panel')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('transfer_diagnostics_toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('transfer_diagnostics_panel')), findsOneWidget);
    expect(find.text('Copy Summary'), findsOneWidget);

    // Switch to Security section.
    await tester.tap(find.byKey(const ValueKey('nav_rail_security')));
    await tester.pumpAndSettle();
    expect(find.byType(SecuritySettingsWorkspace), findsOneWidget);
    expect(find.text('Offline Pairing & Keys'), findsOneWidget);
    expect(find.text('Read Privacy Disclosure'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Mobile layout switches cleanly across bottom pill tabs and opens Chat with ChirpText Listen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final deps = (await tester.runAsync(_createIsolatedAppDependencies))!;
    addTearDown(() async {
      deps.discovery.dispose();
      deps.sendCtrl.dispose();
      deps.rxCtrl.dispose();
      deps.deviceSelection.dispose();
      if (await deps.tempDir.exists()) {
        await deps.tempDir.delete(recursive: true);
      }
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ChirpDropTheme.dark,
        home: HomeScreen(
          pairingManager: deps.pairing,
          historyStore: deps.history,
          discoveryService: deps.discovery,
          deviceSelection: deps.deviceSelection,
          sendController: deps.sendCtrl,
          receiveController: deps.rxCtrl,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // All 4 mobile dock destinations exist without overflow.
    expect(find.byKey(const ValueKey('bottom_nav_chats')), findsOneWidget);
    expect(find.byKey(const ValueKey('bottom_nav_contacts')), findsOneWidget);
    expect(find.byKey(const ValueKey('bottom_nav_transfers')), findsOneWidget);
    expect(find.byKey(const ValueKey('bottom_nav_security')), findsOneWidget);

    // Open explicit Broadcast Room chat and verify ChirpText Listen toggle + real attachment tray.
    await tester.tap(find.byKey(const ValueKey('open_broadcast_room_button')));
    await tester.pumpAndSettle();

    expect(find.byType(ChatScreen), findsOneWidget);
    expect(find.text('ChirpText'), findsWidgets);
    expect(find.text('GGWave'), findsNothing);
    expect(find.byKey(const ValueKey('ggwave_listen_toggle_button')), findsOneWidget);
    expect(find.text('Listen'), findsOneWidget);

    // Header shows honest static status without fake Connected/Connecting cycling.
    expect(find.text('Connected'), findsNothing);
    expect(find.text('Connecting'), findsNothing);

    await tester.tap(find.byIcon(Icons.attach_file_rounded));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('attach_gallery_chip')), findsOneWidget);
    expect(find.byKey(const ValueKey('attach_document_chip')), findsOneWidget);
    // Fake sample attachment chips are completely gone.
    expect(find.text('ZIP'), findsNothing);
    expect(find.text('Video'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
