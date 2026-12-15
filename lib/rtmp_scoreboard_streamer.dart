import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// A status event from the native streaming layer.
class RtmpEvent {
  const RtmpEvent(this.type, {this.code, this.message, this.data = const {}});

  /// One of: previewBound, previewUnbound, connected, disconnected, error,
  /// stats (about once a second while live: [bitrate], [targetBitrate], [congested]),
  /// replayStarted, replayEnded.
  final String type;
  final String? code;
  final String? message;
  final Map<dynamic, dynamic> data;

  /// stats: bits per second actually sent.
  int get bitrate => (data['bitrate'] as num?)?.toInt() ?? 0;

  /// stats: the video bitrate the encoder is set to now (drops on a weak network).
  int get targetBitrate => (data['target'] as num?)?.toInt() ?? 0;

  /// stats: the highest video bitrate (the one given to initPreview).
  int get maxBitrate => (data['max'] as num?)?.toInt() ?? 0;

  /// stats: data is piling up because the network is too slow.
  bool get congested => data['congested'] == true;

  factory RtmpEvent.fromMap(Map<dynamic, dynamic> map) => RtmpEvent(
        map['type'] as String,
        code: map['code'] as String?,
        message: (map['message'] ?? map['reason']) as String?,
        data: map,
      );

  @override
  String toString() => 'RtmpEvent($type, $code, $message)';
}

/// Where an overlay sits on the frame. The `x`/`y` values passed with it are the margin (percent
/// of the frame) from the anchored edge(s); for [custom] they are the top-left corner instead.
enum OverlayAnchor {
  custom,
  topLeft,
  topCenter,
  topRight,
  centerLeft,
  center,
  centerRight,
  bottomLeft,
  bottomCenter,
  bottomRight,
}

/// Camera -> scoreboard overlay -> RTMP, composited natively so the overlay is part of the
/// video sent to every viewer. Flutter owns the UI; the native layer owns the video pipeline.
class RtmpScoreboardStreamer {
  RtmpScoreboardStreamer._();

  static final RtmpScoreboardStreamer instance = RtmpScoreboardStreamer._();

  static const MethodChannel _methods = MethodChannel('rtmp_scoreboard_streamer');
  static const EventChannel _events = EventChannel('rtmp_scoreboard_streamer/events');

  Stream<RtmpEvent>? _stream;

  /// Broadcast stream of native events. Listen before calling [initPreview].
  Stream<RtmpEvent> get events => _stream ??= _events
      .receiveBroadcastStream()
      .map((e) => RtmpEvent.fromMap(e as Map<dynamic, dynamic>));

  /// Prepares the encoder and camera. Show [RtmpScoreboardPreview] afterwards to bind the preview.
  ///
  /// [fillPreview] crops the on-screen preview to fill its whole area instead of leaving bars
  /// around a 16:9 picture. It changes only what is shown on screen, not the video that is sent.
  Future<void> initPreview({
    int width = 1280,
    int height = 720,
    int fps = 30,
    int bitrate = 2500000,
    bool front = false,
    bool fillPreview = false,
  }) =>
      _methods.invokeMethod('initPreview', {
        'width': width,
        'height': height,
        'fps': fps,
        'bitrate': bitrate,
        'front': front,
        'fill': fillPreview,
      });

  /// [url] is the full RTMP endpoint including the stream key, e.g. `rtmp://a.rtmp.youtube.com/live2/KEY`.
  Future<void> startStream(String url) => _methods.invokeMethod('startStream', {'url': url});

  Future<void> stopStream() => _methods.invokeMethod('stopStream');

  Future<void> switchCamera() => _methods.invokeMethod('switchCamera');

  /// Zooms the camera (pinch zoom). [level] 1.0 = no zoom; it is kept inside the camera's range.
  /// Returns the zoom actually applied. The zoom is in the outgoing video too.
  Future<double> setZoom(double level) async =>
      ((await _methods.invokeMethod<num>('setZoom', {'level': level})) ?? 1).toDouble();

