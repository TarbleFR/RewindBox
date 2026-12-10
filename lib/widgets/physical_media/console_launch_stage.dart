import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:neostation/l10n/physical_media_locale.dart';
import 'package:neostation/services/physical_media/physical_media_catalog.dart';
import 'package:neostation/services/physical_media/physical_media_resolver.dart';
import 'package:neostation/widgets/library_reduce_motion.dart';
import 'package:neostation/widgets/physical_media/physical_media_widget.dart';

/// Interpolated mechanical state of a [ConsoleLaunchProfile] at normalized
/// progress `t` in `[0.0, 1.0]`.
@immutable
class ConsoleLaunchFrameState {
  const ConsoleLaunchFrameState({
    required this.stepName,
    required this.partStates,
    required this.mediumVisible,
    required this.mediumInsertion,
    required this.mediumOffset,
    required this.mediumSpinTurns,
    required this.powerLedIntensity,
  });

  final String stepName;
  final Map<String, double> partStates;
  final bool mediumVisible;
  final double mediumInsertion;
  final Offset mediumOffset;
  final double mediumSpinTurns;
  final double powerLedIntensity;

  double part(String id) => partStates[id] ?? 0.0;

  /// Evaluates a sequence of [LaunchAnimationStep] at elapsed [elapsedMs].
  static ConsoleLaunchFrameState evaluate(
    List<LaunchAnimationStep> steps,
    double elapsedMs,
  ) {
    if (steps.isEmpty) {
      return const ConsoleLaunchFrameState(
        stepName: 'idle',
        partStates: <String, double>{},
        mediumVisible: true,
        mediumInsertion: 1.0,
        mediumOffset: Offset.zero,
        mediumSpinTurns: 0.0,
        powerLedIntensity: 1.0,
      );
    }

    var prevParts = <String, double>{};
    var prevInsertion = 0.0;
    var prevOffset = steps.first.mediumOffset;
    var prevSpin = 0.0;
    var prevLed = 0.0;

    var cursor = 0.0;
    for (final step in steps) {
      final stepEnd = cursor + step.totalMs;
      if (elapsedMs <= stepEnd || identical(step, steps.last)) {
        final localMs = (elapsedMs - cursor).clamp(0.0, step.totalMs.toDouble());
        final rawT = step.durationMs <= 0
            ? 1.0
            : (localMs / step.durationMs).clamp(0.0, 1.0);
        final curvedT = _applyCurve(step.curve, rawT);

        final keys = <String>{...prevParts.keys, ...step.partStates.keys};
        final parts = <String, double>{};
        for (final key in keys) {
          final a = prevParts[key] ?? 0.0;
          final b = step.partStates[key] ?? a;
          parts[key] = a + (b - a) * curvedT;
        }
        return ConsoleLaunchFrameState(
          stepName: step.name,
          partStates: parts,
          mediumVisible: step.mediumVisible,
          mediumInsertion:
              prevInsertion + (step.mediumInsertion - prevInsertion) * curvedT,
          mediumOffset:
              Offset.lerp(prevOffset, step.mediumOffset, curvedT) ?? Offset.zero,
          mediumSpinTurns:
              prevSpin + (step.mediumSpinTurns - prevSpin) * curvedT,
          powerLedIntensity: prevLed + (step.powerLedIntensity - prevLed) * curvedT,
        );
      }
      prevParts = Map<String, double>.from(prevParts)..addAll(step.partStates);
      prevInsertion = step.mediumInsertion;
      prevOffset = step.mediumOffset;
      prevSpin = step.mediumSpinTurns;
      prevLed = step.powerLedIntensity;
      cursor = stepEnd;
    }

    final last = steps.last;
    return ConsoleLaunchFrameState(
      stepName: last.name,
      partStates: last.partStates,
      mediumVisible: last.mediumVisible,
      mediumInsertion: last.mediumInsertion,
      mediumOffset: last.mediumOffset,
      mediumSpinTurns: last.mediumSpinTurns,
      powerLedIntensity: last.powerLedIntensity,
    );
  }

