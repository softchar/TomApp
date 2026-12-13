/// 策略晋升闸门（纯计算，零 I/O，无 Flutter 依赖）。
///
/// 把 `trading-signal-validation` 技能里的 promotion gate 固化成代码：
/// 输入是任何回测导出的 JSON，输出是逐门 PASS / FAIL / **UNVERIFIED** 和一行结论。
///
/// 设计上最重要的一条：**缺少证据的门判 UNVERIFIED，绝不当成 PASS**。
/// 这是这套工具唯一能防止「只看一张期望值表就上架」的机制。
library;

/// 单道门的判定。
enum GateVerdict {
  /// 通过。
  pass,

  /// 不通过（有数字支撑）。
  fail,

  /// 没跑 / 输入里没有这项证据。**不等于通过**。
  unverified,
}

/// 总体结论。
enum OverallVerdict {
  /// 六道门全过，可以作为买入类提醒（仍需 kill criteria）。
  shippable,

  /// 只能作为「观察提醒」上架。由止损测试单独锁死（per §5）。
  observeOnly,

  /// 有门没跑：补齐证据前不下结论。
  needsMoreEvidence,

  /// 有门明确失败。
  blocked,
}

class GateCheck {
  /// 门编号（G0..G11），与技能文档的章节顺序一致。
  final String id;
  final String title;
  final GateVerdict verdict;

  /// 带具体数字的一句话说明（报告里逐行打印）。
  final String detail;

  const GateCheck({
    required this.id,
    required this.title,
    required this.verdict,
    required this.detail,
  });

  String get verdictLabel {
    switch (verdict) {
      case GateVerdict.pass:
        return 'PASS';
      case GateVerdict.fail:
        return 'FAIL';
      case GateVerdict.unverified:
        return 'UNVERIFIED';
    }
  }
}

class GateReport {
  final List<GateCheck> checks;
  final OverallVerdict overall;

  /// 一行结论，点名决定性的那一道门。
  final String headline;

  const GateReport({
    required this.checks,
    required this.overall,
    required this.headline,
  });

  List<GateCheck> get failures =>
      checks.where((c) => c.verdict == GateVerdict.fail).toList();

  List<GateCheck> get unverified =>
      checks.where((c) => c.verdict == GateVerdict.unverified).toList();

  String get overallLabel {
    switch (overall) {
      case OverallVerdict.shippable:
        return '可上架（买入类仍需 kill criteria）';
      case OverallVerdict.observeOnly:
        return '仅观察提醒（止损测试锁死）';
      case OverallVerdict.needsMoreEvidence:
        return '证据不足，不下结论';
      case OverallVerdict.blocked:
        return '阻断';
    }
  }

  /// 退出码约定：0 可上架 / 1 观察或证据不足 / 2 阻断。
  int get exitCode {
    switch (overall) {
      case OverallVerdict.shippable:
        return 0;
      case OverallVerdict.observeOnly:
      case OverallVerdict.needsMoreEvidence:
        return 1;
      case OverallVerdict.blocked:
        return 2;
    }
  }

  String toMarkdown({String title = '策略晋升闸门报告'}) {
    final buffer = StringBuffer()
      ..writeln('# $title')
      ..writeln()
      ..writeln('**结论：$overallLabel** —— $headline')
      ..writeln()
      ..writeln('| 门 | 判定 | 说明 |')
      ..writeln('|---|---|---|');
    for (final c in checks) {
      buffer.writeln('| ${c.id} ${c.title} | **${c.verdictLabel}** | ${c.detail} |');
    }
    if (unverified.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('未验证的门（**不得当作通过**）：'
            '${unverified.map((c) => c.id).join('、')}');
    }
    if (failures.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('失败的门：${failures.map((c) => c.id).join('、')}');
    }
    return buffer.toString();
  }
}

// ── 输入模型 ────────────────────────────────────────────────

/// 某一组统计量（每笔净 R 的口径）。
class RStats {
  final int n;
  final double meanR;
  final double medianR;
  final double winRate;

