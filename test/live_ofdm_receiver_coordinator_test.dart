import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/live_ofdm_receiver_coordinator.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeCaptureSession implements AudioCaptureSession {
  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  AudioDeviceInfo? get device => null;

  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _doneCompleter = Completer<void>();
  bool _closed = false;
  int stopCalls = 0;

  @override
  Stream<Float32List> get stream => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _doneCompleter.future;

  bool get hasListener => _controller.hasListener;

  void addChunk(Float32List samples) {
    if (_closed || _controller.isClosed) return;
    _controller.add(samples);
  }

  void addError(Object error) {
    if (_closed || _controller.isClosed) return;
    _controller.addError(error);
  }

  Future<void> finishStreamWithoutStopCall() async {
    if (!_closed) {
      _closed = true;
      await _controller.close();
      if (!_doneCompleter.isCompleted) {
        _doneCompleter.complete();
      }
    }
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    if (!_closed) {
      _closed = true;
      await _controller.close();
      if (!_doneCompleter.isCompleted) {
        _doneCompleter.complete();
      }
    }
    return _doneCompleter.future;
  }
}

List<Float32List> _splitIntoChunks(List<double> samples, int chunkSize) {
  final chunks = <Float32List>[];
  for (int start = 0; start < samples.length; start += chunkSize) {
    final end =
        (start + chunkSize <= samples.length) ? start + chunkSize : samples.length;
    chunks.add(Float32List.fromList(samples.sublist(start, end)));
  }
  return chunks;
}

