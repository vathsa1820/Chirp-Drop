import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/ggwave/ggwave_service.dart';

const String kTestText = 'ChirpDrop 2.0 GGWave live 🚀';

AudioDeviceInfo? _selectRealtekSpeaker(List<AudioDeviceInfo> outputs) {
  for (final dev in outputs) {
    final lower = dev.name.toLowerCase();
    if (lower.contains('speaker') &&
        lower.contains('realtek') &&
        !lower.contains('headphone') &&
        !lower.contains('headset')) {
      return dev;
    }
  }
  return null;
}

AudioDeviceInfo? _selectAmdMicrophone(List<AudioDeviceInfo> inputs) {
  for (final dev in inputs) {
    final lower = dev.name.toLowerCase();
    if (lower.contains('microphone') && lower.contains('amd')) {
      return dev;
    }
  }
  return null;
}

Future<void> main() async {
  final sb = StringBuffer();
  sb.writeln('=== ChirpDrop 2.0 Physical GGWave Text Verification ===');

  final codec = NativeGgwaveCodec();
  final txAudio = createPlatformAudioService(format: AudioFormat.ofdmDefault);
  final rxAudio = createPlatformAudioService(format: AudioFormat.ofdmDefault);

  try {
    final hasPerm = await rxAudio.hasMicrophonePermission();
    final inputs = await rxAudio.listInputDevices();
    final outputs = await txAudio.listOutputDevices();
    final mic = _selectAmdMicrophone(inputs);
    final speaker = _selectRealtekSpeaker(outputs);

    sb.writeln('Format             : ${rxAudio.format}');
    sb.writeln('Mic permission     : $hasPerm');
    sb.writeln('Selected input     : ${mic?.name} (id=${mic?.id})');
    sb.writeln('Selected output    : ${speaker?.name} (id=${speaker?.id})');

    if (!hasPerm || mic == null || speaker == null) {
      sb.writeln('ERROR              : Required speaker/mic not ready.');
      sb.writeln('FINAL VERDICT      : FAIL');
      await File('physical_ggwave_text_report.txt').writeAsString(sb.toString());
      stdout.write(sb.toString());
      exitCode = 1;
      return;
    }

    final rawPcm = codec.encodeText(kTestText);
    const padSamples = 21600; // 0.45 s at 48 kHz
    final txBuffer = Float32List(padSamples + rawPcm.length + padSamples);
    txBuffer.setAll(padSamples, rawPcm);

    final rxSession = codec.createReceiver();
    final capture = await rxAudio.startCapture(
      inputDeviceId: mic.id,
      chunkFrames: 2048,
    );

    final received = <String>[];
    final completer = Completer<String>();
    final sub = capture.stream.listen((chunk) {
      final msgs = rxSession.feedFloat32(chunk);
      for (final m in msgs) {
        final trimmed = m.trim();
        if (trimmed.isNotEmpty) {
          received.add(trimmed);
          if (!completer.isCompleted) {
            completer.complete(trimmed);
          }
        }
      }
    });

    try {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final playRes = await txAudio.play(txBuffer, outputDeviceId: speaker.id);
      final durationSec =
          playRes.duration.inMilliseconds / Duration.millisecondsPerSecond;

      String? firstRx;
      try {
        firstRx = await completer.future.timeout(const Duration(seconds: 4));
      } on TimeoutException {
        firstRx = null;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));

      final exactMatch = firstRx == kTestText;
      sb.writeln('Original text      : "$kTestText"');
      sb.writeln('TX duration        : ${durationSec.toStringAsFixed(2)} s');
      sb.writeln('RX count           : ${received.length}');
      sb.writeln('Received text      : ${firstRx == null ? "<none>" : "\"$firstRx\""}');
      sb.writeln('Exact UTF-8 match  : $exactMatch');
      sb.writeln('FINAL VERDICT      : ${exactMatch ? "PASS" : "FAIL"}');

      await File('physical_ggwave_text_report.txt').writeAsString(sb.toString());
      stdout.write(sb.toString());
      if (!exactMatch) {
        exitCode = 1;
      }
    } finally {
      await sub.cancel();
      await capture.stop();
      rxSession.close();
    }
  } finally {
    await txAudio.dispose();
    await rxAudio.dispose();
  }
}
