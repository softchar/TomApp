# 策略晋升闸门（可执行版）

把一个候选策略/假设从「回测数字好看」推进到「可以给用户看」，中间隔着十二道门。
这个仓库把它们固化成了代码，而不是某份文档里的约定：

- 库：`lib/services/research/promotion_gate.dart`（纯计算，零 I/O，无 Flutter 依赖）
- CLI：`tool/promotion_gate.dart`
- 示例输入：`tool/examples/gate_observe_only.json`、`tool/examples/gate_blocked.json`

口径来源：`trading-signal-validation` 技能的 `references/promotion-gate.md`
与 `references/robustness-battery.md`。

## 为什么要有它

最初的动机不是「自动化」，是**防自我说服**。回测最容易骗人的地方不是算错，是选择性引用：
只看期望值表、不看邻域网格、不记多个变体、把代理数据当目标数据。
所以工具的第一条设计约束是：

> **缺少证据的门判 `UNVERIFIED`，绝不当成 `PASS`。**

第二条是结论只能落在四种之一，其中 `observeOnly` 是给「止损测试过不去」留的专用出口：

| 结论 | 含义 | 退出码 |
|---|---|---|
| `shippable` | 十二道门全过（仍需写下 kill criteria） | 0 |
| `observeOnly` | **只有** G4 止损测试失败 → 只能做观察提醒 | 1 |
| `needsMoreEvidence` | 有门没跑，补齐前不下结论 | 1 |
| `blocked` | 有门明确失败（或 G4 + 别的门一起失败） | 2 |

## 用法

```bash
dart run tool/promotion_gate.dart tool/examples/gate_observe_only.json
dart run tool/promotion_gate.dart my-run.json --out report.md
```

示例真实输出（`gate_observe_only.json`）：

```
**结论：仅观察提醒（止损测试锁死）** —— 仅观察提醒：G4 止损测试 失败（止损测试锁死了买入类上架）
| G4 止损测试 | **FAIL** | 不设止损 mean=+0.120R median=+0.050R win=58.0%；
  2×ATR mean=+0.041R median=-0.018R win=44.0% 被止损 55.0%；…
  → 均值被压平、中位转负、胜率掉 14.0%、止损掉 55.0%：伪装成边缘的彩票，只能观察 |
```

## 输入 schema

全部字段可选，但**不存在 = UNVERIFIED**。数字单位统一为「每笔净 R」（已扣成本）。

| 字段 | 门 | 说明 |
|---|---|---|
| `overall` (或 `trades`) | — | `{n, meanR, medianR, winRate, worstR?, best5Share?, meanWithoutBest5?}` |
| `previousRound` + `reproductionTolerance` | G0 | 上一轮头条数字；默认要求逐位一致（1e-9） |
| `grid[]` + `chosenParams` | G1 | 每格 `{params:{轴:值}, meanR, medianR, n}`；**每个轴至少 3 个取值**才能判刀尖 |
| `survivorshipMean` / `survivorshipHaircut` / `plausibleDelistingLo/Hi` / `inSampleAnchor80` | G2 | `X* = m/(m+H)`，与工程区间比较 |
| `filters[]` | G3 | `{name, fullDeltaR, latestYearDeltaR?, required?}` |
| `stopTest` | G4 | `{bare, atr2, disaster}`，每档 `{meanR, medianR, winRate, stoppedShare}` |
| `latestYear` + `latestYearMaxDrawdownPct` + `latestYearLongestLosingStreak` | G5 | 最近 12 个月单独重测 |
| `overall.best5Share` / `overall.meanWithoutBest5` | G6 | 集中度 |
| `inSample` / `outOfSample` | G7 | 样本外均值须 > 0 且 ≥ 样本内的一半 |
| `controlMeans[]` | G8 | 随机入场对照，每轮一个均值；经验 p = 高于信号的轮数占比 |
| `costApplied` / `grossMeanR` | G9 | `false` = 明确没计成本 → FAIL；缺字段 → UNVERIFIED |
| `variantsTried` / `smallestP` | G10 | Bonferroni 阈值 = 0.05 / variantsTried |
| `datasetProvenance` | G11 | `venueArchive` 才算过；`proxy`/`live` 只能产生假设 |

## 十二道门在判什么

| 门 | 判定规则（代码里的常数） |
|---|---|
| G0 复现上一轮 | n/mean/median 与上一轮在容差内一致；不一致 → 后面每个 delta 都在测量管线 |
| G1 邻域 | 逐轴取选中值的左右邻居：**两侧都 ≤ 0** 才是拟合点（FAIL）；一侧塌是边界（PASS）；每个轴都缺邻居 → UNVERIFIED |
| G2 存活偏差 | `X* = m/(m+H)`；`X* > plausibleDelistingHi` 才算有余量 |
| G3 过滤器 | 负增益且 `required` → FAIL；负增益非必需 → PASS 但要求删除 |
| G4 止损测试 | `atr2.medianR < 0` 且均值被压平 且 胜率掉 ≥10pp 且 被止损 ≥40% → 彩票，FAIL |
| G5 最近一年 | mean > 0 **且** median > 0（均值正/中位负 = 制度依赖的尾部） |
| G6 集中度 | `best5Share < 50%` 且剔除最好 5 笔后均值 > 0 |
| G7 样本外 | `oos.meanR > 0` 且 `>= is.meanR × 50%` |
| G8 随机对照 | 经验 p ≤ 0.05 |
| G9 成本 | 必须显式声明已计入 |
| G10 多重检验 | `smallestP <= 0.05 / variantsTried` |
| G11 数据来源 | 只有 `venueArchive` 通过 |

## 和研究副驾（AI）怎么配合

这条链是 AI 在量化里唯一被反复验证有效的用法（Man Group AlphaGPT 的三角色流程）：

```
AI 提假设（可检验的一句话）
  → AI 写 Dart 回测，接 BacktestEngine / walk_forward
  → 导出 gate-input.json（overall / is-oos / grid / stopTest / filters / 变体计数）
  → dart run tool/promotion_gate.dart gate-input.json
  → 只有 SHIPPABLE 才允许把结论写进 App 的信号逻辑
```

三条纪律必须一起执行，否则闸门会被绕过：

1. **AI 产出的每个假设都要记进 `variantsTried`**。不记，G10 的阈值就是假的。
2. **AI 写的回测必须走同一个 `BacktestEngine`**，否则 G0 复现检查失去意义（两套引擎的数字天然不同）。
3. **闸门输出直接进报告**，不允许人工转录（`--out` 就是为此）。手工抄表是错行的主要来源。

## 已知限制（别把它当证明）

- 它**只判定**，不计算：`controlMeans`、`grid`、`stopTest` 都要由回测侧产出。工具不知道你跑没跑，只知道你报没报。
- 单位是 R。若原始研究是「百分比收益」，转换假设（1R = 止损距离）必须写进报告，否则跨研究比较无意义。
- G1 需要每个轴 ≥3 个取值；只给选中格会得到 UNVERIFIED——这是故意的。
- `reproductionTolerance` 默认 1e-9：改过数据口径后必然 FAIL，这正是 G0 的用途。

## 验证

`flutter test test/services/research/promotion_gate_test.dart` —— 21 个用例，覆盖
每道门的 PASS/FAIL/UNVERIFIED 三条路径、四种总体结论的优先级、markdown 输出，
以及两份示例输入必须给出预期结论（防止示例悄悄漂移）。
