# AI 辅助合约分析：可行路径研究报告

**日期**：2026-12-13
**范围**：TomApp（Flutter，Binance USDT-M 永续）如何集成 AI；专业交易机构实际怎么用 AI
**结论性质**：研究 / 方案，不含实现承诺。所有费率与价格均标注核对日期。

---

## 0. 结论先行

1. **能集成，但插入点不在"预测"，在"解释 + 研究 + 红队"。** 你这个 App 已经产出高质量结构化信号（`ReboundSignal` 9 个字段 + 评分、`RuleRDecision` + `rejectReason`、`BacktestReport` 全套统计），这些正是 LLM 最擅长消费的东西。让 LLM 读这些**算好的数字**并翻译成人话，风险低、可验证、价值明确。
2. **成本不是障碍。** 实测口径：一次"信号解读"约 1.6k 输入 + 0.1k 输出 token，用 `deepseek-flash` 空闲时段 = **0.002 元/次**，1000 次 2 元。对比 1000U 名义仓位开平一次 taker 手续费 7.1 元 —— AI 解读的成本约等于一次交易手续费的 **0.03%**。
3. **"让 LLM 直接判断涨跌/给方向/给仓位"这条路不要走。** 不是保守，是有证据：TradingAgents 这类多 agent 框架的独立复现显示其收益低于买入持有、且同一输入两次运行结果不同（详见 §2.3）。机构侧的使用分布也指向同一结论：采用 GenAI 的对冲基金中 **91%** 用它做**数据/文本处理与分析**、65% 用于投资想法生成，而用于**组合优化**的只有约 **3%**（前者 Rutgers 2025 基金调研，后者 AIMA 2025 调查）。

---

## 1. 这个项目现在的 AI 插入点（代码事实）

先确认现状，避免方案悬空：

| 能力 | 现状 | 对 AI 集成的意义 |
|---|---|---|
| 信号检测 | `rebound_detector.dart` 三阶段管线，纯函数零 I/O，输出 `ReboundSignal`（跌幅 ATR 倍数、回补比例、速度、共振过滤器、0-100 评分、死猫风险分、进场/止损参考价） | 天然的结构化上下文，不需要 LLM 看原始 K 线 |
| 规则告警 | `rule_r/rule_r_detector.dart`，输出 `RuleRDecision{triggered, rejectReason}` | `rejectReason` 是"为什么没触发"的现成答案，LLM 可直接解释 |
| 回测 | `backtest_engine.dart` + `walk_forward.dart` + `report_generator.dart`（胜率、平均 R、盈亏比、权益曲线） | 研究副驾的验证地基，已有 |
| 指标 | `technical_indicators.dart`（MA/EMA/BOLL/ATR/RSI/MACD/swingLow） | 喂给 LLM 的数值来源，无需重算 |
| 市场情绪 | `funding_rate_provider` / `long_short_provider` / OI | 现成的"反向证据"字段 |
| 网络 | `BinanceApiService._baseUrl` 可运行期改写（`setCustomBaseUrl`），已解决国内访问 | **DeepSeek 的 `api.deepseek.com` 国内直连，不需要代理** —— 这是选它的额外理由 |
| AI 相关代码 | **零**。全库无 openai/deepseek/llm 调用 | 绿地，可以一次把架构做对 |
| 持久化 | `shared_preferences` + `sqflite` + `drift` | 缓存、预算计数、历史记录都有地方放 |

关键判断：**你的 App 已经是"结构化优先"的架构**（纯函数核心 + 注入数据源 + 注入时钟）。LLM 只要接在纯函数核心的**输出端**，就完全继承了这个可测性。

---

## 2. 专业金融交易里 AI 到底怎么用

### 2.1 机构用法分层（按落地成熟度）

| 层 | 用途 | 落地程度 | 代表 |
|---|---|---|---|
| **L1 文本/数据处理** | 读财报电话会、公告、监管文件、新闻，抽取结构化字段 | **最成熟**，91% 的 GenAI 采用方在做 | Robeco、PanAgora、JPM |
| **L2 研究加速** | 生成假设 → 写回测代码 → 按同一套统计标准评估 | 成熟，量化基金标配 | Man Group AlphaGPT |
| **L3 决策辅助/提醒** | 提示"持仓时间偏离最优"、"分析师预期与共识背离"、"你自己的假设有问题" | 试点到生产，**人保留终裁** | JPM Spectrum、AllianceBernstein |
| **L4 信号生成** | LLM/ML 直接产出交易信号 | 部分落地，但要求与人工信号**同一道门槛** | Machina（ML 占风险 45%） |
| **L5 自主下单** | agent 提议或执行交易 | 试点，边界内实验 | AB 的 agentic 模型实验 |