  static double _applyCurve(LaunchStepCurve curve, double t) => switch (curve) {
        LaunchStepCurve.linear => t,
        LaunchStepCurve.easeIn => Curves.easeInCubic.transform(t),
        LaunchStepCurve.easeOut => Curves.easeOutCubic.transform(t),
        LaunchStepCurve.easeInOut => Curves.easeInOutCubic.transform(t),
        LaunchStepCurve.snapOut => Curves.easeOutBack.transform(t).clamp(0.0, 1.06),
      };
}

/// Console-specific animated launch stage inspired by Cartouche's
/// `adding-a-console.md` and `adding-a-launch-animation.md`, adapted to
/// RewindBox's Flutter/iOS architecture.
///
/// Runs simultaneously while the native engine initializes (no artificial delay
/// once rendering is ready), respects Reduce Motion with a short calm
/// transition, supports a dedicated digital-only transition, and renders an
/// explicit failure view with "Back to library" when launch fails.
class ConsoleLaunchStage extends StatefulWidget {
  const ConsoleLaunchStage({
    super.key,
    required this.identity,
    required this.gameTitle,
    required this.statusText,
    this.errorMessage,
    this.errorDetails,
    this.onBackToLibrary,
    this.forceReducedMotion,
  });

  final PhysicalMediaIdentity identity;
  final String gameTitle;
  final String statusText;
  final String? errorMessage;
  final String? errorDetails;
  final VoidCallback? onBackToLibrary;

  /// Optional test hook overriding system Reduce Motion detection.
  final bool? forceReducedMotion;

  @override
  State<ConsoleLaunchStage> createState() => _ConsoleLaunchStageState();
}

