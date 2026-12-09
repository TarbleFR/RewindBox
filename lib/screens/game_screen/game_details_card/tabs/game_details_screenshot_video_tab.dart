import 'dart:io';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';
import '../../../../providers/file_provider.dart';
import '../../../../providers/sqlite_config_provider.dart';
import '../../../../services/sfx_service.dart';
import '../../../../themes/corner_radii.dart';

class GameDetailsScreenshotVideoTab extends StatefulWidget {
  final String screenshotPath;
  final FileProvider? fileProvider;
  final bool isVisible;
  final bool isVideoDelayActive;
  final VideoPlayerController? videoController;
  final int imageVersion;
  final VoidCallback onToggleVideoMute;

  const GameDetailsScreenshotVideoTab({
    super.key,
    required this.screenshotPath,
    this.fileProvider,
    this.isVisible = true,
    required this.isVideoDelayActive,
    this.videoController,
    required this.imageVersion,
    required this.onToggleVideoMute,
  });

  @override
  State<GameDetailsScreenshotVideoTab> createState() =>
      _GameDetailsScreenshotVideoTabState();
}

class _GameDetailsScreenshotVideoTabState
    extends State<GameDetailsScreenshotVideoTab> {
  final Map<String, double> _imageAspectRatios = {};
  static const int _maxAspectRatioCacheEntries = 64;
  String? _checkedExistsKey;
  bool _checkedExists = false;
  String? _measuringKey;

  ImageStream? _currentImageStream;
  ImageStreamListener? _currentImageListener;

  bool _screenshotExists(String path) {
    if (path.isEmpty) return false;
    final fp = widget.fileProvider;
    if (fp != null) return fp.cachedFileExists(path);
    final key = '$path|${widget.imageVersion}';
    if (_checkedExistsKey == key) return _checkedExists;
    _checkedExistsKey = key;
    return _checkedExists = File(path).existsSync();
  }

  void _loadImageAspectRatio(String path) {
    final key = '$path|${widget.imageVersion}';
    if (path.isEmpty ||
        _imageAspectRatios.containsKey(key) ||
        _measuringKey == key) {
      return;
    }

    if (!_screenshotExists(path)) return;
    _measuringKey = key;

    _removeImageListener();

    // Share the exact ResizeImage(height: 640) cache key with Image.file below
    // so the screenshot is never decoded twice (full-res + resized).
    final provider = ResizeImage(FileImage(File(path)), height: 640);
    final ImageStream stream = provider.resolve(const ImageConfiguration());

    final listener = ImageStreamListener((
      ImageInfo info,
      bool synchronousCall,
    ) {
      if (!mounted) return;
      final double aspectRatio = info.image.width / info.image.height;
      if (aspectRatio <= 0 || (_imageAspectRatios[key] == aspectRatio)) {
        return;
      }

      void update() {
        setState(() {
          if (_imageAspectRatios.length >= _maxAspectRatioCacheEntries) {
            _imageAspectRatios.clear();
          }
          _imageAspectRatios[key] = aspectRatio;
        });
      }

      if (synchronousCall) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) update();
        });
      } else {
        update();
      }
    });

    stream.addListener(listener);
    _currentImageStream = stream;
    _currentImageListener = listener;
  }

  void _removeImageListener() {
    if (_currentImageStream != null && _currentImageListener != null) {
      _currentImageStream!.removeListener(_currentImageListener!);
      _currentImageStream = null;
      _currentImageListener = null;
    }
  }

  @override
  void dispose() {
    _removeImageListener();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // When another details tab is active (Wheel, Box, Info, Achievements), skip
    // disk existence checks and screenshot decoding for every browsed game.
    if (!widget.isVisible) {
      _removeImageListener();
      _measuringKey = null;
      return const SizedBox.shrink();
    }

    final screenshotPath = widget.screenshotPath;

    final bool hasVideo =
        widget.videoController != null &&
        widget.videoController!.value.isInitialized;

    if (screenshotPath.isNotEmpty) {
      _loadImageAspectRatio(screenshotPath);
    }

    double mediaAspectRatio = 16 / 9;

    final aspectKey = '$screenshotPath|${widget.imageVersion}';
    if (!widget.isVideoDelayActive && hasVideo) {
      mediaAspectRatio = widget.videoController!.value.aspectRatio;
    } else if (_imageAspectRatios.containsKey(aspectKey)) {
      mediaAspectRatio = _imageAspectRatios[aspectKey]!;
    }

    if (mediaAspectRatio <= 0 ||
        mediaAspectRatio.isNaN ||
        mediaAspectRatio.isInfinite) {
      mediaAspectRatio = 16 / 9;
    }

    final radii = Theme.of(context).extension<CornerRadii>() ?? CornerRadii.m();

    // Reserve the real top and bottom chrome before fitting media. The header
    // is 46.r and the footer is 61.r, so tall 4:3/vertical previews can never
    // touch the tabs while wide Switch previews still get a little more room.
    return LayoutBuilder(
      builder: (context, constraints) {
        final horizontalClearance = 8.r;
        final headerClearance = 58.r;
        final footerClearance = 72.r;

        final availableWidth =
            constraints.maxWidth - (horizontalClearance * 2);
        final availableHeight =
            constraints.maxHeight - headerClearance - footerClearance;

        if (availableWidth <= 0 || availableHeight <= 0) {
          return const SizedBox.shrink();
        }

        final maxMediaWidth = availableWidth < 230.r
            ? availableWidth
            : 230.r;
        final maxMediaHeight = availableHeight < 175.r
            ? availableHeight
            : 175.r;

        return Padding(
          padding: EdgeInsets.fromLTRB(
            horizontalClearance,
            headerClearance,
            horizontalClearance,
            footerClearance,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: maxMediaWidth,
                maxHeight: maxMediaHeight,
              ),
              child: AspectRatio(
                aspectRatio: mediaAspectRatio,
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: radii.radiusInternal,
                    boxShadow: [
                      BoxShadow(
                        color: Theme.of(
                          context,
                        ).colorScheme.shadow.withValues(alpha: 0.3),
                        blurRadius: 3.r,
                        offset: Offset(3.0.r, 3.0.r),
                      ),
                    ],
                    color: Colors.black,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (!widget.isVideoDelayActive &&
                          hasVideo &&
                          widget.videoController!.value.isInitialized &&
                          widget.videoController!.value.size.width > 0 &&
                          widget.videoController!.value.size.height > 0) ...[
                        VideoPlayer(widget.videoController!),
                      ] else if (_screenshotExists(screenshotPath)) ...[
                        Image.file(
                          File(screenshotPath),
                          height: double.infinity,
                          cacheHeight: 640,
                          key: ValueKey(
                            '${screenshotPath}_fg_${widget.imageVersion}',
                          ),
                          fit: BoxFit.contain,
                          errorBuilder: (_, _, _) => const SizedBox.shrink(),
                        ),
                      ] else
                        Center(
                          child: Icon(
                            Symbols.videogame_asset_rounded,
                            size: 48.r,
                            color: Colors.white24,
                          ),
                        ),

                      if (!widget.isVideoDelayActive && hasVideo)
                        Positioned(
                          bottom: 8.r,
                          right: 8.r,
                          child: ExcludeFocus(
                            child: Material(
                              color: Colors.black54,
                              borderRadius: radii.radiusExternal,
                              child: InkWell(
                                onTap: () {
                                  SfxService().playNavSound();
                                  widget.onToggleVideoMute();
                                },
                                canRequestFocus: false,
                                focusColor: Colors.transparent,
                                hoverColor: Colors.transparent,
                                highlightColor: Colors.transparent,
                                splashColor: Colors.transparent,
                                borderRadius: radii.radiusInternal,
                                child: Padding(
                                  padding: EdgeInsets.symmetric(
                                    horizontal: 8.r,
                                    vertical: 4.r,
                                  ),
                                  child: Selector<SqliteConfigProvider, bool>(
                                    selector: (_, provider) =>
                                        !provider.config.videoSound,
                                    builder: (context, isMuted, child) {
                                      return Icon(
                                        isMuted
                                            ? Symbols.volume_off_rounded
                                            : Symbols.volume_up_rounded,
                                        size: 16.r,
                                        color: Colors.white,
                                      );
                                    },
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
