import 'dart:ui' show DisplayFeature, DisplayFeatureType;

import 'package:flutter/material.dart';

class Responsive extends StatelessWidget {
  final Widget handheldXS;
  final Widget handheldSmall;
  final Widget handheldMedium;
  final Widget handheldLarge;
  final Widget handheldXL;

  const Responsive({
    super.key,
    required this.handheldXS,
    required this.handheldSmall,
    required this.handheldMedium,
    required this.handheldLarge,
    required this.handheldXL,
  });

  // This size work fine on my design, maybe you need some customization depends on your design

  // Breakpoints ajustados para dispositivos gaming con DPI alto y pantallas plegables
  // (ej. iPhone Duo 5.4" plegado 466x678 / 678x466 <-> 7.6" desplegado 626x890 / 890x626).
  static bool isHandheldXS(BuildContext context) =>
      MediaQuery.sizeOf(context).width < 560;

  static bool isHandheldSmall(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    return width < 690 && width >= 560;
  }

  static bool isHandheldMedium(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    return width < 840 && width >= 690;
  }

  static bool isHandheldLarge(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    return width < 1280 && width >= 840;
  }

  static bool isHandheldXLarge(BuildContext context) =>
      MediaQuery.sizeOf(context).width >= 1280;

  /// Active physical hinge or fold crease reported by the platform, if any.
  static Rect? hingeBounds(BuildContext context) {
    final features = MediaQuery.displayFeaturesOf(context);
    for (final DisplayFeature feature in features) {
      if ((feature.type == DisplayFeatureType.hinge ||
              feature.type == DisplayFeatureType.fold) &&
          !feature.bounds.isEmpty) {
        return feature.bounds;
      }
    }
    return null;
  }

  /// True on an unfolded foldable inner canvas (e.g. iPhone Duo 7.6" ~626x890 pt)
  /// or whenever the platform reports a physical hinge/fold display feature.
  static bool isFoldableUnfolded(BuildContext context) {
    if (hingeBounds(context) != null) return true;
    final size = MediaQuery.sizeOf(context);
    return size.shortestSide >= 560 && size.longestSide >= 760;
  }

  /// True on narrow compact outer screens (e.g. iPhone Duo 5.4" folded portrait).
  static bool isCompactFoldedOuter(BuildContext context) =>
      MediaQuery.sizeOf(context).width < 560;

  // Métodos alternativos basados en tamaño físico (para DPI alto)

  /// Obtener el crossAxisCount para theme selection grid
  /// Grid de selección de temas optimizado para previews
  static int getThemesCrossAxisCount(BuildContext context) {
    if (isHandheldXLarge(context)) return 6; // Desktop muy grande
    if (isHandheldLarge(context)) return 5; // Desktop grande / plegable 7.6" paisaje
    if (isHandheldMedium(context)) return 4; // Desktop/tablet
    if (isHandheldSmall(context)) return 4; // Tablet / plegable 7.6" retrato
    return 3; // Móvil compacto / pantalla exterior plegada 5.4"
  }

  /// Convierte el tamaño de card del usuario ('S', 'M', 'L', 'XL') a columnas.
  static int getSystemsCrossAxisCountFromSize(String size) {
    switch (size) {
      case 'S':
        return 7;
      case 'M':
        return 6;
      case 'L':
        return 5;
      case 'XL':
        return 4;
      default:
        return 6;
    }
  }

  /// Caps a requested systems-grid column count on compact folded screens so
  /// cards stay legible while keeping the full preference on unfolded displays.
  static int clampSystemsColumnsForViewport(
    BuildContext context,
    int requestedCols,
  ) {
    final width = MediaQuery.sizeOf(context).width;
    if (width < 560) return requestedCols.clamp(2, 4);
    if (width < 720) return requestedCols.clamp(2, 5);
    return requestedCols.clamp(2, 7);
  }

  /// Obtener el crossAxisCount para el grid de Apps de Android
  /// 10 para pantallas grandes, menos para pequeñas
  static int getAndroidAppsCrossAxisCount(BuildContext context) {
    if (isHandheldXLarge(context)) return 10;
    if (isHandheldLarge(context)) return 10;
    if (isHandheldMedium(context)) return 8;
    if (isHandheldSmall(context)) return 6;
    return 4; // HandheldXS / pantalla exterior plegada
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);

    if (size.width >= 1280) {
      return handheldXL;
    }
    if (size.width >= 840) {
      return handheldLarge;
    } else if (size.width >= 690) {
      return handheldMedium;
    } else if (size.width >= 560) {
      return handheldSmall;
    } else {
      return handheldXS;
    }
  }
}
