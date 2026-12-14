import 'package:flutter/material.dart';
import 'package:tomapp/services/theme_provider.dart'
    show AppColors, AppRadius, AppSpacing, AppTextStyles;

/// 亮色主题专用调色板。
///
/// 为什么不直接用 [AppColors]：`AppColors` 的全部常量都是为**暗色**主题挑的
/// （`textPrimary` = `#F8FAFC` 近白、`surface` = `#1E293B` 深蓝）。
/// 亮色主题如果把 `scaffoldBackgroundColor` 设成浅色却继续用这套前景色，
/// 就会得到「白底白字」——真机上表现为 AppBar 标题、设置项标题全部看不见。
///
/// 这份调色板与 [AppColors] 一一对应，只是亮度方向相反，且每个前景色
/// 对白底/浅底都达到 WCAG AA（正文 ≥ 4.5:1）。
class AppLightColors {
  // Primary：暗色主题用 #F59E0B 亮琥珀；在浅底上只有 ~2.1:1，不可读。
  // 浅色主题改用同色相的深琥珀（≈4.6:1），品牌色感不变。
  static const Color primary = Color(0xFFB45309);
  static const Color onPrimary = Color(0xFFFFFFFF);
  static const Color primaryContainer = Color(0xFFFEF3C7);
  static const Color onPrimaryContainer = Color(0xFF78350F);

  static const Color secondary = Color(0xFFD97706);
  static const Color onSecondary = Color(0xFFFFFFFF);

  static const Color background = Color(0xFFF8FAFC);
  static const Color surface = Color(0xFFFFFFFF);
  static const Color onSurface = Color(0xFF0F172A); // 对白底 16:1
  static const Color surfaceVariant = Color(0xFFF1F5F9);
  static const Color onSurfaceVariant = Color(0xFF475569); // 对白底 7.4:1

  static const Color textPrimary = Color(0xFF0F172A);
  static const Color textSecondary = Color(0xFF475569);
  static const Color textTertiary = Color(0xFF64748B); // 对白底 4.8:1（hint 也够）

  static const Color border = Color(0xFFE2E8F0);
  static const Color divider = Color(0xFFE2E8F0);
}

/// 亮色主题。与 [buildTomAppDarkTheme] 结构完全对称，只有配色不同。
ThemeData buildTomAppLightTheme() {
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.light,

    colorScheme: ColorScheme.light(
      primary: AppLightColors.primary,
      onPrimary: AppLightColors.onPrimary,
      primaryContainer: AppLightColors.primaryContainer,
      onPrimaryContainer: AppLightColors.onPrimaryContainer,
      secondary: AppLightColors.secondary,
      onSecondary: AppLightColors.onSecondary,
      tertiary: AppColors.accent,
      onTertiary: AppColors.onAccent,
      surface: AppLightColors.surface,
      onSurface: AppLightColors.onSurface,
      surfaceVariant: AppLightColors.surfaceVariant,
      onSurfaceVariant: AppLightColors.onSurfaceVariant,
      error: AppColors.destructive,
      onError: Colors.white,
      outline: AppLightColors.border,
    ),

    scaffoldBackgroundColor: AppLightColors.background,

    appBarTheme: AppBarTheme(
      centerTitle: true,
      elevation: 0,
      backgroundColor: AppLightColors.surface,
      foregroundColor: AppLightColors.textPrimary,
      iconTheme: const IconThemeData(color: AppLightColors.textPrimary),
      titleTextStyle: AppTextStyles.headingMedium.copyWith(
        color: AppLightColors.textPrimary,
      ),
      actionsIconTheme:
          const IconThemeData(color: AppLightColors.textSecondary),
    ),

    cardTheme: CardThemeData(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
        side: const BorderSide(color: AppLightColors.border, width: 1),
      ),
      color: AppLightColors.surface,
      margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 0),
    ),

    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: AppLightColors.surfaceVariant,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppLightColors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppLightColors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppLightColors.primary, width: 2),
      ),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: 12,
      ),
      hintStyle: AppTextStyles.bodyMedium.copyWith(
        color: AppLightColors.textTertiary,
      ),
    ),

    iconTheme: const IconThemeData(
      color: AppLightColors.textSecondary,
      size: 24,
    ),

    textTheme: TextTheme(
      displayLarge: AppTextStyles.headingLarge.copyWith(
        color: AppLightColors.textPrimary,
      ),
      displayMedium: AppTextStyles.headingMedium.copyWith(
        color: AppLightColors.textPrimary,
      ),
      displaySmall: AppTextStyles.headingSmall.copyWith(
        color: AppLightColors.textPrimary,
      ),
      bodyLarge: AppTextStyles.bodyLarge.copyWith(
        color: AppLightColors.textPrimary,
      ),
      bodyMedium: AppTextStyles.bodyMedium.copyWith(
        color: AppLightColors.textPrimary,
      ),
      bodySmall: AppTextStyles.bodySmall.copyWith(
        color: AppLightColors.textSecondary,
      ),
      labelLarge: AppTextStyles.labelLarge.copyWith(
        color: AppLightColors.textPrimary,
      ),
      labelMedium: AppTextStyles.labelMedium.copyWith(
        color: AppLightColors.textSecondary,
      ),
      labelSmall: AppTextStyles.labelSmall.copyWith(
        color: AppLightColors.textTertiary,
      ),
    ),

    bottomNavigationBarTheme: BottomNavigationBarThemeData(
      backgroundColor: AppLightColors.surface,
      selectedItemColor: AppLightColors.primary,
      unselectedItemColor: AppLightColors.textSecondary,
      selectedLabelStyle: AppTextStyles.labelMedium,
      unselectedLabelStyle: AppTextStyles.labelMedium,
      type: BottomNavigationBarType.fixed,
      elevation: 8,
    ),

    dividerTheme: const DividerThemeData(
      color: AppLightColors.divider,
      thickness: 1,
      space: 1,
    ),

    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: AppColors.accent,
      foregroundColor: AppColors.onAccent,
      elevation: 4,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
      ),
    ),
  );
}

