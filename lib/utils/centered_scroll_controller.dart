import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';
import 'package:neostation/main.dart' show FullscreenNotifier;
import 'package:neostation/services/logger_service.dart';

/// A custom controller designed to handle scrollable lists where a specific item
/// is always centered smoothly within the viewport.
///
/// Cross-platform behavior:
/// - Desktop: Utilizes [WindowListener] to handle maximization, restoration, and resizing.
/// - Mobile: Uses [WidgetsBindingObserver] to monitor orientation and screen metric changes.
/// - Synchronization: Forces UI rebuilds when the viewport changes and re-centers the active item.
class CenteredScrollController with WindowListener, WidgetsBindingObserver {
  /// The underlying [ScrollController] used by the ListView.
  final ScrollController scrollController;

  /// The relative position within the viewport (0.0 to 1.0) where items should center.
  /// Default is 0.5 (middle of the screen).
  final double centerPosition;

  /// Duration for centering animations.
  final Duration animationDuration;

  /// Animation curve used for centering transitions.
  final Curve animationCurve;

  static final _log = LoggerService.instance;

  Timer? _debounceTimer;
  Timer? _initDelayTimer;
  Timer? _recenterDelayTimer;
  bool _disposed = false;
  int? _currentSelectedIndex;
  int _totalItems = 0;
  Size? _lastSize;
  double? _itemExtent;
  double _paddingTop = 0;

  /// Notifier to trigger manual rebuilds of the list when layout changes occur.
  final ValueNotifier<int> rebuildNotifier = ValueNotifier<int>(0);

  VoidCallback? _fullscreenListener;

  CenteredScrollController({
    ScrollController? scrollController,
    this.centerPosition = 0.5,
    this.animationDuration = const Duration(milliseconds: 360),
    this.animationCurve = Curves.easeInOut,
  }) : scrollController = scrollController ?? ScrollController();

  /// Sets the fixed height of each list item and the top padding of the list.
  ///
  /// When provided, scroll calculations use this exact extent instead of
  /// deriving it from [maxScrollExtent], which avoids drift after list
  /// mutations such as deletions.
  void setItemExtent(double? itemExtent, {double paddingTop = 0}) {
    _itemExtent = itemExtent;
    _paddingTop = paddingTop;
  }

  /// Initializes the controller and registers platform-specific listeners.
  void initialize({
    required BuildContext context,
    required int initialIndex,
    int? totalItems,
  }) {
    _currentSelectedIndex = initialIndex;
    _totalItems = totalItems ?? 0;

    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      if (!Platform.isLinux) {
        windowManager.addListener(this);
      }

      _fullscreenListener = () {
        _handleWindowStateChange();
      };
      FullscreenNotifier().addListener(_fullscreenListener!);
    }

    if (Platform.isAndroid || Platform.isIOS) {
      WidgetsBinding.instance.addObserver(this);
      _lastSize = MediaQuery.sizeOf(context);
    }