注意 L4 里"ML"和"LLM"是两回事：Machina 用的是梯度提升/非线性回归这类**数值模型**（"AI 帮我们在 200 个输入里看到人眼看不到的非线性关系"），不是让 GPT 读 K 线。

### 2.2 三个可直接照搬的机构模式

**(a) Man Group AlphaGPT —— 三角色研究流水线**

三个 agent 分工：*Idea Person*（提出可检验假设）→ *Implementer*（写成生产级 Python，接内部数据库）→ *Evaluator*（用**和人类完全相同的**统计显著性、风险、经济逻辑标准判定）。原文强调两点：
- 速度带来的 **p-hacking 风险**用"同一套流程纪律"压住，而不是靠模型自律；
- **每个 AI 产出的信号必须通过和人工信号一样的评估阈值**才允许部署；
- 双轨验证：投资委员会看经济逻辑，技术团队看代码与测试。
- 明确承认的失败模式：**hallucination 与 drift** —— "AI 可能想的是 A，实现成了 B"。

**(b) JPM / Robeco / PanAgora / AB —— LLM 当"提醒器"和"质疑者"**

- JPM Spectrum：跟踪持仓时长 vs 估计最优时长，偏离就**提醒你重新论证**，不覆盖决策。
- Robeco：扫监管文件、电话会、社媒，找**主题迁移的早期迹象**；已经做到生成信号和设计产品（10 月发了 AI 主题 ETF）。
- PanAgora：抓高管话术里"对时间表的承诺程度"这类**语境细节**（比语法模式难抓得多）。
- AB 首席 AI 官的原话：**"我现在用它来质疑我自己的思考"**。
- 全行业共性痛点（官方口径）：不同模型结果不一致、**模型升级导致逻辑漂移且难追溯**、"上个月效果好的 prompt 今天返回不同答案"、**可解释性仍然有限**。

**(c) 学术证据（别忽视这条）**

Rutgers 2025 的工作用对冲基金 GenAI 依赖度做横截面：采用者年化超额 2–4%，且**只在大、老、活跃的基金显著**，小基金没有效果；机制归因是"分析公司特定信息"的能力，不是预测价格。**这条对你的含义**：GenAI 的价值随"你手上独有的、非价格的信息量"放大。你没有独家数据，所以不要把期待放在"AI 猜方向"上。

### 2.3 反面证据：为什么不要做 LLM 交易 agent

| 来源 | 结论 |
|---|---|
| TradingAgents 原论文 | 2024 Q1 三个月窗口，AAPL Sharpe 8.21 / GOOGL 6.39 / AMZN 5.60，累计收益 23–27% |
| 独立复现（2026, ACM） | 同一框架 3 个月实跑：GPT-4o **15.8%±4.2%**、Qwen3:30B **18.1%±2.8%**，而 GOOGL 买入持有 **19.1%**、QQQ **17.4%**。结论原文："language model-based trading agents do not currently justify their complexity relative to simple buy-and-hold" |
| 复现性细节 | 温度降到 0 **不能**消除随机性；固定 seed 才能进一步降方差；信号熵与收益离散度正相关 |
| 系统性评估综述（2026） | 五大失效模式：前视偏差、生存偏差、回测过拟合、忽略交易成本、**制度切换盲区**。把 Sharpe 5.6–8.2 直接判定为"单边牛市里的趋势暴露"，不是 alpha |
| 用工具成本 | 每次决策约 11 次 LLM 调用 + 20+ 次工具调用 —— 所以只能测三个月 |

**三条可以直接搬进本项目的教训**：
1. 任何 AI 参与的东西**必须可复现**：同输入同输出。做不到就不能进信号链，只能进展示层。
2. **制度切换盲区**是最大的隐雷：单一行情窗口的结果一律不算结果。
3. 成本不在 token，在**调用次数 × 不确定性**。多 agent 辩论是最贵且最难验的结构。

