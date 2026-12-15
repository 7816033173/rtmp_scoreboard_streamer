import AVFoundation
import Flutter
import HaishinKit
import UIKit

/// Registers the method/event channels and the camera preview platform view.
///
/// Mirrors the Android implementation: camera -> offscreen screen (camera + overlay images) ->
/// RTMP. Overlays are part of the encoded video, so every viewer sees them.
public class RtmpScoreboardStreamerPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private let controller = StreamController()
  private var events: FlutterEventSink?
  private var pending: [[String: Any]] = []

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = RtmpScoreboardStreamerPlugin()
    let channel = FlutterMethodChannel(name: "rtmp_scoreboard_streamer", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: channel)
    let eventChannel = FlutterEventChannel(name: "rtmp_scoreboard_streamer/events", binaryMessenger: registrar.messenger())
    eventChannel.setStreamHandler(instance)
    registrar.register(
      PreviewFactory(controller: instance.controller),
      withId: "rtmp_scoreboard_streamer/preview"
    )
    instance.controller.onEvent = { [weak instance] event in instance?.emit(event) }
  }

  // MARK: Events

  private func emit(_ event: [String: Any]) {
    DispatchQueue.main.async {
      if let sink = self.events {
        sink(event)
      } else if self.pending.count < 32 {
        self.pending.append(event)
      }
    }
  }

  public func onListen(withArguments arguments: Any?, eventSink: @escaping FlutterEventSink) -> FlutterError? {
    events = eventSink
    let drained = pending
    pending.removeAll()
    drained.forEach { eventSink($0) }
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    events = nil
    return nil
  }

  // MARK: Method calls

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    Task {
      do {
        switch call.method {
        case "initPreview":
          try await controller.prepare(
            width: args["width"] as? Int ?? 1280,
            height: args["height"] as? Int ?? 720,
            fps: args["fps"] as? Int ?? 30,
            bitrate: args["bitrate"] as? Int ?? 2_500_000,
            front: args["front"] as? Bool ?? false,
            fill: args["fill"] as? Bool ?? false
          )
          result(nil)
        case "startStream":
          guard let url = args["url"] as? String else { throw PluginError.invalidArguments("url") }
          try await controller.startStream(url: url)
          result(nil)
        case "stopStream":
          await controller.stopStream()
          result(nil)
        case "switchCamera":
          try await controller.switchCamera()
          result(nil)
        case "setMuted":
          await controller.setMuted(args["muted"] as? Bool ?? false)
          result(nil)
        case "setZoom":
          result(try await controller.setZoom(args["level"] as? Double ?? 1))
        case "getZoomRange":
          result(await controller.zoomRange())
        case "setOverlay":
          guard let id = args["id"] as? String,
                let png = (args["png"] as? FlutterStandardTypedData)?.data
          else { throw PluginError.invalidArguments("id/png") }
          try await controller.setOverlay(
            id: id,
            png: png,
            widthPct: args["width"] as? Double ?? 40,
            anchor: args["anchor"] as? String ?? "custom",
            x: args["x"] as? Double ?? 2,
            y: args["y"] as? Double ?? 2
          )
          result(nil)
        case "removeOverlay":
          guard let id = args["id"] as? String else { throw PluginError.invalidArguments("id") }
          await controller.removeOverlay(id: id)
          result(nil)
        case "clearOverlays":
          await controller.clearOverlays()
          result(nil)
        case "release":
          await controller.release()
          result(nil)
        case "replaySupported":
          result(true)
        case "startReplayBuffer":
          result(await controller.startReplayBuffer())
        case "stopReplayBuffer":
          await controller.stopReplayBuffer()
          result(nil)
        case "playReplay":
          result(await controller.playReplay(
            seconds: args["seconds"] as? Int ?? 20,
            speed: args["speed"] as? Double ?? 1,
            skipEndMs: args["skipEndMs"] as? Int ?? 0
          ))
        case "stopReplay":
          await controller.stopReplay()
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      } catch let error as PluginError {
        result(FlutterError(code: error.code, message: error.message, details: nil))
      } catch {
        result(FlutterError(code: "NATIVE_ERROR", message: "\(error)", details: nil))
      }
    }
  }
}

