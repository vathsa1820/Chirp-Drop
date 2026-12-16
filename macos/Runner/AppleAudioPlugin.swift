import AVFoundation
import CoreAudio
import FlutterMacOS
import Foundation

/// Native macOS audio backend using `AVAudioEngine` + `CoreAudio` targeting
/// strict 48,000 Hz mono Float32 PCM over `chirpdrop/apple_audio`.
final class AppleAudioPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private static let methodChannelName = "chirpdrop/apple_audio"
  private static let streamChannelName = "chirpdrop/apple_audio_stream"
  private static let targetSampleRate: Double = 48000.0
  private static let targetChannels: AVAudioChannelCount = 1

  private let lock = NSLock()
  private var captureEngine: AVAudioEngine?
  private var captureConverter: AVAudioConverter?
  private var playbackEngine: AVAudioEngine?
  private var eventSink: FlutterEventSink?
  private var chunkFrames: Int = 2048
  private var accumulator: [Float] = []
  private var isCapturing = false
  private var isPlaying = false

  static func register(with registrar: FlutterPluginRegistrar) {
    let methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: registrar.messenger
    )
    let eventChannel = FlutterEventChannel(
      name: streamChannelName,
      binaryMessenger: registrar.messenger
    )
    let instance = AppleAudioPlugin()
    registrar.addMethodCallDelegate(instance, channel: methodChannel)
    eventChannel.setStreamHandler(instance)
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
      result(enumerateDevices(isInput: true))
    case "listOutputDevices":
      result(enumerateDevices(isInput: false))
    case "hasMicrophonePermission":
      let status = AVCaptureDevice.authorizationStatus(for: .audio)
      result(status == .authorized)
    case "requestMicrophonePermission":
      let status = AVCaptureDevice.authorizationStatus(for: .audio)
      if status == .authorized {
        result(true)
        return
      }
      AVCaptureDevice.requestAccess(for: .audio) { granted in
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

  private func ensureMicAuthorized(_ result: @escaping FlutterResult) -> Bool {
    if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
      result(FlutterError(
        code: "PERMISSION_DENIED",
        message: "Microphone permission is required for offline acoustic audio.",
        details: nil
      ))
      return false
    }
    return true
  }

  private func targetFormat() -> AVAudioFormat {
    AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: Self.targetSampleRate,
      channels: Self.targetChannels,
      interleaved: true
    )!
  }

  private func startContinuousCapture(chunkFrames: Int, inputDeviceId: String?, result: @escaping FlutterResult) {
    guard ensureMicAuthorized(result) else { return }
    lock.lock()
    if isCapturing {
      lock.unlock()
      result(FlutterError(code: "STREAM_BUSY", message: "Capture already active", details: nil))
      return
    }
    self.chunkFrames = chunkFrames
    self.accumulator.removeAll(keepingCapacity: true)
    lock.unlock()

    let engine = AVAudioEngine()
    let inputNode = engine.inputNode
    if let deviceIdStr = inputDeviceId, let devId = AudioDeviceID(deviceIdStr),
       let unit = inputNode.audioUnit {
      var mutableDev = devId
      AudioUnitSetProperty(
        unit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &mutableDev,
        UInt32(MemoryLayout<AudioDeviceID>.size)
      )
    }

    let hwFormat = inputNode.outputFormat(forBus: 0)
    let destFormat = targetFormat()
    guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
          let converter = AVAudioConverter(from: hwFormat, to: destFormat) else {
      result(FlutterError(code: "DEVICE_ERROR", message: "Unsupported CoreAudio input format", details: nil))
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
    guard ensureMicAuthorized(result) else { return }
    let neededFrames = max(1, Int((Double(durationMs) / 1000.0 * Self.targetSampleRate).rounded()))
    let engine = AVAudioEngine()
    let inputNode = engine.inputNode
    if let deviceIdStr = inputDeviceId, let devId = AudioDeviceID(deviceIdStr),
       let unit = inputNode.audioUnit {
      var mutableDev = devId
      AudioUnitSetProperty(
        unit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &mutableDev,
        UInt32(MemoryLayout<AudioDeviceID>.size)
      )
    }

    let hwFormat = inputNode.outputFormat(forBus: 0)
    let destFormat = targetFormat()
    guard let converter = AVAudioConverter(from: hwFormat, to: destFormat) else {
      result(FlutterError(code: "DEVICE_ERROR", message: "Cannot initialize 48kHz converter", details: nil))
      return
    }

    var collected: [Float] = []
    collected.reserveCapacity(neededFrames)
    var finished = false
    let syncQueue = DispatchQueue(label: "chirpdrop.macos.record")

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
          DispatchQueue.main.async {
            result([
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
      result(FlutterError(code: "DEVICE_ERROR", message: "Failed to record audio: \(error)", details: nil))
    }
  }

  private func playSamples(_ samples: [Float], outputDeviceId: String?, result: @escaping FlutterResult) {
    lock.lock()
    if isPlaying {
      lock.unlock()
      result(FlutterError(code: "STREAM_BUSY", message: "Playback already active", details: nil))
      return
    }
    isPlaying = true
    lock.unlock()

    if samples.isEmpty {
      lock.lock()
      isPlaying = false
      lock.unlock()
      result(nil)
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

    if let deviceIdStr = outputDeviceId, let devId = AudioDeviceID(deviceIdStr),
       let unit = engine.outputNode.audioUnit {
      var mutableDev = devId
      AudioUnitSetProperty(
        unit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &mutableDev,
        UInt32(MemoryLayout<AudioDeviceID>.size)
      )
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
          self?.lock.lock()
          self?.playbackEngine = nil
          self?.isPlaying = false
          self?.lock.unlock()
          result(nil)
        }
      }
      player.play()
    } catch {
      engine.stop()
      lock.lock()
      playbackEngine = nil
      isPlaying = false
      lock.unlock()
      result(FlutterError(code: "DEVICE_ERROR", message: "Playback failed: \(error)", details: nil))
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

  private func enumerateDevices(isInput: Bool) -> [[String: Any]] {
    var propAddr = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var dataSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &dataSize) == noErr,
          dataSize > 0 else {
      return []
    }
    let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
    var deviceIds = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &dataSize, &deviceIds) == noErr else {
      return []
    }

    var defaultId: AudioDeviceID = 0
    var defSize = UInt32(MemoryLayout<AudioDeviceID>.size)
    var defAddr = AudioObjectPropertyAddress(
      mSelector: isInput ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, &defSize, &defaultId)

    let scope = isInput ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
    var out: [[String: Any]] = []
    for dev in deviceIds {
      let channels = channelCount(device: dev, scope: scope)
      if channels <= 0 { continue }
      let name = deviceName(device: dev) ?? "CoreAudio Device"
      out.append([
        "id": "\(dev)",
        "name": name,
        "maxChannels": channels,
        "supportsTargetFormat": true,
        "isDefault": dev == defaultId,
      ])
    }
    return out
  }

  private func channelCount(device: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
    var addr = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamConfiguration,
      mScope: scope,
      mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else {
      return 0
    }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else {
      return 0
    }
    let bufferList = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
  }

  private func deviceName(device: AudioDeviceID) -> String? {
    var addr = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyDeviceNameCFString,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var name: CFString = "" as CFString
    var size = UInt32(MemoryLayout<CFString>.size)
    guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &name) == noErr else {
      return nil
    }
    return name as String
  }
}
