import AVFoundation
import Flutter
import Foundation
import UIKit

/// Native iOS audio backend using `AVAudioSession` (.playAndRecord + .measurement,
/// 48 kHz) and `AVAudioEngine` targeting strict 48,000 Hz mono Float32 PCM.
final class AppleAudioPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private static let methodChannelName = "chirpdrop/apple_audio"
  private static let streamChannelName = "chirpdrop/apple_audio_stream"
  private static let targetSampleRate: Double = 48000.0
  private static let targetChannels: AVAudioChannelCount = 1

  private let lock = NSLock()
  private var captureEngine: AVAudioEngine?
  private var captureConverter: AVAudioConverter?
  private var recordingEngine: AVAudioEngine?
  private var playbackEngine: AVAudioEngine?
  private var pendingRecordResult: FlutterResult?
  private var pendingPlayResult: FlutterResult?
  private var eventSink: FlutterEventSink?
  private var chunkFrames: Int = 2048
  private var accumulator: [Float] = []
  private var isCapturing = false
  private var isPlaying = false
  private var interruptionObserver: NSObjectProtocol?

  static func register(with registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger()
    let methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: messenger
    )
    let eventChannel = FlutterEventChannel(
      name: streamChannelName,
      binaryMessenger: messenger
    )
    let instance = AppleAudioPlugin()
    registrar.addMethodCallDelegate(instance, channel: methodChannel)
    eventChannel.setStreamHandler(instance)
  }

  deinit {
    if let obs = interruptionObserver {
      NotificationCenter.default.removeObserver(obs)
    }
    stopCaptureEngine()
    abortPendingPlayback(message: "Audio plugin disposed.")
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    lock.lock()
    self.eventSink = events
    lock.unlock()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    lock.lock()
    self.eventSink = nil
    lock.unlock()
    stopCaptureEngine()
    return nil
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "listInputDevices":
      result(enumerateInputPorts())
    case "listOutputDevices":
      result(enumerateOutputPorts())
    case "hasMicrophonePermission":
      if checkMicPermission() {
        result(true)
        return
      }
      let promptIfDenied = (args["promptIfDenied"] as? Bool) ?? false
      if promptIfDenied && isMicPermissionUndetermined() {
        requestMicPermission { granted in
          DispatchQueue.main.async { result(granted) }
        }
      } else {
        result(false)
      }
    case "requestMicrophonePermission":
      requestMicPermission { granted in
        DispatchQueue.main.async { result(granted) }
      }
    case "record":
      let durationMs = (args["durationMs"] as? NSNumber)?.intValue ?? 0
      if durationMs <= 0 {
        result(FlutterError(code: "INVALID_ARGS", message: "durationMs must be positive", details: nil))
        return
      }
      recordFinite(durationMs: durationMs, inputDeviceId: args["inputDeviceId"] as? String, result: result)
    case "startCapture":
      let reqFrames = (args["chunkFrames"] as? NSNumber)?.intValue ?? 2048
      startContinuousCapture(chunkFrames: max(256, reqFrames), inputDeviceId: args["inputDeviceId"] as? String, result: result)
    case "stopCapture":
      stopCaptureEngine()
      result(nil)
    case "play":
      guard let typed = args["samples"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "INVALID_ARGS", message: "Expected Float32List samples", details: nil))
        return
      }
      let floatCount = typed.data.count / MemoryLayout<Float>.stride
      let samples = typed.data.withUnsafeBytes { rawPtr -> [Float] in
        let ptr = rawPtr.bindMemory(to: Float.self)
        return Array(ptr.prefix(floatCount))
      }
      playSamples(samples, outputDeviceId: args["outputDeviceId"] as? String, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func checkMicPermission() -> Bool {
    if #available(iOS 17.0, *) {
      return AVAudioApplication.shared.recordPermission == .granted
    } else {
      return AVAudioSession.sharedInstance().recordPermission == .granted
    }
  }

  private func isMicPermissionUndetermined() -> Bool {
    if #available(iOS 17.0, *) {
      return AVAudioApplication.shared.recordPermission == .undetermined
    } else {
      return AVAudioSession.sharedInstance().recordPermission == .undetermined
    }
  }

  private func requestMicPermission(_ completion: @escaping (Bool) -> Void) {
    if checkMicPermission() {
      completion(true)
      return
    }
    if #available(iOS 17.0, *) {
      AVAudioApplication.requestRecordPermission(completionHandler: completion)
    } else {
      AVAudioSession.sharedInstance().requestRecordPermission(completion)
    }
  }

  private func configureAudioSession(inputPortId: String?) throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(
      .playAndRecord,
      mode: .measurement,
      options: [.defaultToSpeaker, .allowBluetoothA2DP]
    )
    try session.setPreferredSampleRate(Self.targetSampleRate)
    try session.setPreferredIOBufferDuration(2048.0 / Self.targetSampleRate)
    if let portId = inputPortId,
       let match = session.availableInputs?.first(where: { $0.uid == portId }) {
      try session.setPreferredInput(match)
    }
    try session.setActive(true)
  }

  private func targetFormat() -> AVAudioFormat {
    AVAudioFormat(
      standardFormatWithSampleRate: Self.targetSampleRate,
      channels: Self.targetChannels
    )!
  }

  private func installInterruptionObserver() {
    if interruptionObserver != nil { return }
    interruptionObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification,
      object: AVAudioSession.sharedInstance(),
      queue: .main
    ) { [weak self] notification in
      guard let self = self,
            let info = notification.userInfo,
            let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
        return
      }
      if type == .began {
        self.lock.lock()
        let sink = self.eventSink
        self.lock.unlock()
        self.stopCaptureEngine()
        self.abortPendingRecord(message: "Audio session interrupted by system.")
        self.abortPendingPlayback(message: "Audio session interrupted by system.")
        sink?(FlutterError(code: "STREAM_BUSY", message: "Audio session interrupted by system.", details: nil))
      }
    }
  }

  private func abortPendingRecord(message: String) {
    lock.lock()
    let recEngine = recordingEngine
    let recResult = pendingRecordResult
    recordingEngine = nil
    pendingRecordResult = nil
    if recEngine != nil {
      isCapturing = false
    }
    lock.unlock()

    if let recEngine = recEngine {
      recEngine.inputNode.removeTap(onBus: 0)
      recEngine.stop()
    }
    if let recResult = recResult {
      DispatchQueue.main.async {
        recResult(FlutterError(code: "STREAM_BUSY", message: message, details: nil))
      }
    }
  }

  private func abortPendingPlayback(message: String) {
    lock.lock()
    let playEngine = playbackEngine
    let playResult = pendingPlayResult
    playbackEngine = nil
    pendingPlayResult = nil
    isPlaying = false
    lock.unlock()

    if let playEngine = playEngine {
      playEngine.stop()
    }
    if let playResult = playResult {
      DispatchQueue.main.async {
        playResult(FlutterError(code: "STREAM_BUSY", message: message, details: nil))
      }
    }
  }

  private func startContinuousCapture(chunkFrames: Int, inputDeviceId: String?, result: @escaping FlutterResult) {
    guard checkMicPermission() else {
      result(FlutterError(
        code: "PERMISSION_DENIED",
        message: "Microphone access is required for offline acoustic messaging and transfers.",
        details: nil
      ))
      return
    }

    lock.lock()
    if isCapturing {
      lock.unlock()
      result(FlutterError(code: "STREAM_BUSY", message: "Capture already active", details: nil))
      return
    }
    self.chunkFrames = chunkFrames
    self.accumulator.removeAll(keepingCapacity: true)
    lock.unlock()

    do {
      try configureAudioSession(inputPortId: inputDeviceId)
      installInterruptionObserver()
    } catch {
      result(FlutterError(code: "DEVICE_ERROR", message: "AVAudioSession config failed: \(error)", details: nil))
      return
    }

    let engine = AVAudioEngine()
    let inputNode = engine.inputNode
    let hwFormat = inputNode.outputFormat(forBus: 0)
    let destFormat = targetFormat()
    guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
          let converter = AVAudioConverter(from: hwFormat, to: destFormat) else {
      result(FlutterError(code: "DEVICE_ERROR", message: "Unsupported iOS input format", details: nil))
      return
    }

    inputNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(chunkFrames), format: hwFormat) { [weak self] buffer, _ in
      guard let self = self else { return }
      let converted = self.convertBuffer(buffer, using: converter, to: destFormat)
      if converted.isEmpty { return }
      self.lock.lock()
      if !self.isCapturing {
        self.lock.unlock()
        return
      }
      self.accumulator.append(contentsOf: converted)
      let targetSize = self.chunkFrames
      var chunks: [Data] = []
      while self.accumulator.count >= targetSize {
        let slice = Array(self.accumulator.prefix(targetSize))
        self.accumulator.removeFirst(targetSize)
        chunks.append(slice.withUnsafeBufferPointer { Data(buffer: $0) })
      }
      let sink = self.eventSink
      self.lock.unlock()
      if let sink = sink, !chunks.isEmpty {
        DispatchQueue.main.async {
          for data in chunks {
            sink(FlutterStandardTypedData(float32: data))
          }
        }
      }
    }

    do {
      engine.prepare()
      try engine.start()
      lock.lock()
      self.captureEngine = engine
      self.captureConverter = converter
      self.isCapturing = true
      lock.unlock()
      result(nil)
    } catch {
      inputNode.removeTap(onBus: 0)
      result(FlutterError(code: "DEVICE_ERROR", message: "Failed to start AVAudioEngine capture: \(error)", details: nil))
    }
  }

  private func stopCaptureEngine() {
    lock.lock()
    let engine = captureEngine
    captureEngine = nil
    captureConverter = nil
    isCapturing = false
    accumulator.removeAll(keepingCapacity: false)
    lock.unlock()

    if let engine = engine {
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
    }
  }

  private func recordFinite(durationMs: Int, inputDeviceId: String?, result: @escaping FlutterResult) {
    guard checkMicPermission() else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "Microphone permission denied", details: nil))
      return
    }
    lock.lock()
    if isCapturing {
      lock.unlock()
      result(FlutterError(code: "STREAM_BUSY", message: "Capture already active", details: nil))
      return
    }
    isCapturing = true
    pendingRecordResult = result
    lock.unlock()

    do {
      try configureAudioSession(inputPortId: inputDeviceId)
      installInterruptionObserver()
    } catch {
      lock.lock()
      isCapturing = false
      pendingRecordResult = nil
      lock.unlock()
      result(FlutterError(code: "DEVICE_ERROR", message: "AVAudioSession config failed: \(error)", details: nil))
      return
    }

    let neededFrames = max(1, Int((Double(durationMs) / 1000.0 * Self.targetSampleRate).rounded()))
    let engine = AVAudioEngine()
    let inputNode = engine.inputNode
    let hwFormat = inputNode.outputFormat(forBus: 0)
    let destFormat = targetFormat()
    guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
          let converter = AVAudioConverter(from: hwFormat, to: destFormat) else {
      lock.lock()
      isCapturing = false
      pendingRecordResult = nil
      lock.unlock()
      result(FlutterError(code: "DEVICE_ERROR", message: "Cannot initialize 48kHz converter", details: nil))
      return
    }

    lock.lock()
    recordingEngine = engine
    lock.unlock()

    var collected: [Float] = []
    collected.reserveCapacity(neededFrames)
    var finished = false
    let syncQueue = DispatchQueue(label: "chirpdrop.ios.record")

    inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
      guard let self = self else { return }
      let pcm = self.convertBuffer(buffer, using: converter, to: destFormat)
      if pcm.isEmpty { return }
      syncQueue.async {
        if finished { return }
        collected.append(contentsOf: pcm)
        if collected.count >= neededFrames {
          finished = true
          let trimmed = Array(collected.prefix(neededFrames))
          let data = trimmed.withUnsafeBufferPointer { Data(buffer: $0) }
          inputNode.removeTap(onBus: 0)
          engine.stop()
          self.lock.lock()
          let callback = self.pendingRecordResult
          self.pendingRecordResult = nil
          self.recordingEngine = nil
          self.isCapturing = false
          self.lock.unlock()
          DispatchQueue.main.async {
            callback?([
              "samples": FlutterStandardTypedData(float32: data),
              "sampleRate": Int(Self.targetSampleRate),
              "channels": Int(Self.targetChannels),
            ])
          }
        }
      }
    }

    do {
      engine.prepare()
      try engine.start()
    } catch {
      inputNode.removeTap(onBus: 0)
      lock.lock()
      let callback = pendingRecordResult
      pendingRecordResult = nil
      recordingEngine = nil
      isCapturing = false
      lock.unlock()
      callback?(FlutterError(code: "DEVICE_ERROR", message: "Failed to record audio: \(error)", details: nil))
    }
  }

  private func playSamples(_ samples: [Float], outputDeviceId: String?, result: @escaping FlutterResult) {
    lock.lock()
    if isPlaying {
      lock.unlock()
      result(FlutterError(code: "STREAM_BUSY", message: "Playback already active", details: nil))
      return
    }
    let alreadyCapturing = isCapturing
    isPlaying = true
    pendingPlayResult = result
    lock.unlock()

    if samples.isEmpty {
      lock.lock()
      isPlaying = false
      pendingPlayResult = nil
      lock.unlock()
      result(nil)
      return
    }

    do {
      if !alreadyCapturing {
        try configureAudioSession(inputPortId: nil)
      }
      installInterruptionObserver()
      if let outId = outputDeviceId {
        let session = AVAudioSession.sharedInstance()
        let matchedPort = session.currentRoute.outputs.first(where: { $0.uid == outId })
        if outId == "speaker" || matchedPort?.portType == .builtInSpeaker {
          try session.overrideOutputAudioPort(.speaker)
        } else {
          try session.overrideOutputAudioPort(.none)
        }
      }
    } catch {
      lock.lock()
      isPlaying = false
      pendingPlayResult = nil
      lock.unlock()
      result(FlutterError(code: "DEVICE_ERROR", message: "AVAudioSession playback failed: \(error)", details: nil))
      return
    }

    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let srcFormat = targetFormat()
    guard let buffer = AVAudioPCMBuffer(
      pcmFormat: srcFormat,
      frameCapacity: AVAudioFrameCount(samples.count)
    ) else {
      lock.lock()
      isPlaying = false
      pendingPlayResult = nil
      lock.unlock()
      result(FlutterError(code: "DEVICE_ERROR", message: "Unable to allocate AVAudioPCMBuffer", details: nil))
      return
    }
    buffer.frameLength = AVAudioFrameCount(samples.count)
    if let chData = buffer.floatChannelData {
      samples.withUnsafeBufferPointer { ptr in
        chData[0].update(from: ptr.baseAddress!, count: samples.count)
      }
    }

    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: srcFormat)

    do {
      engine.prepare()
      try engine.start()
      lock.lock()
      self.playbackEngine = engine
      lock.unlock()

      player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionCallbackType: .dataPlayedBack) { [weak self] _ in
        DispatchQueue.main.async {
          player.stop()
          engine.stop()
          guard let self = self else { return }
          self.lock.lock()
          let callback = self.pendingPlayResult
          self.pendingPlayResult = nil
          self.playbackEngine = nil
          self.isPlaying = false
          self.lock.unlock()
          callback?(nil)
        }
      }
      player.play()
    } catch {
      engine.stop()
      lock.lock()
      let callback = pendingPlayResult
      pendingPlayResult = nil
      playbackEngine = nil
      isPlaying = false
      lock.unlock()
      callback?(FlutterError(code: "DEVICE_ERROR", message: "Playback failed: \(error)", details: nil))
    }
  }

  private func convertBuffer(
    _ input: AVAudioPCMBuffer,
    using converter: AVAudioConverter,
    to format: AVAudioFormat
  ) -> [Float] {
    let ratio = format.sampleRate / max(1.0, input.format.sampleRate)
    let outCapacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 32
    guard let outBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: outCapacity) else {
      return []
    }
    var supplied = false
    var error: NSError?
    converter.convert(to: outBuffer, error: &error) { _, outStatus in
      if supplied {
        outStatus.pointee = .noDataNow
        return nil
      }
      supplied = true
      outStatus.pointee = .haveData
      return input
    }
    if error != nil || outBuffer.frameLength == 0 {
      return []
    }
    guard let ptr = outBuffer.floatChannelData?[0] else {
      return []
    }
    return Array(UnsafeBufferPointer(start: ptr, count: Int(outBuffer.frameLength)))
  }

  private func enumerateInputPorts() -> [[String: Any]] {
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
    let inputs = session.availableInputs ?? []
    let activeUid = session.currentRoute.inputs.first?.uid
    return inputs.enumerated().map { idx, port in
      [
        "id": port.uid,
        "name": port.portName,
        "maxChannels": port.channels?.count ?? 1,
        "supportsTargetFormat": true,
        "isDefault": activeUid != nil ? (port.uid == activeUid) : (idx == 0),
      ]
    }
  }

  private func enumerateOutputPorts() -> [[String: Any]] {
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
    if outputs.isEmpty {
      return [[
        "id": "speaker",
        "name": "iPhone Speaker",
        "maxChannels": 2,
        "supportsTargetFormat": true,
        "isDefault": true,
      ]]
    }
    return outputs.enumerated().map { idx, port in
      [
        "id": port.uid,
        "name": port.portName,
        "maxChannels": port.channels?.count ?? 2,
        "supportsTargetFormat": true,
        "isDefault": idx == 0,
      ]
    }
  }
}