enum PluginError: Error {
  case invalidArguments(String)
  case notReady(String)
  case decode
  case invalidUrl

  var code: String {
    switch self {
    case .invalidArguments: return "INVALID_ARGUMENTS"
    case .notReady: return "PREVIEW_NOT_READY"
    case .decode: return "OVERLAY_DECODE_FAILED"
    case .invalidUrl: return "INVALID_URL"
    }
  }

  var message: String {
    switch self {
    case .invalidArguments(let what): return "Missing or invalid argument: \(what)"
    case .notReady(let why): return why
    case .decode: return "Overlay PNG could not be decoded"
    case .invalidUrl: return "Expected rtmp://host/app/streamKey"
    }
  }
}

// MARK: - Preview platform view

final class PreviewFactory: NSObject, FlutterPlatformViewFactory {
  private let controller: StreamController

  init(controller: StreamController) {
    self.controller = controller
    super.init()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    PreviewPlatformView(frame: frame, controller: controller)
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

final class PreviewPlatformView: NSObject, FlutterPlatformView {
  private let container: UIView
  private let hkView: MTHKView
  private let controller: StreamController

  init(frame: CGRect, controller: StreamController) {
    self.controller = controller
    container = UIView(frame: frame)
    hkView = MTHKView(frame: frame)
    super.init()
    hkView.videoGravity = .resizeAspect
    hkView.frame = container.bounds
    hkView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    container.backgroundColor = .black
    container.addSubview(hkView)
    let view = hkView
    Task { await controller.attachPreview(view) }
  }

  func view() -> UIView { container }

  deinit {
    let view = hkView
    let controller = controller
    Task { await controller.detachPreview(view) }
  }
}

// MARK: - Stream controller

/// Owns the mixer, the RTMP connection and the overlay layers. All calls come in from Flutter's
/// method channel; HaishinKit's own actors handle the threading.
actor StreamController {
  nonisolated(unsafe) var onEvent: (([String: Any]) -> Void)?

  private let mixer = MediaMixer(multiCamSessionEnabled: false, multiTrackAudioMixingEnabled: false)
  // OverlayLayers is isolated to HaishinKit's ScreenActor, so it can't be built in a synchronous
  // property initializer; overlayLayers() creates it with an await on first use.
  private var layers: OverlayLayers?
  private var connection: RTMPConnection?
  private var stream: RTMPStream?
  private var statusTask: Task<Void, Never>?
  private var previews: [ObjectIdentifier: MTHKView] = [:]

  private var prepared = false
  private var front = false
  // The camera in use, kept for pinch zoom (videoZoomFactor).
  private var videoDevice: AVCaptureDevice?
  private var size = CGSize(width: 1280, height: 720)
  private var bitrate = 2_500_000
  private var fillPreview = false
  private var zoomLevel: CGFloat = 1

  // Network: upload speed reported about once a second; the bitrate adapts on a weak network.
  private var statsTask: Task<Void, Never>?

  // Instant replay: the mixed video (camera + overlays) is recorded into short rolling files.
  // A replay detaches the camera and feeds the last seconds into the mixer, then the camera returns.
  private var recorder: HKStreamRecorder?
  private var replayBuffer = false
  private var replaying = false
  private var segmentURL: URL?
  private var finished: [URL] = []
  private var segIndex = 0
  private var rotateTask: Task<Void, Never>?
  private var replayTask: Task<Void, Never>?

  private func emit(_ event: [String: Any]) {
    onEvent?(event)
  }

  private func overlayLayers() async -> OverlayLayers {
    if let layers { return layers }
    let created = await OverlayLayers()
    if let layers { return layers }
    layers = created
    return created
  }

  // MARK: Preview

  func attachPreview(_ view: MTHKView) async {
    previews[ObjectIdentifier(view)] = view
    let fill = fillPreview
    await MainActor.run { view.videoGravity = fill ? .resizeAspectFill : .resizeAspect }
    await mixer.addOutput(view)
    emit(["type": "previewBound"])
  }

  func detachPreview(_ view: MTHKView) async {
    previews.removeValue(forKey: ObjectIdentifier(view))
    await mixer.removeOutput(view)
    emit(["type": "previewUnbound"])
  }

  // MARK: Prepare

  func prepare(width: Int, height: Int, fps: Int, bitrate: Int, front: Bool, fill: Bool) async throws {
    size = CGSize(width: width, height: height)
    fillPreview = fill
    self.bitrate = bitrate
    self.front = front

    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
    try session.setActive(true)

    await mixer.setFrameRate(Float64(fps))
    await mixer.setSessionPreset(height >= 1080 ? .hd1920x1080 : .hd1280x720)
    // Offscreen mode renders the camera plus overlay objects into every frame before encoding.
    await mixer.setVideoMixerSettings(VideoMixerSettings(mode: .offscreen))
    await mixer.setVideoOrientation(await Self.currentVideoOrientation())
    await overlayLayers().configure(mixer: mixer, size: size)

    try await mixer.attachAudio(AVCaptureDevice.default(for: .audio))
    videoDevice = Self.camera(front: front)
    try await mixer.attachVideo(videoDevice)
    prepared = true
  }

  func switchCamera() async throws {
    guard prepared else { throw PluginError.notReady("call initPreview first") }
    front.toggle()
    videoDevice = Self.camera(front: front)
    try await mixer.attachVideo(videoDevice)
    zoomLevel = 1
  }

  /// Pinch zoom: clamps to the camera's range (at most 10x) and returns the zoom applied.
  func setZoom(_ level: Double) throws -> Double {
    guard prepared, let device = videoDevice else { throw PluginError.notReady("call initPreview first") }
    let upper = min(device.activeFormat.videoMaxZoomFactor, 10)
    let zoom = max(device.minAvailableVideoZoomFactor, min(CGFloat(level), upper))
    try device.lockForConfiguration()
    device.videoZoomFactor = zoom
    device.unlockForConfiguration()
    zoomLevel = zoom
    return Double(zoom)
  }

  func zoomRange() -> [String: Double] {
    guard let device = videoDevice else { return ["min": 1, "max": 1, "current": 1] }
    return ["min": Double(device.minAvailableVideoZoomFactor),
            "max": Double(min(device.activeFormat.videoMaxZoomFactor, 10)),
            "current": Double(device.videoZoomFactor)]
  }

  func setMuted(_ muted: Bool) async {
    var settings = await mixer.audioMixerSettings
    settings.isMuted = muted
    await mixer.setAudioMixerSettings(settings)
  }

  private static func camera(front: Bool) -> AVCaptureDevice? {
    AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .front : .back)
  }

  @MainActor
  private static func currentVideoOrientation() -> AVCaptureVideoOrientation {
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    switch scene?.interfaceOrientation {
    case .landscapeLeft: return .landscapeLeft
    case .landscapeRight: return .landscapeRight
    default: return .landscapeRight
    }
  }

  // MARK: Streaming

  /// `url` is `rtmp://host/app/streamKey`; the last path segment is the stream key.
  func startStream(url: String) async throws {
    guard prepared else { throw PluginError.notReady("call initPreview first") }
    guard let slash = url.lastIndex(of: "/") else { throw PluginError.invalidUrl }
    let base = String(url[..<slash])
    let key = String(url[url.index(after: slash)...])
    guard !key.isEmpty, base.hasPrefix("rtmp") else { throw PluginError.invalidUrl }

    await stopStream()

    let connection = RTMPConnection()
    let stream = RTMPStream(connection: connection)
    self.connection = connection
    self.stream = stream

    var settings = await stream.videoSettings
    settings.videoSize = size
    settings.bitRate = bitrate
    await stream.setVideoSettings(settings)
    await stream.setBitrateStorategy(HKStreamVideoAdaptiveBitRateStrategy(mamimumVideoBitrate: bitrate))
    await mixer.addOutput(stream)

    statusTask = Task { [weak self] in
      for await status in await connection.status {
        guard let self else { return }
        if status.code == RTMPConnection.Code.connectClosed.rawValue
          || status.code == RTMPConnection.Code.connectFailed.rawValue
          || status.code == RTMPConnection.Code.connectRejected.rawValue
        {
          await self.emit(["type": "disconnected", "reason": status.description])
        }
      }
    }

    do {
      _ = try await connection.connect(base)
      _ = try await stream.publish(key)
      emit(["type": "connected"])
      startStats(maxRate: bitrate)
    } catch {
      await stopStream()
      emit(["type": "disconnected", "reason": "\(error)"])
      throw error
    }
  }

  private func currentStream() -> RTMPStream? { stream }

  private func startStats(maxRate: Int) {
    statsTask?.cancel()
    statsTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        guard let self, let s = await self.currentStream() else { return }
        let bytes = await s.info.currentBytesPerSecond
        let target = await s.videoSettings.bitRate
        await self.emit([
          "type": "stats", "bitrate": bytes * 8, "target": target,
          "max": maxRate, "congested": target < maxRate
        ])
      }
    }
  }

  func stopStream() async {
    statsTask?.cancel()
    statsTask = nil
    await stopReplayBuffer()
    statusTask?.cancel()
    statusTask = nil
    if let stream {
      _ = try? await stream.close()
      await mixer.removeOutput(stream)
    }
    try? await connection?.close()
    stream = nil
    connection = nil
  }

  // MARK: Overlays

  func setOverlay(id: String, png: Data, widthPct: Double, anchor: String, x: Double, y: Double) async throws {
    try await overlayLayers().set(mixer: mixer, id: id, png: png, widthPct: widthPct, anchor: anchor, x: x, y: y)
  }

  func removeOverlay(id: String) async {
    await overlayLayers().remove(mixer: mixer, id: id)
  }

  func clearOverlays() async {
    await overlayLayers().clear(mixer: mixer)
  }

  // MARK: Instant replay

  private func replayDir() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("replay", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  /// Starts keeping the last seconds of the outgoing video. Call once the stream is connected.
  func startReplayBuffer() async -> Bool {
    guard prepared, stream != nil else { return false }
    if recorder == nil {
      let created = HKStreamRecorder()
      recorder = created
      await mixer.addOutput(created)
    }
    replayBuffer = true
    if segmentURL == nil && !replaying { await startSegment() }
    return true
  }

  func stopReplayBuffer() async {
    replayBuffer = false
    rotateTask?.cancel()
    rotateTask = nil
    if replaying {
      replayTask?.cancel()
      await endReplay()
    }
    if let recorder {
      if segmentURL != nil { _ = try? await recorder.stopRecording() }
      await mixer.removeOutput(recorder)
    }
    recorder = nil
    segmentURL = nil
    finished.removeAll()
    try? FileManager.default.removeItem(at: replayDir())
  }

  private func startSegment() async {
    guard replayBuffer, !replaying, let recorder else { return }
    // Three file names in turn: the one being written and the two newest finished ones.
    let url = replayDir().appendingPathComponent("seg\(segIndex % 4).mp4")
    segIndex += 1
    finished.removeAll { $0 == url }
    try? FileManager.default.removeItem(at: url)
    do {
      try await recorder.startRecording(url)
      segmentURL = url
    } catch {
      segmentURL = nil
      return
    }
    rotateTask?.cancel()
    rotateTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 15_000_000_000)
      if Task.isCancelled { return }
      await self?.rotateSegment()
    }
  }

  private func finishSegment() async {
    rotateTask?.cancel()
    rotateTask = nil
    guard let url = segmentURL, let recorder else { return }
    segmentURL = nil
    _ = try? await recorder.stopRecording()
    finished.append(url)
    while finished.count > 3 { finished.removeFirst() }
  }

  private func rotateSegment() async {
    await finishSegment()
    await startSegment()
  }

  /// Plays the last `seconds` into the stream at `speed` (1 normal, 0.5 slow motion). Only the
  /// overlay "replay" is drawn meanwhile. Returns false when nothing is recorded yet.
  /// `skipEndMs` leaves out the newest part (e.g. the graphic shown just before the replay).
  func playReplay(seconds: Int, speed: Double, skipEndMs: Int = 0) async -> Bool {
    guard replayBuffer, !replaying, stream != nil else { return false }
    guard segmentURL != nil || !finished.isEmpty else { return false }
    await finishSegment()
    var remaining = Double(seconds)
    var skip = max(0, Double(skipEndMs) / 1000)
    var clips: [(URL, Double, Double)] = []
    for url in finished.reversed() {
      if remaining <= 0 { break }
      let duration = AVURLAsset(url: url).duration.seconds
      guard duration.isFinite, duration > 0 else { continue }
      var end = duration
      if skip > 0 {
        if skip >= duration { skip -= duration; continue }
        end = duration - skip
        skip = 0
      }
      if end <= remaining {
        clips.insert((url, 0, end), at: 0)
        remaining -= end
      } else {
        clips.insert((url, end - remaining, end), at: 0)
        remaining = 0
      }
    }
    if clips.isEmpty {
      await startSegment()
      return false
    }
    replaying = true
    await overlayLayers().showOnly(Self.replayLayer)
    try? await mixer.attachVideo(nil)
    let mixer = self.mixer
    let rate = speed > 0 ? speed : 1
    replayTask = Task { [weak self] in
      await Self.feed(clips: clips, rate: rate, mixer: mixer)
      await self?.endReplay()
    }
    emit(["type": "replayStarted", "ms": Int((Double(seconds) - remaining) * 1000)])
    return true
  }

  /// Ends a running replay early (the camera comes back).
  func stopReplay() async {
    guard replaying else { return }
    replayTask?.cancel()
    await endReplay()
  }

  private func endReplay() async {
    guard replaying else { return }
    replaying = false
    replayTask = nil
    let zoom = zoomLevel
    videoDevice = Self.camera(front: front)
    try? await mixer.attachVideo(videoDevice)
    if zoom > 1 { _ = try? setZoom(Double(zoom)) }
    await overlayLayers().showOnly(nil)
    emit(["type": "replayEnded"])
    await startSegment()
  }

  static let replayLayer = "replay"

  /// Reads the clips and appends their frames to the mixer in real time (divided by `rate`),
  /// stamped with the host clock like camera frames.
  private static func feed(clips: [(URL, Double, Double)], rate: Double, mixer: MediaMixer) async {
    for (url, start, end) in clips {
      if Task.isCancelled { return }
      let asset = AVURLAsset(url: url)
      guard let track = asset.tracks(withMediaType: .video).first,
            let reader = try? AVAssetReader(asset: asset)
      else { continue }
      let output = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_32BGRA)]
      )
      output.alwaysCopiesSampleData = false
      guard reader.canAdd(output) else { continue }
      reader.add(output)
      reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                     duration: CMTime(seconds: max(0.1, end - start), preferredTimescale: 600))
      guard reader.startReading() else { continue }
      let began = CACurrentMediaTime()
      var first: Double?
      while !Task.isCancelled, let sample = output.copyNextSampleBuffer() {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        let base = first ?? pts
        first = base
        let wait = began + (pts - base) / rate - CACurrentMediaTime()
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        if let fresh = retime(sample) { await mixer.append(fresh) }
      }
      reader.cancelReading()
    }
  }

  private static func retime(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
    var timing = CMSampleTimingInfo(
      duration: CMSampleBufferGetDuration(sample),
      presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      decodeTimeStamp: .invalid
    )
    var out: CMSampleBuffer?
    let status = CMSampleBufferCreateCopyWithNewTiming(
      allocator: kCFAllocatorDefault,
      sampleBuffer: sample,
      sampleTimingEntryCount: 1,
      sampleTimingArray: &timing,
      sampleBufferOut: &out
    )
    return status == noErr ? out : nil
  }

  // MARK: Teardown

  func release() async {
    await stopStream()
    await overlayLayers().clear(mixer: mixer)
    for view in previews.values { await mixer.removeOutput(view) }
    previews.removeAll()
    try? await mixer.attachVideo(nil)
    try? await mixer.attachAudio(nil)
    prepared = false
  }
}

