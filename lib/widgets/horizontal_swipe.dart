import 'package:flutter/material.dart';

/// Detects a deliberate horizontal swipe on [child] and fires [onSwipeLeft] /
/// [onSwipeRight].
///
/// This widget deliberately uses Flutter's horizontal-drag gesture arena
/// instead of raw pointer events. A nested horizontal control (carousel,
/// PageView, slider, etc.) therefore keeps its own gesture when it wins the
/// arena; the ancestor swipe only handles drags that are otherwise free.
///
/// [dragFeedback] can be enabled for full-screen surfaces so the current page
/// follows the finger with a small amount of resistance. Cancelling a swipe
/// eases the page back into place, while a committed swipe lets the parent swap
/// the page immediately.
class HorizontalSwipe extends StatefulWidget {
  final Widget child;
  final VoidCallback? onSwipeLeft;
  final VoidCallback? onSwipeRight;
  final HitTestBehavior behavior;

  /// Travel past this many logical px (in one direction) fires regardless of
  /// speed.
  final double distanceThreshold;

  /// Fling faster than this (logical px/s) fires even on a short travel.
  final double velocityThreshold;

  /// Optional direction guards. A blocked swipe settles back without firing.
  final bool Function()? canSwipeLeft;
  final bool Function()? canSwipeRight;

  /// Whether [child] should visibly follow the drag.
  final bool dragFeedback;

  /// Maximum fraction of the available width used for drag feedback.
  final double maxFeedbackFraction;

  /// Snap-back duration when the gesture does not commit.
  final Duration settleDuration;

  const HorizontalSwipe({
    super.key,
    required this.child,
    this.onSwipeLeft,
    this.onSwipeRight,
    this.behavior = HitTestBehavior.opaque,
    this.distanceThreshold = 36.0,
    this.velocityThreshold = 120.0,
    this.canSwipeLeft,
    this.canSwipeRight,
    this.dragFeedback = false,
    this.maxFeedbackFraction = 0.18,
    this.settleDuration = const Duration(milliseconds: 140),
  }) : assert(maxFeedbackFraction >= 0 && maxFeedbackFraction <= 1);

  @override
  State<HorizontalSwipe> createState() => _HorizontalSwipeState();
}

class _HorizontalSwipeState extends State<HorizontalSwipe>
    with SingleTickerProviderStateMixin {
  double _dx = 0;
  double _feedbackLimit = 0;
  late final ValueNotifier<double> _offset = ValueNotifier<double>(0);
  AnimationController? _settleController;
  double _settleStart = 0;

  void _cancelSettle() {
    _settleController?.stop();
  }

  void _updateOffset(double rawDx) {
    final limit = _feedbackLimit;
    final clamped = limit > 0 ? rawDx.clamp(-limit, limit).toDouble() : rawDx;
    if (_offset.value != clamped) {
      _offset.value = clamped;
    }
  }

  void _startDrag(DragStartDetails _) {
    _dx = 0;
    if (!widget.dragFeedback) return;
    _cancelSettle();
    if (_offset.value != 0) _offset.value = 0;
  }

  void _updateDrag(DragUpdateDetails details) {
    _dx += details.delta.dx;
    if (!widget.dragFeedback) return;
    _updateOffset(_dx);
  }

  void _settleBack() {
    _dx = 0;
    if (!widget.dragFeedback) return;
    final from = _offset.value;
    if (from == 0) return;
    if (widget.settleDuration == Duration.zero) {
      _offset.value = 0;
      return;
    }
    _settleStart = from;
    final controller = _settleController ??=
        AnimationController(vsync: this, duration: widget.settleDuration)
          ..addListener(() {
            final t = Curves.easeOutCubic.transform(_settleController!.value);
            _offset.value = _settleStart * (1.0 - t);
          });
    controller.duration = widget.settleDuration;
    controller.forward(from: 0);
  }

  void _endDrag(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    final left =
        _dx <= -widget.distanceThreshold ||
        velocity <= -widget.velocityThreshold;
    final right =
        _dx >= widget.distanceThreshold ||
        velocity >= widget.velocityThreshold;

    final leftAllowed = left && (widget.canSwipeLeft?.call() ?? true);
    final rightAllowed = right && (widget.canSwipeRight?.call() ?? true);

    if (!leftAllowed && !rightAllowed) {
      _settleBack();
      return;
    }

    _dx = 0;
    if (widget.dragFeedback) {
      _cancelSettle();
      if (_offset.value != 0) _offset.value = 0;
    }

    if (leftAllowed) {
      widget.onSwipeLeft?.call();
    } else {
      widget.onSwipeRight?.call();
    }
  }

  @override
  void dispose() {
    _settleController?.dispose();
    _offset.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.dragFeedback) {
      return GestureDetector(
        behavior: widget.behavior,
        onHorizontalDragStart: _startDrag,
        onHorizontalDragUpdate: _updateDrag,
        onHorizontalDragEnd: _endDrag,
        onHorizontalDragCancel: _settleBack,
        child: widget.child,
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        _feedbackLimit = width * widget.maxFeedbackFraction;

        return GestureDetector(
          behavior: widget.behavior,
          onHorizontalDragStart: _startDrag,
          onHorizontalDragUpdate: _updateDrag,
          onHorizontalDragEnd: _endDrag,
          onHorizontalDragCancel: _settleBack,
          child: ClipRect(
            child: ValueListenableBuilder<double>(
              valueListenable: _offset,
              builder: (context, offset, child) => Transform.translate(
                offset: Offset(offset, 0),
                child: child,
              ),
              child: RepaintBoundary(child: widget.child),
            ),
          ),
        );
      },
    );
  }
}