void main() {
  final modem = OfdmIntegratedModem();

  group('LiveOfdmReceiverCoordinator frame sizing & validation', () {
    test('computes exact preamble + payload OFDM sample lengths', () {
      // 13 B payload ("ChirpDrop 2.0"): wire=29 B -> 476 coded bits -> 3 symbols.
      expect(
        LiveOfdmReceiverCoordinator.computeRequiredFrameSamples(13),
        OfdmPreamble.preambleSamples + 3 * OfdmConfig.symbolSamples, // 17760
      );
      expect(
        LiveOfdmReceiverCoordinator.computeRequiredFrameSamples(67),
        OfdmPreamble.preambleSamples + 9 * OfdmConfig.symbolSamples, // 36192
      );
      expect(
        () => LiveOfdmReceiverCoordinator(
          expectedPayloadLength: 13,
          maxBufferSamples: 5000,
        ),
        throwsArgumentError,
      );
      expect(
        () => LiveOfdmReceiverCoordinator(
          expectedPayloadLength: 13,
          preChirpMargin: -1,
        ),
        throwsArgumentError,
      );
    });
  });

  group('LiveOfdmReceiverCoordinator streaming decode behavior', () {
    test('decodes a frame split across multiple small incoming PCM chunks', () async {
      final payload = Uint8List.fromList(utf8.encode('ChirpDrop 2.0'));
      final tx = modem.encodeFrame(payload, packetId: 2041);

      final session = _FakeCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: payload.length,
        modem: modem,
      );

      final events = <LiveOfdmReceiverEvent>[];
      final decodedCompleter = Completer<OfdmFrameDecodedEvent>();
      final sub = coordinator.events.listen((event) {
        events.add(event);
        if (event is OfdmFrameDecodedEvent && !decodedCompleter.isCompleted) {
          decodedCompleter.complete(event);
        }
      });

      await coordinator.start(session);
      expect(coordinator.isRunning, isTrue);
      expect(session.hasListener, isTrue);

      for (final chunk in _splitIntoChunks(tx.waveform, 1024)) {
        session.addChunk(chunk);
        await Future<void>.delayed(Duration.zero);
      }

      final decoded = await decodedCompleter.future.timeout(
        const Duration(seconds: 2),
      );
      expect(decoded.result.packetId, 2041);
      expect(decoded.result.payload, payload);
      expect(decoded.decodedCount, 1);

      await coordinator.stop(stopCaptureSession: true);
      await sub.cancel();

      expect(session.stopCalls, 1);
      expect(coordinator.isRunning, isFalse);
      expect(coordinator.hasTerminated, isTrue);
      expect(events.whereType<OfdmChirpDetectedEvent>().length, 1);
      expect(events.whereType<OfdmFrameDecodedEvent>().length, 1);
      expect(events.whereType<OfdmFrameDecodeFailedEvent>(), isEmpty);
      expect(events.whereType<OfdmReceiverStoppedEvent>().single.stoppedByCaller, isTrue);
    });

    test('detects and decodes frame at non-zero buffer offset across silence', () async {
      final payload = Uint8List.fromList(utf8.encode('OffsetCheck!!'));
      final tx = modem.encodeFrame(payload, packetId: 3005);

      const leadingOffset = 14321;
      final fullSignal = Float32List(leadingOffset + tx.waveform.length + 1500);
      fullSignal.setRange(
        leadingOffset,
        leadingOffset + tx.waveform.length,
        tx.waveform,
      );

      final session = _FakeCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: payload.length,
        modem: modem,
      );

      final events = <LiveOfdmReceiverEvent>[];
      final decodedCompleter = Completer<OfdmFrameDecodedEvent>();
      final sub = coordinator.events.listen((e) {
        events.add(e);
        if (e is OfdmFrameDecodedEvent && !decodedCompleter.isCompleted) {
          decodedCompleter.complete(e);
        }
      });

      await coordinator.start(session);
      for (final chunk in _splitIntoChunks(fullSignal, 2048)) {
        session.addChunk(chunk);
        await Future<void>.delayed(Duration.zero);
      }

      final decoded = await decodedCompleter.future;
      expect(decoded.result.packetId, 3005);
      expect(decoded.result.payload, payload);
      expect((decoded.globalChirpIndex - leadingOffset).abs(), lessThanOrEqualTo(4));

      await coordinator.stop();
      await sub.cancel();
    });

    test('waits for more chunks on incomplete frame instead of premature failure', () async {
      final payload = Uint8List.fromList(utf8.encode('SplitBoundary'));
      final tx = modem.encodeFrame(payload, packetId: 4001);

      const lead = 1200;
      // Cut strictly inside the final OFDM payload symbol (short of requiredFrameSamples).
      final partialEnd = lead + tx.waveform.length - 1200;
      final fullBuf = Float32List(lead + tx.waveform.length + 500);
      fullBuf.setRange(lead, lead + tx.waveform.length, tx.waveform);

      final session = _FakeCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: payload.length,
        modem: modem,
      );

      final events = <LiveOfdmReceiverEvent>[];
      final sub = coordinator.events.listen(events.add);

      await coordinator.start(session);

      // Push chunks strictly before partialEnd -> chirp should be detected, decode must wait.
      for (final chunk in _splitIntoChunks(fullBuf.sublist(0, partialEnd), 2048)) {
        session.addChunk(chunk);
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(events.whereType<OfdmChirpDetectedEvent>().length, 1);
      expect(events.whereType<OfdmFrameDecodedEvent>(), isEmpty);
      expect(events.whereType<OfdmFrameDecodeFailedEvent>(), isEmpty);

      // Push the remaining tail chunks -> frame must finish decoding now without duplicate chirp events.
      for (final chunk in _splitIntoChunks(fullBuf.sublist(partialEnd), 1024)) {
        session.addChunk(chunk);
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(events.whereType<OfdmChirpDetectedEvent>().length, 1);
      final decodedList = events.whereType<OfdmFrameDecodedEvent>().toList();
      expect(decodedList.length, 1);
      expect(decodedList.single.result.packetId, 4001);
      expect(decodedList.single.result.payload, payload);

      await coordinator.stop();
      await sub.cancel();
    });

    test('decodes multiple sequential frames in order without duplicates', () async {
      final payloads = [
        Uint8List.fromList(utf8.encode('PacketOne0001')),
        Uint8List.fromList(utf8.encode('PacketTwo0002')),
        Uint8List.fromList(utf8.encode('PacketThree03')),
      ];
      final tx0 = modem.encodeFrame(payloads[0], packetId: 101);
      final tx1 = modem.encodeFrame(payloads[1], packetId: 102);
      final tx2 = modem.encodeFrame(payloads[2], packetId: 103);

      const pre = 1500;
      const gap = 3500;
      final streamBuf = Float32List(
        pre +
            tx0.waveform.length +
            gap +
            tx1.waveform.length +
            gap +
            tx2.waveform.length +
            1000,
      );
      var pos = pre;
      streamBuf.setRange(pos, pos + tx0.waveform.length, tx0.waveform);
      pos += tx0.waveform.length + gap;
      streamBuf.setRange(pos, pos + tx1.waveform.length, tx1.waveform);
      pos += tx1.waveform.length + gap;
      streamBuf.setRange(pos, pos + tx2.waveform.length, tx2.waveform);

      final session = _FakeCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: 13,
        modem: modem,
      );

      final decoded = <OfdmFrameDecodedEvent>[];
      final sub = coordinator.events.listen((e) {
        if (e is OfdmFrameDecodedEvent) decoded.add(e);
      });

      await coordinator.start(session);
      for (final chunk in _splitIntoChunks(streamBuf, 2048)) {
        session.addChunk(chunk);
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(decoded.length, 3);
      expect(decoded.map((d) => d.result.packetId).toList(), [101, 102, 103]);
      for (int i = 0; i < 3; i++) {
        expect(decoded[i].result.payload, payloads[i]);
        expect(decoded[i].decodedCount, i + 1);
      }

      await coordinator.stop();
      await sub.cancel();
    });

    test('emits decode failure once on corrupted frame and recovers on next frame', () async {
      final goodPayload = Uint8List.fromList(utf8.encode('ValidFrameNow'));
      final txBad = modem.encodeFrame(goodPayload, packetId: 501);
      final txGood = modem.encodeFrame(goodPayload, packetId: 502);

      // Corrupt payload region of txBad while leaving its chirp preamble intact.
      final badWave = Float32List.fromList(txBad.waveform);
      for (int i = OfdmPreamble.preambleSamples; i < badWave.length; i++) {
        badWave[i] = 0.0;
      }

      const gap = 3000;
      final combined = Float32List(500 + badWave.length + gap + txGood.waveform.length + 500);
      combined.setRange(500, 500 + badWave.length, badWave);
      final goodStart = 500 + badWave.length + gap;
      combined.setRange(goodStart, goodStart + txGood.waveform.length, txGood.waveform);

      final session = _FakeCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: 13,
        modem: modem,
      );

      final failed = <OfdmFrameDecodeFailedEvent>[];
      final decoded = <OfdmFrameDecodedEvent>[];
      final sub = coordinator.events.listen((e) {
        if (e is OfdmFrameDecodeFailedEvent) failed.add(e);
        if (e is OfdmFrameDecodedEvent) decoded.add(e);
      });

      await coordinator.start(session);
      for (final chunk in _splitIntoChunks(combined, 2048)) {
        session.addChunk(chunk);
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(failed.length, 1);
      expect(failed.single.failedCount, 1);
      expect(decoded.length, 1);
      expect(decoded.single.result.packetId, 502);
      expect(decoded.single.result.payload, goodPayload);

      await coordinator.stop();
      await sub.cancel();
    });

    test('bounds buffer memory over long streams and handles stream termination/errors cleanly', () async {
      final session = _FakeCaptureSession();
      const maxCap = 65536;
      final coordinator = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: 13,
        modem: modem,
        maxBufferSamples: maxCap,
      );

      final stoppedCompleter = Completer<OfdmReceiverStoppedEvent>();
      final sub = coordinator.events.listen((e) {
        if (e is OfdmReceiverStoppedEvent && !stoppedCompleter.isCompleted) {
          stoppedCompleter.complete(e);
        }
      });

      await coordinator.start(session);
      await expectLater(
        () => coordinator.start(session),
        throwsStateError,
      );

      // Push > 4x maxCap silence samples cleanly without growing bufferedSamplesCount.
      final silenceChunk = Float32List(4096);
      for (int i = 0; i < 70; i++) {
        session.addChunk(silenceChunk);
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.bufferedSamplesCount, lessThanOrEqualTo(maxCap));
      }
      expect(coordinator.totalSamplesProcessed, 70 * 4096);

      // Simulate upstream audio error termination.
      session.addError(const AudioDeviceException('Stream aborted'));
      final stopped = await stoppedCompleter.future.timeout(
        const Duration(seconds: 2),
      );
      await sub.cancel();

      expect(stopped.stoppedByCaller, isFalse);
      expect(stopped.error, isA<AudioDeviceException>());
      expect(coordinator.isRunning, isFalse);
      expect(coordinator.hasTerminated, isTrue);
      expect(coordinator.bufferedSamplesCount, 0);

      // Idempotent stop & no restart allowed after termination.
      await coordinator.stop();
      await expectLater(
        () => coordinator.start(session),
        throwsStateError,
      );
    });
  });

  group('Blind Variable-Length OFDM Reception (expectedPayloadLength == null)', () {
    Float32List loadMonoPcm16Wav(String path) {
      final bytes = File(path).readAsBytesSync();
      final pcmBytes = ByteData.sublistView(bytes, 44);
      final count = (bytes.length - 44) ~/ 2;
      final out = Float32List(count);
      for (int i = 0; i < count; i++) {
        out[i] = pcmBytes.getInt16(i * 2, Endian.little) / 32768.0;
      }
      return out;
    }

    test('validates maxBlindPayloadLength against protocol maxPayloadBytes and bounds buffer', () {
      expect(
        () => LiveOfdmReceiverCoordinator(
          maxBlindPayloadLength: maxPayloadBytes + 1,
        ),
        throwsArgumentError,
      );
      expect(
        () => LiveOfdmReceiverCoordinator(
          expectedPayloadLength: null,
          maxBlindPayloadLength: -1,
        ),
        throwsArgumentError,
      );

      final blind = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: null,
        maxBlindPayloadLength: 256,
        modem: modem,
      );
      expect(blind.expectedPayloadLength, isNull);
      expect(blind.requiredFrameSamples, isNull);
      expect(
        blind.maxFrameSamples,
        LiveOfdmReceiverCoordinator.computeRequiredFrameSamples(256),
      );
      expect(blind.maxBufferSamples, greaterThanOrEqualTo(blind.maxFrameSamples));
    });

    test('receives consecutive variable-length frames split across 2048-sample chunks', () async {
      final payloads = <Uint8List>[
        Uint8List(0),
        Uint8List.fromList(utf8.encode('Short13Bytes!')),
        Uint8List.fromList(List<int>.generate(41, (i) => (i * 19 + 3) & 0xFF)),
        Uint8List.fromList(List<int>.generate(67, (i) => (i * 53 + 7) & 0xFF)),
      ];
      final frames = <IntegratedFrameTransmitResult>[
        for (int i = 0; i < payloads.length; i++)
          modem.encodeFrame(payloads[i], packetId: 600 + i),
      ];

      const gap = 8000;
      var totalLen = 2000;
      for (final f in frames) {
        totalLen += f.waveform.length + gap;
      }
      final streamBuf = Float32List(totalLen);
      var pos = 2000;
      for (final f in frames) {
        streamBuf.setRange(pos, pos + f.waveform.length, f.waveform);
        pos += f.waveform.length + gap;
      }

      final session = _FakeCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator(modem: modem);
      final decoded = <OfdmFrameDecodedEvent>[];
      final chirps = <OfdmChirpDetectedEvent>[];
      final sub = coordinator.events.listen((e) {
        if (e is OfdmChirpDetectedEvent) chirps.add(e);
        if (e is OfdmFrameDecodedEvent) decoded.add(e);
      });

      await coordinator.start(session);
      for (final chunk in _splitIntoChunks(streamBuf, 2048)) {
        session.addChunk(chunk);
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(chirps.length, 4);
      expect(decoded.length, 4);
      for (int i = 0; i < payloads.length; i++) {
        expect(decoded[i].result.packetId, 600 + i);
        expect(decoded[i].result.payload, payloads[i]);
        expect(decoded[i].decodedCount, i + 1);
      }

      await coordinator.stop();
      await sub.cancel();
    });

    test('receives blind META followed by differently sized CHUNK and reconstructs SHA-256 verified file', () async {
      final original = Uint8List.fromList(
        List<int>.generate(32, (i) => (i * 73 + 19) & 0xFF),
      );
      final sender = FileTransferSenderSession.fromFileBytes(
        fileName: 'live_stream_test.bin',
        fileBytes: original,
        fileId: 7777,
        chunkSize: 32,
      );
      final wires = sender.drainOutgoingWirePackets();
      expect(wires.length, 2);

      final metaTx = FileTransferCodec.encodeWirePacketToOfdmFrame(
        wires[0],
        modem: modem,
      );
      final chunkTx = FileTransferCodec.encodeWirePacketToOfdmFrame(
        wires[1],
        modem: modem,
      );
      expect(metaTx.symbolCount, isNot(equals(chunkTx.symbolCount)));

      // Add post-frame reverberant trailing echoes (~9% energy = 0.30x amplitude) + silence.
      final echoLen = OfdmConfig.symbolSamples;
      final totalLen =
          1000 +
          metaTx.waveform.length +
          echoLen +
          9000 +
          chunkTx.waveform.length +
          echoLen +
          9000;
      final composite = Float32List(totalLen);

      var cursor = 1000;
      composite.setRange(cursor, cursor + metaTx.waveform.length, metaTx.waveform);
      final metaEchoStart = cursor + metaTx.waveform.length;
      final metaLastSym = metaTx.waveform.length - echoLen;
      for (int i = 0; i < echoLen; i++) {
        composite[metaEchoStart + i] = 0.30 * metaTx.waveform[metaLastSym + i];
      }
      cursor = metaEchoStart + echoLen + 9000;

      composite.setRange(cursor, cursor + chunkTx.waveform.length, chunkTx.waveform);
      final chunkEchoStart = cursor + chunkTx.waveform.length;
      final chunkLastSym = chunkTx.waveform.length - echoLen;
      for (int i = 0; i < echoLen; i++) {
        composite[chunkEchoStart + i] = 0.30 * chunkTx.waveform[chunkLastSym + i];
      }

      final session = _FakeCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator(modem: modem);
      final receiverSession = FileTransferReceiverSession(expectedFileId: 7777);
      final decoded = <OfdmFrameDecodedEvent>[];

      final sub = coordinator.events.listen((e) {
        if (e is OfdmFrameDecodedEvent) {
          decoded.add(e);
          receiverSession.ingestWirePacket(e.result.wireBytes);
        }
      });

      await coordinator.start(session);
      for (final chunk in _splitIntoChunks(composite, 2048)) {
        session.addChunk(chunk);
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(decoded.length, 2);
      expect(receiverSession.isCompleteAndVerified, isTrue);
      expect(receiverSession.completedTransfer?.bytes, original);
      expect(
        digestsEqual(
          receiverSession.completedTransfer!.sha256Digest,
          computeSha256(original),
        ),
        isTrue,
      );

      await coordinator.stop();
      await sub.cancel();
    });

    test('recovers from corrupted frame in blind mode, prevents duplicates, bounds memory, and shuts down', () async {
      final p1 = Uint8List.fromList(utf8.encode('ShortBad'));
      final p2 = Uint8List.fromList(List<int>.generate(55, (i) => i & 0xFF));
      final txBad = modem.encodeFrame(p1, packetId: 801);
      final txGood = modem.encodeFrame(p2, packetId: 802);

      final badWave = Float32List.fromList(txBad.waveform);
      for (int i = OfdmPreamble.preambleSamples; i < badWave.length; i++) {
        badWave[i] = 0.0;
      }

      const gap = 8000;
      final buf = Float32List(1000 + badWave.length + gap + txGood.waveform.length + 7000);
      buf.setRange(1000, 1000 + badWave.length, badWave);
      final gStart = 1000 + badWave.length + gap;
      buf.setRange(gStart, gStart + txGood.waveform.length, txGood.waveform);

      final session = _FakeCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator(
        modem: modem,
        maxBlindPayloadLength: 128,
        maxBufferSamples: 90000,
      );

      final failed = <OfdmFrameDecodeFailedEvent>[];
      final decoded = <OfdmFrameDecodedEvent>[];
      final stoppedCompleter = Completer<OfdmReceiverStoppedEvent>();
      final sub = coordinator.events.listen((e) {
        if (e is OfdmFrameDecodeFailedEvent) failed.add(e);
        if (e is OfdmFrameDecodedEvent) decoded.add(e);
        if (e is OfdmReceiverStoppedEvent && !stoppedCompleter.isCompleted) {
          stoppedCompleter.complete(e);
        }
      });

      await coordinator.start(session);
      for (final chunk in _splitIntoChunks(buf, 2048)) {
        session.addChunk(chunk);
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.bufferedSamplesCount, lessThanOrEqualTo(90000));
      }

      // Feed a long silent tail (> maxBufferSamples) to verify compaction and zero duplicate hits.
      final silent = Float32List(4096);
      for (int i = 0; i < 30; i++) {
        session.addChunk(silent);
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.bufferedSamplesCount, lessThanOrEqualTo(90000));
      }

      expect(failed.length, 1);
      expect(decoded.length, 1);
      expect(decoded.single.result.packetId, 802);
      expect(decoded.single.result.payload, p2);

      await session.finishStreamWithoutStopCall();
      final stopped = await stoppedCompleter.future.timeout(
        const Duration(seconds: 2),
      );
      await sub.cancel();

      expect(stopped.framesDecoded, 1);
      expect(stopped.framesFailed, 1);
      expect(coordinator.bufferedSamplesCount, 0);
      expect(coordinator.hasTerminated, isTrue);
    });

    test('streams preserved physical 32-byte META + CHUNK recording offline without expectedPayloadLength', () async {
      const wavPath = 'physical_file_transfer_32b_recording.wav';
      const srcPath = 'physical_file_transfer_32b_source.bin';
      if (!File(wavPath).existsSync() || !File(srcPath).existsSync()) return;

      final wavSamples = loadMonoPcm16Wav(wavPath);
      final originalBytes = File(srcPath).readAsBytesSync();

      final session = _FakeCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator(modem: modem);
      final receiverSession = FileTransferReceiverSession(expectedFileId: 2040);

      final decoded = <OfdmFrameDecodedEvent>[];
      final stoppedCompleter = Completer<OfdmReceiverStoppedEvent>();
      final sub = coordinator.events.listen((e) {
        if (e is OfdmFrameDecodedEvent) {
          decoded.add(e);
          receiverSession.ingestWirePacket(e.result.wireBytes);
        } else if (e is OfdmReceiverStoppedEvent &&
            !stoppedCompleter.isCompleted) {
          stoppedCompleter.complete(e);
        }
      });

      await coordinator.start(session);
      for (final chunk in _splitIntoChunks(wavSamples, 2048)) {
        session.addChunk(chunk);
        await Future<void>.delayed(Duration.zero);
      }
      await session.finishStreamWithoutStopCall();
      await stoppedCompleter.future.timeout(const Duration(seconds: 5));
      await sub.cancel();

      expect(decoded.length, 2);
      expect(decoded[0].result.packetId, 2040);
      expect(decoded[1].result.packetId, 1);
      expect(receiverSession.isCompleteAndVerified, isTrue);
      expect(receiverSession.completedTransfer?.bytes, originalBytes);
      expect(
        digestsEqual(
          receiverSession.completedTransfer!.sha256Digest,
          computeSha256(originalBytes),
        ),
        isTrue,
      );
    });
  });
}