/// 暗色主题（原 `main.dart::_buildDarkTheme`，行为保持不变）。
ThemeData buildTomAppDarkTheme() {
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,

    colorScheme: ColorScheme.dark(
      primary: AppColors.primary,
      onPrimary: AppColors.onPrimary,
      secondary: AppColors.secondary,
      onSecondary: AppColors.onSecondary,
      tertiary: AppColors.accent,
      onTertiary: AppColors.onAccent,
      surface: AppColors.surface,
      onSurface: AppColors.onSurface,
      surfaceVariant: AppColors.surfaceVariant,
      onSurfaceVariant: AppColors.onSurfaceVariant,
      error: AppColors.destructive,
      onError: Colors.white,
      outline: AppColors.border,
    ),

    scaffoldBackgroundColor: AppColors.background,

    appBarTheme: AppBarTheme(
      centerTitle: true,
      elevation: 0,
      backgroundColor: AppColors.surface,
      foregroundColor: AppColors.onSurface,
      iconTheme: const IconThemeData(color: AppColors.onSurface),
      titleTextStyle: AppTextStyles.headingMedium.copyWith(
        color: AppColors.onSurface,
      ),
      actionsIconTheme: const IconThemeData(color: AppColors.onSurfaceVariant),
    ),

    cardTheme: CardThemeData(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
        side: const BorderSide(color: AppColors.border, width: 1),
      ),
      color: AppColors.surfaceVariant,
      margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 0),
    ),

    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: AppColors.surfaceVariant,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.primary, width: 2),
      ),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: 12,
      ),
      hintStyle: AppTextStyles.bodyMedium.copyWith(
        color: AppColors.textTertiary,
      ),
    ),

    iconTheme: const IconThemeData(
      color: AppColors.onSurfaceVariant,
      size: 24,
    ),

    textTheme: TextTheme(
      displayLarge: AppTextStyles.headingLarge.copyWith(
        color: AppColors.onSurface,
      ),
      displayMedium: AppTextStyles.headingMedium.copyWith(
        color: AppColors.onSurface,
      ),
      displaySmall: AppTextStyles.headingSmall.copyWith(
        color: AppColors.onSurface,
      ),
      bodyLarge: AppTextStyles.bodyLarge.copyWith(color: AppColors.onSurface),
      bodyMedium: AppTextStyles.bodyMedium.copyWith(color: AppColors.onSurface),
      bodySmall: AppTextStyles.bodySmall.copyWith(
        color: AppColors.onSurfaceVariant,
      ),
      labelLarge: AppTextStyles.labelLarge.copyWith(color: AppColors.onSurface),
      labelMedium: AppTextStyles.labelMedium.copyWith(
        color: AppColors.onSurfaceVariant,
      ),
      labelSmall: AppTextStyles.labelSmall.copyWith(
        color: AppColors.textTertiary,
      ),
    ),

    bottomNavigationBarTheme: BottomNavigationBarThemeData(
      backgroundColor: AppColors.surface,
      selectedItemColor: AppColors.primary,
      unselectedItemColor: AppColors.onSurfaceVariant,
      selectedLabelStyle: AppTextStyles.labelMedium,
      unselectedLabelStyle: AppTextStyles.labelMedium,
      type: BottomNavigationBarType.fixed,
      elevation: 8,
    ),

    dividerTheme: const DividerThemeData(
      color: AppColors.divider,
      thickness: 1,
      space: 1,
    ),

    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: AppColors.accent,
      foregroundColor: AppColors.onAccent,
      elevation: 4,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
      ),
    ),
  );
}