  /// 最差单笔（净 R，负数）。
  final double? worstR;

  /// 最好 5 笔占总盈亏的比例（0-1）。
  final double? best5Share;

  /// 剔除最好 5 笔后的均值（净 R）。
  final double? meanWithoutBest5;

  const RStats({
    required this.n,
    required this.meanR,
    required this.medianR,
    required this.winRate,
    this.worstR,
    this.best5Share,
    this.meanWithoutBest5,
  });

  static RStats? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final m = raw.cast<String, dynamic>();
    final n = _int(m['n']);
    final mean = _double(m['meanR']);
    final median = _double(m['medianR']);
    final win = _double(m['winRate']);
    if (n == null || mean == null || median == null || win == null) {
      return null;
    }
    return RStats(
      n: n,
      meanR: mean,
      medianR: median,
      winRate: win,
      worstR: _double(m['worstR']),
      best5Share: _double(m['best5Share']),
      meanWithoutBest5: _double(m['meanWithoutBest5']),
    );
  }
}

/// 邻域网格的一个格子。
class GridCell {
  final Map<String, num> params;
  final double meanR;
  final double medianR;
  final int n;

  const GridCell({
    required this.params,
    required this.meanR,
    required this.medianR,
    required this.n,
  });

  static GridCell? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final m = raw.cast<String, dynamic>();
    final paramsRaw = m['params'];
    if (paramsRaw is! Map) return null;
    final mean = _double(m['meanR']);
    final median = _double(m['medianR']);
    if (mean == null || median == null) return null;
    return GridCell(
      params: paramsRaw.map((k, v) => MapEntry(k.toString(), (v as num))),
      meanR: mean,
      medianR: median,
      n: _int(m['n']) ?? 0,
    );
  }
}

/// 止损测试的三档结果。
class StopVariant {
  final double meanR;
  final double medianR;
  final double winRate;

  /// 被止损掉的比例（0-1）。
  final double stoppedShare;

  const StopVariant({
    required this.meanR,
    required this.medianR,
    required this.winRate,
    required this.stoppedShare,
  });

  static StopVariant? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final m = raw.cast<String, dynamic>();
    final mean = _double(m['meanR']);
    final median = _double(m['medianR']);
    final win = _double(m['winRate']);
    final stopped = _double(m['stoppedShare']);
    if (mean == null || median == null || win == null || stopped == null) {
      return null;
    }
    return StopVariant(
      meanR: mean,
      medianR: median,
      winRate: win,
      stoppedShare: stopped,
    );
  }
}

class StopTest {
  /// 持有到固定时限（不设止损）。
  final StopVariant bare;

  /// 用户真会下的止损：事件根 2×ATR(14)。
  final StopVariant atr2;

  /// 灾难止损：MAE 10 分位。
  final StopVariant disaster;

  const StopTest({
    required this.bare,
    required this.atr2,
    required this.disaster,
  });

  static StopTest? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final m = raw.cast<String, dynamic>();
    final bare = StopVariant.fromJson(m['bare']);
    final atr2 = StopVariant.fromJson(m['atr2']);
    final disaster = StopVariant.fromJson(m['disaster']);
    if (bare == null || atr2 == null || disaster == null) return null;
    return StopTest(bare: bare, atr2: atr2, disaster: disaster);
  }
}

class FilterTest {
  final String name;
  final double fullDeltaR;
  final double? latestYearDeltaR;

  /// 该过滤器是否是策略的必要组成。
  /// 非必需且为负 → 删掉即可（不阻断）；必需且为负 → 策略本身站不住（阻断）。
  final bool required;

  const FilterTest({
    required this.name,
    required this.fullDeltaR,
    this.latestYearDeltaR,
    this.required = false,
  });

