import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_config.dart';

/// AI 分析设置的持久化（SharedPreferences）。
///
/// 安全口径（明确写在设置页 UI 上）：API Key 以**应用私有目录内的明文**保存，
/// 不加密、不上传、不导出。适用于用户自备、仅本人使用的 key；
/// 若需更高强度可替换为 flutter_secure_storage（Android Keystore），
/// 接口不变，只换这两个读写方法。
class AiSettings with ChangeNotifier {
  static const String _keyEnabled = 'ai_enabled';
  static const String _keyBaseUrl = 'ai_base_url';
  static const String _keyModel = 'ai_model';
  static const String _keyApiKey = 'ai_api_key';
  static const String _keyDailyLimit = 'ai_daily_limit';

  AiConfig _config = AiConfig.initial;

  AiConfig get config => _config;

  bool get isConfigured => _config.isConfigured;

  /// 从磁盘加载。失败保持默认值（不抛，避免启动链被设置读取阻断）。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _config = AiConfig(
        enabled: prefs.getBool(_keyEnabled) ?? false,
        baseUrl: prefs.getString(_keyBaseUrl) ?? AiConfig.defaultBaseUrl,
        model: prefs.getString(_keyModel) ?? AiConfig.defaultModel,
        apiKey: prefs.getString(_keyApiKey) ?? '',
        dailyLimit:
            prefs.getInt(_keyDailyLimit) ?? AiConfig.defaultDailyLimit,
      );
      notifyListeners();
    } catch (e) {
      debugPrint('AiSettings.load failed: $e');
    }
  }

  /// 整体保存（设置页编辑完一次性提交，避免逐字段写盘）。
  Future<void> save(AiConfig next) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_keyEnabled, next.enabled);
      await prefs.setString(_keyBaseUrl, next.baseUrl.trim());
      await prefs.setString(_keyModel, next.model.trim());
      await prefs.setString(_keyApiKey, next.apiKey.trim());
      await prefs.setInt(_keyDailyLimit, next.dailyLimit);
      _config = next;
      notifyListeners();
    } catch (e) {
      debugPrint('AiSettings.save failed: $e');
    }
  }

  Future<void> setEnabled(bool enabled) async {
    await save(_config.copyWith(enabled: enabled));
  }
}
