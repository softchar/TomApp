# 代码库审计（2026-12-13）

**范围**：`lib/` 120 个文件 / 26,790 行（不含生成代码）。全部结论附 `file:line` 证据。
**方法**：静态扫描（引用计数、定时器/监听/触达尺寸统计）+ 关键路径阅读 + 真机观察。
**不含**：需要改产品决策的部分（例如是否上架、是否保留调试页）。

---

## 0. 一句话结论

这个项目的**架构纪律其实很好**（只有 5 处 `context.watch`、4 处 `MediaQuery`、80 处 `kDebugMode` 门控、纯函数核心可测），
真正的问题集中在三处：**① 页面生命周期管理（tab 切换销毁重建）② 后台/定时器没有暂停机制 ③ 死代码与被白算的指标**。
UI 层的问题是**一致性**（颜色/字号/价格格式/触摸目标各自为政），不是结构。

---

## P0 · 性能与电量（有明确浪费）

### P0-1 切换 tab 会销毁并重建整页，导致「反弹」每次重新全市场扫描

- `lib/screens/main_navigation.dart:69-74`：每个 tab 用 `KeyedSubtree(key: ValueKey(_currentIndex))` 构建，
  **新的 key ⇒ 旧页面被 dispose、新页面从零 initState**。
- `main_navigation.dart:27`：`_builtPages` 只写不读（声明「懒加载」的字段其实是死代码）。
- 后果：离开「反弹」页 → `ReboundDashboardScreen.dispose()` 停扫描器；再回来 → 重新建扫描器、
  重新拉 400 个合约、日志里又从「第 0 轮 · 首轮约 40-50s」开始。用户看到的是**每次回到这一页都要等近一分钟**。
  其余 5 个页面的滚动位置、展开状态同样每次丢失。

**改法**：`IndexedStack` 保活 + **可见性门控**（页面收到 `isActive` 才启动轮询/WS）。
只保活不加门控会更糟——6 套轮询同时跑，电量翻倍。
成本：~1 天；收益：首屏等待消失 + 滚动状态保留。

### P0-2 全库没有任何 App 生命周期处理

- `grep AppLifecycleState|WidgetsBindingObserver lib` → **0 处**。
- 但立即执行且在跑的定时器有：`market_overview_provider.dart:265`（30s）、
  `rebound_alert_service.dart:194`（20s 重评）、`rebound_market_scanner.dart:153`（60s 全市场）、
  `funding_rate_provider.dart:73`、`exchange_info_service.dart:253`、`contract_sync_service.dart:62`。
- 后果：App 切到后台，主 isolate 的这些定时器照跑（后台 isolate 另有一套）。MIUI 上这是被判定「耗电后台」的典型特征。

**改法**：`WidgetsBindingObserver.didChangeAppLifecycleState` → `paused` 时逐个 `pause()`，
`resumed` 时恢复并**立即补一次**（而不是等下一个周期）。成本：~半天。

### P0-3 后台 isolate 每 5 秒写一行 logcat，且每分钟重建对象

- `lib/main.dart:172`：`debugPrint('🔧 callbackDispatcher: 定时器触发 #${timer.tick}')` —— **release 下 `debugPrint` 仍会输出**，
  5 秒一条 = 约 1.7 万行/天，占 I/O 与 logcat 环形缓冲。
- `lib/main.dart:184-193`：每 60 秒 `PumpAnalyticsService(...)` + `RepositoryFactory.create()` 各新建一次。

**改法**：`if (kDebugMode)` 包裹；analytics/repository 提到循环外复用。成本：~15 分钟。

### P0-4 MACD 每根 K 线都算一遍，但从没被渲染

- `lib/providers/kline_provider.dart:138`：`_macdData = _indicators.calculateMACD(_klineData)`（500 根）。
- 唯一消费者 `lib/widgets/macd_chart_widget.dart` **引用数 0**（死文件）。
- 后果：每次进入/切换周期都白算一遍 MACD（含 EMA/DEA 递推 + List 分配），千级元素。

**改法**：先删计算（要 MACD 时再加回）。成本：10 分钟；收益：K 线切换路径少一次 O(n) 计算与分配。

### P0-5 首页对同一个接口有两套拉取源

