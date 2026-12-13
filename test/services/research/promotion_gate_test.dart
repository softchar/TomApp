import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tomapp/services/research/promotion_gate.dart';

GateInput _input(Map<String, dynamic> json) => GateInput.fromJson(json);

GateCheck _check(GateReport r, String id) =>
    r.checks.firstWhere((c) => c.id == id);

/// 一份能全部通过的输入（用 `copyWith` 做单门破坏）。
Map<String, dynamic> _baseJson() => {
      'datasetProvenance': 'venueArchive',
      'costApplied': true,
      'grossMeanR': 0.19,
      'overall': {
        'n': 180,
        'meanR': 0.12,
        'medianR': 0.05,
        'winRate': 0.58,
        'best5Share': 0.42,
        'meanWithoutBest5': 0.05,
      },
      'previousRound': {'n': 180, 'meanR': 0.12, 'medianR': 0.05, 'winRate': 0.58},
      'grid': [
        {'params': {'p': 6, 'h': 12}, 'meanR': 0.07, 'medianR': 0.02, 'n': 400},
        {'params': {'p': 8, 'h': 12}, 'meanR': 0.12, 'medianR': 0.05, 'n': 180},
        {'params': {'p': 10, 'h': 12}, 'meanR': 0.08, 'medianR': 0.02, 'n': 90},
        {'params': {'p': 8, 'h': 6}, 'meanR': 0.06, 'medianR': 0.01, 'n': 180},
        {'params': {'p': 8, 'h': 24}, 'meanR': 0.10, 'medianR': 0.03, 'n': 176},
      ],
      'chosenParams': {'p': 8, 'h': 12},
      'survivorshipMean': 0.12,
      'survivorshipHaircut': 0.8,
      'inSampleAnchor80': 0.043,
      'plausibleDelistingLo': 0.02,
      'plausibleDelistingHi': 0.10,
      'filters': [
        {'name': '剔除大票', 'fullDeltaR': 0.011, 'latestYearDeltaR': 0.009},
      ],
      'stopTest': {
        'bare': {'meanR': 0.12, 'medianR': 0.05, 'winRate': 0.58, 'stoppedShare': 0},
        'atr2': {'meanR': 0.11, 'medianR': 0.04, 'winRate': 0.55, 'stoppedShare': 0.35},
        'disaster': {'meanR': 0.10, 'medianR': 0.03, 'winRate': 0.53, 'stoppedShare': 0.1},
      },
      'latestYear': {'n': 62, 'meanR': 0.09, 'medianR': 0.03, 'winRate': 0.56},
      'inSample': {'n': 108, 'meanR': 0.15, 'medianR': 0.06, 'winRate': 0.6},
      'outOfSample': {'n': 72, 'meanR': 0.085, 'medianR': 0.03, 'winRate': 0.55},
      'controlMeans': [
        0.002, -0.011, 0.006, -0.005, 0.009, -0.019, 0.003, 0.013, -0.007,
        0.001, -0.014, 0.010, 0.004, -0.002, 0.008, -0.018, 0.011, 0.002,
        -0.006, 0.005, -0.010, 0.007, 0.001, -0.013, 0.012, 0.005, -0.004,
        0.002, 0.009, -0.016
      ],
      'variantsTried': 10,
      'smallestP': 0.002,
    };