  /// The current camera's zoom range: {'min', 'max', 'current'} (1.0 = no zoom).
  /// Changes after [switchCamera].
  Future<({double min, double max, double current})> getZoomRange() async {
    final m = await _methods.invokeMapMethod<String, dynamic>('getZoomRange') ?? const {};
    double v(String k, double d) => (m[k] as num?)?.toDouble() ?? d;
    return (min: v('min', 1), max: v('max', 1), current: v('current', 1));
  }

  /// Mutes or unmutes the microphone in the outgoing stream.
  Future<void> setMuted(bool muted) => _methods.invokeMethod('setMuted', {'muted': muted});

  /// Adds or updates the overlay named [id] and draws [png] onto every outgoing frame.
  /// [width] is percent of the frame width; height follows the image's aspect ratio. Place it with
  /// [anchor] (e.g. [OverlayAnchor.center], [OverlayAnchor.topRight]) plus [x]/[y] as margins in
  /// percent, or with [OverlayAnchor.custom] and [x]/[y] as the top-left corner. Overlays stack in the order their ids were first used (later = on top).
  /// Call again with the same [id] to replace its image or move it.
  Future<void> setOverlay(
    String id,
    Uint8List png, {
    double width = 40,
    OverlayAnchor anchor = OverlayAnchor.topLeft,
    double x = 2,
    double y = 2,
  }) =>
      _methods.invokeMethod('setOverlay', {
        'id': id,
        'png': png,
        'width': width,
        'anchor': anchor.name,
        'x': x,
        'y': y,
      });

  /// Removes the overlay named [id]. No-op if it doesn't exist.
  Future<void> removeOverlay(String id) => _methods.invokeMethod('removeOverlay', {'id': id});

  /// Removes every overlay.
  Future<void> clearOverlays() => _methods.invokeMethod('clearOverlays');

  Future<void> release() => _methods.invokeMethod('release');

  // ── Instant replay ──
  // The outgoing video (with overlays) is kept for the last ~30 seconds while live. A replay plays
  // the last seconds into the stream, then the camera comes back. Only the overlay with id
  // 'replay' is drawn during a replay (use it for a REPLAY badge).

  /// Whether this platform supports instant replay.
  Future<bool> replaySupported() async {
    try {
      return await _methods.invokeMethod<bool>('replaySupported') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Starts keeping the last seconds of video. Call after the 'connected' event.
  Future<bool> startReplayBuffer() async =>
      await _methods.invokeMethod<bool>('startReplayBuffer') ?? false;

  Future<void> stopReplayBuffer() => _methods.invokeMethod('stopReplayBuffer');

  /// Plays the last [seconds] into the stream at [speed] (1.0 normal, 0.5 slow motion).
  /// [skipEnd] leaves out the newest part (e.g. a graphic shown just before the replay).
  /// Returns false if nothing is recorded yet. Ends with a 'replayEnded' event.
  Future<bool> playReplay({int seconds = 20, double speed = 1.0, Duration skipEnd = Duration.zero}) async =>
      await _methods.invokeMethod<bool>('playReplay',
          {'seconds': seconds, 'speed': speed, 'skipEndMs': skipEnd.inMilliseconds}) ?? false;

  /// Ends a running replay early.
  Future<void> stopReplay() => _methods.invokeMethod('stopReplay');
}

/// The live camera preview. Place it in the tree after calling [RtmpScoreboardStreamer.initPreview].
class RtmpScoreboardPreview extends StatelessWidget {
  const RtmpScoreboardPreview({super.key});

  @override
  Widget build(BuildContext context) {
    const viewType = 'rtmp_scoreboard_streamer/preview';
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return const AndroidView(viewType: viewType, creationParamsCodec: StandardMessageCodec());
      case TargetPlatform.iOS:
        return const UiKitView(viewType: viewType, creationParamsCodec: StandardMessageCodec());
      default:
        return const SizedBox.shrink();
    }
  }
}