- `market_overview_provider.dart:265` 自带 30s 轮询；`home_screen.dart:27` init 又 `refresh()`、`:106` 下拉刷新又调一次。
- 该接口是 `/fapi/v1/ticker/24hr`（全市场，weight 40）。重复拉取不致命但纯浪费。

**改法**：把 provider 的轮询改成「有订阅者才跑」（或在 P0-2 的可见性门控里统一管）。

---

## P1 · UI 与可用性（一致性问题）

### P1-1 触摸目标普遍小于 48dp

| 位置 | 尺寸 | 说明 |
|---|---|---|
| `rebound_dashboard_screen.dart:899-904` | 30×30 / 视觉 20 | 信号行 ✨ 入口 |
| `rebound_dashboard_screen.dart:935-936` | 36×36 | 评分徽章 |
| `kline_symbol_chips.dart`（新增） | ~32 高 | 顶部合约标签 |
| `home_screen.dart:325` | 宽 32 | 排行徽章 |

Android 可点区域建议 ≥48dp；现在这些在窄屏上容易点错。**视觉不用变大，把 `hitTest` 区域撑到 44-48 即可**
（`Behavior: opaque` + 外层 `SizedBox`）。成本：半天，收益：误触率直降。

### P1-2 图表刻度字号 9-10sp

- `grep fontSize: [6-9]|fontSize: 10 lib` → 10 处（价格轴、时间轴、标签）。
- 在 1080p / 420dpi 上 10sp ≈ 26px 物理像素，实际观感偏小；横屏分屏更糟。

**改法**：轴文字 ≥11sp，或做「紧凑/舒适」两档。成本：1 小时。

### P1-3 语义色不统一：跌用青绿、涨用红，但 `AppColors.success` 是金色

- `theme_provider.dart:35`：`success = 0xFFF59E0B`（金）；`:37 destructive = 0xFFEF4444`（红）。
- `kline_screen.dart:174/322/337` 又硬编码 `0xFF26a69a` 表示跌。
- 全库硬编码颜色 **52 处**。同一个「跌」在不同页面可能是青绿、也可能是灰色。

**改法**：`AppColors` 补 `up/down/neutral` 三个语义色并存到主题，把 52 处收敛。成本：半天。

### P1-4 价格格式化 31 处各自为政

- `grep toStringAsFixed(2|4|8) lib/screens lib/widgets` → 31 处。
- 典型后果：0.00001234 这类币在固定 2 位的地方显示成 `0.00`。
- 项目里已有正确实现：`RuleRMessage.formatPrice(price, tickSize:)`（按 tickSize 推小数位）。

**改法**：抽 `PriceFormatter`（tickSize 优先 + 量级兜底），替换 31 处。成本：半天。

### P1-5 空/加载/错误三态在 10 个屏幕各写一遍

- `CircularProgressIndicator` 出现在 14 处、10 个屏幕文件；`kline_skeleton.dart`（现成骨架屏，shimmer 实现）**引用数 0**。
- 建议抽 `AsyncStateView<T>(loading/empty/error/data)`，顺带把骨架屏用起来。成本：1 天。

### P1-6 屏幕内 81 处硬编码尺寸

`SizedBox(width: N)` 散落各屏。不急着全改，但**新增代码应走 `AppSpacing`**，否则以后改密度要改 81 处。

---

## P2 · 代码健康（可直接删）

### P2-1 四个无人引用的 widget 文件（合计约 600 行）

| 文件 | 行数 | 引用 |
|---|---|---|
| `lib/widgets/kline_chart_widget.dart` | 409 | 0（chen_kchart 版 K 线，已被 fl_chart 版取代） |
| `lib/widgets/macd_chart_widget.dart` | — | 0 |
| `lib/widgets/kline_skeleton.dart` | — | 0 |
| `lib/widgets/pump_item.dart` | — | 0 |

删掉它们连带可以移除 **两个依赖**：`flutter_chen_kchart`、`shimmer`
（`grep` 确认两者只被上述死文件引用）。收益：APK 体积 + 构建时间 + 依赖面。

### P2-2 死字段与不安全写法