void main() {
  group('PromotionGate 总体结论', () {
    test('全门的输入 → shippable / 退出码 0', () {
      final report = PromotionGate.evaluate(_input(_baseJson()));
      expect(report.overall, OverallVerdict.shippable,
          reason: report.toMarkdown());
      expect(report.exitCode, 0);
      expect(report.failures, isEmpty);
      expect(report.unverified, isEmpty);
    });

    test('只有 G4（止损测试）失败 → observeOnly / 退出码 1', () {
      final json = _baseJson()
        ..['stopTest'] = {
          'bare': {'meanR': 0.12, 'medianR': 0.05, 'winRate': 0.58, 'stoppedShare': 0},
          'atr2': {'meanR': 0.041, 'medianR': -0.018, 'winRate': 0.44, 'stoppedShare': 0.55},
          'disaster': {'meanR': 0.093, 'medianR': 0.031, 'winRate': 0.52, 'stoppedShare': 0.12},
        };
      final report = PromotionGate.evaluate(_input(json));
      expect(report.overall, OverallVerdict.observeOnly, reason: report.toMarkdown());
      expect(report.exitCode, 1);
      expect(report.headline, contains('G4'));
      expect(report.headline, contains('观察'));
    });

    test('G4 之外还有别的门失败 → blocked / 退出码 2', () {
      final json = _baseJson()
        ..['outOfSample'] = {'n': 72, 'meanR': -0.01, 'medianR': -0.02, 'winRate': 0.44}
        ..['stopTest'] = {
          'bare': {'meanR': 0.12, 'medianR': 0.05, 'winRate': 0.58, 'stoppedShare': 0},
          'atr2': {'meanR': 0.03, 'medianR': -0.02, 'winRate': 0.42, 'stoppedShare': 0.6},
          'disaster': {'meanR': 0.09, 'medianR': 0.03, 'winRate': 0.52, 'stoppedShare': 0.1},
        };
      final report = PromotionGate.evaluate(_input(json));
      expect(report.overall, OverallVerdict.blocked);
      expect(report.exitCode, 2);
    });

    test('空输入 → 全部 UNVERIFIED，不得是 shippable', () {
      final report = PromotionGate.evaluate(_input(const {}));
      expect(report.checks.length, 12);
      expect(report.overall, isNot(OverallVerdict.shippable));
      expect(report.unverified.length, greaterThanOrEqualTo(10));
    });
  });

  group('逐门判定', () {
    test('G0 数字不一致 → fail', () {
      final json = _baseJson()
        ..['previousRound'] = {'n': 180, 'meanR': 0.11, 'medianR': 0.05, 'winRate': 0.58};
      expect(_check(PromotionGate.evaluate(_input(json)), 'G0').verdict,
          GateVerdict.fail);
    });

    test('G1 两侧邻居都 ≤ 0 → 刀尖 fail', () {
      final json = _baseJson()
        ..['grid'] = [
          {'params': {'p': 6, 'h': 12}, 'meanR': -0.01, 'medianR': -0.02, 'n': 400},
          {'params': {'p': 8, 'h': 12}, 'meanR': 0.12, 'medianR': 0.05, 'n': 180},
          {'params': {'p': 10, 'h': 12}, 'meanR': -0.02, 'medianR': -0.03, 'n': 90},
        ];
      final check = _check(PromotionGate.evaluate(_input(json)), 'G1');
      expect(check.verdict, GateVerdict.fail);
      expect(check.detail, contains('拟合点'));
    });

    test('G1 只有一侧为负 → 边界，pass', () {
      final json = _baseJson()
        ..['grid'] = [
          {'params': {'p': 6, 'h': 12}, 'meanR': 0.07, 'medianR': 0.02, 'n': 400},
          {'params': {'p': 8, 'h': 12}, 'meanR': 0.12, 'medianR': 0.05, 'n': 180},
          {'params': {'p': 10, 'h': 12}, 'meanR': -0.02, 'medianR': -0.03, 'n': 90},
        ];
      final check = _check(PromotionGate.evaluate(_input(json)), 'G1');
      expect(check.verdict, GateVerdict.pass);
      expect(check.detail, contains('边界'));
    });

    test('G1 每个轴都缺一侧邻居 → unverified', () {
      final json = _baseJson()
        ..['grid'] = [
          {'params': {'p': 8, 'h': 12}, 'meanR': 0.12, 'medianR': 0.05, 'n': 180},
        ];
      expect(_check(PromotionGate.evaluate(_input(json)), 'G1').verdict,
          GateVerdict.unverified);
    });

    test('G2 X* = m/(m+H)，落入退市区间 → fail', () {
      // m=0.049, H=0.8 → X* = 5.77%，区间 2%–10%
      final json = _baseJson()
        ..['survivorshipMean'] = 0.049
        ..['overall'] = {
          'n': 120,
          'meanR': 0.049,
          'medianR': 0.004,
          'winRate': 0.51,
          'best5Share': 0.42,
          'meanWithoutBest5': 0.05,
        }
        ..['previousRound'] = {'n': 120, 'meanR': 0.049, 'medianR': 0.004, 'winRate': 0.51};
      final check = _check(PromotionGate.evaluate(_input(json)), 'G2');
      expect(check.verdict, GateVerdict.fail);
      expect(check.detail, contains('5.8%'));
      expect(check.detail, contains('没有余量'));
    });

    test('G2 均值 ≤ 0 → fail（X* 无意义）', () {
      final json = _baseJson()
        ..['survivorshipMean'] = -0.01;
      final check = _check(PromotionGate.evaluate(_input(json)), 'G2');
      expect(check.verdict, GateVerdict.fail);
    });

    test('G3 非必需过滤器为负 → pass 但要求删除', () {
      final json = _baseJson()
        ..['filters'] = [
          {'name': 'funding z', 'fullDeltaR': -0.004},
        ];
      final check = _check(PromotionGate.evaluate(_input(json)), 'G3');
      expect(check.verdict, GateVerdict.pass);
      expect(check.detail, contains('建议删除'));
    });

    test('G3 必需过滤器为负 → fail', () {
      final json = _baseJson()
        ..['filters'] = [
          {'name': 'funding z', 'fullDeltaR': -0.004, 'required': true},
        ];
      expect(_check(PromotionGate.evaluate(_input(json)), 'G3').verdict,
          GateVerdict.fail);
    });

    test('G5 均值正、中位负 → fail（制度依赖）', () {
      final json = _baseJson()
        ..['latestYear'] = {'n': 62, 'meanR': 0.03, 'medianR': -0.01, 'winRate': 0.47};
      final check = _check(PromotionGate.evaluate(_input(json)), 'G5');
      expect(check.verdict, GateVerdict.fail);
      expect(check.detail, contains('制度依赖'));
    });

    test('G6 最好 5 笔占比高 → fail', () {
      final json = _baseJson()
        ..['overall'] = {
          'n': 120,
          'meanR': 0.049,
          'medianR': 0.004,
          'winRate': 0.51,
          'best5Share': 0.87,
          'meanWithoutBest5': -0.004,
        };
      expect(_check(PromotionGate.evaluate(_input(json)), 'G6').verdict,
          GateVerdict.fail);
    });

    test('G7 样本外保留不足一半 → fail', () {
      final json = _baseJson()
        ..['outOfSample'] = {'n': 72, 'meanR': 0.05, 'medianR': 0.01, 'winRate': 0.51};
      // IS 0.15 → 要求 ≥ 0.075
      expect(_check(PromotionGate.evaluate(_input(json)), 'G7').verdict,
          GateVerdict.fail);
    });

    test('G8 信号低于所有对照 → p=1 → fail', () {
      final json = _baseJson()
        ..['controlMeans'] = [0.2, 0.3, 0.4]
        ..['overall'] = {
          'n': 180,
          'meanR': 0.12,
          'medianR': 0.05,
          'winRate': 0.58,
          'best5Share': 0.42,
          'meanWithoutBest5': 0.05,
        };
      final check = _check(PromotionGate.evaluate(_input(json)), 'G8');
      expect(check.verdict, GateVerdict.fail);
      expect(check.detail, contains('p=1.000'));
    });

    test('G9 明确未计成本 → fail；缺字段 → unverified', () {
      final noCost = _baseJson()..['costApplied'] = false;
      expect(_check(PromotionGate.evaluate(_input(noCost)), 'G9').verdict,
          GateVerdict.fail);

      final missing = _baseJson()..remove('costApplied');
      expect(_check(PromotionGate.evaluate(_input(missing)), 'G9').verdict,
          GateVerdict.unverified);
    });

    test('G10 Bonferroni 阈值按变体数收紧', () {
      // variants=96 → 阈值 5.2e-4；p=0.004 不通过
      final json = _baseJson()
        ..['variantsTried'] = 96
        ..['smallestP'] = 0.004;
      final check = _check(PromotionGate.evaluate(_input(json)), 'G10');
      expect(check.verdict, GateVerdict.fail);
      expect(check.detail, contains('96'));
    });

    test('G11 代理数据 → unverified（只能产生假设）', () {
      final json = _baseJson()..['datasetProvenance'] = 'proxy';
      final check = _check(PromotionGate.evaluate(_input(json)), 'G11');
      expect(check.verdict, GateVerdict.unverified);
      expect(check.detail, contains('只能用来产生假设'));
    });
  });

  group('报告输出', () {
    test('markdown 含全部门与结论，且未验证门单独列出', () {
      final json = _baseJson()..remove('stopTest');
      final report = PromotionGate.evaluate(_input(json));
      final md = report.toMarkdown(title: 'T');
      expect(md, contains('# T'));
      for (var i = 0; i <= 11; i++) {
        expect(md, contains('| G$i '), reason: 'G$i 缺失');
      }
      expect(md, contains('未验证的门'));
      expect(md, contains(report.overallLabel));
    });

    test('两份示例输入给出预期结论（防止示例悄悄漂移）', () {
      final observe = jsonDecode(
              File('tool/examples/gate_observe_only.json').readAsStringSync())
          as Map<String, dynamic>;
      expect(PromotionGate.evaluate(_input(observe)).overall,
          OverallVerdict.observeOnly);

      final blocked = jsonDecode(
              File('tool/examples/gate_blocked.json').readAsStringSync())
          as Map<String, dynamic>;
      expect(PromotionGate.evaluate(_input(blocked)).overall,
          OverallVerdict.blocked);
    });
  });
}