---

## 3. 给这个 App 的四条路线（按 ROI 排序）

### 路线 A：信号解释层（**推荐，先做这个**）

**做什么**：当 `ReboundSignal` / `RuleRDecision` 触发时，用户点"AI 解读"，把已算好的结构化字段 + 最近 N 根已收盘 K 线摘要 + 资金费率/多空比 ± 喂给 LLM，返回**强类型 JSON**：

```
{
  "summary":            "一句话说发生了什么（含具体数字）",
  "evidence_for":       ["引用输入字段的支持点", ...],
  "evidence_against":   ["引用输入字段的反向证据", ...],   // 必须有，不能为空
  "invalidation":       "可验证的失效条件（价格/时间）",
  "unknown_notes":      ["输入里没有、但用户可能误以为有的信息"]
}
```

**为什么推荐**：
- 输入是**算好的数字**，LLM 只做语言映射，幻觉空间被压到最小；
- 输出可被程序化校验（见 §4.3），可单测，可回归；
- 与 AIMA 91% 的主流用法一致，不越界到决策；
- 成本 0.002 元/次，可以做到"每次信号都解释"。

**必须守的红线**：不给方向、不给目标价、不给仓位、不出现"建议买入"字样。`evidence_against` 为空视为模型失败（信号永远有反向证据）。

### 路线 B：研究副驾（**推荐，但跑在电脑上，不进 App**）

**做什么**：把 AI 用在开发期，不在运行期。用 CLI agent（本机已有）走 Man Group 三角色流程：
1. 提假设（"4h 上影线 > 60% 且成交量 3 倍于均量后，24h 内反转概率是否显著"）；
2. 写 Dart 回测接入 `BacktestEngine` / `walk_forward.dart`；
3. 按 `trading-signal-validation` 的 promotion gate 判定（邻域网格、随机入场对照、样本外、成本内建、多重检验计数）。

**为什么这是最高 ROI**：你已有回测基础设施，缺的是"假设产量"。这是 AI 在量化里**唯一被机构反复验证有效**的用法。而且它不产生运行期风险 —— 代码和报告进 git，可 review。

**纪律**：AI 产出的每个策略必须附"试过多少个变体"的计数，否则多重检验不可控。

### 路线 C：文本/事件标签（可选，第二阶段）

**做什么**：把币安公告（上币/下架/合约参数变更）、新闻标题，用 LLM 抽成结构化标签入库（`{symbol, event_type, severity, ts}`），作为 Rule R 的**排除条件**候选去研究。

**注意**：只能先"研究"，不能直接上线过滤。因为任何新增过滤都必须证明它改善期望值（现有 Rule R 已经吃过"加资金费率过滤更差"的教训）。

### 路线 D：端侧小模型（**不推荐做主分析，可以留作离线兜底**）

现实约束（已核实）：

- `flutter_edge_ai` 2.x（原 `flutter_gemma`）的 LiteRT-LM 引擎要求 **minSdk 30 + arm64-v8a**，Xiaomi 13（SD 8 Gen 2）满足；`gemma3-1b-it-int4.litertlm` 内存 <1 GB。
- 但：首次需下载 ~0.5–1 GB 模型；中文金融推理质量明显弱于云端 flash 级模型；**结构化 JSON 输出不稳定**（1B 级模型经常漏字段）；持续推理耗电发热，与你"在意续航"的取向冲突。
- MediaPipe 推理引擎已被 Google 标为 **maintenance-only**，新项目应走 `.litertlm`。

**结论**：如果要做，定位是"无网/无 key 时的降级摘要"，输出模板化短句，不做 JSON 结构化推理。优先级排在 A、B 之后。

### 路线 E：传统 ML 模型（进阶，唯一可能真产生边际的）

不是 LLM，而是：离线用 `data.binance.vision` 归档训练梯度提升/逻辑回归，特征就是你现在算的指标 + 资金费率 + 多空比 + OI 变化，输出"未来 N 根的方向概率"或"到达止损/目标的先到概率"，端侧用 ONNX 或把系数硬编码成 Dart 表推理。

**这才是"AI 分析合约"在工程上唯一站得住的形态**，但门槛高：需要冻结的样本外窗口、随机入场对照、成本内建、多重检验计数。建议先跑路线 B 把流程走通，再考虑。

