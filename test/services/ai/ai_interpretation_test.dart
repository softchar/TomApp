import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/ai/ai_interpretation.dart';

import 'ai_test_fixtures.dart';

void main() {
  group('AiInterpretationParser', () {
    test('带代码块围栏的合法输出能解析', () {
      final result = AiInterpretationParser.parse(validModelOutput);
      expect(result.isOk, isTrue, reason: result.userMessage);
      final value = result.value!;
      expect(value.summary, contains('ETHUSDT'));
      expect(value.evidenceFor.length, 2);
      expect(value.evidenceAgainst.length, 2);
      expect(value.invalidation, contains('3044.10'));
      expect(value.unknownNotes.length, 1);
    });

    test('前后有多余文字也能提取 JSON 主体', () {
      final raw = '好的，以下是结果：\n${validModelOutput.replaceAll('```json', '').replaceAll('```', '')}\n以上。';
      final result = AiInterpretationParser.parse(raw);
      expect(result.isOk, isTrue, reason: result.userMessage);
    });

    test('evidence_against 为空 → 视为失败（红线）', () {
      final raw = jsonEncode({
        'summary': '有内容',
        'evidence_for': ['a'],
        'evidence_against': <String>[],
        'invalidation': '跌破 3044.10',
      });
      final result = AiInterpretationParser.parse(raw);
      expect(result.isOk, isFalse);
      expect(result.failure, AiParseFailure.emptyAgainstEvidence);
    });

    test('缺 invalidation → missingField', () {
      final raw = jsonEncode({
        'summary': '有内容',
        'evidence_for': ['a'],
        'evidence_against': ['b'],
      });
      final result = AiInterpretationParser.parse(raw);
      expect(result.failure, AiParseFailure.missingField);
      expect(result.detail, 'invalidation');
    });

    test('evidence_for 类型错误 → wrongType', () {
      final raw = jsonEncode({
        'summary': '有内容',
        'evidence_for': '不是数组',
        'evidence_against': ['b'],
        'invalidation': '跌破 3044.10',
      });
      expect(AiInterpretationParser.parse(raw).failure,
          AiParseFailure.wrongType);
    });

    test('summary 为空 → emptySummary', () {
      final raw = jsonEncode({
        'summary': '   ',
        'evidence_for': ['a'],
        'evidence_against': ['b'],
        'invalidation': '跌破 3044.10',
      });
      expect(
          AiInterpretationParser.parse(raw).failure, AiParseFailure.emptySummary);
    });

    test('出现方向性建议 → directionalAdvice', () {
      final raw = jsonEncode({
        'summary': '可以考虑做多该标的',
        'evidence_for': ['a'],
        'evidence_against': ['b'],
        'invalidation': '跌破 3044.10',
      });
      final result = AiInterpretationParser.parse(raw);
      expect(result.failure, AiParseFailure.directionalAdvice);
    });

    test('"多头"这类状态描述不算方向性建议', () {
      final raw = jsonEncode({
        'summary': '大户多空比偏高，多头拥挤',
        'evidence_for': ['a'],
        'evidence_against': ['b'],
        'invalidation': '跌破 3044.10',
      });
      expect(AiInterpretationParser.parse(raw).isOk, isTrue);
    });

    test('完全不是 JSON → notJson', () {
      expect(AiInterpretationParser.parse('我今天不想输出 JSON').failure,
          AiParseFailure.notJson);
    });

    test('unknown_notes 缺失不致命', () {
      final raw = jsonEncode({
        'summary': '有内容',
        'evidence_for': ['a'],
        'evidence_against': ['b'],
        'invalidation': '跌破 3044.10',
      });
      final result = AiInterpretationParser.parse(raw);
      expect(result.isOk, isTrue);
      expect(result.value!.unknownNotes, isEmpty);
    });
  });

  group('AiAnalysisRecord 序列化', () {
    test('往返一致', () {
      final result = AiInterpretationParser.parse(validModelOutput);
      final record = AiAnalysisRecord(
        interpretation: result.value!,
        model: 'deepseek-flash',
        promptTokens: 1642,
        completionTokens: 210,
        generatedAt: DateTime.utc(2026, 12, 13, 8, 16),
      );
      final restored =
          AiAnalysisRecord.fromJson(jsonDecode(jsonEncode(record.toJson())));
      expect(restored, isNotNull);
      expect(restored!.interpretation.summary, record.interpretation.summary);
      expect(restored.interpretation.evidenceAgainst.length, 2);
      expect(restored.promptTokens, 1642);
      expect(restored.generatedAt.toUtc(), record.generatedAt.toUtc());
    });
  });
}
