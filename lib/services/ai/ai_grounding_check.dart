import 'dart:math' as math;

import 'ai_interpretation.dart';
import 'ai_signal_context.dart';

/// 幻觉闸门的判定结果。
class AiGroundingResult {
  /// 未能追溯到输入的数字（原文 + 所在段落），为空即通过。
  final List<String> ungrounded;

  const AiGroundingResult(this.ungrounded);

  bool get ok => ungrounded.isEmpty;
}

/// 数值对齐闸门（纯函数）。
///
/// 目的：LLM 输出里的每个数字都必须能在**输入**里找到来源。
/// 这是唯一能自动化的幻觉检测——比让用户肉眼核对便宜，也比让模型自省可靠。
///
/// 口径说明（明确留痕，避免以后被当成"绝对正确"）：
/// - 允许 1% 相对误差（覆盖四舍五入，如 3128.44 → 3128）；
/// - 允许比例→百分比的换算（0.62 → 62）；
/// - 允许大数按万/亿缩放的换算（412000000 → 4.12）；
/// - 0-20 的整数视为计数用词（"2 条证据"、"3 根 K 线"）而放行。
/// 结论：这是"地板"而不是"证明"——小整数范围内的编造抓不到，
/// 价格/百分比/评分类的编造能抓到。
class AiGroundingCheck {
  /// 计数用词白名单：0-20 的整数。
  static const int _countWordMax = 20;

  static AiGroundingResult check({
    required AiInterpretation interpretation,
    required Set<double> allowed,
  }) {
    final numbers = extractNumbers(interpretation.allText);
    final ungrounded = <String>[];
    for (final n in numbers) {
      if (!isGrounded(n, allowed)) {
        ungrounded.add(_format(n));
      }
    }
    return AiGroundingResult(ungrounded);
  }

  /// 从文本中抽出所有独立数字（含负号与小数）。
  static List<double> extractNumbers(String text) {
    final out = <double>[];
    for (final m in RegExp(r'-?\d+(?:\.\d+)?').allMatches(text)) {
      final v = double.tryParse(m.group(0)!);
      if (v != null && v.isFinite) out.add(v);
    }
    return out;
  }

  /// 单个数字是否可追溯到白名单。
  static bool isGrounded(double v, Set<double> allowed) {
    if (v == 0) return true;
    final rounded = v.roundToDouble();
    if (v == rounded && v.abs() <= _countWordMax) return true;
    for (final a in allowed) {
      if (a == 0) continue;
      final tol = math.max(a.abs() * 0.01, 1e-12);
      if ((v - a).abs() <= tol) return true;
    }
    return false;
  }

  /// 由上下文构建白名单：原始值 + 舍入变体 + 比例/缩放变体。
  static Set<double> allowedNumbers(AiSignalContext ctx) {
    final out = <double>{};
    for (final n in ctx.rawNumbers()) {
      _addWithVariants(out, n);
    }
    // 周期数字（"15m"/"4h"）与常见计数常量。
    out.addAll(const [0, 1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 24, 30, 60, 100]);
    return out;
  }

  static void _addWithVariants(Set<double> out, double n) {
    if (!n.isFinite || n == 0) return;
    out.add(n);
    // 舍入变体：0-4 位小数。
    for (var dp = 0; dp <= 4; dp++) {
      out.add(double.parse(n.toStringAsFixed(dp)));
    }
    // 比例 → 百分比（0.62 → 62），以及它的补数（0.62 → 38，"剩余未回补部分"）。
    // 补数不是新信息，是同一事实的另一种说法；不放进白名单会让模型每次
    // 说"还剩 38%"都被整条判废，属过度收紧。
    final abs = n.abs();
    if (abs < 1) {
      out.add(n * 100);
      out.add((n * 100).roundToDouble());
      out.add(100 - n * 100);
      out.add((100 - n * 100).roundToDouble());
    }
    if (abs < 0.01) {
      // 资金费率这类极小值：0.00031 → 0.031（百分数）。
      out.add(n * 1000);
    }
    // 大数按万/亿缩放（412000000 → 41200（万）/ 4.12（亿））。
    if (abs >= 10000) {
      out.add(n / 10000);
      out.add(n / 100000000);
    }
    if (abs >= 100) {
      out.add(n / 100);
    }
  }

  static String _format(double v) {
    if (v == v.roundToDouble()) return v.toStringAsFixed(0);
    return v.toString();
  }
}