  static FilterTest? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final m = raw.cast<String, dynamic>();
    final delta = _double(m['fullDeltaR']);
    if (delta == null) return null;
    return FilterTest(
      name: (m['name'] ?? '').toString(),
      fullDeltaR: delta,
      latestYearDeltaR: _double(m['latestYearDeltaR']),
      required: m['required'] == true,
    );
  }
}

/// 闸门输入。全部来自外部 JSON——这个库不跑回测、不碰网络。
class GateInput {
  /// 全样本净 R 统计（含成本）。
  final RStats? overall;

  /// 上一轮报告的头条数字，用于 G0 复现检查。
  final RStats? previousRound;

  /// G0 允许的绝对误差（默认 1e-9 = 要求逐位一致）。
  final double reproductionTolerance;

  /// 参数网格（G1）。每个轴至少要有 3 个取值才能判「两侧都 ≤ 0」。
  final List<GridCell> grid;

  /// 当前选中的参数组合（G1）。
  final Map<String, num> chosenParams;

  /// 存活偏差参数（G2）：m = 均值优势（小数），H = 退市折价（0.80 或 1.00）。
  final double? survivorshipMean;
  final double? survivorshipHaircut;

  /// 可接受的退市比例上界（工程假设）。
  final double? plausibleDelistingLo;
  final double? plausibleDelistingHi;

  /// 样本内「90 天内跌 80% 且仍上市」的比例（G2 的锚）。
  final double? inSampleAnchor80;

  /// 候选过滤器（G3）。
  final List<FilterTest> filters;

  /// 止损测试（G4）。
  final StopTest? stopTest;

  /// 最近 12 个月单独重测（G5）。
  final RStats? latestYear;
  final double? latestYearMaxDrawdownPct;
  final int? latestYearLongestLosingStreak;

  /// 样本内/样本外（G7）。
  final RStats? inSample;
  final RStats? outOfSample;

  /// 随机入场对照，每轮一个均值 R（G8）。
  final List<double> controlMeans;

  /// 成本是否已计入回测（G9）。
  /// `null` = 输入里没写（UNVERIFIED）；`false` = 明确没计入（FAIL）。
  final bool? costApplied;

  /// 不计成本的名义均值（用于展示成本缺口）。
  final double? grossMeanR;

  /// 多重检验计数（G10）。
  final int? variantsTried;
  final double? smallestP;

  /// 数据来源（G11）：`venueArchive` / `proxy` / `live` / null。
  final String? datasetProvenance;

  const GateInput({
    this.overall,
    this.previousRound,
    this.reproductionTolerance = 1e-9,
    this.grid = const [],
    this.chosenParams = const {},
    this.survivorshipMean,
    this.survivorshipHaircut,
    this.plausibleDelistingLo,
    this.plausibleDelistingHi,
    this.inSampleAnchor80,
    this.filters = const [],
    this.stopTest,
    this.latestYear,
    this.latestYearMaxDrawdownPct,
    this.latestYearLongestLosingStreak,
    this.inSample,
    this.outOfSample,
    this.controlMeans = const [],
    this.costApplied,
    this.grossMeanR,
    this.variantsTried,
    this.smallestP,
    this.datasetProvenance,
  });

