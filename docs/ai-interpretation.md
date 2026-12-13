# AI 解读（已实现）

**状态**：P0–P3 已落地并验证（2026-12-13）。研究背景与外部证据见
`.planning/research/ai-contract-analysis-research.md`。

## 它做什么 / 不做什么

对一条**已算好的**反弹信号，让 LLM 输出四段结构化内容：

| 字段 | 内容 |
|---|---|
| `summary` | 一句话说清发生了什么（必须引用输入中的数字与周期） |
| `evidence_for` | 支持该信号成立的证据（每条注明字段名） |
| `evidence_against` | **反向证据（必填，空则整条作废）** |
| `invalidation` | 可验证的失效条件（哪个价位/多少根 K 线） |
| `unknown_notes` | 输入里没有、但读者容易误以为有的信息 |

**不做**：预测方向、给目标价、给仓位、给买入/卖出建议。这些在 prompt 里是硬性禁止项，
输出侧还有正则拦截（`AiParseFailure.directionalAdvice`）。

## 数据流

```
ReboundSignal
   ↓ ReboundAiContextLoader（2 次 REST：60 根 K 线 + 资金费率）
AiSignalContext（metrics + meta + 最近 40 根已收盘 K 线）
   ↓ AiPromptBuilder（纯函数，版本号进缓存键）
POST {baseUrl}/chat/completions（response_format=json_object）
   ↓ AiInterpretationParser（结构校验 + 方向性建议拦截）
   ↓ AiGroundingCheck（数字必须来自输入）
   ↓ AiCacheStore（同一根 K 线只算一次）
AiAnalysisOutcome → AiAnalysisProvider → 底部弹窗
```

任何一步失败都**返回带降级文案的结果**，不抛异常给 UI：云端不可用时展示
`AiFallbackFormatter` 生成的本地摘要（同一份摘要也是"零 AI 基线"）。

## 文件

```
lib/services/ai/
  ai_config.dart            配置值对象 + 费用估算
  ai_settings.dart          设置持久化（SharedPreferences）
  ai_client.dart            OpenAI 兼容客户端 + 失败分类
  ai_signal_context.dart    上下文数据类 + K 线紧凑编码
  ai_context_loader.dart    信号 → 上下文（网络，可注入假数据源）
  ai_rule_r_loader.dart     规则 R 记录 → 4h 上下文（离线可降级）
  ai_prompt_builder.dart    prompt（纯函数，含字段字典与红线）
  ai_interpretation.dart    输出模型 + 严格解析器 + 落库记录
  ai_grounding_check.dart   幻觉闸门（纯函数）
  ai_fallback_formatter.dart 本地规则摘要（纯函数）
  ai_budget_store.dart      日限次 / 月 token 记账
  ai_cache_store.dart       解读缓存（上限 40 条）
  ai_analysis_service.dart  编排：配置 → 缓存 → 预算 → 调用 → 校验 → 落缓存
lib/providers/ai_analysis_provider.dart
lib/widgets/ai_interpretation_sheet.dart   底部弹窗（三态 + 降级）
lib/screens/ai_settings_screen.dart        设置页（key/模型/上限/测试连接/用量）
```

入口：
- 看板信号行右上角 ✨（`Stack` + `Positioned` 叠层，**不占行内布局宽度**，360px 断点逻辑不受影响）
- 长按任意信号行（图标被窄屏裁掉时的兜底）
- 「我 → AI 分析 → AI 解读设置」

## 三道闸门

1. **结构闸门**：缺字段、类型错、`evidence_against` 为空、`invalidation` 为空 → 判废。
2. **方向性建议闸门**：命中 `(建议|应该|可以|宜|立即|考虑)+(买入|卖出|做多|做空|开多|开空|加仓|减仓|抄底|追多)`、`目标价`、`止盈位`、`止损设在` → 判废。
   「多头/空头」属状态描述，不算违规。
3. **数值对齐闸门**：输出里的每个数字都要能在输入中找到来源。允许 1% 相对误差（四舍五入）、
   比例↔百分比换算（0.62↔62）、补数（62→38）、大数万/亿缩放、0–20 整数计数词。
   这是**地板不是证明**——小整数范围内的编造抓不到，价格/百分比/评分类编造能抓到。

判废后重试 1 次，仍失败则降级。网络/鉴权失败**不重试**（断网重试只会让用户多等 45 秒）。

## 成本与预算

