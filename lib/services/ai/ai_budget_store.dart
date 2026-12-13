import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_config.dart';

/// 预算状态（给设置页与降级判定用）。
class AiBudgetStatus {
  final int usedToday;
  final int dailyLimit;
  final int promptTokensMonth;
  final int completionTokensMonth;

  const AiBudgetStatus({
    required this.usedToday,
    required this.dailyLimit,
    required this.promptTokensMonth,
    required this.completionTokensMonth,
  });

  bool get exceeded => usedToday >= dailyLimit;

  int get totalTokensMonth => promptTokensMonth + completionTokensMonth;

  double get estimatedYuanMonth => AiCost.estimateYuan(
        promptTokens: promptTokensMonth,
        completionTokens: completionTokensMonth,
      );
}

/// 调用预算计数器（按日限次 + 按月累计 token）。
///
/// 存在的理由不是省钱（一次解读 0.002 元），而是**防失控**：
/// 误触循环、脚本重试、设置错模型，都会在用户无感的前提下烧钱或烧额度。
/// 日跨天/月跨月时自动归零。
class AiBudgetStore {
  static const String _kDay = 'ai_budget_day';
  static const String _kDayCount = 'ai_budget_day_count';
  static const String _kMonth = 'ai_budget_month';
  static const String _kPromptTokens = 'ai_budget_prompt_tokens';
  static const String _kCompletionTokens = 'ai_budget_completion_tokens';

  final DateTime Function() _clock;

  AiBudgetStore({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  static String _dayKey(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}'
      '-${t.day.toString().padLeft(2, '0')}';

  static String _monthKey(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}';

  Future<AiBudgetStatus> status(int dailyLimit) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = _clock();
      final today = _dayKey(now);
      final month = _monthKey(now);
      final storedDay = prefs.getString(_kDay);
      final usedToday =
          storedDay == today ? (prefs.getInt(_kDayCount) ?? 0) : 0;
      final storedMonth = prefs.getString(_kMonth);
      final isCurrentMonth = storedMonth == month;
      return AiBudgetStatus(
        usedToday: usedToday,
        dailyLimit: dailyLimit,
        promptTokensMonth:
            isCurrentMonth ? (prefs.getInt(_kPromptTokens) ?? 0) : 0,
        completionTokensMonth:
            isCurrentMonth ? (prefs.getInt(_kCompletionTokens) ?? 0) : 0,
      );
    } catch (e) {
      debugPrint('AiBudgetStore.status failed: $e');
      return AiBudgetStatus(
        usedToday: 0,
        dailyLimit: dailyLimit,
        promptTokensMonth: 0,
        completionTokensMonth: 0,
      );
    }
  }

  /// 记录一次实际调用。超限时**不**记录并返回 null，由调用方降级。
  Future<AiBudgetStatus?> consume({
    required int dailyLimit,
    required int promptTokens,
    required int completionTokens,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = _clock();
      final today = _dayKey(now);
      final month = _monthKey(now);

      var usedToday =
          prefs.getString(_kDay) == today ? (prefs.getInt(_kDayCount) ?? 0) : 0;
      if (usedToday >= dailyLimit) return null;
      usedToday += 1;

      final isCurrentMonth = prefs.getString(_kMonth) == month;
      final promptMonth =
          (isCurrentMonth ? (prefs.getInt(_kPromptTokens) ?? 0) : 0) + promptTokens;
      final completionMonth =
          (isCurrentMonth ? (prefs.getInt(_kCompletionTokens) ?? 0) : 0) +
              completionTokens;

      await prefs.setString(_kDay, today);
      await prefs.setInt(_kDayCount, usedToday);
      await prefs.setString(_kMonth, month);
      await prefs.setInt(_kPromptTokens, promptMonth);
      await prefs.setInt(_kCompletionTokens, completionMonth);

      return AiBudgetStatus(
        usedToday: usedToday,
        dailyLimit: dailyLimit,
        promptTokensMonth: promptMonth,
        completionTokensMonth: completionMonth,
      );
    } catch (e) {
      debugPrint('AiBudgetStore.consume failed: $e');
      return null;
    }
  }

  Future<void> reset() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_kDay);
      await prefs.remove(_kDayCount);
      await prefs.remove(_kMonth);
      await prefs.remove(_kPromptTokens);
      await prefs.remove(_kCompletionTokens);
    } catch (e) {
      debugPrint('AiBudgetStore.reset failed: $e');
    }
  }
}
