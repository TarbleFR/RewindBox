import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

/// The selected game's gameplay video behind a playlist's carousel
/// ([CarouselVideoBackground]).
///
/// The playlist publishes the preview it plays in [video]: a controller that
/// is initialized and playing, or null. The video then fades in, covering the
/// whole screen under a dark veil so the boxes, the letters and the footer
/// stay readable. When the selection moves the playlist publishes null and
/// keeps the controller (paused, silent) a moment longer than [fadeOut]: the
/// last picture fades out instead of cutting to black.
///
/// Only this layer listens to [video]: the carousel above it is never rebuilt
/// by the video starting or stopping.
class CarouselVideoBackdrop extends StatefulWidget {
  const CarouselVideoBackdrop({super.key, required this.video});

  final ValueListenable<VideoPlayerController?> video;

  static const Duration fadeIn = Duration(milliseconds: 450);
  static const Duration fadeOut = Duration(milliseconds: 180);

  /// How long the playlist keeps a controller that was shown here before it
  /// disposes it (longer than [fadeOut]).
  static const Duration linger = Duration(milliseconds: 260);

  @override
  State<CarouselVideoBackdrop> createState() => _CarouselVideoBackdropState();
}

class _CarouselVideoBackdropState extends State<CarouselVideoBackdrop> {
  VideoPlayerController? _shown;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    widget.video.addListener(_onVideo);
    _onVideo();
  }

  @override
  void didUpdateWidget(CarouselVideoBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.video != widget.video) {
      oldWidget.video.removeListener(_onVideo);
      widget.video.addListener(_onVideo);
      _onVideo();
    }
  }

  @override
  void dispose() {
    widget.video.removeListener(_onVideo);
    super.dispose();
  }

  void _onVideo() {
    final next = widget.video.value;
    if (next != null) {
      if (identical(next, _shown) && _visible) return;
      setState(() {
        _shown = next;
        _visible = true;
      });
    } else if (_visible) {
      // The last picture stays during the fade, then goes.
      setState(() => _visible = false);
    }
  }

  void _onFadeEnd() {
    if (!_visible && _shown != null && mounted) {
      setState(() => _shown = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _shown;
    if (controller == null) return const SizedBox.shrink();
    final size = controller.value.size;
    final width = size.width > 0 ? size.width : 16.0;
    final height = size.height > 0 ? size.height : 9.0;
    return IgnorePointer(
      child: ExcludeSemantics(
        child: AnimatedOpacity(
          opacity: _visible ? 1 : 0,
          duration: _visible
              ? CarouselVideoBackdrop.fadeIn
              : CarouselVideoBackdrop.fadeOut,
          curve: _visible ? Curves.easeOut : Curves.easeIn,
          onEnd: _onFadeEnd,
          child: RepaintBoundary(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRect(
                  child: FittedBox(
                    fit: BoxFit.cover,
                    child: SizedBox(
                      width: width,
                      height: height,
                      child: VideoPlayer(controller),
                    ),
                  ),
                ),
                // A veil over the whole video, darker at the bottom where the
                // letters and the footer sit.
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Color(0x8C000000),
                        Color(0x73000000),
                        Color(0xB3000000),
                      ],
                      stops: [0.0, 0.5, 1.0],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