class _ConsoleLaunchStageState extends State<ConsoleLaunchStage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late List<LaunchAnimationStep> _steps;
  late int _totalMs;
  bool _reducedMotion = false;
  bool _initialized = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = widget.forceReducedMotion ?? libraryReduceMotion(context);
    if (!_initialized || reduced != _reducedMotion) {
      _initialized = true;
      _reducedMotion = reduced;
      _configureSequence();
    }
  }

  @override
  void didUpdateWidget(ConsoleLaunchStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final reduced = widget.forceReducedMotion ?? libraryReduceMotion(context);
    if (oldWidget.identity.consoleProfile.id !=
            widget.identity.consoleProfile.id ||
        oldWidget.identity.isDigitalOnly != widget.identity.isDigitalOnly ||
        reduced != _reducedMotion) {
      _reducedMotion = reduced;
      _configureSequence();
    }
    if (widget.errorMessage != null && _controller.isAnimating) {
      _controller.stop();
    }
  }

  void _configureSequence() {
    final profile = widget.identity.consoleProfile;
    _steps = profile.stepsFor(
      reducedMotion: _reducedMotion,
      isDigitalOnly: widget.identity.isDigitalOnly,
    );
    _totalMs = math.max(
      180,
      profile.totalDurationMs(
        reducedMotion: _reducedMotion,
        isDigitalOnly: widget.identity.isDigitalOnly,
      ),
    );
    _controller.duration = Duration(milliseconds: _totalMs);
    if (widget.errorMessage == null) {
      _controller.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final profile = widget.identity.consoleProfile;
    final hasError = widget.errorMessage != null &&
        widget.errorMessage!.trim().isNotEmpty;

    return Container(
      key: ValueKey(
        'console_launch_stage_${profile.id}_${widget.identity.isDigitalOnly ? 'digital' : profile.loadMechanism.name}',
      ),
      constraints: const BoxConstraints(maxWidth: 420),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
      decoration: BoxDecoration(
        color: theme.scaffoldBackgroundColor.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: (hasError ? Colors.redAccent : profile.consoleAccentColor)
              .withValues(alpha: 0.45),
          width: 1.4,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.45),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Console & medium edition pill
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: hasError
                      ? Colors.redAccent
                      : profile.consoleAccentColor,
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  '${widget.identity.consoleDisplayName} · ${widget.identity.editionLabel}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.78),
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.3,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          // Console hardware + medium insertion viewport
          SizedBox(
            height: 172,
            width: 300,
            child: AnimatedBuilder(
              animation: _controller,
              builder: (context, _) {
                final elapsed = _controller.value * _totalMs;
                final frame = ConsoleLaunchFrameState.evaluate(_steps, elapsed);
                return _ConsoleMechanismViewport(
                  identity: widget.identity,
                  gameTitle: widget.gameTitle,
                  frame: frame,
                  reducedMotion: _reducedMotion,
                  hasError: hasError,
                );
              },
            ),
          ),
          const SizedBox(height: 12),
          // Game title
          Text(
            widget.gameTitle,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w700,
              color: theme.colorScheme.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          if (!hasError)
            AnimatedBuilder(
              animation: _controller,
              builder: (context, _) {
                final frame = ConsoleLaunchFrameState.evaluate(
                  _steps,
                  _controller.value * _totalMs,
                );
                final phaseHint = _phaseCaption(context, frame);
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.statusText.isNotEmpty
                          ? widget.statusText
                          : phaseHint,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: profile.consoleAccentColor,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      phaseHint,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color:
                            theme.colorScheme.onSurface.withValues(alpha: 0.62),
                      ),
                    ),
                  ],
                );
              },
            )
          else ...[
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(top: 4),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.red.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: Colors.redAccent.withValues(alpha: 0.55),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    PhysicalMediaLocale.text(
                      context,
                      PhysicalMediaLocale.launchFailedTitle,
                    ),
                    style: const TextStyle(
                      color: Colors.redAccent,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    widget.errorMessage!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: theme.colorScheme.onSurface,
                      fontSize: 13,
                    ),
                  ),
                  if (widget.errorDetails != null &&
                      widget.errorDetails!.trim().isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      widget.errorDetails!,
                      textAlign: TextAlign.center,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color:
                            theme.colorScheme.onSurface.withValues(alpha: 0.68),
                        fontSize: 11,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (widget.onBackToLibrary != null) ...[
              const SizedBox(height: 12),
              FilledButton.icon(
                key: const ValueKey('console_launch_back_to_library'),
                onPressed: widget.onBackToLibrary,
                icon: const Icon(Icons.arrow_back_rounded, size: 18),
                label: Text(
                  PhysicalMediaLocale.text(
                    context,
                    PhysicalMediaLocale.backToLibrary,
                  ),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  String _phaseCaption(BuildContext context, ConsoleLaunchFrameState frame) {
    if (_reducedMotion) {
      return PhysicalMediaLocale.format(
        context,
        PhysicalMediaLocale.launchReducedMotion,
        {'console': widget.identity.consoleDisplayName},
      );
    }
    if (widget.identity.isDigitalOnly ||
        widget.identity.mediumKind == PhysicalMediumKind.digital) {
      return PhysicalMediaLocale.text(
        context,
        PhysicalMediaLocale.launchDigital,
      );
    }
    if (frame.powerLedIntensity >= 0.85) {
      return PhysicalMediaLocale.format(
        context,
        PhysicalMediaLocale.launchPoweringOn,
        {'console': widget.identity.consoleDisplayName},
      );
    }
    if (frame.mediumInsertion >= 0.9) {
      return PhysicalMediaLocale.format(
        context,
        PhysicalMediaLocale.launchClosing,
        {'console': widget.identity.consoleDisplayName},
      );
    }
    return PhysicalMediaLocale.format(
      context,
      PhysicalMediaLocale.launchInserting,
      {'medium': widget.identity.editionLabel},
    );
  }
}

class _ConsoleMechanismViewport extends StatelessWidget {
  const _ConsoleMechanismViewport({
    required this.identity,
    required this.gameTitle,
    required this.frame,
    required this.reducedMotion,
    required this.hasError,
  });

  final PhysicalMediaIdentity identity;
  final String gameTitle;
  final ConsoleLaunchFrameState frame;
  final bool reducedMotion;
  final bool hasError;

  @override
  Widget build(BuildContext context) {
    final profile = identity.consoleProfile;
    final mechanism = identity.isDigitalOnly
        ? ConsoleLoadMechanism.digitalActivation
        : profile.loadMechanism;

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        final isOptical = identity.mediumKind.isOpticalOrUmd;
        final mediumBaseH = isOptical ? h * 0.44 : h * 0.46;
        final mediumAspect = identity.mediumShape.aspectRatio.clamp(0.6, 1.8);
        final mediumW = (mediumBaseH * mediumAspect).clamp(38.0, w * 0.44);
        final mediumH = mediumW / mediumAspect;

        final seatX = w * profile.insertionPoint.dx;
        final seatY = h * (profile.insertionPoint.dy + 0.16);
        final dx = frame.mediumOffset.dx * w * 0.72;
        final dy = frame.mediumOffset.dy * h * 0.85;
        final effectiveOpacity = hasError
            ? 0.65
            : reducedMotion
                ? (0.35 + 0.65 * frame.powerLedIntensity).clamp(0.0, 1.0)
                : (frame.mediumVisible ? 1.0 : 0.0);

        // Slot / front-loader / card-slot clip masks the seated bottom half
        // behind the console bezel for realistic physical insertion.
        final clipsBehindBezel =
            mechanism == ConsoleLoadMechanism.topCartridgeSlot ||
                mechanism == ConsoleLoadMechanism.rearHandheldSlot ||
                mechanism == ConsoleLoadMechanism.topCardSlot ||
                mechanism == ConsoleLoadMechanism.slotInDrive ||
                mechanism == ConsoleLoadMechanism.frontHuCardSlide ||
                mechanism == ConsoleLoadMechanism.floppyDriveSlot;

        final mediumScale = mechanism == ConsoleLoadMechanism.digitalActivation
            ? (0.78 + 0.22 * frame.mediumInsertion)
            : (1.0 - 0.10 * frame.mediumInsertion);

        Widget mediumLayer = Opacity(
          opacity: effectiveOpacity,
          child: Transform.translate(
            offset: Offset(seatX - mediumW / 2 + dx, seatY - mediumH / 2 + dy),
            child: Transform.scale(
              scale: mediumScale,
              child: SizedBox(
                width: mediumW,
                height: mediumH,
                child: PhysicalMediaWidget(
                  identity: identity,
                  title: gameTitle,
                  decodeWidth: 256,
                  compact: true,
                  spinTurns: frame.mediumSpinTurns,
                  showShadow: !clipsBehindBezel,
                ),
              ),
            ),
          ),
        );

        if (clipsBehindBezel && !reducedMotion) {
          final clipBottom =
              mechanism == ConsoleLoadMechanism.frontHuCardSlide ||
                      mechanism == ConsoleLoadMechanism.floppyDriveSlot
                  ? h * 0.92
                  : h * (profile.insertionPoint.dy + 0.24);
          mediumLayer = ClipRect(
            clipper: _SlotMaskClipper(maxY: clipBottom),
            child: mediumLayer,
          );
        }

        return Stack(
          clipBehavior: Clip.none,
          children: [
            // Soft console ambient glow
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: RadialGradient(
                    colors: [
                      (hasError ? Colors.redAccent : profile.consoleAccentColor)
                          .withValues(alpha: 0.16 + 0.14 * frame.powerLedIntensity),
                      Colors.transparent,
                    ],
                    radius: 0.72,
                  ),
                ),
              ),
            ),
            // Back layer of console chassis (well / tray bed / slot bay)
            Positioned.fill(
              child: CustomPaint(
                painter: _ConsoleChassisPainter(
                  profile: profile,
                  mechanism: mechanism,
                  frame: frame,
                  foregroundPass: false,
                  hasError: hasError,
                ),
              ),
            ),
            // Animated physical medium
            mediumLayer,
            // Foreground mechanical layer (closing lid, front bezel lip, flaps, power LED)
            Positioned.fill(
              child: CustomPaint(
                painter: _ConsoleChassisPainter(
                  profile: profile,
                  mechanism: mechanism,
                  frame: frame,
                  foregroundPass: true,
                  hasError: hasError,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _SlotMaskClipper extends CustomClipper<Rect> {
  const _SlotMaskClipper({required this.maxY});
  final double maxY;

  @override
  Rect getClip(Size size) => Rect.fromLTWH(0, -40, size.width, maxY + 40);

  @override
  bool shouldReclip(_SlotMaskClipper old) => old.maxY != maxY;
}

class _ConsoleChassisPainter extends CustomPainter {
  const _ConsoleChassisPainter({
    required this.profile,
    required this.mechanism,
    required this.frame,
    required this.foregroundPass,
    required this.hasError,
  });

  final ConsoleLaunchProfile profile;
  final ConsoleLoadMechanism mechanism;
  final ConsoleLaunchFrameState frame;
  final bool foregroundPass;
  final bool hasError;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final bodyRect = Rect.fromCenter(
      center: Offset(w * 0.5, h * 0.64),
      width: w * 0.76,
      height: h * 0.44,
    );

    if (mechanism == ConsoleLoadMechanism.digitalActivation) {
      _paintDigitalStage(canvas, size);
      return;
    }

    if (!foregroundPass) {
      // Main console chassis shadow & body
      canvas.drawRRect(
        RRect.fromRectAndRadius(bodyRect.shift(const Offset(0, 6)), const Radius.circular(14)),
        Paint()..color = Colors.black.withValues(alpha: 0.34),
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(bodyRect, const Radius.circular(14)),
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color.lerp(profile.consoleBodyColor, Colors.white, 0.12)!,
              profile.consoleBodyColor,
              Color.lerp(profile.consoleBodyColor, Colors.black, 0.25)!,
            ],
          ).createShader(bodyRect),
      );

      // Mechanism-specific recessed opening / tray / spindle
      switch (mechanism) {
        case ConsoleLoadMechanism.topDiscLid:
          final wellCenter = Offset(bodyRect.center.dx, bodyRect.center.dy - 2);
          final wellR = math.min(bodyRect.width, bodyRect.height) * 0.44;
          canvas.drawCircle(wellCenter, wellR, Paint()..color = const Color(0xFF101319));
          canvas.drawCircle(
            wellCenter,
            wellR * 0.18,
            Paint()..color = const Color(0xFF94A3B8),
          );
          break;
        case ConsoleLoadMechanism.motorizedTray:
          final trayOpen = frame.part('tray');
          final trayRect = Rect.fromCenter(
            center: Offset(
              bodyRect.center.dx,
              bodyRect.top + bodyRect.height * (0.45 + 0.34 * trayOpen),
            ),
            width: bodyRect.width * 0.54,
            height: bodyRect.height * 0.52,
          );
          canvas.drawRRect(
            RRect.fromRectAndRadius(trayRect, const Radius.circular(8)),
            Paint()..color = const Color(0xFF1C2029),
          );
          canvas.drawCircle(
            trayRect.center,
            trayRect.height * 0.36,
            Paint()..color = const Color(0xFF0E1117),
          );
          break;
        case ConsoleLoadMechanism.umdRearDoor:
          final doorOpen = frame.part('door');
          final cradle = Rect.fromCenter(
            center: Offset(bodyRect.center.dx, bodyRect.center.dy - 4 * doorOpen),
            width: bodyRect.width * 0.42,
            height: bodyRect.height * 0.72,
          );
          canvas.drawRRect(
            RRect.fromRectAndRadius(cradle, const Radius.circular(18)),
            Paint()..color = const Color(0xFF10131A),
          );
          break;
        case ConsoleLoadMechanism.topCartridgeSlot:
        case ConsoleLoadMechanism.rearHandheldSlot:
        case ConsoleLoadMechanism.topCardSlot:
        case ConsoleLoadMechanism.frontLoaderDrop:
        case ConsoleLoadMechanism.slotInDrive:
        case ConsoleLoadMechanism.frontHuCardSlide:
        case ConsoleLoadMechanism.floppyDriveSlot:
        case ConsoleLoadMechanism.cassetteDeck:
        case ConsoleLoadMechanism.arcadeBoardBoot:
          final slotRect = Rect.fromCenter(
            center: Offset(w * profile.insertionPoint.dx, bodyRect.top + 12),
            width: bodyRect.width * (mechanism == ConsoleLoadMechanism.topCardSlot ? 0.34 : 0.56),
            height: 11,
          );
          canvas.drawRRect(
            RRect.fromRectAndRadius(slotRect, const Radius.circular(4)),
            Paint()..color = const Color(0xFF0A0C10),
          );
          final glow = frame.part('opening');
          if (glow > 0.05) {
            canvas.drawRRect(
              RRect.fromRectAndRadius(slotRect.inflate(2), const Radius.circular(5)),
              Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = 2
                ..color = profile.consoleAccentColor.withValues(alpha: glow * 0.85),
            );
          }
          break;
        case ConsoleLoadMechanism.digitalActivation:
          break;
      }
      return;
    }

    // FOREGROUND PASS: closing lids, parting flaps, front lip bezel & power LED.
    switch (mechanism) {
      case ConsoleLoadMechanism.topDiscLid:
        final lidOpen = frame.part('lid').clamp(0.0, 1.0);
        final wellCenter = Offset(bodyRect.center.dx, bodyRect.center.dy - 2);
        final lidR = math.min(bodyRect.width, bodyRect.height) * 0.45;
        final lidTopY = wellCenter.dy - lidR;
        final foreshorten = (1.0 - lidOpen * 0.82).clamp(0.16, 1.0);
        final lidRect = Rect.fromLTWH(
          wellCenter.dx - lidR,
          lidTopY - lidOpen * lidR * 0.42,
          lidR * 2,
          lidR * 2 * foreshorten,
        );
        canvas.drawOval(
          lidRect,
          Paint()
            ..color = Color.lerp(profile.consoleBodyColor, profile.consoleTrimColor, 0.35)!
                .withValues(alpha: (1.0 - lidOpen * 0.25).clamp(0.65, 1.0)),
        );
        canvas.drawOval(
          lidRect,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6
            ..color = profile.consoleAccentColor.withValues(alpha: 0.55),
        );
        break;
      case ConsoleLoadMechanism.umdRearDoor:
        final doorOpen = frame.part('door').clamp(0.0, 1.0);
        final doorH = bodyRect.height * 0.72 * (1.0 - doorOpen * 0.65);
        final doorRect = Rect.fromLTWH(
          bodyRect.center.dx - bodyRect.width * 0.21,
          bodyRect.bottom - 10 - doorH,
          bodyRect.width * 0.42,
          doorH,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(doorRect, const Radius.circular(14)),
          Paint()..color = profile.consoleTrimColor.withValues(alpha: 0.78),
        );
        break;
      case ConsoleLoadMechanism.frontLoaderDrop:
      case ConsoleLoadMechanism.cassetteDeck:
        final doorOpen = frame.part('door').clamp(0.0, 1.0);
        final doorRect = Rect.fromLTWH(
          bodyRect.left + bodyRect.width * 0.16,
          bodyRect.top + 8 - doorOpen * 20,
          bodyRect.width * 0.68,
          bodyRect.height * 0.44 * (1.0 - doorOpen * 0.62),
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(doorRect, const Radius.circular(6)),
          Paint()..color = profile.consoleTrimColor,
        );
        break;
      case ConsoleLoadMechanism.topCartridgeSlot:
        // Twin spring flaps + front lip covering bottom of seated cartridge.
        final flapOpen = frame.part('flap_left').clamp(0.0, 1.0);
        final lipRect = Rect.fromLTWH(
          bodyRect.left,
          bodyRect.top + 14,
          bodyRect.width,
          bodyRect.height - 14,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(lipRect, const Radius.circular(12)),
          Paint()..color = profile.consoleBodyColor,
        );
        final flapH = 6.0 * (1.0 - flapOpen * 0.7);
        canvas.drawRect(
          Rect.fromCenter(
            center: Offset(bodyRect.center.dx, bodyRect.top + 14),
            width: bodyRect.width * 0.52,
            height: flapH,
          ),
          Paint()..color = profile.consoleTrimColor,
        );
        break;
      case ConsoleLoadMechanism.topCardSlot:
      case ConsoleLoadMechanism.rearHandheldSlot:
      case ConsoleLoadMechanism.slotInDrive:
      case ConsoleLoadMechanism.frontHuCardSlide:
      case ConsoleLoadMechanism.floppyDriveSlot:
      case ConsoleLoadMechanism.arcadeBoardBoot:
        final lipTop = bodyRect.top + 16;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(bodyRect.left, lipTop, bodyRect.width, bodyRect.bottom - lipTop),
            const Radius.circular(12),
          ),
          Paint()..color = profile.consoleBodyColor,
        );
        break;
      case ConsoleLoadMechanism.motorizedTray:
      case ConsoleLoadMechanism.digitalActivation:
        break;
    }

    // Console trim stripe + live Power LED
    canvas.drawRect(
      Rect.fromLTWH(bodyRect.left + 12, bodyRect.bottom - 14, bodyRect.width - 24, 3),
      Paint()..color = profile.consoleAccentColor.withValues(alpha: 0.72),
    );
    final ledColor = hasError ? Colors.redAccent : profile.powerLedColor;
    final ledPos = Offset(bodyRect.right - 20, bodyRect.bottom - 24);
    final ledAlpha = hasError ? 1.0 : (0.25 + 0.75 * frame.powerLedIntensity);
    canvas.drawCircle(
      ledPos,
      8,
      Paint()..color = ledColor.withValues(alpha: ledAlpha * 0.35),
    );
    canvas.drawCircle(
      ledPos,
      3.8,
      Paint()..color = ledColor.withValues(alpha: ledAlpha),
    );
  }

  void _paintDigitalStage(Canvas canvas, Size size) {
    final center = Offset(size.width * 0.5, size.height * 0.52);
    final accent = hasError ? Colors.redAccent : profile.consoleAccentColor;
    if (!foregroundPass) {
      final pulse = 0.55 + 0.45 * frame.mediumInsertion;
      canvas.drawCircle(
        center,
        size.height * 0.36 * pulse,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..color = accent.withValues(alpha: 0.32 * pulse),
      );
      canvas.drawCircle(
        center,
        size.height * 0.28,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4
          ..color = accent.withValues(alpha: 0.55),
      );
    } else if (frame.powerLedIntensity > 0.2) {
      canvas.drawCircle(
        center,
        size.height * (0.29 + 0.08 * frame.powerLedIntensity),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2
          ..color = accent.withValues(alpha: (1.0 - frame.powerLedIntensity * 0.45) * 0.7),
      );
    }
  }

  @override
  bool shouldRepaint(_ConsoleChassisPainter old) =>
      old.profile != profile ||
      old.mechanism != mechanism ||
      old.frame != frame ||
      old.foregroundPass != foregroundPass ||
      old.hasError != hasError;
}