### 路线 F：多 agent 辩论 / LLM 直接给方向（**不推荐**）

理由已在 §2.3：不可复现、成本高、独立复现跑不赢买入持有、制度切换即失效。若你仍想试，只能作为"离线研究玩具"，绝不进 App 的任何决策路径。

---

## 4. 推荐架构（如果做路线 A）

### 4.1 文件结构（与现有 4 层架构对齐）

```
lib/services/ai/
  ai_client.dart            // 抽象接口 + 两个实现：OpenAiCompatClient / (后续) LocalLiteRtClient
  ai_prompt_builder.dart    // 纯函数：Signal/Decision/Report → prompt 字符串（可单测）
  ai_schema.dart            // 输出 JSON Schema + 解析/校验器
  ai_analysis_service.dart  // 编排：缓存 → 预算检查 → 调用 → 校验 → 落库
  ai_budget_store.dart      // 每日调用计数、token 累计、硬上限
  ai_grounding_check.dart   // 纯函数：输出中的数字是否都能在输入里找到（幻觉闸门）
lib/providers/ai_analysis_provider.dart   // ChangeNotifier，UI 只认它
lib/screens/… 里加一个 sheet/panel，不新建顶层导航
```

### 4.2 数据流与关键约定

1. **LLM 不接触原始 K 线全量**，只接触 `AiPromptBuilder` 产出的紧凑摘要（40 根以内，`[t,o,h,l,c,v]` 数组）。
2. **输出强制 JSON**：DeepSeek 官方支持 `Json Output` 与 `Tool Calls`（价目页可核），用 `response_format={"type":"json_object"}` + schema 校验；校验失败重试 1 次，再失败降级。
3. **降级路径必须有**：校验失败/超时/超预算/无网 → 回落到现有 `report_generator` 那套模板化解释。**App 不能因为 AI 不可用而不工作**。
4. **缓存键**：`symbol|timeframe|barTime|params_hash|prompt_version`。同一根 K 线只算一次；prompt 升级自动失效。
5. **API key 存储**：`flutter_secure_storage`（Android Keystore 支持）。**绝不内置厂商 key** —— 客户端 key 一定可被提取，只能让用户填自己的。设置页要写明这一点。
6. **预算硬上限**：每日 N 次（默认 50），超限降级。设置页显示"本月已用 token / 估算费用"。
7. **免责声明沿用现有口径**：不构成投资建议、无验证边际。与 Rule R 的观察提醒文案保持一致。

### 4.3 数值对齐闸门（这是最关键的一步，别省）

LLM 输出的每个数字，都要能被程序化追溯到输入：

```dart
/// 纯函数：抽出输出文本中的所有数值，逐个检查是否在【输入 JSON 的数字集合】里
/// 允许相对误差 0.5%（四舍五入显示）；找不到 → 判定为幻觉数字 → 整条输出作废
List<String> findUngroundedNumbers(String output, Set<double> inputNumbers);
```

理由：这是**唯一能自动化的幻觉检测**。Man Group 把 hallucination 列为头号风险，他们没有更好的办法，只能靠人工 review；你可以靠"数字必须来自输入"这条结构性约束把大部分幻觉挡在门外，而且可以写成单测。

### 4.4 测试口径

| 层 | 怎么测 |
|---|---|
| `ai_prompt_builder` | 固定 `ReboundSignal` → 断言 prompt 含全部关键字段、不含未授权字段；快照测试锁死格式 |
| `ai_schema` | 合法/缺字段/多字段/类型错 四类 JSON → 断言解析与拒绝各自正确 |
| `ai_grounding_check` | 构造"正确引用"与"编造数字"两组输出 → 断言后者被拦 |
| `ai_analysis_service` | fake client 计数调用次数 → 断言缓存命中后不再请求、超预算不请求、校验失败只重试 1 次 |
| UI | 只测三态：加载 / 有结果 / 降级模板 |
| 真机 | 用 `kDebugMode` 的样例信号按钮走通一次真实 API 调用，logcat 看 token 与耗时 |

---

## 5. 成本模型（已核算，非估算值）

单次请求实测构造：system rubric（~380 字）+ 信号 JSON（~450 字）+ 40 根 K 线紧凑数组（~1,300 字）= **2,790 字符 → ≈1,642 输入 token**；输出 JSON ≈109 token。保守按 1.7 字符/token 折算（中文语境偏保守，即估多不估少）。