- `main_navigation.dart:27` `_builtPages` 只写不读。
- `main_navigation.dart:165` 在 `dispose()` 里 `context.read<FundingRateProvider>()`（外面包了 try/catch 掩盖）。

### P2-3 超大文件（可维护性）

`rebound_dashboard_screen.dart` 1049 / `profile_screen.dart` 875 / `backtest_screen.dart` 844 /
`rule_r_scanner.dart` 739 / `main.dart` 735 / `promotion_gate.dart` 984。
其中 dashboard 里 6 段 `_build*` 可以按面板拆成独立 widget（信号列表 / 历史 / 日志 / 横幅），
拆完单文件能降到 400 行以内，且每块可单独 widget 测试。

---

## P3 · 可靠性

### P3-1 没有全局错误捕获

`grep FlutterError.onError|runZonedGuarded|PlatformDispatcher.onError` → **0 处**。
release 下 build 期异常只会打一条日志，用户侧表现为「界面某块白了」。建议加：
`FlutterError.onError` + `PlatformDispatcher.instance.onError` → 落本地文件（现成的 `docs/` 同级 cache 目录）+ 设置页可导出。

### P3-2 测试基线长期是红的

- 11 个失败用例自 `33da35d` 起一直存在（websocket 3 / pump_alert 2 / test_data_generator 1 / test_orchestrator 2 /
  technical_indicators 1 / trade_simulator 1 / widget_test 1），
  其中 5 个是**真实断言与实现不一致**，6 个是环境（无网/无插件）。
- `integration_test` 缺依赖导致 `flutter analyze` 恒有 2 条 error。
- 后果：任何人（包括 AI）说「全绿」都不可信，只能靠「与基线比」。

**改法**：环境类的加 `skip: '需要网络/插件'` 并注明；真实不一致的 5 个按实现口径修断言（它们本来就该失败）。
成本：半天；收益：把「测试通过」恢复成一个有意义信号。

### P3-3 历史表无保留策略

`PumpHistory` 只有 `save`/`findAll`，全库搜不到任何 `DELETE FROM PumpHistory` 或条数上限
（对比：`kline_cache` 有 TTL + 清理，`rule_r` 有 1000 条上限，`ai_cache` 有 40 条上限）。
长期使用后 DB 会单调增长。

**改法**：写入时按 `triggerTime` 保留最近 N 天/条（比如 30 天或 5 万条），与现有 pattern 一致。

---

## 快速收益清单（按 投入/收益 排序）

| # | 动作 | 成本 | 收益 |
|---|---|---|---|
| 1 | 删 4 个死 widget + 2 个依赖 | 15 min | APK 更小、依赖更少 |
| 2 | `debugPrint` 加 `kDebugMode` + 复用 analytics 实例 | 15 min | 后台不再刷 logcat |
| 3 | 删 MACD 计算 | 10 min | K 线切换少一次 O(n) |
| 4 | 触摸目标撑到 44-48dp | 0.5 d | 误触点减少 |
| 5 | 生命周期暂停定时器（P0-2） | 0.5 d | 后台耗电明显下降 |
| 6 | PumpHistory 保留策略 | 0.5 d | DB 不再无限增长 |
| 7 | 统一价格格式化（tickSize） | 0.5 d | 小价币不再显示 0.00 |
| 8 | tab 保活 + 可见性门控（P0-1） | 1 d | 回到「反弹」不用再等 40-50s |
| 9 | 三态视图抽公共组件 | 1 d | 10 个屏幕少 200+ 行重复 |
| 10 | 修 5 个真实断言失败的测试 + skip 6 个环境类 | 0.5 d | 「全绿」恢复可信 |

---

## 不建议动的部分（避免过度重构）

1. **不要换状态管理**。全库只有 5 处 `context.watch`、大量 `Selector`/`Consumer`，纪律良好；
   迁到 Riverpod/Bloc 是净负债。
2. **不要给 6 个 tab 全量 `IndexedStack` 且不做门控**——会同时跑 6 套定时器，电量比现在更差。
3. **不要换 K 线绘图库**。自绘 + `KlineViewport` 已经把「按可见数据自适应」这件事做实了。
4. **不要给所有屏幕加骨架屏**。只有「反弹」「首页」这种有明显首屏等待的页面值得，其余加起来是噪音。
