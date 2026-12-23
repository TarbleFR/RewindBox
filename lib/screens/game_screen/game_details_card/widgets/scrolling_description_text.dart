import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../../widgets/ambient_motion.dart';

/// A performance-optimized auto-scrolling container for long text descriptions.
///
/// Uses a VSync-locked [Ticker] (smooth at 60 Hz and 120 Hz ProMotion) gated
/// by [AmbientMotion] so scrolling stops cleanly when the user is idle, in Low
/// Power Mode, under Reduce Motion, backgrounded, or while an emulator runs.
class ScrollingDescriptionText extends StatefulWidget {
  final String text;
  final TextStyle style;

  const ScrollingDescriptionText({
    super.key,
    required this.text,
    required this.style,
  });

  @override
  State<ScrollingDescriptionText> createState() {
    return _ScrollingDescriptionTextState();
  }
}

class _ScrollingDescriptionTextState extends State<ScrollingDescriptionText>
    with SingleTickerProviderStateMixin, AmbientMotion {
  final ScrollController _scrollController = ScrollController();
  Ticker? _ticker;
  Timer? _delayTimer;
  Duration? _lastElapsed;

  /// Configuration for readable scrolling speed (~20 logical pixels per second).
  static const double _pixelsPerSecond = 20.0;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    // Defer the start of scrolling until the layout is fully resolved.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ambientMotionAllowed) _scheduleStart(2000);
    });
  }

  @override
  void onAmbientMotionChanged(bool allowed) {
    if (allowed) {
      if (_delayTimer == null && !(_ticker?.isActive ?? false)) {
        _scheduleStart(2000);
      }
    } else {
      _stopAll();
    }
  }

  @override
  void didUpdateWidget(ScrollingDescriptionText oldWidget) {
    super.didUpdateWidget(oldWidget);
    // If the content changes, reset the scroll position and restart cleanly.
    if (oldWidget.text != widget.text) {
      _stopAll();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_scrollController.hasClients) {
          _scrollController.jumpTo(0);
        }
        if (ambientMotionAllowed) _scheduleStart(2000);
      });
    }
  }

  /// Schedules the start of the scrolling sequence after an optional initial delay.
  void _scheduleStart(int delayMs) {
    _stopAll();
    if (!ambientMotionAllowed) return;
    _delayTimer = Timer(Duration(milliseconds: delayMs), _startTicking);
  }

  /// Initiates VSync-locked smooth scrolling.
  void _startTicking() {
    _delayTimer?.cancel();
    _delayTimer = null;
    if (!mounted || !ambientMotionAllowed || !_scrollController.hasClients) {
      return;
    }
    if (_scrollController.position.maxScrollExtent <= 0) return;
    _lastElapsed = null;
    if (!(_ticker?.isActive ?? false)) {
      _ticker?.start();
    }
  }

  /// Execution logic for each VSync frame.
  void _onTick(Duration elapsed) {
    if (!mounted || !ambientMotionAllowed || !_scrollController.hasClients) {
      _ticker?.stop();
      return;
    }

    final maxScroll = _scrollController.position.maxScrollExtent;
    if (maxScroll <= 0) {
      // If the text fits the viewport, no scrolling is required.
      _ticker?.stop();
      return;
    }

    final last = _lastElapsed;
    _lastElapsed = elapsed;
    if (last == null) return;
    final dtSeconds = (elapsed - last).inMicroseconds / 1000000.0;
    if (dtSeconds <= 0) return;

    final current = _scrollController.offset;
    if (current >= maxScroll - 0.5) {
      // Boundary Condition: Reached the end.
      // Pause, reset to top, and schedule a restart.
      _ticker?.stop();
      _delayTimer?.cancel();
      _delayTimer = Timer(const Duration(milliseconds: 2500), () {
        if (!mounted) return;
        if (_scrollController.hasClients) _scrollController.jumpTo(0);
        if (ambientMotionAllowed) _scheduleStart(1000);
      });
    } else {
      // Incremental movement toward the boundary, clamped for huge frame gaps.
      final step = (_pixelsPerSecond * dtSeconds).clamp(0.0, 20.0);
      _scrollController.jumpTo((current + step).clamp(0.0, maxScroll));
    }
  }

  void _stopAll() {
    _delayTimer?.cancel();
    _delayTimer = null;
    _ticker?.stop();
    _lastElapsed = null;
  }

  @override
  void dispose() {
    _stopAll();
    _ticker?.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SingleChildScrollView(
        controller: _scrollController,
        physics: const BouncingScrollPhysics(),
        child: Text(widget.text, style: widget.style),
      ),
    );
  }
}
