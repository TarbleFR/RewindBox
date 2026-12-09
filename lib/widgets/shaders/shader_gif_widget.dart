import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:video_player/video_player.dart';

import '../../utils/image_utils.dart';
import '../../services/frontend_media_gate.dart';
import '../../services/glass_performance_governor.dart';
import '../../services/user_activity_monitor.dart';

/// Renders animated background media from the local filesystem.
///
/// GIFs keep NeoStation's shader-backed frame renderer. Supported videos
/// (MP4/M4V/MOV) use video_player, autoplay silently, loop indefinitely and
/// honour the same [BoxFit] contract as GIF backgrounds.
class ShaderGifWidget extends StatefulWidget {
  final String imagePath;
  final BoxFit fit;

  const ShaderGifWidget({
    super.key,
    required this.imagePath,
    this.fit = BoxFit.cover,
  });

  @override
  State<ShaderGifWidget> createState() => _ShaderGifWidgetState();
}

class _ShaderGifWidgetState extends State<ShaderGifWidget>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static ui.FragmentProgram? _programCache;
  ui.FragmentProgram? _program;
  ui.FragmentShader? _shader;
  List<ui.Image> _frames = [];
  List<int> _cumulativeFrameEndMicros = const [];
  int _totalCycleMicros = 0;

  final ValueNotifier<int> _frameIndexNotifier = ValueNotifier<int>(0);
  Ticker? _ticker;
  Duration _elapsedSinceStart = Duration.zero;
  Duration? _lastTick;
  bool _foreground = true;

  VideoPlayerController? _videoController;
  bool _videoReady = false;
  int _mediaGeneration = 0;
  Future<void> _mediaWork = Future<void>.value();

  @override
  void initState() {
    super.initState();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    FrontendMediaGate.instance.register(this, _suspendMedia);
    FrontendMediaGate.instance.addListener(_onMediaGateChanged);
    GlassPerformanceGovernor.instance.addListener(_syncGifTicker);
    UserActivityMonitor.instance
      ..ensureStarted()
      ..addListener(_syncGifTicker);
    _loadMedia();
  }

  @override
  void didUpdateWidget(covariant ShaderGifWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imagePath != widget.imagePath) {
      _loadMedia();
    }
  }

  void _onMediaGateChanged() {
    if (mounted && !FrontendMediaGate.instance.blocked) unawaited(_loadMedia());
  }

  Future<void> _suspendMedia() async {
    _mediaGeneration++;
    _ticker?.stop();
    await _mediaWork;
    await _clearVideo();
  }

  Future<void> _loadMedia() {
    final generation = ++_mediaGeneration;
    final pending = _mediaWork.catchError((Object _) {}).then((_) async {
      if (!mounted || FrontendMediaGate.instance.blocked || generation != _mediaGeneration) return;
      await _loadMediaImpl();
    });
    _mediaWork = pending;
    return pending;
  }

  Future<void> _loadMediaImpl() async {
    if (ImageUtils.isVideo(widget.imagePath)) {
      await _clearGif();
      await _loadVideo();
      return;
    }

    await _clearVideo();
    await _loadShader();
    await _loadGif();
  }

  Future<void> _loadShader() async {
    if (_program != null && _shader != null) return;
    if (_programCache != null) {
      _program = _programCache;
      _shader ??= _program!.fragmentShader();
      if (mounted) setState(() {});
      return;
    }
    try {
      final program = await ui.FragmentProgram.fromAsset(
        'assets/shaders/gif_player.frag',
      );
      _programCache = program;
      if (mounted) {
        setState(() {
          _program = program;
          _shader ??= program.fragmentShader();
        });
      }
    } catch (e) {
      debugPrint('Error loading GIF shader: $e');
    }
  }

  Future<void> _loadVideo() async {
    final path = widget.imagePath;
    final file = File(path);
    if (!await file.exists()) return;

    await _clearVideo();
    if (!mounted || FrontendMediaGate.instance.blocked) return;
    final generation = _mediaGeneration;
    final controller = VideoPlayerController.file(file);
    _videoController = controller;

    try {
      await controller.initialize();
      if (!mounted || FrontendMediaGate.instance.blocked || generation != _mediaGeneration ||
          _videoController != controller ||
          widget.imagePath != path) {
        await controller.dispose();
        return;
      }
      await controller.setLooping(true);
      await controller.setVolume(0.0);
      if (FrontendMediaGate.instance.blocked || generation != _mediaGeneration) {
        await _clearVideo();
        return;
      }
      await controller.play();
      if (mounted && _videoController == controller) {
        setState(() => _videoReady = true);
      }
    } catch (e) {
      debugPrint('Error loading background video "$path": $e');
      if (_videoController == controller) {
        _videoController = null;
      }
      await controller.dispose();
      if (mounted) setState(() => _videoReady = false);
    }
  }

  Future<void> _clearVideo() async {
    final controller = _videoController;
    _videoController = null;
    _videoReady = false;
    if (controller != null) {
      try {
        await controller.setVolume(0.0);
        await controller.pause();
      } catch (_) {}
      try {
        await controller.dispose();
      } catch (_) {}
    }
  }

  Future<void> _clearGif() async {
    _ticker?.stop();
    _ticker?.dispose();
    _ticker = null;
    for (final frame in _frames) {
      frame.dispose();
    }
    _frames = [];
    _cumulativeFrameEndMicros = const [];
    _totalCycleMicros = 0;
    _frameIndexNotifier.value = 0;
  }

  Future<void> _loadGif() async {
    await _clearGif();

    final file = File(widget.imagePath);
    if (!await file.exists()) return;

    try {
      final bytes = await file.readAsBytes();

      // First pass: get the logical source size.
      final initialCodec = await ui.instantiateImageCodec(bytes);
      final firstFrame = await initialCodec.getNextFrame();
      final int logicalWidth = firstFrame.image.width;
      final int logicalHeight = firstFrame.image.height;
      firstFrame.image.dispose();
      initialCodec.dispose();

      if (logicalWidth == 0) return;

      // Decode composed frames at a modest width. Supplying both dimensions
      // avoids delta-frame offset artefacts while keeping card memory bounded.
      const double targetWidthBase = 250.0;
      final double scale = targetWidthBase / logicalWidth;
      final int cellWidth = targetWidthBase.toInt();
      final int cellHeight = (logicalHeight * scale).toInt();

      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: cellWidth,
        targetHeight: cellHeight,
      );

      final int frameCount = codec.frameCount;
      final List<ui.Image> decodedFrames = [];
      final List<Duration> durations = [];

      for (int i = 0; i < frameCount; i++) {
        final frameInfo = await codec.getNextFrame();
        decodedFrames.add(frameInfo.image);
        durations.add(frameInfo.duration);
      }
      codec.dispose();

      if (mounted && !FrontendMediaGate.instance.blocked && !ImageUtils.isVideo(widget.imagePath)) {
        const minFrameMicros = 33000;
        final ends = List<int>.filled(durations.length, 0);
        int acc = 0;
        for (int i = 0; i < durations.length; i++) {
          final dur = durations[i].inMicroseconds;
          acc += dur < minFrameMicros ? minFrameMicros : dur;
          ends[i] = acc;
        }
        setState(() {
          _frames = decodedFrames;
          _cumulativeFrameEndMicros = ends;
          _totalCycleMicros = acc;
          _frameIndexNotifier.value = 0;
        });
        _startAnimation();
      } else {
        for (final frame in decodedFrames) {
          frame.dispose();
        }
      }
    } catch (e) {
      debugPrint('Error loading GIF: $e');
    }
  }

  bool get _canRunGifTicker =>
      _frames.length > 1 &&
      _totalCycleMicros > 0 &&
      _foreground &&
      !FrontendMediaGate.instance.blocked &&
      !UserActivityMonitor.instance.idle &&
      GlassPerformanceGovernor.instance.decorativeMotion;

  void _syncGifTicker() {
    final ticker = _ticker;
    if (ticker == null) return;
    if (_canRunGifTicker) {
      if (!ticker.isActive) {
        _lastTick = null;
        ticker.start();
      }
    } else {
      ticker.stop();
    }
  }

  void _startAnimation() {
    _ticker?.dispose();
    _ticker = createTicker(_onTick);
    _elapsedSinceStart = Duration.zero;
    _lastTick = null;
    _syncGifTicker();
  }

  void _onTick(Duration elapsed) {
    if (_cumulativeFrameEndMicros.isEmpty ||
        _totalCycleMicros <= 0 ||
        FrontendMediaGate.instance.blocked) {
      return;
    }

    final last = _lastTick;
    _lastTick = elapsed;
    if (last == null) return;
    final delta = elapsed - last;
    _elapsedSinceStart += delta;

    final int cycleMicros =
        _elapsedSinceStart.inMicroseconds % _totalCycleMicros;

    int lo = 0;
    int hi = _cumulativeFrameEndMicros.length - 1;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (cycleMicros < _cumulativeFrameEndMicros[mid]) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    if (_frameIndexNotifier.value != lo) {
      _frameIndexNotifier.value = lo;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _syncGifTicker();

    final controller = _videoController;
    if (controller == null || !_videoReady) return;

    if (state == AppLifecycleState.resumed && !FrontendMediaGate.instance.blocked) {
      unawaited(controller.play());
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      unawaited(controller.pause());
    }
  }

  @override
  void dispose() {
    _mediaGeneration++;
    FrontendMediaGate.instance.unregister(this);
    FrontendMediaGate.instance.removeListener(_onMediaGateChanged);
    GlassPerformanceGovernor.instance.removeListener(_syncGifTicker);
    UserActivityMonitor.instance.removeListener(_syncGifTicker);
    WidgetsBinding.instance.removeObserver(this);
    final controller = _videoController;
    _videoController = null;
    if (controller != null) unawaited(controller.dispose());
    _ticker?.dispose();
    _frameIndexNotifier.dispose();
    _shader?.dispose();
    for (final frame in _frames) {
      frame.dispose();
    }
    super.dispose();
  }

  Widget _buildVideo() {
    final controller = _videoController;
    if (!_videoReady || controller == null || !controller.value.isInitialized) {
      return const SizedBox.shrink();
    }

    final size = controller.value.size;
    if (size.width <= 0 || size.height <= 0) {
      return const SizedBox.shrink();
    }

    return ClipRect(
      child: SizedBox.expand(
        child: FittedBox(
          fit: widget.fit,
          clipBehavior: Clip.hardEdge,
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: VideoPlayer(controller),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (ImageUtils.isVideo(widget.imagePath)) {
      return _buildVideo();
    }

    if (_program == null || _shader == null || _frames.isEmpty) {
      return const SizedBox.shrink();
    }

    return RepaintBoundary(
      child: CustomPaint(
        painter: _ShaderGifPainter(
          shader: _shader!,
          frames: _frames,
          frameIndexNotifier: _frameIndexNotifier,
          fit: widget.fit,
        ),
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _ShaderGifPainter extends CustomPainter {
  final ui.FragmentShader shader;
  final List<ui.Image> frames;
  final ValueNotifier<int> frameIndexNotifier;
  final BoxFit fit;

  _ShaderGifPainter({
    required this.shader,
    required this.frames,
    required this.frameIndexNotifier,
    required this.fit,
  }) : super(repaint: frameIndexNotifier);

  @override
  void paint(ui.Canvas canvas, ui.Size size) {
    if (frames.isEmpty) return;
    final int index = frameIndexNotifier.value.clamp(0, frames.length - 1);
    final ui.Image currentFrame = frames[index];
    shader.setFloat(0, size.width);
    shader.setFloat(1, size.height);
    shader.setFloat(2, currentFrame.width.toDouble());
    shader.setFloat(3, currentFrame.height.toDouble());

    double fitValue = 0.0; // fill
    if (fit == BoxFit.contain) {
      fitValue = 1.0;
    } else if (fit == BoxFit.cover) {
      fitValue = 2.0;
    }

    shader.setFloat(4, fitValue);
    shader.setImageSampler(0, currentFrame);

    final paint = Paint()..shader = shader;
    canvas.drawRect(ui.Offset.zero & size, paint);
  }

  @override
  bool shouldRepaint(covariant _ShaderGifPainter oldDelegate) {
    return oldDelegate.frames != frames ||
        oldDelegate.shader != shader ||
        oldDelegate.fit != fit ||
        oldDelegate.frameIndexNotifier != frameIndexNotifier;
  }
}
