import 'dart:convert';

/// AI 解读的结构化结果。
///
/// 字段与 `AiPromptBuilder.outputContract` 严格一一对应；任何一项缺失都算
/// 解析失败（[evidenceAgainst] 为空同样算失败——信号永远有反向证据，
/// 空列表说明模型在偷懒而不是"真的没有"）。
class AiInterpretation {
  final String summary;
  final List<String> evidenceFor;
  final List<String> evidenceAgainst;
  final String invalidation;
  final List<String> unknownNotes;

  const AiInterpretation({
    required this.summary,
    required this.evidenceFor,
    required this.evidenceAgainst,
    required this.invalidation,
    this.unknownNotes = const [],
  });

  /// 参与幻觉检查的全部自由文本。
  String get allText => [
        summary,
        ...evidenceFor,
        ...evidenceAgainst,
        invalidation,
        ...unknownNotes,
      ].join('\n');

  Map<String, dynamic> toJson() => {
        'summary': summary,
        'evidence_for': evidenceFor,
        'evidence_against': evidenceAgainst,
        'invalidation': invalidation,
        'unknown_notes': unknownNotes,
      };

  static AiInterpretation fromJson(Map<String, dynamic> json) {
    List<String> strings(Object? v) => v is List
        ? v.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList()
        : const [];
    return AiInterpretation(
      summary: (json['summary'] ?? '').toString().trim(),
      evidenceFor: strings(json['evidence_for']),
      evidenceAgainst: strings(json['evidence_against']),
      invalidation: (json['invalidation'] ?? '').toString().trim(),
      unknownNotes: strings(json['unknown_notes']),
    );
  }
}

/// 解析失败的原因。分类而非 `bool`，是为了让上层决定"重试"还是"直接降级"。
enum AiParseFailure {
  /// 根本不是 JSON（含代码块围栏外的废话）。
  notJson,

  /// 缺必填键。
  missingField,

  /// 类型不对（如 evidence_for 是字符串而不是数组）。
  wrongType,

  /// summary 为空。
  emptySummary,

  /// evidence_against 为空——按红线段落视为失败。
  emptyAgainstEvidence,

  /// invalidation 为空。
  emptyInvalidation,

  /// 出现了方向性建议（买入/卖出/做多/做空/目标价…）。
  directionalAdvice,
}

class AiParseResult {
  final AiInterpretation? value;
  final AiParseFailure? failure;
  final String? detail;

  const AiParseResult.ok(AiInterpretation this.value)
      : failure = null,
        detail = null;

  const AiParseResult.fail(AiParseFailure this.failure, this.detail)
      : value = null;

  bool get isOk => value != null;

  String get userMessage {
    switch (failure) {
      case null:
        return '';
      case AiParseFailure.notJson:
        return 'AI 返回的不是合法 JSON';
      case AiParseFailure.missingField:
        return 'AI 返回缺少字段：$detail';
      case AiParseFailure.wrongType:
        return 'AI 返回字段类型错误：$detail';
      case AiParseFailure.emptySummary:
        return 'AI 返回的摘要为空';
      case AiParseFailure.emptyAgainstEvidence:
        return 'AI 未给出任何反向证据（按规范视为无效）';
      case AiParseFailure.emptyInvalidation:
        return 'AI 未给出失效条件';
      case AiParseFailure.directionalAdvice:
        return 'AI 输出含方向性建议，已拒绝：$detail';
    }
  }
}

/// 把模型原始输出解析成 [AiInterpretation]（纯函数）。
class AiInterpretationParser {
  /// 方向性建议关键词。「多头/空头」是状态描述不算违规，
  /// 「建议做多/买入/目标价」才算。
  static final RegExp _directional = RegExp(
    r'(建议|应该|可以|宜|立即|考虑)\s*(买入|卖出|做多|做空|开多|开空|加仓|减仓|抄底|追多)'
    r'|目标价|止盈位|止损设在',
  );

