import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/modem/modem.dart';

const String kTestPayloadText = 'ChirpDrop 2.0';
const int kTestPacketId = 2031;
const double kWaveformScaleOfDefault = 1.0;
const int kSampleRate = 48000;
const double kPreSilenceSeconds = 0.25;
const double kPostSilenceSeconds = 0.50;
const Duration kRecordDuration = Duration(milliseconds: 2200);
const Duration kPlaybackLeadDelay = Duration(milliseconds: 250);

/// Independent bitwise IEEE 802.3 CRC-32 verifier (separate from modem table).
int independentIeeeCrc32(List<int> data) {
  int crc = 0xFFFFFFFF;
  for (final byte in data) {
    crc ^= byte;
    for (int i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? ((crc >>> 1) ^ 0xEDB88320) : (crc >>> 1);
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

/// Zero-phase raised-cosine-tapered 1100-3600 Hz bandpass filter applied in the
/// verification tool without modifying any existing modem modules.
Float64List applyZeroPhaseBandpass(
  List<double> samples, {
  int sampleRate = kSampleRate,
  double fLowStop = 950.0,
  double fLowPass = 1100.0,
  double fHighPass = 3600.0,
  double fHighStop = 3750.0,
}) {
  int nfft = 8;
  final target = math.max(8, 2 * samples.length);
  while (nfft < target) {
    nfft <<= 1;
  }

  final fft = Radix2Fft.forSize(nfft);
  final re = Float64List(nfft);
  final im = Float64List(nfft);
  for (int i = 0; i < samples.length; i++) {
    re[i] = samples[i];
  }
  fft.transformInPlace(re, im, inverse: false);

  final df = sampleRate / nfft;
  for (int k = 0; k <= nfft ~/ 2; k++) {
    final freq = k * df;
    double gain = 0.0;
    if (freq >= fLowPass && freq <= fHighPass) {
      gain = 1.0;
    } else if (freq > fLowStop && freq < fLowPass) {
      gain =
          0.5 *
          (1.0 - math.cos(math.pi * (freq - fLowStop) / (fLowPass - fLowStop)));
    } else if (freq > fHighPass && freq < fHighStop) {
      gain =
          0.5 *
          (1.0 +
              math.cos(math.pi * (freq - fHighPass) / (fHighStop - fHighPass)));
    }

    re[k] *= gain;
    im[k] *= gain;
    if (k > 0 && k < nfft ~/ 2) {
      final neg = nfft - k;
      re[neg] *= gain;
      im[neg] *= gain;
    }
  }

  fft.transformInPlace(re, im, inverse: true);
  return Float64List.fromList(Float64List.sublistView(re, 0, samples.length));
}

/// Writes mono 16-bit PCM WAV bytes from normalized float samples.
Future<void> writeMonoPcm16Wav(
  String path,
  List<double> samples, {
  int sampleRate = kSampleRate,
}) async {
  final sampleCount = samples.length;
  final dataBytes = sampleCount * 2;
  final totalBytes = 44 + dataBytes;
  final out = Uint8List(totalBytes);
  final header = ByteData.sublistView(out, 0, 44);

  // RIFF header
  out.setAll(0, ascii.encode('RIFF'));
  header.setUint32(4, 36 + dataBytes, Endian.little);
  out.setAll(8, ascii.encode('WAVE'));

  // fmt chunk
  out.setAll(12, ascii.encode('fmt '));
  header.setUint32(16, 16, Endian.little); // PCM
  header.setUint16(20, 1, Endian.little); // Linear PCM
  header.setUint16(22, 1, Endian.little); // Mono
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);

  // data chunk
  out.setAll(36, ascii.encode('data'));
  header.setUint32(40, dataBytes, Endian.little);

  final pcmView = ByteData.sublistView(out, 44);
  for (int i = 0; i < sampleCount; i++) {
    final scaled = (samples[i] * 32767.0).round().clamp(-32768, 32767);
    pcmView.setInt16(i * 2, scaled, Endian.little);
  }

  await File(path).writeAsBytes(out, flush: true);
}

({double peak, double rms, int clippedCount}) measureSignal(List<double> samples) {
  double peak = 0.0;
  double sumSq = 0.0;
  int clipped = 0;
  for (final s in samples) {
    final a = s.abs();
    if (a > peak) peak = a;
    if (a >= 0.999) clipped++;
    sumSq += s * s;
  }
  final rms = samples.isEmpty ? 0.0 : math.sqrt(sumSq / samples.length);
  return (peak: peak, rms: rms, clippedCount: clipped);
}

({
  bool passed,
  IntegratedFrameDecodeResult? result,
  String? error,
  double maxEnvelope,
  double maxRhoAbs,
  int maxEnvIndex,
  bool? indepCrcOk,
  bool? exactPayloadMatch,
  String? recoveredText,
})
evaluateDecode({
  required String label,
  required List<double> samples,
  required OfdmIntegratedModem modem,
  required OfdmSynchronizer sync,
  required Uint8List expectedPayload,
}) {
  final corr = sync.computeChirpCorrelation(samples);
  double maxEnv = -1.0;
  int maxEnvIdx = 0;
  double maxRho = -1.0;
  for (int i = 0; i < corr.envelope.length; i++) {
    if (corr.envelope[i] > maxEnv) {
      maxEnv = corr.envelope[i];
      maxEnvIdx = i;
    }
    final r = corr.rho[i].abs();
    if (r > maxRho) maxRho = r;
  }

  try {
    final res = modem.decodeFrame(
      samples,
      expectedPayloadLength: expectedPayload.length,
      referenceAmplitude:
          OfdmConfig.defaultAmplitude * kWaveformScaleOfDefault,
    );

    final wire = res.wireBytes;
    final body = wire.sublist(0, wire.length - crcSize);
    final trailerCrc = ByteData.sublistView(
      wire,
      wire.length - crcSize,
      wire.length,
    ).getUint32(0, Endian.big);
    final indepCrc = independentIeeeCrc32(body);
    final crcOk =
        (indepCrc == trailerCrc) && (indepCrc == res.crc32);

    bool bytesEqual = res.payload.length == expectedPayload.length;
    if (bytesEqual) {
      for (int i = 0; i < expectedPayload.length; i++) {
        if (res.payload[i] != expectedPayload[i]) {
          bytesEqual = false;
          break;
        }
      }
    }

    String decodedText;
    try {
      decodedText = utf8.decode(res.payload);
    } catch (_) {
      decodedText = '<non-UTF8 bytes: ${res.payload.length}>';
    }

    final ok = crcOk && bytesEqual && res.packetId == kTestPacketId;
    return (
      passed: ok,
      result: res,
      error: ok ? null : 'Payload/ID/CRC check failed ($label)',
      maxEnvelope: maxEnv,
      maxRhoAbs: maxRho,
      maxEnvIndex: maxEnvIdx,
      indepCrcOk: crcOk,
      exactPayloadMatch: bytesEqual,
      recoveredText: decodedText,
    );
  } catch (e) {
    return (
      passed: false,
      result: null,
      error: e.toString(),
      maxEnvelope: maxEnv,
      maxRhoAbs: maxRho,
      maxEnvIndex: maxEnvIdx,
      indepCrcOk: null,
      exactPayloadMatch: null,
      recoveredText: null,
    );
  }
}

void formatDecodeReport(
  StringBuffer sb,
  String title,
  dynamic eval,
) {
  sb.writeln('--- $title ---');
  sb.writeln(
    'Max chirp envelope : ${eval.maxEnvelope.toStringAsFixed(6)} at idx=${eval.maxEnvIndex}, '
    'max |rho|=${eval.maxRhoAbs.toStringAsFixed(6)}',
  );
  final IntegratedFrameDecodeResult? res = eval.result;
  if (res == null) {
    sb.writeln('Decode outcome     : FAILED');
    sb.writeln('Error              : ${eval.error}');
    return;
  }
  sb.writeln(
    'Decoder path       : '
    '${res.usedPilotChannelFallback ? "FALLBACK (0.75 * H_ltf + 0.25 * H_pilot_linear)" : "PRIMARY (LTF only)"}',
  );
  sb.writeln('Chirp detection    : idx=${res.detectedChirpIndex} (${res.detectedTimeSeconds.toStringAsFixed(4)} s), confidence=${res.detectionConfidence.toStringAsFixed(6)}');
  sb.writeln(
    'CFO estimation     : est=${res.cfoResult.estimatedCfoHz.toStringAsFixed(4)} Hz, '
    'residual=${res.cfoResult.residualCfoHz.toStringAsFixed(4)} Hz, '
    'ltf_rel_error=${res.cfoResult.ltfRelErrorBefore.toStringAsFixed(4)} -> ${res.cfoResult.ltfRelErrorAfter.toStringAsFixed(4)}',
  );
  sb.writeln(
    'LTF channel        : mean|H|=${res.channelEstimate.meanMagnitude.toStringAsFixed(4)}, '
    'min|H|=${res.channelEstimate.minMagnitude.toStringAsFixed(4)}, '
    'max|H|=${res.channelEstimate.maxMagnitude.toStringAsFixed(4)}, '
    'dynRange=${res.channelEstimate.dynamicRangeDb.toStringAsFixed(2)} dB, '
    'consistency=${res.channelEstimate.ltfPairConsistency.toStringAsFixed(4)}, '
    'estChSNR=${res.channelEstimate.estimatedSnrDb.toStringAsFixed(2)} dB, '
    'ltfInband=${res.channelEstimate.inbandEnergyRatio.toStringAsFixed(4)}',
  );
  sb.writeln(
    'Payload / FEC      : symbols=${res.symbolCount}, '
    'pilotGainRatio=${res.meanPilotGainRatio.toStringAsFixed(4)}, '
    'mean|CPE|=${res.meanResidualCpeRad.toStringAsFixed(4)} rad, '
    'payloadInband=${res.payloadInbandEnergyRatio.toStringAsFixed(4)}, '
    'EVM=${res.constellationEvmDb.toStringAsFixed(2)} dB, '
    'minMargin=${res.minConstellationMargin.toStringAsFixed(4)}, '
    'rawHardBitErrors=${res.rawHardBitErrorsEstimated}',
  );
  sb.writeln(
    'Packet recovered   : packetId=${res.packetId}, '
    'wireLen=${res.wireBytes.length} B, '
    'payloadText="${eval.recoveredText}", '
    'exactPayloadMatch=${eval.exactPayloadMatch}, '
    'indepCrcOk=${eval.indepCrcOk} (0x${res.crc32.toRadixString(16).padLeft(8, '0')})',
  );
  sb.writeln('Decode outcome     : ${eval.passed ? "PASS" : "FAIL"}');
}

AudioDeviceInfo? selectRealtekSpeaker(List<AudioDeviceInfo> outputs) {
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

AudioDeviceInfo? selectAmdMicrophone(List<AudioDeviceInfo> inputs) {
  for (final dev in inputs) {
    final lower = dev.name.toLowerCase();
    if (lower.contains('microphone') && lower.contains('amd')) {
      return dev;
    }
  }
  return null;
}

Future<void> main(List<String> args) async {
  final rootDir = Directory.current.path;
  final wavPath =
      '$rootDir${Platform.pathSeparator}physical_ofdm_2031_recording.wav';
  final reportPath =
      '$rootDir${Platform.pathSeparator}physical_ofdm_2031_report.txt';

  final sb = StringBuffer();
  sb.writeln('=== ChirpDrop 2.0 Physical OFDM Transmission Report (Packet ID 2031) ===');

  final modem = OfdmIntegratedModem();
  final sync = const OfdmSynchronizer();
  final audio = createPlatformAudioService(format: AudioFormat.ofdmDefault);

  try {
    final hasPerm = await audio.hasMicrophonePermission();
    final inputs = await audio.listInputDevices();
    final outputs = await audio.listOutputDevices();

    sb.writeln('Audio format       : ${audio.format}');
    sb.writeln('Mic permission     : $hasPerm');
    sb.writeln('Input devices (${inputs.length}):');
    for (final dev in inputs) {
      sb.writeln(
        '  - [${dev.id}] ${dev.name} (ch=${dev.maxChannels}, '
        'ok=${dev.supportsTargetFormat}, default=${dev.isDefault})',
      );
    }
    sb.writeln('Output devices (${outputs.length}):');
    for (final dev in outputs) {
      sb.writeln(
        '  - [${dev.id}] ${dev.name} (ch=${dev.maxChannels}, '
        'ok=${dev.supportsTargetFormat}, default=${dev.isDefault})',
      );
    }

    if (!hasPerm || inputs.isEmpty || outputs.isEmpty) {
      sb.writeln('');
      sb.writeln(
        'ERROR: Audio readiness failed (hasPerm=$hasPerm, '
        'inputs=${inputs.length}, outputs=${outputs.length}). Stopped without transmitting.',
      );
      sb.writeln('FINAL VERDICT      : FAIL');
      await File(reportPath).writeAsString(sb.toString(), flush: true);
      stdout.write(sb.toString());
      exitCode = 1;
      return;
    }

    final selectedSpeaker = selectRealtekSpeaker(outputs);
    if (selectedSpeaker == null || !selectedSpeaker.supportsTargetFormat) {
      sb.writeln('');
      sb.writeln(
        'ERROR: Could not select/open Speaker (Realtek(R) Audio) for '
        '${audio.format} (matched=${selectedSpeaker?.name}, '
        'supported=${selectedSpeaker?.supportsTargetFormat}). '
        'Stopped without transmitting.',
      );
      sb.writeln('FINAL VERDICT      : FAIL');
      await File(reportPath).writeAsString(sb.toString(), flush: true);
      stdout.write(sb.toString());
      exitCode = 1;
      return;
    }

    final selectedMic = selectAmdMicrophone(inputs);
    if (selectedMic == null || !selectedMic.supportsTargetFormat) {
      sb.writeln('');
      sb.writeln(
        'ERROR: Could not select/open Microphone Array (AMD Audio Device) for '
        '${audio.format} (matched=${selectedMic?.name}, '
        'supported=${selectedMic?.supportsTargetFormat}). '
        'Stopped without transmitting.',
      );
      sb.writeln('FINAL VERDICT      : FAIL');
      await File(reportPath).writeAsString(sb.toString(), flush: true);
      stdout.write(sb.toString());
      exitCode = 1;
      return;
    }

    // 1. Generate integrated OFDM frame at default 1.0x amplitude (peak ~0.5).
    final payloadBytes = Uint8List.fromList(utf8.encode(kTestPayloadText));
    final tx = modem.encodeFrame(payloadBytes, packetId: kTestPacketId);

    final preSamples = (kPreSilenceSeconds * kSampleRate).round();
    final postSamples = (kPostSilenceSeconds * kSampleRate).round();
    final txPadded = Float32List(
      preSamples + tx.waveform.length + postSamples,
    );
    for (int i = 0; i < tx.waveform.length; i++) {
      txPadded[preSamples + i] =
          (tx.waveform[i] * kWaveformScaleOfDefault).toDouble();
    }

    final burstStats = measureSignal(
      txPadded.sublist(preSamples, preSamples + tx.waveform.length),
    );
    sb.writeln(
      'Selected input     : [${selectedMic.id}] ${selectedMic.name}',
    );
    sb.writeln(
      'Selected output    : [${selectedSpeaker.id}] ${selectedSpeaker.name}',
    );
    sb.writeln(
      'Payload            : "$kTestPayloadText" (${payloadBytes.length} B), '
      'packetId=$kTestPacketId, wire=${tx.wireLength} B, coded=${tx.codedBitCount} bits, '
      'symbols=${tx.symbolCount}',
    );
    sb.writeln(
      'TX scaling         : ${kWaveformScaleOfDefault}x of default (peak=${burstStats.peak.toStringAsFixed(6)}, '
      'rms=${burstStats.rms.toStringAsFixed(6)}, burstSamples=${tx.totalSamples}, '
      'totalTxSamples=${txPadded.length})',
    );

    stdout.writeln(
      'Starting microphone capture (${kRecordDuration.inMilliseconds} ms) on '
      '"${selectedMic.name}" and playing OFDM packet $kTestPacketId ONCE on '
      '"${selectedSpeaker.name}" (id=${selectedSpeaker.id})...',
    );

    // 2. Start recording BEFORE playback, then play once on verified Realtek Speaker.
    final captureFuture = audio.record(
      kRecordDuration,
      inputDeviceId: selectedMic.id,
    );
    await Future<void>.delayed(kPlaybackLeadDelay);

    AudioPlaybackResult? playRes;
    Object? playbackError;
    try {
      playRes = await audio.play(
        txPadded,
        outputDeviceId: selectedSpeaker.id,
      );
    } catch (e) {
      playbackError = e;
    }
    final capRes = await captureFuture;

    if (playbackError != null || playRes == null) {
      sb.writeln('');
      sb.writeln(
        'ERROR: Failed to play through selected output device '
        '[${selectedSpeaker.id}] ${selectedSpeaker.name}: $playbackError',
      );
      sb.writeln('FINAL VERDICT      : FAIL');
      await File(reportPath).writeAsString(sb.toString(), flush: true);
      stdout.write(sb.toString());
      exitCode = 1;
      return;
    }

    // 3. Measure raw recording & clipping / buffer integrity, then preserve WAV.
    final rxStats = measureSignal(capRes.samples);
    final expectedCapSamples =
        (kRecordDuration.inMicroseconds * kSampleRate / 1e6).round();
    final sampleDelta = capRes.samples.length - expectedCapSamples;
    await writeMonoPcm16Wav(wavPath, capRes.samples);

    sb.writeln('');
    sb.writeln('=== Capture Telemetry ===');
    sb.writeln(
      'Playback           : ${playRes.samplesPlayed} samples (${playRes.duration.inMilliseconds} ms) '
      'on "[${playRes.device?.id}] ${playRes.device?.name}"',
    );
    sb.writeln(
      'Recorded           : ${capRes.samples.length} samples (${capRes.duration.inMilliseconds} ms, expected=$expectedCapSamples, delta=$sampleDelta)',
    );
    sb.writeln(
      'Raw signal         : peak=${capRes.peak.toStringAsFixed(6)}, rms=${capRes.rms.toStringAsFixed(6)}, '
      'clippedSamples=${rxStats.clippedCount}, nonZero=${capRes.hasNonZeroAudio}',
    );
    sb.writeln(
      'Overflow status    : WinMM finite-capture sampleDelta=$sampleDelta (0 dropped capture frames=${sampleDelta == 0}; '
      'note: WinMM waveIn does not expose driver-level overflow counters)',
    );
    sb.writeln('Saved WAV          : $wavPath');

    // 4. Evaluate raw decode AND 1100-3600 Hz bandpass-filtered decode (on a copy).
    final rawEval = evaluateDecode(
      label: 'raw',
      samples: capRes.samples,
      modem: modem,
      sync: sync,
      expectedPayload: payloadBytes,
    );

    final bpSamples = applyZeroPhaseBandpass(capRes.samples);
    final bpStats = measureSignal(bpSamples);
    final bpEval = evaluateDecode(
      label: 'bandpass_1100_3600Hz',
      samples: bpSamples,
      modem: modem,
      sync: sync,
      expectedPayload: payloadBytes,
    );

    sb.writeln('');
    formatDecodeReport(sb, 'Raw Unfiltered Decode', rawEval);
    sb.writeln('');
    sb.writeln(
      'Filtered copy stat : peak=${bpStats.peak.toStringAsFixed(6)}, rms=${bpStats.rms.toStringAsFixed(6)} '
      '(out-of-band energy removed=${((1.0 - (bpStats.rms * bpStats.rms) / math.max(capRes.rms * capRes.rms, 1e-18)) * 100.0).clamp(0.0, 100.0).toStringAsFixed(1)}%)',
    );
    formatDecodeReport(sb, '1100-3600 Hz Zero-Phase Bandpass Decode', bpEval);

    final captureSuccess =
        sampleDelta == 0 && capRes.hasNonZeroAudio && rxStats.clippedCount == 0;
    final overallPass = rawEval.passed || bpEval.passed;
    final filterNeeded = !rawEval.passed && bpEval.passed;

    sb.writeln('');
    sb.writeln('=== Summary ===');
    sb.writeln('Physical capture   : ${captureSuccess ? "PASS" : "FAIL"} (delta=$sampleDelta, clipped=${rxStats.clippedCount}, nonZero=${capRes.hasNonZeroAudio})');
    sb.writeln('Raw unfiltered pass: ${rawEval.passed ? "PASS (${rawEval.result?.usedPilotChannelFallback == true ? "fallback" : "primary"})" : "FAIL"}');
    sb.writeln('Bandpass pass      : ${bpEval.passed ? "PASS (${bpEval.result?.usedPilotChannelFallback == true ? "fallback" : "primary"})" : "FAIL"}');
    sb.writeln('Bandpass needed?   : $filterNeeded');
    sb.writeln('FINAL VERDICT      : ${overallPass ? "PASS" : "FAIL"}');

    await File(reportPath).writeAsString(sb.toString(), flush: true);
    stdout.write(sb.toString());
    if (!overallPass) {
      exitCode = 1;
    }
  } finally {
    await audio.dispose();
  }
}
