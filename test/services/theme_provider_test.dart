import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tomapp/services/theme_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 回归背景：isDarkMode 曾经把 ThemeMode.system 一律当成暗色。
  // 系统是浅色时 MaterialApp(themeMode: system) 渲染亮色主题，
  // 而页面按 isDarkMode 画深色背景 + 亮色文字 → 主题与页面打架
  // （模拟器实测：系统浅色下「快速上涨」页平均亮度 33/255）。
  group('ThemeProvider.isDarkMode 必须与系统亮度一致', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({'theme_mode': 2});
    });

    tearDown(() {
      TestWidgetsFlutterBinding.instance.platformDispatcher
          .clearPlatformBrightnessTestValue();
    });

    Future<ThemeProvider> provider(ThemeMode mode) async {
      final p = ThemeProvider();
      await p.setThemeMode(mode);
      return p;
    }

    test('system + 系统浅色 → false', () async {
      TestWidgetsFlutterBinding.instance.platformDispatcher
          .platformBrightnessTestValue = Brightness.light;
      expect((await provider(ThemeMode.system)).isDarkMode, isFalse);
    });

    test('system + 系统深色 → true', () async {
      TestWidgetsFlutterBinding.instance.platformDispatcher
          .platformBrightnessTestValue = Brightness.dark;
      expect((await provider(ThemeMode.system)).isDarkMode, isTrue);
    });

    test('显式亮色 → false（即使系统是深色）', () async {
      TestWidgetsFlutterBinding.instance.platformDispatcher
          .platformBrightnessTestValue = Brightness.dark;
      expect((await provider(ThemeMode.light)).isDarkMode, isFalse);
    });

    test('显式暗色 → true（即使系统是浅色）', () async {
      TestWidgetsFlutterBinding.instance.platformDispatcher
          .platformBrightnessTestValue = Brightness.light;
      expect((await provider(ThemeMode.dark)).isDarkMode, isTrue);
    });
  });
}
