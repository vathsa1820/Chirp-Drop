import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';

const int kExpectedFileId = 2040;
const String kExpectedFileName = 'test_32b.bin';
const int kExpectedFileBytesLength = 32;
const int kExpectedChunkSize = 32;
const int kExpectedChunkCount = 1;
const int kExpectedSampleRate = 48000;

/// Expected PDU payload lengths inside outer ChirpDrop framing:
/// - META PDU: 55 B fixed header + "test_32b.bin" (12 B) = 67 B (9 OFDM symbols).
/// - CHUNK PDU: 9 B header + 32 B chunk data = 41 B (6 OFDM symbols).
const int kExpectedMetaPayloadLength = 67;
const int kExpectedChunkPayloadLength = 41;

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

/// Reads a mono 16-bit PCM WAV recording without modifying the file on disk.
({int sampleRate, int channels, int bitsPerSample, Float64List samples})
readMonoPcm16Wav(String path) {
  final bytes = File(path).readAsBytesSync();
  if (bytes.length < 44) {
    throw FormatException('WAV file too small (${bytes.length} B): $path');
  }
  final view = ByteData.sublistView(bytes);
  final riff = ascii.decode(bytes.sublist(0, 4));
  final wave = ascii.decode(bytes.sublist(8, 12));
  if (riff != 'RIFF' || wave != 'WAVE') {
    throw FormatException('Invalid RIFF/WAVE header in $path');
  }

  int? sampleRate;
  int? channels;
  int? bitsPerSample;
  int? dataOffset;
  int? dataLength;

  int offset = 12;
  while (offset + 8 <= bytes.length) {
    final chunkId = ascii.decode(bytes.sublist(offset, offset + 4));
    final chunkSize = view.getUint32(offset + 4, Endian.little);
    final payloadStart = offset + 8;
    if (chunkId == 'fmt ' && chunkSize >= 16) {
      final audioFormat = view.getUint16(payloadStart, Endian.little);
      if (audioFormat != 1) {
        throw FormatException('Unsupported WAV format $audioFormat (need PCM)');
      }
      channels = view.getUint16(payloadStart + 2, Endian.little);
      sampleRate = view.getUint32(payloadStart + 4, Endian.little);
      bitsPerSample = view.getUint16(payloadStart + 14, Endian.little);
    } else if (chunkId == 'data') {
      dataOffset = payloadStart;
      dataLength = math.min(chunkSize, bytes.length - payloadStart);
      break;
    }
    offset = payloadStart + chunkSize + (chunkSize.isOdd ? 1 : 0);
  }

  if (sampleRate == null ||
      channels == null ||
      bitsPerSample == null ||
      dataOffset == null ||
      dataLength == null) {
    throw FormatException('Missing fmt/data chunks in WAV file: $path');
  }
  if (channels != 1 || bitsPerSample != 16) {
    throw FormatException(
      'Expected mono 16-bit PCM WAV, got ch=$channels, bits=$bitsPerSample',
    );
  }

  final sampleCount = dataLength ~/ 2;
  final samples = Float64List(sampleCount);
  for (int i = 0; i < sampleCount; i++) {
    samples[i] = view.getInt16(dataOffset + i * 2, Endian.little) / 32768.0;
  }
  return (
    sampleRate: sampleRate,
    channels: channels,
    bitsPerSample: bitsPerSample,
    samples: samples,
  );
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

String toHexBytes(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');

String? computeExternalWindowsSha256Hex(String filePath) {
  final escaped = filePath.replaceAll("'", "''");
  final proc = Process.runSync('powershell', [
    '-NoProfile',
    '-Command',
    "(Get-FileHash -LiteralPath '$escaped' -Algorithm SHA256).Hash.ToLowerInvariant()",
  ]);
  if (proc.exitCode != 0) return null;
  final out = (proc.stdout as String).trim();
  return out.length == 64 ? out : null;
}

void appendDecodeDiagnostics(
  StringBuffer sb,
  String label,
  IntegratedFrameDecodeResult res,
  bool indepCrcOk,
) {
  sb.writeln('--- $label ---');
  sb.writeln(
    'Decoder path       : '
    '${res.usedPilotChannelFallback ? "FALLBACK (0.75 * H_ltf + 0.25 * H_pilot_linear)" : "PRIMARY (LTF only)"}',
  );
  sb.writeln(
    'Chirp detection    : idx=${res.detectedChirpIndex} '
    '(${res.detectedTimeSeconds.toStringAsFixed(4)} s), '
    'confidence=${res.detectionConfidence.toStringAsFixed(6)}',
  );
  sb.writeln(
    'CFO estimation     : est=${res.cfoResult.estimatedCfoHz.toStringAsFixed(4)} Hz, '
    'residual=${res.cfoResult.residualCfoHz.toStringAsFixed(4)} Hz, '
    'ltf_rel_error=${res.cfoResult.ltfRelErrorBefore.toStringAsFixed(4)} -> '
    '${res.cfoResult.ltfRelErrorAfter.toStringAsFixed(4)}',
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
    'Wire frame         : packetId=${res.packetId}, '
    'wireLen=${res.wireBytes.length} B, '
    'payloadLen=${res.payload.length} B, '
    'indepCrcOk=$indepCrcOk '
    '(0x${res.crc32.toRadixString(16).padLeft(8, '0')})',
  );
}

Future<void> main(List<String> args) async {
  final rootDir = Directory.current.path;
  final sourcePath =
      '$rootDir${Platform.pathSeparator}physical_file_transfer_32b_source.bin';
  final reconstructedPath =
      '$rootDir${Platform.pathSeparator}physical_file_transfer_32b_reconstructed.bin';
  final wavPath =
      '$rootDir${Platform.pathSeparator}physical_file_transfer_32b_recording.wav';
  final reportPath =
      '$rootDir${Platform.pathSeparator}physical_file_transfer_32b_verification_report.txt';

  final sb = StringBuffer();
  sb.writeln(
    '=== ChirpDrop 2.0 Physical Acoustic File Transfer Verification Report ===',
  );
  sb.writeln('Mode               : Offline verification of preserved physical recording');

  if (!File(wavPath).existsSync()) {
    sb.writeln('ERROR: Preserved WAV recording not found: $wavPath');
    sb.writeln('FINAL VERDICT      : FAIL');
    await File(reportPath).writeAsString(sb.toString(), flush: true);
    stdout.write(sb.toString());
    exitCode = 1;
    return;
  }
  if (!File(sourcePath).existsSync()) {
    sb.writeln('ERROR: Original source file not found: $sourcePath');
    sb.writeln('FINAL VERDICT      : FAIL');
    await File(reportPath).writeAsString(sb.toString(), flush: true);
    stdout.write(sb.toString());
    exitCode = 1;
    return;
  }

  // Stage 1: Load preserved recording and original source file.
  final originalBytes = await File(sourcePath).readAsBytes();
  final originalProtocolSha256Hex = computeSha256Hex(originalBytes);
  final originalExternalSha256Hex = computeExternalWindowsSha256Hex(sourcePath);

  final wav = readMonoPcm16Wav(wavPath);
  final wavStats = measureSignal(wav.samples);

  sb.writeln('');
  sb.writeln('=== Stage 1: Preserved Artifacts Loaded ===');
  sb.writeln('Source file        : $sourcePath (${originalBytes.length} B)');
  sb.writeln('Source bytes (hex) : ${toHexBytes(originalBytes)}');
  sb.writeln('Source SHA-256     : $originalProtocolSha256Hex (protocol)');
  sb.writeln('Source SHA-256 OS  : ${originalExternalSha256Hex ?? "<unavailable>"} (PowerShell Get-FileHash)');
  sb.writeln('Preserved WAV      : $wavPath');
  sb.writeln(
    'WAV properties     : ${wav.sampleRate} Hz, ch=${wav.channels}, '
    '${wav.bitsPerSample}-bit, ${wav.samples.length} samples '
    '(${(wav.samples.length / wav.sampleRate).toStringAsFixed(3)} s)',
  );
  sb.writeln(
    'WAV signal stats   : peak=${wavStats.peak.toStringAsFixed(6)}, '
    'rms=${wavStats.rms.toStringAsFixed(6)}, clippedSamples=${wavStats.clippedCount}',
  );

  if (wav.sampleRate != kExpectedSampleRate) {
    sb.writeln('ERROR: Expected $kExpectedSampleRate Hz WAV, got ${wav.sampleRate} Hz.');
    sb.writeln('FINAL VERDICT      : FAIL');
    await File(reportPath).writeAsString(sb.toString(), flush: true);
    stdout.write(sb.toString());
    exitCode = 1;
    return;
  }

  // Stage 2: Chirp synchronization across preserved recording.
  const sync = OfdmSynchronizer();
  final hits = sync.detectChirps(wav.samples, minSeparation: 20000);

  sb.writeln('');
  sb.writeln('=== Stage 2: Acoustic Chirp Synchronization ===');
  sb.writeln('Detected chirps    : ${hits.length}');
  for (int i = 0; i < hits.length; i++) {
    sb.writeln(
      '  Hit[$i]: idx=${hits[i].sampleIndex} '
      '(${hits[i].timeSeconds.toStringAsFixed(4)} s), '
      'confidence=${hits[i].confidence.toStringAsFixed(6)}',
    );
  }

  if (hits.length < 2) {
    sb.writeln(
      'ERROR: Expected 2 acoustic frames (META + CHUNK), found ${hits.length}.',
    );
    sb.writeln('FINAL VERDICT      : FAIL');
    await File(reportPath).writeAsString(sb.toString(), flush: true);
    stdout.write(sb.toString());
    exitCode = 1;
    return;
  }

  // Stage 3 & 4: Decode META (expectedPayloadLength: 67) & CHUNK (expectedPayloadLength: 41)
  // via production OfdmIntegratedModem, verify CRC-32, and ingest PDUs into FileTransferReceiverSession.
  final modem = OfdmIntegratedModem();
  final receiver = FileTransferReceiverSession(expectedFileId: kExpectedFileId);

  const frameSpecs = [
    (
      index: 0,
      label: 'Frame 0 (META)',
      expectedPayloadLength: kExpectedMetaPayloadLength,
    ),
    (
      index: 1,
      label: 'Frame 1 (CHUNK seq=0)',
      expectedPayloadLength: kExpectedChunkPayloadLength,
    ),
  ];

  FileTransferMetadata? verifiedMetadata;
  FileChunk? verifiedChunk;

  sb.writeln('');
  sb.writeln('=== Stage 3: OFDM Frame Decoding & Session Ingestion ===');

  for (final spec in frameSpecs) {
    final i = spec.index;
    final sliceStart = math.max(0, hits[i].sampleIndex - 512);
    final sliceEnd = (i + 1 < hits.length)
        ? math.max(sliceStart, hits[i + 1].sampleIndex - 512)
        : wav.samples.length;
    final frameSlice = Float64List.sublistView(wav.samples, sliceStart, sliceEnd);

    late final IntegratedFrameDecodeResult frameRes;
    try {
      frameRes = modem.decodeFrame(
        frameSlice,
        expectedPayloadLength: spec.expectedPayloadLength,
      );
    } catch (e) {
      sb.writeln('');
      sb.writeln('ERROR decoding ${spec.label} [slice $sliceStart..$sliceEnd]: $e');
      sb.writeln('FINAL VERDICT      : FAIL');
      await File(reportPath).writeAsString(sb.toString(), flush: true);
      stdout.write(sb.toString());
      exitCode = 1;
      return;
    }

    final wire = frameRes.wireBytes;
    final trailerCrc = ByteData.sublistView(
      wire,
      wire.length - crcSize,
      wire.length,
    ).getUint32(0, Endian.big);
    final indepCrcOk =
        independentIeeeCrc32(wire.sublist(0, wire.length - crcSize)) ==
            trailerCrc &&
        trailerCrc == frameRes.crc32;

    sb.writeln('');
    appendDecodeDiagnostics(sb, spec.label, frameRes, indepCrcOk);

    if (!indepCrcOk) {
      sb.writeln('ERROR: Independent CRC verification failed for ${spec.label}.');
      sb.writeln('FINAL VERDICT      : FAIL');
      await File(reportPath).writeAsString(sb.toString(), flush: true);
      stdout.write(sb.toString());
      exitCode = 1;
      return;
    }

    late final TransferPdu decodedPdu;
    try {
      decodedPdu = FileTransferCodec.decodeTransferWirePacket(frameRes.wireBytes);
    } catch (e) {
      sb.writeln('ERROR parsing transfer PDU for ${spec.label}: $e');
      sb.writeln('FINAL VERDICT      : FAIL');
      await File(reportPath).writeAsString(sb.toString(), flush: true);
      stdout.write(sb.toString());
      exitCode = 1;
      return;
    }

    if (i == 0) {
      if (decodedPdu is! MetaTransferPdu) {
        sb.writeln(
          'ERROR: Expected MetaTransferPdu for Frame 0, got ${decodedPdu.runtimeType}.',
        );
        sb.writeln('FINAL VERDICT      : FAIL');
        await File(reportPath).writeAsString(sb.toString(), flush: true);
        stdout.write(sb.toString());
        exitCode = 1;
        return;
      }
      verifiedMetadata = decodedPdu.metadata;
      sb.writeln(
        'Decoded META PDU   : fileId=${verifiedMetadata.fileId}, '
        'fileName="${verifiedMetadata.fileName}", '
        'totalSize=${verifiedMetadata.totalSize} B, '
        'chunkSize=${verifiedMetadata.chunkSize} B, '
        'chunkCount=${verifiedMetadata.chunkCount}, '
        'sha256=${verifiedMetadata.sha256Hex}',
      );
    } else {
      if (decodedPdu is! ChunkTransferPdu) {
        sb.writeln(
          'ERROR: Expected ChunkTransferPdu for Frame 1, got ${decodedPdu.runtimeType}.',
        );
        sb.writeln('FINAL VERDICT      : FAIL');
        await File(reportPath).writeAsString(sb.toString(), flush: true);
        stdout.write(sb.toString());
        exitCode = 1;
        return;
      }
      verifiedChunk = decodedPdu.chunk;
      sb.writeln(
        'Decoded CHUNK PDU  : fileId=${verifiedChunk.fileId}, '
        'seq=${verifiedChunk.sequenceNumber}, '
        'dataLen=${verifiedChunk.data.length} B',
      );
    }

    final ingestRes = receiver.ingestValidatedPdu(decodedPdu);
    sb.writeln(
      'Session ingest     : status=${ingestRes.status.name}, '
      'seq=${ingestRes.sequenceNumber}, '
      'receivedChunks=${ingestRes.receivedChunks}/${ingestRes.expectedChunks}, '
      'completeAndVerified=${ingestRes.isCompleteAndVerified}',
    );

    if (ingestRes.status != PacketIngestStatus.accepted) {
      sb.writeln(
        'ERROR: FileTransferReceiverSession rejected ${spec.label}: '
        '${ingestRes.diagnosticMessage}',
      );
      sb.writeln('FINAL VERDICT      : FAIL');
      await File(reportPath).writeAsString(sb.toString(), flush: true);
      stdout.write(sb.toString());
      exitCode = 1;
      return;
    }
  }

  // Stage 5: Verify metadata, chunk sequence, file reconstruction, and SHA-256.
  sb.writeln('');
  sb.writeln('=== Stage 4: Metadata, Chunk Sequence, Reassembly & SHA-256 ===');

  final metaValid =
      verifiedMetadata != null &&
      verifiedMetadata.fileId == kExpectedFileId &&
      verifiedMetadata.fileName == kExpectedFileName &&
      verifiedMetadata.totalSize == kExpectedFileBytesLength &&
      verifiedMetadata.chunkSize == kExpectedChunkSize &&
      verifiedMetadata.chunkCount == kExpectedChunkCount;

  final chunkValid =
      verifiedChunk != null &&
      verifiedChunk.fileId == kExpectedFileId &&
      verifiedChunk.sequenceNumber == 0 &&
      verifiedChunk.data.length == kExpectedFileBytesLength;

  final completed = receiver.completedTransfer;
  if (!receiver.isCompleteAndVerified || completed == null) {
    sb.writeln(
      'ERROR: Transfer did not complete/verify '
      '(complete=${receiver.isCompleteAndVerified}, '
      'hashFailed=${receiver.hashVerificationFailed}).',
    );
    sb.writeln('FINAL VERDICT      : FAIL');
    await File(reportPath).writeAsString(sb.toString(), flush: true);
    stdout.write(sb.toString());
    exitCode = 1;
    return;
  }

  await File(reconstructedPath).writeAsBytes(completed.bytes, flush: true);
  final reconstructedProtocolSha256Hex = computeSha256Hex(completed.bytes);
  final reconstructedExternalSha256Hex =
      computeExternalWindowsSha256Hex(reconstructedPath);

  bool bytesMatch = completed.bytes.length == originalBytes.length;
  if (bytesMatch) {
    for (int i = 0; i < originalBytes.length; i++) {
      if (completed.bytes[i] != originalBytes[i]) {
        bytesMatch = false;
        break;
      }
    }
  }

  final protocolShaMatch =
      digestsEqual(completed.sha256Digest, computeSha256(originalBytes)) &&
      reconstructedProtocolSha256Hex == originalProtocolSha256Hex &&
      verifiedMetadata?.sha256Hex == originalProtocolSha256Hex;
  final externalShaMatch =
      originalExternalSha256Hex != null &&
      reconstructedExternalSha256Hex != null &&
      originalExternalSha256Hex == reconstructedExternalSha256Hex &&
      reconstructedExternalSha256Hex == reconstructedProtocolSha256Hex;

  sb.writeln('Metadata verified  : $metaValid');
  sb.writeln('Chunk seq verified : $chunkValid (seq=${verifiedChunk?.sequenceNumber})');
  sb.writeln('Reconstructed file : $reconstructedPath (${completed.bytes.length} B)');
  sb.writeln('Recovered (hex)    : ${toHexBytes(completed.bytes)}');
  sb.writeln('Exact bytes match  : $bytesMatch');
  sb.writeln('Protocol SHA-256   : $reconstructedProtocolSha256Hex (match=$protocolShaMatch)');
  sb.writeln('External OS SHA-256: ${reconstructedExternalSha256Hex ?? "<unavailable>"} (match=$externalShaMatch)');
  sb.writeln('Duplicates count   : ${completed.duplicatePacketsCount}');
  sb.writeln('Corrupted count    : ${completed.corruptedPacketsCount}');
  sb.writeln('Receiver ACK kind  : ${receiver.buildAck().kind.name}');

  final passed =
      metaValid && chunkValid && bytesMatch && protocolShaMatch && externalShaMatch;

  sb.writeln('');
  sb.writeln('=== Verification Verdict ===');
  sb.writeln('Stage 1 (WAV/Src)  : PASS');
  sb.writeln('Stage 2 (Sync)     : PASS (${hits.length} chirps)');
  sb.writeln('Stage 3 (OFDM/PDU) : PASS (META 67 B / 9 sym, CHUNK 41 B / 6 sym)');
  sb.writeln('Stage 4 (Reassm/H) : ${passed ? "PASS" : "FAIL"}');
  sb.writeln('FINAL VERDICT      : ${passed ? "PASS" : "FAIL"}');

  await File(reportPath).writeAsString(sb.toString(), flush: true);
  stdout.write(sb.toString());
  if (!passed) {
    exitCode = 1;
  }
}