// MARK: - Overlay layers

/// Named overlay images drawn on the mixer's offscreen screen. Insertion order is z-order.
/// Kept on HaishinKit's ScreenActor because ScreenObject is isolated to it.
@ScreenActor
final class OverlayLayers {
  private var objects: [String: ImageScreenObject] = [:]
  private var frame = CGSize(width: 1280, height: 720)
  // During a replay only this overlay is drawn (nil = all overlays).
  private var onlyId: String?

  func showOnly(_ id: String?) {
    onlyId = id
    for (key, object) in objects { object.isVisible = id == nil || key == id }
  }

  func configure(mixer: MediaMixer, size: CGSize) async {
    frame = size
    let screen = await mixer.screen
    screen.size = size
  }

  func set(mixer: MediaMixer, id: String, png: Data, widthPct: Double, anchor: String, x: Double, y: Double) async throws {
    guard let image = UIImage(data: png)?.cgImage else { throw PluginError.decode }
    let screen = await mixer.screen

    let object: ImageScreenObject
    if let existing = objects[id] {
      object = existing
    } else {
      object = ImageScreenObject()
      objects[id] = object
      try screen.addChild(object)
    }

    // Width is percent of the frame width; height follows the image aspect ratio.
    let width = max(1, Int((frame.width * CGFloat(widthPct / 100)).rounded()))
    let height = max(1, Int((CGFloat(width) * CGFloat(image.height) / CGFloat(image.width)).rounded()))
    let marginX = frame.width * CGFloat(x / 100)
    let marginY = frame.height * CGFloat(y / 100)

    // HaishinKit draws cgImage at its native pixel size and only uses `size` as clip bounds,
    // so the PNG (captured at 2x) must be resampled to the target size first.
    object.cgImage = Self.resample(image, width: width, height: height) ?? image
    object.size = CGSize(width: width, height: height)
    object.horizontalAlignment = Self.horizontal(anchor)
    object.verticalAlignment = Self.vertical(anchor)
    object.layoutMargin = UIEdgeInsets(top: marginY, left: marginX, bottom: marginY, right: marginX)
    object.isVisible = onlyId == nil || onlyId == id
    object.invalidateLayout()
  }

  func remove(mixer: MediaMixer, id: String) async {
    guard let object = objects.removeValue(forKey: id) else { return }
    let screen = await mixer.screen
    screen.removeChild(object)
  }

  func clear(mixer: MediaMixer) async {
    let screen = await mixer.screen
    for object in objects.values { screen.removeChild(object) }
    objects.removeAll()
  }

  private static func resample(_ image: CGImage, width: Int, height: Int) -> CGImage? {
    if image.width == width && image.height == height { return image }
    guard let context = CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
  }

  // "custom" places the top-left corner at (x, y): left/top alignment with those margins.
  private static func horizontal(_ anchor: String) -> ScreenObject.HorizontalAlignment {
    if anchor.hasSuffix("Left") || anchor == "custom" { return .left }
    if anchor.hasSuffix("Right") { return .right }
    return .center
  }

  private static func vertical(_ anchor: String) -> ScreenObject.VerticalAlignment {
    if anchor.hasPrefix("top") || anchor == "custom" { return .top }
    if anchor.hasPrefix("bottom") { return .bottom }
    return .middle
  }
}