单次请求 ≈1.6k 输入 + 0.1k 输出 token → `deepseek-flash` 空闲时段 ≈ **0.0021 元/次**，
1000 次 ≈ 2.08 元（≈1000U 仓位一次往返 taker 手续费的 0.03%）。

预算的意义不是省钱而是防失控：默认日上限 50 次，超限直接降级、不发起请求；
月度 token 与费用估算在设置页可见。缓存命中不计次、不计费。

## 安全与已知限制

- **API Key 以应用私有目录明文存储**（SharedPreferences），不上传、不导出。
  如需 Keystore 级保护，替换 `AiSettings` 的两个读写方法为 `flutter_secure_storage` 即可，接口不变。
  **绝不内置厂商 key**——客户端 key 一定可被提取。
- **LLM 输出不进入信号链**。解读结果不参与检测、回测、通知，只做展示。理由：不可复现
  （T=0 仍有随机性），进决策路径就无法归因。
- Rule R 已接入（见下节「规则 R 接入」）。
- 端侧兜底模型（`flutter_edge_ai` + Qwen3 0.6B）未实现，优先级低于云端路径。

## 规则 R 接入（第二阶段）

规则 R 的观察记录以往只活在本地通知里（划掉就没了）。现在：

- 新增 `lib/screens/rule_r_observations_screen.dart`：「我 → 规则 R（观察提醒）→ 观察记录」，
  列表最多 50 条（存储上限 1000），点任意一条 → 同一个 AI 弹窗。
- 新增 `lib/services/ai/ai_rule_r_loader.dart`：4h 上下文 + 规则 R 专属字段字典
  （`move` / `volumeRatio` / `prior20` / `liqUsdt` / `entry` / `stopPrice` / `targetPrice` /
  `barsSinceEvent` / `lastClose` / `pctSinceEntry`）。
- **事件后走势由代码算好喂进去**（`barsSinceEvent` 用时间算术、`pctSinceEntry` 用最近收盘），
  模型仍然不做任何计算——这是数值对齐闸门能守住的前提。

### 一条重要的降级改动

两个装载器都改成了**失败不抛错**：拿不到 K 线时返回只带业务字段的上下文（`bars` 为空），
服务层看到 `bars.isEmpty` 直接返回 `AiOutcomeKind.noMarketData` 并展示本地摘要。
好处有三：
1. 无网/币安不可达时，用户仍然看到可读摘要（不是空白弹窗）；
2. 上下文不完整时**不花钱**调模型（也不会产出低质答案）；
3. `barsSinceEvent` 这类纯时间算术的指标离线也算得出来。

## 验证记录（2026-12-13）

| 项 | 结果 |
|---|---|
| `flutter analyze` | **0 error**（仅剩 2 条既有 `integration_test` 缺依赖）；本改动新增 0 条 issue |
| AI 相关测试 | **55 passed**（services/ai 48 + 弹窗 widget 3 + 规则 R 列表 widget 2 + 其它） |
| `flutter test`（全量） | 373 passed / **11 failed**，11 个与基线 `33da35d` 完全同名同文件（websocket 3、pump_alert 2、test_data_generator 1、test_orchestrator 2、technical_indicators 1、trade_simulator 1、widget_test 1），非本次引入 |
| release APK | `build/app/outputs/flutter-apk/app-release.apk` = 11.6 MB（arm64-only） |
| 真机（小米 23113RKC6C / Android 16） | 已完成（第一阶段）：安装启动无崩溃、「我 → AI 分析」分区显示正确副标题、AI 设置页完整渲染（默认值/base URL/模型/上限/用量 0/50 · 0 tokens · 0.0000 元）、点「测试连接」正确拦截并提示「请先填写 API Key」 |
| 真机未完成 | ① 弹窗的真机渲染（设备当前无法直连币安，看板无信号行可点；弹窗渲染由 400px/320px widget 测试覆盖）；② 真实 key 的端到端调用（无可用 key，不伪造）；③ 规则 R 列表页真机渲染（复跑该阶段时手机处于锁屏，无法操作；渲染由 widget 测试覆盖） |

## 下一步（按 ROI）

1. 用户填入自己的 key，跑一次真实调用，确认 token 数与延迟与本节估算一致。
2. 研究副驾流程：用 `docs/promotion-gate.md` 里的可执行闸门（`tool/promotion_gate.dart`）
   当裁判 —— AI 提假设 → 写 Dart 回测 → 导出 gate-input.json → 只有 SHIPPABLE 才允许
   把结论写进 App 的信号逻辑。
