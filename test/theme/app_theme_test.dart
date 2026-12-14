import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/theme_provider.dart' show AppColors;
import 'package:tomapp/theme/app_theme.dart';

/// WCAG 2.1 相对对比度。
double contrastRatio(Color fg, Color bg) {
  final l1 = fg.computeLuminance();
  final l2 = bg.computeLuminance();
  final hi = l1 > l2 ? l1 : l2;
  final lo = l1 > l2 ? l2 : l1;
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  // 回归背景：亮色主题曾经直接复用 AppColors（那是给暗色主题挑的调色板），
  // 结果 scaffoldBackgroundColor 是浅色、前景字色是 #F8FAFC 近白 → 真机上
  // AppBar 标题与设置项标题全部看不见（真机像素实测对比度 0）。
  // 这里把「可比度」钉成断言，防止以后再改回去。
  group('亮色主题对比度（WCAG AA）', () {
    final theme = buildTomAppLightTheme();
    final bg = theme.scaffoldBackgroundColor;
    final cs = theme.colorScheme;
    final tt = theme.textTheme;

    /// 正文/标题类文本：≥ 4.5:1
    void expectReadable(String name, Color? fg, Color background,
        {double min = 4.5}) {
      expect(fg, isNotNull, reason: '$name 没有颜色');
      final r = contrastRatio(fg!, background);
      expect(r, greaterThanOrEqualTo(min),
          reason: '$name 对比度只有 ${r.toStringAsFixed(2)}:1（要求 ≥ $min）');
    }

    test('AppBar 标题在 AppBar 背景上可读', () {
      final bar = theme.appBarTheme;
      expectReadable('AppBar 标题', bar.titleTextStyle?.color,
          bar.backgroundColor ?? bg);
    });

    test('正文/标题文本在页面背景上可读', () {
      expectReadable('bodyMedium', tt.bodyMedium?.color, bg);
      expectReadable('displaySmall', tt.displaySmall?.color, bg);
      expectReadable('labelLarge', tt.labelLarge?.color, bg);
      // 副标题/次要文本
      expectReadable('bodySmall', tt.bodySmall?.color, bg);
      expectReadable('labelMedium', tt.labelMedium?.color, bg);
    });

    test('colorScheme.onSurface 在 surface 上可读', () {
      expectReadable('onSurface', cs.onSurface, cs.surface);
      expectReadable('onSurfaceVariant', cs.onSurfaceVariant, cs.surfaceVariant);
    });

    test('底部导航未选中项可读（选中项用 primary，按大字号 ≥3:1）', () {
      final nav = theme.bottomNavigationBarTheme;
      final navBg = nav.backgroundColor ?? bg;
      expectReadable('未选中项', nav.unselectedItemColor, navBg);
      expectReadable('选中项', nav.selectedItemColor, navBg, min: 3.0);
    });

    test('输入框 hint 在填充色上可读', () {
      final deco = theme.inputDecorationTheme;
      expectReadable('hint', deco.hintStyle?.color, deco.fillColor ?? bg,
          min: 4.0);
    });

    test('亮色主题不得复用暗色调色板的近白色前景', () {
      // 这条是本 bug 的字面形式：浅底 + #F8FAFC 前景 = 看不见。
      expect(tt.bodyMedium?.color, isNot(AppColors.textPrimary));
      expect(theme.appBarTheme.titleTextStyle?.color,
          isNot(AppColors.textPrimary));
      expect(contrastRatio(AppColors.textPrimary, bg), lessThan(1.2),
          reason: '暗色调用在浅底上本来就只有 ~1.05:1，不能再被当亮色主题用');
    });
  });

  group('暗色主题仍然可读（不能被亮色修复打破）', () {
    final theme = buildTomAppDarkTheme();
    final bg = theme.scaffoldBackgroundColor;
    final cs = theme.colorScheme;
    final tt = theme.textTheme;

    test('正文与 AppBar 标题可读', () {
      expect(contrastRatio(tt.bodyMedium!.color!, bg), greaterThanOrEqualTo(4.5));
      expect(
        contrastRatio(theme.appBarTheme.titleTextStyle!.color!,
            theme.appBarTheme.backgroundColor!),
        greaterThanOrEqualTo(4.5),
      );
      expect(contrastRatio(cs.onSurface, cs.surface), greaterThanOrEqualTo(4.5));
    });
  });
}