  static AiParseResult parse(String raw) {
    final jsonText = _extractJson(raw);
    if (jsonText == null) {
      return const AiParseResult.fail(AiParseFailure.notJson, '未找到 JSON 对象');
    }
    Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } on FormatException catch (e) {
      return AiParseResult.fail(AiParseFailure.notJson, e.message);
    }
    if (decoded is! Map) {
      return const AiParseResult.fail(AiParseFailure.notJson, '顶层不是对象');
    }
    final map = decoded.cast<String, dynamic>();

    final summary = map['summary'];
    if (summary is! String) {
      return const AiParseResult.fail(AiParseFailure.missingField, 'summary');
    }
    if (summary.trim().isEmpty) {
      return const AiParseResult.fail(AiParseFailure.emptySummary, null);
    }

    final forRaw = map['evidence_for'];
    if (forRaw is! List) {
      return const AiParseResult.fail(
          AiParseFailure.wrongType, 'evidence_for 应为数组');
    }
    final evidenceFor = forRaw
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);

    final againstRaw = map['evidence_against'];
    if (againstRaw is! List) {
      return const AiParseResult.fail(
          AiParseFailure.wrongType, 'evidence_against 应为数组');
    }
    final evidenceAgainst = againstRaw
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
    if (evidenceAgainst.isEmpty) {
      return const AiParseResult.fail(
          AiParseFailure.emptyAgainstEvidence, '列表为空');
    }

    final invalidation = map['invalidation'];
    if (invalidation is! String) {
      return const AiParseResult.fail(
          AiParseFailure.missingField, 'invalidation');
    }
    if (invalidation.trim().isEmpty) {
      return const AiParseResult.fail(AiParseFailure.emptyInvalidation, null);
    }

    final notesRaw = map['unknown_notes'];
    final unknownNotes = notesRaw is List
        ? notesRaw
            .map((e) => e.toString().trim())
            .where((e) => e.isNotEmpty)
            .toList(growable: false)
        : const <String>[];

    final interpretation = AiInterpretation(
      summary: summary.trim(),
      evidenceFor: evidenceFor,
      evidenceAgainst: evidenceAgainst,
      invalidation: invalidation.trim(),
      unknownNotes: unknownNotes,
    );

    final violation = _directional.firstMatch(interpretation.allText);
    if (violation != null) {
      return AiParseResult.fail(
          AiParseFailure.directionalAdvice, violation.group(0));
    }
    return AiParseResult.ok(interpretation);
  }

  /// 容错提取 JSON 主体：模型常把 JSON 包在 ```json 围栏里，或在前后加一句话。
  static String? _extractJson(String raw) {
    var text = raw.trim();
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(text);
    if (fence != null) {
      text = fence.group(1)!.trim();
    }
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    return text.substring(start, end + 1);
  }
}

/// 落库/缓存用的完整记录（内容 + 用量 + 元信息）。
class AiAnalysisRecord {
  final AiInterpretation interpretation;
  final String model;
  final int promptTokens;
  final int completionTokens;
  final DateTime generatedAt;

  const AiAnalysisRecord({
    required this.interpretation,
    required this.model,
    required this.promptTokens,
    required this.completionTokens,
    required this.generatedAt,
  });

  Map<String, dynamic> toJson() => {
        'interpretation': interpretation.toJson(),
        'model': model,
        'prompt_tokens': promptTokens,
        'completion_tokens': completionTokens,
        'generated_at': generatedAt.toUtc().toIso8601String(),
      };

  static AiAnalysisRecord? fromJson(Map<String, dynamic> json) {
    final raw = json['interpretation'];
    if (raw is! Map) return null;
    final generated = DateTime.tryParse(
        (json['generated_at'] ?? '').toString(),
      ) ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    return AiAnalysisRecord(
      interpretation: AiInterpretation.fromJson(raw.cast<String, dynamic>()),
      model: (json['model'] ?? '').toString(),
      promptTokens: (json['prompt_tokens'] as num?)?.toInt() ?? 0,
      completionTokens: (json['completion_tokens'] as num?)?.toInt() ?? 0,
      generatedAt: generated,
    );
  }
}