  static GateInput fromJson(Map<String, dynamic> json) {
    final overall =
        RStats.fromJson(json['overall']) ?? RStats.fromJson(json['trades']);
    return GateInput(
      overall: overall,
      previousRound: RStats.fromJson(json['previousRound']),
      reproductionTolerance:
          _double(json['reproductionTolerance']) ?? 1e-9,
      grid: _list(json['grid']).map(GridCell.fromJson).whereType<GridCell>().toList(),
      chosenParams: json['chosenParams'] is Map
          ? (json['chosenParams'] as Map)
              .map((k, v) => MapEntry(k.toString(), v as num))
          : const {},
      survivorshipMean: _double(json['survivorshipMean']),
      survivorshipHaircut: _double(json['survivorshipHaircut']),
      plausibleDelistingLo: _double(json['plausibleDelistingLo']),
      plausibleDelistingHi: _double(json['plausibleDelistingHi']),
      inSampleAnchor80: _double(json['inSampleAnchor80']),
      filters: _list(json['filters'])
          .map(FilterTest.fromJson)
          .whereType<FilterTest>()
          .toList(),
      stopTest: StopTest.fromJson(json['stopTest']),
      latestYear: RStats.fromJson(json['latestYear']),
      latestYearMaxDrawdownPct: _double(json['latestYearMaxDrawdownPct']),
      latestYearLongestLosingStreak: _int(json['latestYearLongestLosingStreak']),
      inSample: RStats.fromJson(json['inSample']),
      outOfSample: RStats.fromJson(json['outOfSample']),
      controlMeans: _list(json['controlMeans'])
          .whereType<num>()
          .map((e) => e.toDouble())
          .toList(),
      costApplied: json.containsKey('costApplied')
          ? json['costApplied'] == true
          : null,
      grossMeanR: _double(json['grossMeanR']),
      variantsTried: _int(json['variantsTried']),
      smallestP: _double(json['smallestP']),
      datasetProvenance:
          json['datasetProvenance'] == null ? null : '${json['datasetProvenance']}',
    );
  }
}

// ── 闸门 ────────────────────────────────────────────────────

class PromotionGate {
  /// 集中度阈值：最好 5 笔占比超过这个值判「彩票」。
  static const double concentrationLimit = 0.50;

  /// 随机入场对照的显著性水平。
  static const double controlAlpha = 0.05;

  /// 多重检验的基准 α（Bonferroni 分子）。
  static const double familyAlpha = 0.05;

  /// 样本外均值至少要达到样本内的这个比例。
  static const double oosRetentionFloor = 0.50;

  /// 止损测试的四个判定量。
  static const double stopWinRateTolerance = 0.10;
  static const double stopStoppedShareFloor = 0.40;

  static GateReport evaluate(GateInput input) {
    final checks = <GateCheck>[
      _g0Reproduce(input),
      _g1Neighbourhood(input),
      _g2Survivorship(input),
      _g3Filters(input),
      _g4StopTest(input),
      _g5LatestYear(input),
      _g6Concentration(input),
      _g7OutOfSample(input),
      _g8Control(input),
      _g9Costs(input),
      _g10Multiplicity(input),
      _g11Provenance(input),
    ];
    return GateReport(
      checks: checks,
      overall: _overall(checks),
      headline: _headline(checks),
    );
  }