    // Perform an initial centering immediately after the first frame is laid out.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      if (scrollController.hasClients) {
        _jumpToIndex(initialIndex);
      } else {
        _initDelayTimer?.cancel();
        _initDelayTimer = Timer(const Duration(milliseconds: 100), () {
          _initDelayTimer = null;
          if (!_disposed && scrollController.hasClients) {
            scrollToIndex(initialIndex, immediate: true);
          }
        });
      }
    });
  }

  @override
  void onWindowMaximize() {
    _handleWindowStateChange();
  }

  @override
  void onWindowUnmaximize() {
    _handleWindowStateChange();
  }

  @override
  void onWindowResized() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(milliseconds: 300), () {
      _handleWindowStateChange();
    });
  }

  @override
  void onWindowEnterFullScreen() {
    _handleWindowStateChange();
  }

  @override
  void onWindowLeaveFullScreen() {
    _handleWindowStateChange();
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();

    if (Platform.isAndroid || Platform.isIOS) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_disposed || !scrollController.hasClients) return;

        final notificationCtx =
            scrollController.position.context.notificationContext;
        if (notificationCtx == null || !notificationCtx.mounted) return;
        final currentSize = MediaQuery.sizeOf(notificationCtx);

        if (_lastSize != null) {
          final widthChanged =
              (currentSize.width - _lastSize!.width).abs() > 10;
          final heightChanged =
              (currentSize.height - _lastSize!.height).abs() > 10;

          if (widthChanged || heightChanged) {
            _lastSize = currentSize;
            _handleWindowStateChange();
          }
        } else {
          _lastSize = currentSize;
        }
      });
    }
  }

  /// Triggers a re-centering logic when the window state or screen metrics change.
  void _handleWindowStateChange() {
    if (_currentSelectedIndex == null) {
      return;
    }

    rebuildNotifier.value++;

    // Sequential post-frame callbacks to ensure the layout has fully settled before re-centering.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_disposed) return;
        _recenterDelayTimer?.cancel();
        _recenterDelayTimer = Timer(const Duration(milliseconds: 120), () {
          _recenterDelayTimer = null;
          if (!_disposed &&
              scrollController.hasClients &&
              _currentSelectedIndex != null) {
            _performRecenter(_currentSelectedIndex!);
          }
        });
      });
    });
  }

  /// Resolves the exact item height.
  ///
  /// Prefers a user-supplied fixed [itemExtent]. Falls back to deriving it from
  /// the scrollable geometry, which can be inaccurate right after the list
  /// mutates (e.g. a game is deleted).
  double? _resolveItemHeight(double viewportHeight, double scrollableHeight) {
    if (_itemExtent != null) {
      return _itemExtent;
    }
    if (_totalItems == 0) {
      return null;
    }
    final contentHeight = scrollableHeight + viewportHeight;
    return contentHeight / _totalItems;
  }

  /// Computes the scroll offset that places the item at [index] at the configured
  /// [centerPosition], or `null` when centering is not possible.
  double? _calculateTargetOffset(int index) {
    if (!scrollController.hasClients || _totalItems == 0) {
      return null;
    }

    try {
      final viewportHeight = scrollController.position.viewportDimension;
      final scrollableHeight = scrollController.position.maxScrollExtent;

      if (_totalItems <= 1 || scrollableHeight == 0) {
        return null;
      }

      final itemHeight = _resolveItemHeight(viewportHeight, scrollableHeight);
      if (itemHeight == null) {
        return null;
      }

      final itemCenterPosition =
          _paddingTop + (index * itemHeight) + (itemHeight / 2);
      final targetOffset =
          itemCenterPosition - (viewportHeight * centerPosition);

      return targetOffset
          .clamp(0.0, scrollController.position.maxScrollExtent)
          .toDouble();
    } catch (e) {
      _log.e('CenteredScrollController: Error calculating target offset: $e');
      return null;
    }
  }

  /// Internal logic to calculate and execute the re-centering jump.
  void _performRecenter(int index) {
    _jumpToIndex(index);
  }

  /// Immediately jumps to center on the item at [index] without animation.
  void jumpToIndex(int index) {
    _currentSelectedIndex = index;
    _jumpToIndex(index);
  }

  void _jumpToIndex(int index) {
    final targetOffset = _calculateTargetOffset(index);
    if (targetOffset == null) return;

    try {
      scrollController.jumpTo(targetOffset);
    } catch (e) {
      _log.e('CenteredScrollController: Error during re-centering: $e');
    }
  }

  /// Scrolls the list to a specific index, ensuring it sits at the [centerPosition].
  void scrollToIndex(
    int index, {
    bool immediate = false,
    Duration? duration,
    Curve? curve,
  }) {
    if (!scrollController.hasClients || _totalItems == 0) {
      return;
    }

    _currentSelectedIndex = index;

    void apply() {
      if (_disposed || !scrollController.hasClients) return;
      final targetOffset = _calculateTargetOffset(index);
      if (targetOffset == null) return;

      try {
        if (immediate) {
          scrollController.jumpTo(targetOffset);
        } else {
          scrollController.animateTo(
            targetOffset,
            duration: duration ?? animationDuration,
            curve: curve ?? animationCurve,
          );
        }
      } catch (e) {
        _log.e('CenteredScrollController: Error scrolling to index: $e');
      }
    }

    if (scrollController.position.hasViewportDimension) {
      apply();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => apply());
    }
  }

  /// Manually updates the tracked selected index without triggering a scroll.
  void updateSelectedIndex(int index) {
    _currentSelectedIndex = index;
  }

  /// Updates the total item count used for scroll calculations.
  void updateTotalItems(int totalItems) {
    _totalItems = totalItems;
  }

  /// Unregisters listeners and disposes of the underlying controller.
  void dispose() {
    _disposed = true;
    _debounceTimer?.cancel();
    _initDelayTimer?.cancel();
    _recenterDelayTimer?.cancel();
    rebuildNotifier.dispose();

    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      if (!Platform.isLinux) {
        windowManager.removeListener(this);
      }

      if (_fullscreenListener != null) {
        FullscreenNotifier().removeListener(_fullscreenListener!);
        _fullscreenListener = null;
      }
    }

    if (Platform.isAndroid || Platform.isIOS) {
      WidgetsBinding.instance.removeObserver(this);
    }

    scrollController.dispose();
  }
}
