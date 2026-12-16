import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_service.dart';

/// Computes normalized single-bin DFT power at [freqHz] across [samples].
double toneMagnitude(Float32List samples, int sampleRate, double freqHz) {
  var re = 0.0;
  var im = 0.0;
  final w = 2.0 * math.pi * freqHz / sampleRate;
  for (var i = 0; i < samples.length; i++) {
    final s = samples[i];
    final angle = w * i;
    re += s * math.cos(angle);
    im -= s * math.sin(angle);
  }
  return math.sqrt(re * re + im * im) / samples.length;
}

Future<void> main() async {
  final service = createPlatformAudioService();
  try {
    stdout.writeln('=== ChirpDrop 2.0 Windows Audio Hardware Verification ===');
    stdout.writeln('Target format       : ${service.format}');
    final hasPerm = await service.hasMicrophonePermission();
    stdout.writeln('Mic permission      : $hasPerm');

    final inputs = await service.listInputDevices();
    final outputs = await service.listOutputDevices();
    stdout.writeln(
      'Input devices       : ${inputs.map((d) => "[${d.id}] ${d.name} (ch=${d.maxChannels}, ok=${d.supportsTargetFormat})").join(", ")}',
    );
    stdout.writeln(
      'Output devices      : ${outputs.map((d) => "[${d.id}] ${d.name} (ch=${d.maxChannels}, ok=${d.supportsTargetFormat})").join(", ")}',
    );

    if (!hasPerm || inputs.isEmpty || outputs.isEmpty) {
      stderr.writeln('ERROR: Missing microphone permission or audio endpoints.');
      exitCode = 1;
      return;
    }

    stdout.writeln('\n[1/2] Recording 1.0 s ambient microphone audio...');
    final ambient = await service.record(const Duration(seconds: 1));
    stdout.writeln(
      'Ambient capture     : samples=${ambient.samples.length}, sr=${ambient.sampleRate}, '
      'ch=${ambient.channels}, duration=${ambient.duration.inMilliseconds}ms, '
      'peak=${ambient.peak.toStringAsFixed(6)}, rms=${ambient.rms.toStringAsFixed(6)}, '
      'nonZero=${ambient.hasNonZeroAudio}',
    );
    if (ambient.sampleRate != 48000 ||
        ambient.channels != 1 ||
        ambient.samples.length != 48000 ||
        !ambient.hasNonZeroAudio) {
      stderr.writeln('ERROR: Ambient capture failed format or non-zero check.');
      exitCode = 1;
      return;
    }

    const toneFreq = 2000.0;
    const playSamplesCount = 38400; // 0.8 s @ 48 kHz
    final tone = Float32List(playSamplesCount);
    const fadeSamples = 480; // 10 ms Hann fade-in/out to prevent clicks
    for (var i = 0; i < playSamplesCount; i++) {
      var env = 1.0;
      if (i < fadeSamples) {
        env = 0.5 * (1.0 - math.cos(math.pi * i / fadeSamples));
      } else if (i >= playSamplesCount - fadeSamples) {
        final j = playSamplesCount - 1 - i;
        env = 0.5 * (1.0 - math.cos(math.pi * j / fadeSamples));
      }
      tone[i] =
          (0.20 * env * math.sin(2.0 * math.pi * toneFreq * i / 48000)).toDouble();
    }

    stdout.writeln(
      '\n[2/2] Playing 0.8 s 2000 Hz tone while capturing 1.5 s asynchronously...',
    );
    final capFuture = service.record(const Duration(milliseconds: 1500));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final playRes = await service.play(tone);
    final capRes = await capFuture;

    final mag2000 = toneMagnitude(capRes.samples, 48000, 2000.0);
    final mag1600 = toneMagnitude(capRes.samples, 48000, 1600.0);
    final mag2400 = toneMagnitude(capRes.samples, 48000, 2400.0);
    final refSideband = math.max((mag1600 + mag2400) / 2.0, 1e-12);
    final snrToneDb = 20.0 * math.log(mag2000 / refSideband) / math.ln10;

    stdout.writeln(
      'Playback result     : samples=${playRes.samplesPlayed}, sr=${playRes.sampleRate}, '
      'ch=${playRes.channels}, duration=${playRes.duration.inMilliseconds}ms, '
      'device="${playRes.device?.name}"',
    );
    stdout.writeln(
      'Loopback capture    : samples=${capRes.samples.length}, peak=${capRes.peak.toStringAsFixed(6)}, '
      'rms=${capRes.rms.toStringAsFixed(6)}',
    );
    stdout.writeln(
      '2000 Hz tone check  : |X(2000Hz)|=${mag2000.toStringAsFixed(6)}, '
      'sidebands=${refSideband.toStringAsFixed(6)}, ratio=${snrToneDb.toStringAsFixed(2)} dB',
    );

    if (snrToneDb < 10.0) {
      stderr.writeln(
        'ERROR: Captured microphone buffer did not show >= 10 dB 2000 Hz speaker tone.',
      );
      exitCode = 1;
      return;
    }
    stdout.writeln(
      '\nVERDICT: PASS (real 48kHz mono float32 speaker playback & microphone capture verified)',
    );
  } finally {
    await service.dispose();
  }
}
