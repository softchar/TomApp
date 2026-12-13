import 'dart:convert';

import 'ai_signal_context.dart';

/// 一次请求的两段文本。
class AiPrompt {
  final String system;
  final String user;

  const AiPrompt({required this.system, required this.user});
}

/// 把结构化信号拼成 prompt（纯函数，零 I/O）。
///
/// 三条设计约束：
/// 1. **只喂算好的数字**，不喂原始 K 线全量，模型不做计算；
/// 2. **输出结构固定**（JSON 对象 + 5 个键），可程序化校验；
/// 3. **版本号进缓存键**，改 prompt 不会命中旧结果。
class AiPromptBuilder {
  /// prompt 版本。任何会改变输出语义的改动都必须 +1（使旧缓存失效）。
  static const int version = 1;

  /// 红线段落：不给方向、不给价格预测、不给仓位。
  /// 单独抽出来是为了让测试能直接断言这些句子存在。
  static const String safetyRules = '''
硬性规则（违反即视为无效输出）：
1. 只能使用【输入】里出现过的数字。禁止计算新数字、禁止四舍五入出输入中不存在的值、禁止补充任何外部行情或新闻。
2. 禁止给出价格预测、目标价、方向判断、仓位建议、杠杆建议、买入/卖出/做多/做空建议。
3. 每条证据都必须写明它来自哪个字段名（字段名照抄输入中的 key）。
4. evidence_against（反向证据）必须至少 1 条：任何信号都存在相反方向的证据，找不到就写"输入字段未显示明确反向信号，但样本仅 40 根 K 线，形态可能失效"，不要留空。
5. 无法从输入判断的，写进 unknown_notes，不要猜。''';

  /// 输出契约。字段名与 [AiInterpretation] 一一对应。
  static const String outputContract = '''
只输出一个 JSON 对象，不要 markdown 代码块、不要任何解释性前后缀：
{
  "summary": "一到两句话说清发生了什么（必须引用具体数字与周期）",
  "evidence_for": ["支持该信号成立的证据，2-4 条，每条注明字段名与数值"],
  "evidence_against": ["反方向的证据或该信号的脆弱点，1-3 条，每条注明字段名与数值"],
  "invalidation": "一句话，可验证的失效条件（跌破/站回哪个价位，或多少根 K 线内未兑现）",
  "unknown_notes": ["输入中没有、但读者容易误以为有的信息"]
}''';

  /// 反弹信号的字段字典。让模型不要自己猜字段含义。
  static const Map<String, String> _reboundDictionary = {
    'dropMagnitude': '下跌段幅度，单位是 ATR 倍数（如 2.53 = 2.53 倍 ATR），越大跌得越狠',
    'recoveryRatio': '回补比例，0-1 的比例（如 0.62 = 已收复跌幅的 62%），越大反弹越强',
    'speed': '回补所用 K 线根数，越小反弹越快',
    'score': '反弹强度综合分 0-100（越高越强）',
    'deadCatRiskScore': '死猫反弹（假反弹）风险分 0-100（越高越可能是假反弹）',
    'entryPrice': '信号确认 K 线的收盘价',
    'swingLowPrice': '下跌段最低价，通常作为参考止损位',
    'swingHighPrice': '下跌段起点最高价',
    'fundingRate': '当期资金费率（如 0.00031 = 0.031%），正数多头付费',
    'fundingHoursToNext': '距下次资金费率结算的小时数',
    'topLongShortAccountRatio': '大户账户多空人数比（>1 多头人多）',
    'volumeRatio': '信号 K 线成交量 / 前 20 根均量（>1 放量）',
    'rsi': 'RSI 值 0-100',
    'atr': 'ATR 绝对值（价格单位）',
    'barsSinceDropEnd': '自下跌段低点以来已过的 K 线根数',
  };

  /// 规则 R（4h 放量异动观察提醒）的字段字典。
  ///
  /// 口径来自 `research/pump-rule-final.md`：规则 R 只做**观察提醒**，
  /// 不构成买入信号。因此字典里刻意不出现"胜率/期望收益"暗示。
  static const Map<String, String> _ruleRDictionary = {
    'move': '事件根（4h）涨幅，0-1 比例（0.1291 = +12.91%）',
    'volumeRatio': '本根成交量 / 前 20 根均量，≥3 才算放量异动',
    'prior20': '事件根之前 20 根累计涨幅，0-1 比例（0.083 = +8.3%）',
    'liqUsdt': '前 30 天日均成交额（USDT），规则要求 < 5 亿才纳入观察',
    'entry': '事件根收盘价',
    'stopPrice': '灾难止损参考位（入场 × 0.83，来自实测 MAE 10 分位）',
    'targetPrice': '48h 目标参考位（入场 × 1.11，来自 MFE 中位）',
    'barsSinceEvent': '事件根之后已收的 4h 根数',
    'lastClose': '最近一根已收盘 4h 的收盘价',
    'pctSinceEntry': '最近收盘相对入场价的变化比例（0.05 = 已高于入场 5%）',
  };

  /// 构建 prompt。
  static AiPrompt build(AiSignalContext ctx) {
    final dictionary = _dictionaryFor(ctx);
    final buffer = StringBuffer();
    buffer.writeln(_systemPrompt(ctx, dictionary));
    return AiPrompt(
      system: buffer.toString(),
      user: _userPayload(ctx),
    );
  }

  static String _systemPrompt(
    AiSignalContext ctx,
    Map<String, String> dictionary,
  ) {
    final dictLines = dictionary.entries
        .where((e) => ctx.metrics.containsKey(e.key))
        .map((e) => '- ${e.key}：${e.value}')
        .join('\n');
    return '''
你是加密永续合约的「信号解读器」，不是交易顾问。你的唯一职责是把已经算好的结构化信号翻译成人能读懂的话，并给出可验证的失效条件。

你只做三件事：
(1) 说明发生了什么（用输入里的数字，说清周期与幅度）；
(2) 列出支持与反对该信号成立的证据；
(3) 给出可验证的失效条件。

$safetyRules

字段字典（只解释本信号实际出现的字段）：
${dictLines.isEmpty ? '（本信号无字段字典，按 metrics 的 key 字面理解）' : dictLines}

$outputContract''';
  }

  static String _userPayload(AiSignalContext ctx) {
    final bars = ctx.bars
        .map((b) => b.toCompactList())
        .toList(growable: false);
    final payload = StringBuffer()
      ..writeln('【输入】')
      ..writeln(jsonEncode(ctx.toPromptJson()))
      ..writeln()
      ..writeln(
          '【最近 ${bars.length} 根已收盘 K 线（升序，格式 [开盘时间ms, 开, 高, 低, 收, 量]）】')
      ..writeln(jsonEncode(bars))
      ..writeln()
      ..writeln('请按约定输出 JSON。');
    return payload.toString();
  }

  static Map<String, String> _dictionaryFor(AiSignalContext ctx) {
    switch (ctx.kind) {
      case 'rebound':
        return _reboundDictionary;
      case 'ruleR':
        return _ruleRDictionary;
      default:
        return const {};
    }
  }
}