  // G0 ─ 先复现上一轮，否则后面每个 delta 都在测量你的管线。
  static GateCheck _g0Reproduce(GateInput input) {
    const id = 'G0';
    const title = '复现上一轮';
    final prev = input.previousRound;
    final now = input.overall;
    if (prev == null || now == null) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '没有上一轮头条数字或本轮统计，无法复现',
      );
    }
    final tol = input.reproductionTolerance;
    final dMean = (now.meanR - prev.meanR).abs();
    final dMedian = (now.medianR - prev.medianR).abs();
    final sameN = now.n == prev.n;
    final ok = sameN && dMean <= tol && dMedian <= tol;
    return GateCheck(
      id: id,
      title: title,
      verdict: ok ? GateVerdict.pass : GateVerdict.fail,
      detail: '上一轮 n=${prev.n} mean=${_r(prev.meanR)} median=${_r(prev.medianR)}；'
          '本轮 n=${now.n} mean=${_r(now.meanR)} median=${_r(now.medianR)}'
          '（差 ${_r(dMean)} / ${_r(dMedian)}，容差 ${tol.toStringAsExponential(0)}）',
    );
  }

  // G1 ─ 邻域：只有两侧邻居都 ≤ 0 才是「刀尖上的一点」。
  static GateCheck _g1Neighbourhood(GateInput input) {
    const id = 'G1';
    const title = '邻域 / 刀尖';
    if (input.grid.isEmpty || input.chosenParams.isEmpty) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '没有参数网格或未指定选中参数',
      );
    }
    final axes = <String, List<num>>{};
    for (final cell in input.grid) {
      for (final e in cell.params.entries) {
        final list = axes.putIfAbsent(e.key, () => <num>[]);
        if (!list.contains(e.value)) list.add(e.value);
      }
    }

    final knifeEdges = <String>[];
    var evaluatedAxes = 0;
    final notes = <String>[];
    for (final axis in axes.entries) {
      final chosen = input.chosenParams[axis.key];
      if (chosen == null) continue;
      final values = List<num>.from(axis.value)..sort();
      final idx = values.indexOf(chosen);
      if (idx < 0) continue;
      final lower = idx > 0 ? values[idx - 1] : null;
      final upper = idx < values.length - 1 ? values[idx + 1] : null;
      if (lower == null || upper == null) continue;
      evaluatedAxes++;

      final lowerCell = _cellAt(input.grid, axis.key, lower, input.chosenParams);
      final upperCell = _cellAt(input.grid, axis.key, upper, input.chosenParams);
      if (lowerCell == null || upperCell == null) continue;
      notes.add('${axis.key}=$chosen 邻域 '
          '($lower:${_r(lowerCell.meanR)} / $upper:${_r(upperCell.meanR)})');
      if (lowerCell.meanR <= 0 && upperCell.meanR <= 0) {
        knifeEdges.add(axis.key);
      }
    }

    if (evaluatedAxes == 0) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '每个轴都缺少一侧邻居，无法判断是否为刀尖（至少需要 3 个取值）',
      );
    }
    if (knifeEdges.isNotEmpty) {
      return GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.fail,
        detail: '轴 ${knifeEdges.join("、")} 两侧邻居均 ≤ 0 → 拟合点；${notes.join('；')}',
      );
    }
    return GateCheck(
      id: id,
      title: title,
      verdict: GateVerdict.pass,
      detail: '${notes.join('；')} → 至少一侧为正，属边界而非刀尖',
    );
  }

  // G2 ─ 存活偏差容忍度：X* = m / (m + H)。
  static GateCheck _g2Survivorship(GateInput input) {
    const id = 'G2';
    const title = '存活偏差 X*';
    final m = input.survivorshipMean ?? input.overall?.meanR;
    final h = input.survivorshipHaircut;
    if (m == null || h == null || h <= 0) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '缺少均值优势 m 或退市折价 H',
      );
    }
    if (m <= 0) {
      return GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.fail,
        detail: '均值优势 m=${_r(m)} ≤ 0，X* 无意义，期望值本身不成立',
      );
    }
    final xStar = m / (m + h);
    final hi = input.plausibleDelistingHi;
    final lo = input.plausibleDelistingLo;
    final anchor = input.inSampleAnchor80;
    final anchorText =
        anchor == null ? '（样本内锚未提供）' : '，样本内 ≥80% 亏损占比 ${_pct(anchor)}';
    if (hi == null || lo == null) {
      return GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: 'X*=${_pct(xStar)}$anchorText，但没给合理的退市比例区间',
      );
    }
    final ok = xStar > hi;
    return GateCheck(
      id: id,
      title: title,
      verdict: ok ? GateVerdict.pass : GateVerdict.fail,
      detail: 'X*=${_pct(xStar)}（m=${_r(m)}，H=${h.toStringAsFixed(2)}）'
          '$anchorText；工程区间 ${_pct(lo)}–${_pct(hi)} → '
          '${ok ? "有余量" : "落在退市区间内，期望值没有余量，别引用头条均值"}',
    );
  }

  // G3 ─ 每加一个过滤器都必须改善；负增益的过滤器要删除。
  // 只有「必需过滤器为负」才是策略本身的问题（阻断）。
  static GateCheck _g3Filters(GateInput input) {
    const id = 'G3';
    const title = '过滤器增益';
    if (input.filters.isEmpty) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '没有过滤器测试记录',
      );
    }
    final negative =
        input.filters.where((f) => f.fullDeltaR <= 0).toList();
    final blocking = negative.where((f) => f.required).toList();
    final text = input.filters
        .map((f) => '${f.name}: 全样本 ${_r(f.fullDeltaR)}'
            '${f.latestYearDeltaR == null ? "" : " / 近一年 ${_r(f.latestYearDeltaR!)}"}'
            '${f.required ? "（必需）" : ""}')
        .join('；');
    if (blocking.isNotEmpty) {
      return GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.fail,
        detail: '$text → 必需过滤器 ${blocking.map((b) => b.name).join("、")} '
            '成本为负，策略本身站不住',
      );
    }
    if (negative.isNotEmpty) {
      return GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.pass,
        detail: '$text → 建议删除：${negative.map((b) => b.name).join("、")}'
            '（非必需，删掉即可，不影响结论）',
      );
    }
    return GateCheck(
      id: id,
      title: title,
      verdict: GateVerdict.pass,
      detail: text,
    );
  }

  // G4 ─ 止损测试决定「观察」还是「可买」。
  static GateCheck _g4StopTest(GateInput input) {
    const id = 'G4';
    const title = '止损测试';
    final st = input.stopTest;
    if (st == null) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '没有三档止损对比（bare / 2×ATR / 灾难止损）',
      );
    }
    final winDrop = st.bare.winRate - st.atr2.winRate;
    final flattening = st.atr2.meanR <= st.bare.meanR;
    final isLottery = st.atr2.medianR < 0 &&
        flattening &&
        winDrop >= stopWinRateTolerance &&
        st.atr2.stoppedShare >= stopStoppedShareFloor;
    final detail = '不设止损 mean=${_r(st.bare.meanR)} median=${_r(st.bare.medianR)} '
        'win=${_pct(st.bare.winRate)}；'
        '2×ATR mean=${_r(st.atr2.meanR)} median=${_r(st.atr2.medianR)} '
        'win=${_pct(st.atr2.winRate)} 被止损 ${_pct(st.atr2.stoppedShare)}；'
        '灾难止损 mean=${_r(st.disaster.meanR)} median=${_r(st.disaster.medianR)}';
    if (isLottery) {
      return GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.fail,
        detail: '$detail → 均值被压平、中位转负、胜率掉 ${_pct(winDrop)}、'
            '止损掉 ${_pct(st.atr2.stoppedShare)}：伪装成边缘的彩票，只能观察',
      );
    }
    return GateCheck(
      id: id,
      title: title,
      verdict: GateVerdict.pass,
      detail: detail,
    );
  }

  // G5 ─ 最近 12 个月单独重测。
  static GateCheck _g5LatestYear(GateInput input) {
    const id = 'G5';
    const title = '最近一年重测';
    final ly = input.latestYear;
    if (ly == null) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '没有最近 12 个月单独重测',
      );
    }
    final dd = input.latestYearMaxDrawdownPct;
    final streak = input.latestYearLongestLosingStreak;
    final extra = '${dd == null ? "" : "，最大回撤 ${dd.toStringAsFixed(1)}pp"}'
        '${streak == null ? "" : "，最长连亏 $streak 笔"}';
    final ok = ly.meanR > 0 && ly.medianR > 0;
    return GateCheck(
      id: id,
      title: title,
      verdict: ok ? GateVerdict.pass : GateVerdict.fail,
      detail: 'n=${ly.n} mean=${_r(ly.meanR)} median=${_r(ly.medianR)} '
          'win=${_pct(ly.winRate)}$extra'
          '${ok ? "" : " → 均值与中位不同号，属制度依赖的尾部"}',
    );
  }

  // G6 ─ 集中度：最好 5 笔占多少。
  static GateCheck _g6Concentration(GateInput input) {
    const id = 'G6';
    const title = '集中度';
    final stats = input.overall;
    if (stats == null || stats.best5Share == null) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '没有最好 5 笔占比 / 剔除后均值',
      );
    }
    final share = stats.best5Share!;
    final without = stats.meanWithoutBest5;
    final ok = share < concentrationLimit && (without == null || without > 0);
    return GateCheck(
      id: id,
      title: title,
      verdict: ok ? GateVerdict.pass : GateVerdict.fail,
      detail: '最好 5 笔占 ${_pct(share)}（阈值 ${_pct(concentrationLimit)}）'
          '${without == null ? "" : "，剔除后均值 ${_r(without)}"}',
    );
  }

  // G7 ─ 样本外，且必须保留样本内的一半以上。
  static GateCheck _g7OutOfSample(GateInput input) {
    const id = 'G7';
    const title = '样本外';
    final is_ = input.inSample;
    final oos = input.outOfSample;
    if (is_ == null || oos == null) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '没有 60/40 样本内/样本外拆分结果',
      );
    }
    final floor = is_.meanR * oosRetentionFloor;
    final ok = oos.meanR > 0 && oos.meanR >= floor;
    return GateCheck(
      id: id,
      title: title,
      verdict: ok ? GateVerdict.pass : GateVerdict.fail,
      detail: '样本内 n=${is_.n} mean=${_r(is_.meanR)}；'
          '样本外 n=${oos.n} mean=${_r(oos.meanR)} median=${_r(oos.medianR)}'
          '（要求 > 0 且 ≥ 样本内的 ${_pct(oosRetentionFloor)}=${_r(floor)}）',
    );
  }

  // G8 ─ 随机入场对照。
  static GateCheck _g8Control(GateInput input) {
    const id = 'G8';
    const title = '随机入场对照';
    final signal = input.overall?.meanR;
    if (signal == null || input.controlMeans.isEmpty) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '没有随机入场对照组（需要几百轮同宇宙、同持有期的均值）',
      );
    }
    final sorted = List<double>.from(input.controlMeans)..sort();
    final p = sorted.where((v) => v >= signal).length / sorted.length;
    final p95 = _percentile(sorted, 0.95);
    final ok = p <= controlAlpha;
    return GateCheck(
      id: id,
      title: title,
      verdict: ok ? GateVerdict.pass : GateVerdict.fail,
      detail: '信号均值 ${_r(signal)}；对照 ${sorted.length} 轮，'
          '中位 ${_r(_percentile(sorted, 0.5))}、P95 ${_r(p95)}；'
          '经验 p=${p.toStringAsFixed(3)}（阈值 $controlAlpha）',
    );
  }

  // G9 ─ 成本必须内建。
  static GateCheck _g9Costs(GateInput input) {
    const id = 'G9';
    const title = '成本内建';
    final applied = input.costApplied;
    if (applied == null) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '输入未声明是否计入成本（costApplied 缺失）',
      );
    }
    if (!applied) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.fail,
        detail: '回测明确未计入手续费/滑点/资金费率——这个结果不能用于任何结论',
      );
    }
    final gross = input.grossMeanR;
    final net = input.overall?.meanR;
    final gap = (gross != null && net != null)
        ? '（毛 ${_r(gross)} → 净 ${_r(net)}，成本吃掉 ${_r(gross - net)}）'
        : '';
    return GateCheck(
      id: id,
      title: title,
      verdict: GateVerdict.pass,
      detail: '成本已计入$gap',
    );
  }

  // G10 ─ 多重检验：α 必须按尝试过的变体数收紧。
  static GateCheck _g10Multiplicity(GateInput input) {
    const id = 'G10';
    const title = '多重检验';
    final variants = input.variantsTried;
    final p = input.smallestP;
    if (variants == null || p == null) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '没有记录尝试过的变体数与最小 p（搜索空间本身就是结果的一部分）',
      );
    }
    final threshold = familyAlpha / variants;
    final ok = p <= threshold;
    return GateCheck(
      id: id,
      title: title,
      verdict: ok ? GateVerdict.pass : GateVerdict.fail,
      detail: '尝试 $variants 个变体 → Bonferroni 阈值 ${threshold.toStringAsExponential(2)}；'
          '最小 p=${p.toStringAsExponential(2)} → ${ok ? "通过" : "未通过（应表述为无可证明优势）"}',
    );
  }

  // G11 ─ 数据来源：代理数据只能产生假设，不能给结论。
  static GateCheck _g11Provenance(GateInput input) {
    const id = 'G11';
    const title = '数据来源';
    final p = input.datasetProvenance;
    if (p == null || p.isEmpty) {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.unverified,
        detail: '未标注数据来源（venueArchive / proxy / live）',
      );
    }
    if (p == 'venueArchive') {
      return const GateCheck(
        id: id,
        title: title,
        verdict: GateVerdict.pass,
        detail: '使用交易所自己的历史归档',
      );
    }
    return GateCheck(
      id: id,
      title: title,
      verdict: GateVerdict.unverified,
      detail: '来源 "$p"：只能用来产生假设，必须在目标交易所自有归档上重跑后才能下结论',
    );
  }

  // ── 汇总 ──────────────────────────────────────────────────

  static OverallVerdict _overall(List<GateCheck> checks) {
    final fails = checks.where((c) => c.verdict == GateVerdict.fail).toList();
    final unverified =
        checks.where((c) => c.verdict == GateVerdict.unverified).toList();
    if (fails.isEmpty) {
      return unverified.isEmpty
          ? OverallVerdict.shippable
          : OverallVerdict.needsMoreEvidence;
    }
    // 只有止损测试这一道失败 → 按技能 §5，降级为观察提醒而不是作废。
    if (fails.length == 1 && fails.first.id == 'G4') {
      return OverallVerdict.observeOnly;
    }
    return OverallVerdict.blocked;
  }

  static String _headline(List<GateCheck> checks) {
    final fails = checks.where((c) => c.verdict == GateVerdict.fail).toList();
    final unverified =
        checks.where((c) => c.verdict == GateVerdict.unverified).toList();
    if (fails.isNotEmpty) {
      final names = fails.map((c) => '${c.id} ${c.title}').join('、');
      if (fails.length == 1 && fails.first.id == 'G4') {
        return '仅观察提醒：$names 失败（止损测试锁死了买入类上架）';
      }
      return '阻断：$names 未通过';
    }
    if (unverified.isNotEmpty) {
      return '证据不足：${unverified.map((c) => c.id).join('、')} 没有跑，补齐前不下结论';
    }
    return '六道门全过（仍需写下 kill criteria 才可上架）';
  }

  // ── 小工具 ────────────────────────────────────────────────

  static GridCell? _cellAt(
    List<GridCell> grid,
    String axis,
    num value,
    Map<String, num> chosen,
  ) {
    for (final cell in grid) {
      if (cell.params[axis] != value) continue;
      // 其它轴的取值必须与选中组合一致
      var matches = true;
      for (final e in chosen.entries) {
        if (e.key == axis) continue;
        if (cell.params.containsKey(e.key) && cell.params[e.key] != e.value) {
          matches = false;
          break;
        }
      }
      if (matches) return cell;
    }
    return null;
  }

  static double _percentile(List<double> sorted, double q) {
    if (sorted.isEmpty) return 0;
    if (sorted.length == 1) return sorted.first;
    final pos = (sorted.length - 1) * q;
    final lo = pos.floor();
    final hi = pos.ceil();
    if (lo == hi) return sorted[lo];
    final w = pos - lo;
    return sorted[lo] * (1 - w) + sorted[hi] * w;
  }

  static String _r(double v) => '${v >= 0 ? "+" : ""}${v.toStringAsFixed(3)}R';
  static String _pct(double v) => '${(v * 100).toStringAsFixed(1)}%';
}

// ── 顶层 JSON 取值工具（供输入模型使用）──────────────────────

double? _double(Object? v) => v is num ? v.toDouble() : null;
int? _int(Object? v) => v is num ? v.toInt() : null;
List<Object?> _list(Object? v) => v is List ? v : const [];
