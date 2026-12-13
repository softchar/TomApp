import 'dart:convert';
import 'dart:io';

import 'package:tomapp/services/research/promotion_gate.dart';

/// 策略晋升闸门 CLI。
///
/// 用法：
///   dart run tool/promotion_gate.dart <gate-input.json> [--out report.md]
///
/// 退出码：0 可上架 / 1 观察或证据不足 / 2 阻断。
///
/// 输入 schema 见 docs/promotion-gate.md。这个工具**不跑回测、不联网**：
/// 它只负责把回测导出的数字按闸门逐条判定，并拒绝把「没跑」当成「通过」。
void main(List<String> args) {
  final positional = args.where((a) => !a.startsWith('-')).toList();
  if (positional.isEmpty) {
    stderr.writeln('用法: dart run tool/promotion_gate.dart <gate-input.json> '
        '[--out report.md]');
    exit(64);
  }
  final inputPath = positional.first;
  String? outPath;
  final outIndex = args.indexOf('--out');
  if (outIndex >= 0 && outIndex + 1 < args.length) {
    outPath = args[outIndex + 1];
  }

  final file = File(inputPath);
  if (!file.existsSync()) {
    stderr.writeln('找不到输入文件: $inputPath');
    exit(66);
  }

  late final Map<String, dynamic> json;
  try {
    json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  } catch (e) {
    stderr.writeln('输入不是合法 JSON: $e');
    exit(65);
  }

  final title = (json['title'] ?? '策略晋升闸门报告').toString();
  final report = PromotionGate.evaluate(GateInput.fromJson(json));
  final markdown = report.toMarkdown(title: title);

  stdout.writeln(markdown);
  if (outPath != null) {
    File(outPath).writeAsStringSync(markdown);
    stdout.writeln('已写入 $outPath');
  }
  exit(report.exitCode);
}