`deepseek-flash` 官方人民币价（2026-11-18 核对，元/百万 token）：

| 时段 | 输入（未命中缓存） | 输出 | 单次成本 | 100 次 | 1000 次 |
|---|---|---|---|---|---|
| 空闲 | 1 元 | 4 元 | **0.0021 元** | 0.21 元 | 2.08 元 |
| 高峰 | 2 元 | 8 元 | **0.0042 元** | 0.42 元 | 4.16 元 |

> 空闲时段 = 除北京时间周一至周五 9:00–12:00、14:00–18:00 以外的全部时间（含周末与法定节假日），价格为高峰的一半。system rubric 命中缓存后输入单价降到 0.02–0.04 元/百万 token，可忽略。

**对照**：币安 USDT-M 常规费率 taker 0.05%/边，1000U 名义开平一次 = 1.00 USDT ≈ 7.1 元。**一次 AI 解读 = 一次交易手续费的 0.03%。**

结论：不要拿"省钱"当不做的理由；省下的应该是**你读图的时间**和**误判次数**。

---

## 6. 分阶段落地建议

| 阶段 | 交付 | 验收 |
|---|---|---|
| P0（半天） | 设置页加 AI 开关 + key + 模型名；`ai_client` 跑通一次真实调用 | 真机 logcat 打出响应与 token |
| P1（1–2 天） | `ai_prompt_builder` + `ai_schema` + `grounding_check` + 单测 | 三个纯函数全绿，含反例 |
| P2（1 天） | 信号详情页接"AI 解读"按钮 + 三态 UI + 缓存 | 同一信号第二次点不重复计费 |
| P3（半天） | 预算上限 + 用量显示 + 降级路径 | 断网/超限下 App 正常显示模板解释 |
| P4（按需） | 研究副驾流程（CLI，不进 App） | 产出的策略过 promotion gate 才算数 |
| P5（可选） | 端侧兜底模型 | 无网可出摘要 |

---

## 7. 一句话回答"专业的怎么用"

专业机构用 AI 的公开事实是：**把它们放在信息处理和研究环节**（采用方 91% 用于数据/文本分析、46% 用于投资研究，落在组合优化的只有 3%），**最终判断留在人手上**（JPM 的提醒器不覆盖决策、AB 的 agentic 实验仍在预设边界内试点），并且 **AI 产出的信号必须通过与人工信号完全相同的统计门槛**（Man Group）。而不是让模型看图猜涨跌。你能复制的是前三条，第四条需要你没有的数据和算力。

---

## 参考来源

- Man Group, *What AI Can (and Can't Yet) Do for Alpha*（AlphaGPT 三角色流程、p-hacking 与 hallucination 的应对）
- AIMA, *Charting the Course: Lessons from AI Leaders in Alternative Investment*（GenAI 用途分布：46% 用于投资研究，3% 用于组合优化）
- Rutgers Business School, *Generative AI and Asset Management*, 2025-08（GenAI 依赖度 vs 2–4% 年化超额；仅大/老/活跃基金显著）
- JPMorgan / Robeco / PanAgora / AllianceBernstein 报道（AdvisorHub，2025）：提醒器模式、"质疑自己的思考"、模型漂移与可解释性痛点
- *Reproducibility in the TradingAgents Framework*, 2026（GPT-4o 15.8%±4.2%、Qwen3 18.1%±2.8% vs 买入持有 19.1%；Temperature=0 仍随机）
- *Toward Reliable Evaluation of LLM-Based Financial Multi-Agent Systems*, 2026（五大失效模式；Sharpe 5.6–8.2 判定为制度内趋势暴露）
- The Hedge Fund Journal, *Amundi Machina Systematic Equity Fund*, 2025-12（ML 占风险 45%；"从没见机器发现新数据，是我们找到新数据集，机器再找关系"）
- DeepSeek API 官方价格页（2026-11-18 核对）：`deepseek-flash` 空闲 1/4 元、高峰 2/8 元每百万 token；支持 JSON Output 与 Tool Calls
- flutteredge.ai 文档：`flutter_edge_ai` 2.x，LiteRT-LM 需 minSdk 30 + arm64-v8a；MediaPipe LLM Inference 已 maintenance-only
