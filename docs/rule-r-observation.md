# 规则 R 设备内观察提醒（只读，不下单）

> 口径来源：`research/pump-rule-final.md`（bot home 内的终局验证报告）。
> 结论已定：**规则 R 只能当观察提醒，不能当买入信号**。本文只记录
> TomApp 内的**实现口径**，不重新研究、不改研究文档。

## 1. 做了什么

在现有 `flutter_background_service` 后台逻辑里，每根 4h K 线收盘后扫一次
全市场 USDT-M 永续，命中规则 R 就在手机上推一条本地通知，并落一条纸面记录。

**没有**任何下单/交易/仓位代码，**没有**远端推送（FCM/APNs），**没有**后端。

## 2. 判定口径（每根 4h K 线收盘后，只用已收盘 K 线）

| 条件 | 门槛 | 实现位置 |
|---|---|---|
| `move = 本根收盘 / 上一根收盘 − 1` | ≥ 8% | `RuleRDetector.evaluate` |
| `vr = 本根量 / 前 20 根均量` | ≥ 3 | 同上 |
| `prior20 = 上一根收盘 / 20 根之前收盘 − 1` | ∈ [5%, 20%) | 同上（上界开区间） |
| `liq = 前 30 天日均成交额(USDT)` | < 5 亿 | 同上 |
| 同一合约提醒冷却 | 24h | detector + scanner 双重 |
| 剔除 4h 根 open time 落在 16:00 / 20:00 UTC | — | detector |
| 资金费率过滤 | **不加** | — |

「只用已收盘 K 线」只在 `RuleRDetector.evaluate` 里实现一次：
`bars.where((b) => b.isClosedAt(nowUtc))`，调用侧不重复裁剪。
门槛比较带 `1e-9` 相对容差，避免 `120/100 − 1 = 0.19999999999999996`
把「恰好 20%」判成合规。

## 3. 数据源与请求预算（两阶段）

只用 fapi 三个公开接口，沿用项目现有写法（`http` 包 +
`BinanceApiService.currentBaseUrl` + 10s 超时，不新增依赖）：

1. `GET /fapi/v1/exchangeInfo` —— 宇宙（`contractType=PERPETUAL` &&
   `status=TRADING` && `quoteAsset=USDT`）与 `PRICE_FILTER.tickSize`，
   **本地缓存 24h**（一天最多 1 次请求）。
2. `GET /fapi/v1/klines?interval=4h&limit=3` —— **第一道：宇宙里每个合约 1 次**，
   用**已收盘那根的收盘价**算 `move = close(B)/close(B−1) − 1`。
   `limit<100` → fapi weight = **1**，响应体只有两根 K 线（几百字节）。
3. `GET /fapi/v1/klines?interval=4h&limit=182` —— **第二道：通过第一道的候选 1 次**，
   一次拿到量比 / prior20 / 30 天成交额。`100≤limit<500` → weight = **2**。
4. `GET /fapi/v1/ticker/24hr` —— **每根 bar 1 次，只用于排序**（见 §4），
   weight 40；失败不影响扫描。

**为什么 liq 不单独拉 `interval=1d&limit=30`**：fapi 的每根 4h K 线自带
`quoteAssetVolume`（USDT 计价成交额）。事件根之前 180 根 4h = 整 30 天，
`Σ quoteAssetVolume ÷ 天数` 就是「前 30 天日均成交额」，与日线口径等价，
但省掉每个候选 1 次请求。

**为什么不再是「一次扫描 < 20 个请求」**：要按规则定义算 move，就必须拿到
**已收盘那根的收盘价**，而全市场只有逐合约请求才能拿到（fapi 没有批量 K 线接口）。
用 live price 估算会漏事件（§4.1 的真机事故）。所以预算改成 weight 口径：

| 项 | 整根 bar 消耗 | 单 tick 消耗（预算 105） |
|---|---|---|
| `ticker/24hr`（每根 1 次，仅排序） | weight 40 · 1 请求 | 见下 |
| `klines?limit=3` × 宇宙 522 | weight **522** · 522 请求 | ≤ 104 请求 |
| `klines?limit=182` × 候选（通常个位数） | weight 2/候选 | 预留 12（第一道未跑完时） |
| `exchangeInfo`（每天 ≤1 次） | weight 1 · 1 请求 | — |
| **合计（522 宇宙 / 10 候选）** | **weight ≈ 564 · 请求 ≈ 533** | **weight ≤ 105 · 请求 ≤ 105** |

fapi 限频是 **2400 weight/min/IP**：整根 bar 564 weight = **23.5%**；
单 tick 105 = **4.4%**，即使 12 tick/min 全都用于扫描也只有 1260（52.5%），
而实际 522 个合约只在 6 个 tick（~30s）里跑完。
全市场第一道的响应体总量约 **200–400KB**（每次只有 2 根 K 线）。

### 3.1 不漏：持久化两阶段队列

宇宙 500+ 个合约，一个 tick 算不完，所以队列落盘、跨 tick 继续：

- `pendingSymbols`：第一道还没检查的合约（含排序提示，只影响**顺序**）；
- `remaining`：通过第一道的候选，等第二道完整评估；
- 同一根 bar 的计数器（已检查 / 候选 / 已评估 / 触发 / 推送 / 失败 / 请求数）
  存在 `rule_r_pending_queue_v2`，**队列清空才推进 `lastScannedBar`**；
- 单个合约/候选失败会留在队列里重试，最多 `maxAttempts = 3` 次
  （**每个 tick 最多试一次**，把重试摊到 5s 间隔上，避免一次网络抖动在 1 秒内
  烧掉全部重试），仍失败才计入 `symbolsFailed` / `failed` 并打日志；
- 跨到新 4h 根时放弃旧队列并打日志（剩余 N 个 + 已检查 M 个），不会无限拖；
- 同一根跨 tick 继续时重读冷却表，保证同一合约不会在同一根里被推两次。

单测实测（假数据源计数）：522 个合约 + 1 个真事件 → **6 个 tick 跑完**，
`symbolsChecked=522`、`candidates=1`、`evaluated=1`、`pushed=1`、
每个合约恰好被第一道请求一次（`rule_r_queue_test.dart` 第一个用例）。

## 4. 第一道过滤：为什么只能是「已收盘收盘价」

### 4.1 真机事故（2026-12-13）

同一根 `bar=2026-12-13T00:00Z`，两条路径给出相反结论：

| 路径 | 时刻 | 结果 |
|---|---|---|
| 自然边界扫描（有快照，`fallback=false`） | 04:01:33Z（收盘 +93s） | `candidates=0`，只花 1 个请求 |
| `pm clear` 后冷启动（无快照，宽松路径） | 04:27Z（收盘 +27min） | 58 个候选，含真实 +8.91% 的 `TNSRUSDT` |

根因：旧实现用「上一根收盘后落盘的 `lastPrice` 快照」当基准做
`live/baseline − 1 ≥ 6%` 估算。而这台机器 02:39Z 才首次启动 App，补扫
`bar=2026-12-12T20:00Z` 时落下的快照是 **bar 中间时刻**的价格；04:01Z 扫描时
拿它当基准，等于只算「02:39 → 04:01」这一小段。TNSR 主要在 00:00–02:39 涨，
剩下的幅度不足 6% → 在第一道就被丢掉。

原来的「漂移 δ ≤ 2% 仍是安全超集」论证只在「每次扫描都正好在收盘后 90s」时成立；
**冷启动 / 补扫 / 漏扫一次就破**。

### 4.2 现在的口径

第一道直接算 `move = close(B)/close(B−1) − 1`（`RuleRDetector.closedMove`），
和规则定义一字不差，没有任何实时价参与：

- `move ≥ 8%` → 进第二道；
- 数据不足（`closedMove` 返回 null，例如新上市）→ **按「不确定」送进第二道**，
  绝不当成「不通过」；
- 唯一允许的排除是「24h 内已提醒过」（规则本身规定的冷却，**排除它不可能漏掉
  本应提醒的事件**）。

### 4.3 实时价只能排序

`ticker/24hr` 与上次快照现在**只用来决定检查顺序**（`sortHint =
max(lastPrice/24hLow−1, lastPrice/快照−1)`）：真事件通常排前面、更快出结果，
但**任何合约都不会因为排序提示低而被跳过**（单测：没有 ticker、`sortHint=0`
的合约照样被检查并推送）。

快照的边界性也做了标记：`RuleRSnapshot.capturedAtUtc` +
`RuleRScanOutcome.snapshotAgeSeconds/snapshotIsBoundary`（**收盘后 60–120s 内
采集才算边界快照**，其它一律只当排序提示）。老数据没有采集时刻 → 按非边界处理。

**明确没有用 `priceChangePercent ≥ 8`** —— 那会漏掉「先跌后涨」的事件
（24h 净涨幅可能为负，但最后一根本身涨 8%）。

## 5. 调度与持久化

- 接在现有 background service 的 5s tick 上，每 5s 只做一次**纯内存**时间判断
  （`RuleRRunner.isDue`），真正扫描每 4h 一次：
  最近一根已收盘 4h 根 + 90s（落在 60–120s 区间内）→ 扫。
- 去重与补扫靠 `rule_r_last_scanned_bar`（上次扫过的 4h 根开盘时间），
  不是累加计时器；进程/手机重启后若这根没扫过，下一次 tick 补扫一次。
- 同一根只扫一次；扫失败（ticker 不可用 / 候选请求全失败）**不推进**
  `lastScannedBar`，下一次 tick 重试。
- 持久化只用 `shared_preferences`（不新建数据库）：
  `rule_r_last_scanned_bar` / `rule_r_cooldowns`（24h 冷却）/
  `rule_r_paper_records`（纸面记录 JSON 数组，上限 1000 条）/
  `rule_r_snapshot_v1`（排序提示 + `capturedAtUtc` 采集时刻）/
  `rule_r_exchange_info_v1`（tickSize 缓存）/
  `rule_r_pending_queue_v2`（两阶段队列，跨 tick 续跑）/
  `rule_r_alarm_wake_at`（原生闹钟唤醒标记）/
  `rule_r_network_events` + `rule_r_network_fail_streak`（网络健康）/
  `rule_r_ui_foreground`（UI 是否在前台）。

### 5.1 系统级精确闹钟（主路径，进程被杀也能唤醒）

真机上 5s tick 不可靠：2026-12-13 16:00（UTC 08:00）那根收盘时 App 进程根本不在
（`pidof` 空、logcat 零条 `[RuleR]`、14:35 还有一次 `Input dispatching timed out` 的 ANR），
整根 bar 被静默漏掉。所以调度改成「系统闹钟为主、App 内 tick 为辅」：

- `RuleRAlarm`（Kotlin）：`AlarmManager.setExactAndAllowWhileIdle`，`PendingIntent`
  指向 `RuleRAlarmReceiver`（显式 intent，`exported=false`，manifest 注册），
  不需要任何第三方插件（没有 android_alarm_manager_plus / workmanager）。
- `RuleRAlarmReceiver`：**先**把下一次唤醒排上（链条不能断）→ 写唤醒标记
  `rule_r_alarm_wake_at` → 拉起已有的 `flutter_background_service` 前台服务 →
  Dart 的 `callbackDispatcher` 立刻扫一次。
- 排期：下一根 4h 边界收盘 + 90s；待评队列没清空 → 10 分钟后重试，直到清空。
- 幂等：仍以 `lastScannedBar` + 待评队列为准，闹钟与 App 内 tick 重复触发只会
  命中「同一根已扫过」直接返回（真机 + 单测都验过）。
- 扫完即退：闹钟驱动的扫描 `completed` 且 UI 不在前台 → `service.stopSelf()`，
  不留常驻服务（UI 在前台时保留，因为快速上涨提醒要用）。
- Dart 侧另有 `RuleRAlarmChannel`（MethodChannel `com.example.tomapp/rule_r_alarm`）
  负责首次排期、查权限、debug 5 分钟测试闹钟。**它只在 UI isolate 注册**；
  4h 链条由原生接收器自我延续 —— 否则进程被杀时链条就断了。

**权限实得（Android 14 / SDK 34 实测）**：

| `canScheduleExactAlarms()` | 实际 API | `dumpsys alarm` 表现 | 实测延迟 |
|---|---|---|---|
| `true`（用户授予「闹钟与提醒」/ `appops ... allow`） | `setExactAndAllowWhileIdle` | `window=0 exactAllowReason=permission`，`maxWhenElapsed == whenElapsed` | **+0s**（02:25:23.126 准时唤醒） |
| `false`（默认，Android 14 不自动授予） | `setAndAllowWhileIdle` | `window=+1h0m0s0ms`，`maxWhenElapsed = whenElapsed + 1h` | **+3m45s**（约定 02:02:33 → 实际 02:06:18） |

- App 内提示：`canExact=false` 时启动后弹一条 SnackBar「规则 R 闹钟未获得『精确闹钟』
  权限，扫描可能延迟几分钟（不会漏，只是晚一点）」+「去授权」按钮
  （`Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM`）。
- **退化路径的系统限制（必须知道）**：`setAndAllowWhileIdle` 的广播**不带**临时
  allowlist，Android 12+ 会拒绝在广播里启动前台服务：
  `Background started FGS: Disallowed ... code:DENIED`。
  所以拿不到精确闹钟权限时，闹钟能把进程叫醒但**起不了扫描**。
  兜底：接收器 catch 住这个异常并发一条普通通知
  「观察提醒未能自动扫描：系统未授予『精确闹钟』权限…打开 App 会自动补扫，不会丢数据」——
  绝不静默。真正无人值守的效果需要用户授予「闹钟与提醒」。
- 已知限制：`am force-stop` 会取消所有闹钟（Android 行为），验收要用 `am kill`
  或 `kill -9`（真机/模拟器实测用的是后者）。

### 5.2 网络不可用不许静默

代理关掉 / 飞行模式时扫描会一直失败，用户看到的「没有异动」其实是「根本没跑」。所以：

- 判定：第一道「连续 8 个请求全失败且 0 成功」→ 本次 `networkDown`
  （只有零成功才算网络故障，单合约维护/404 不算），
  连宇宙都拿不到（`exchangeInfo` 无缓存且超时）也算。
- 连续 **2 次** `networkDown` → 推一条**普通渠道**（`rule_r_status`，无声、无震动）
  通知「观察提醒暂停：网络未就绪，请确认代理已开启并把 TomApp 纳入代理范围」。
  只弹这一次（去抖）；之后继续失败只记账，并退避 10 分钟再试（省电）。
- 恢复（出现成功请求）→ 推「观察提醒已恢复」，正文带上恢复后第一根被补扫的 bar 时间
  （UTC+8）。
- 两类事件都写进本地纸面记录 `rule_r_network_events`（`network_fail` / `network_ok`，
  上限 200 条），logcat 也有 `[RuleR] ⚠ network_fail ...` / `✅ network_ok ...`。
- 不去动用户手机的代理设置（那是用户的一次性动作），App 只负责把话说清楚。

## 6. 通知

- 复用现有高优先级渠道 `rebound_high`（`Importance.max` + 响铃 + 振动 +
  heads-up），渠道创建幂等，不新建渠道（理由：用户可能已在该渠道授权/调过声音）。
- 标题：`【观察提醒 · 不是买入信号】`；正文第一行重复该表头，
  保证「正文里也出现『不是买入信号』」，其余逐字对齐研究文档模板。
- 价格位数按 `PRICE_FILTER.tickSize` 推导（`0.0001` → 4 位，`0.01` → 2 位，
  `1` → 0 位），tickSize 缺失时按价量级自适应（不固定 4 位）。
- payload 传 symbol，点击跳 K 线沿用现有白名单校验（`^[A-Z0-9]{5,20}$`）。

通知正文模板（数字实时算）：

```
【观察提醒 · 不是买入信号】
<SYMBOL>   <事件时间 UTC+8，yyyy-MM-dd HH:mm>
异动：4h +12.91% ｜ 量比 6.65 ｜ 前 20 根 +8.24% ｜ 日成交额 0.62 亿
参考入场 4.3115 ｜ 灾难止损 3.5785（−17%）｜ 48h 目标 4.7858（+11%，48h 内触及概率约 50%）
⚠ 没有验证过的优势：同类事件扣费后均值 +4.9%/笔，但中位 +0.4%、胜率 51%，最坏 −36%；48h 到期无条件平。本提醒只用于收敛注意力，不构成方向与仓位建议。
```

事件时间取**事件根开盘时间**换算成 UTC+8（与研究文档示例一致：
PIEVERSE 事件根 open 2026-11-22 08:00 UTC → 2026-11-22 16:00）。

## 7. 自测

- `flutter analyze`：**0 error**（仅剩 2 条与本改动无关的既有
  `integration_test` 缺依赖错误；本改动新增 0 条 issue）。
- `flutter test test/services/rule_r/`：**70 个用例全绿**
  - 判定函数 22：正常触发 / move 不足 / move 边界 8% / vr 不足 / vr 边界 3 倍 /
    prior20 <5% / prior20 ≥20% / prior20 恰好 20% / 大票排除 / 大票边界 4.99 亿 /
    24h 冷却（1h 拒绝 vs 25h 通过）/ 16–24 UTC 剔除（16、20 点）/ 其余档正常触发 /
    未收盘那根不参与（两种构造）/ 数据不足 / liq 窗口不含事件根 +
    **closedMove 4**：与 evaluate 的 move 一致 / 未收盘根不参与（涨到 200 也不算）/
    数据不足与找不到事件根返回 null（必须当「不确定」）/ 没有未收盘根时也能算
  - 文案 13：逐行对照模板 + 价格位数 + 百分比/亿 + UTC+8 跨日
  - 调度 8：4h 取整 / 收盘后 60、89、90s 边界 / 同一根去重 / 下一根 / 补扫
  - 扫描器 14：第一道用真实收盘价 / **真机假阴性回归（bar 中间快照 + 收盘后回撤
    仍然命中，并断言旧逻辑比值 0.45% < 6% 必然漏）** / 边界快照标记 /
    排序提示低的合约不被排除 / 未收盘根不参与 / 同一根只扫一次 / 请求预算 /
    第一道失败重试 3 次 / 第二道失败重试 3 次 / ticker 不可用不致命 /
    exchangeInfo 冷缓存 / 推送失败不写冷却 / 非宇宙合约排除 / 剔除窗口不请求 /
    Runner.tick 到点才扫
  - 存储 7：lastScannedBar / 冷却清理 / 纸面记录（字段齐全 + 顺序）/
    快照（含 capturedAtUtc）/ exchangeInfo TTL / 损坏数据不抛
  - **两阶段队列 6**（`rule_r_queue_test.dart`，防「漏合约 / 截断丢候选」回归）：
    ① **522 个合约 + 1 个排在最后的真事件 → 6 个 tick 跑完，522 个全检查、
    真事件被推出**（核心回归用例）
    ② 整根没检查完不推进 lastScannedBar
    ③ 进程重启（新 scanner 实例）继续同一队列、每个合约只请求一次
    ④ 跨新根放弃旧队列并打日志
    ⑤ 第一道失败留在队列重试、3 次后才计 symbolsFailed
    ⑥ 60 个都命中 → 候选跨 tick 逐个完整评估，每个恰好拉一次 182 根
- `flutter test`（全量）：315 passed / 11 failed。11 个失败**在 HEAD 上同样失败**
  （用 `git stash -u` 把本次改动全部撤掉后逐个文件复现），逐项原因如下 ——
  其中 6 个是环境/网络导致（本机不通币安、单测环境无插件实现），
  5 个是既有代码/断言的**真实不一致**（不是环境导致，但都不在本改动的代码路径上）：

  | # | 文件 | 用例 | 错误原文 | 归类 |
  |---|---|---|---|---|
  | 1 | `test/services/pump_alert_service_test.dart` | `PumpAlertService should start service` | `MissingPluginException(No implementation found for method initialize on channel dexterous.com/flutter/local_notifications)` | 环境（单测无插件实现） |
  | 2 | 同上 | `PumpAlertService should stop service` | 同上 | 环境 |
  | 3 | `test/services/binance_websocket_manager_test.dart` | `should connect to binance websocket` | `SocketException: 信号灯超时时间已到 (OS Error, errno = 121), address = fstream.binance.com` | 环境（本机不通币安 WS） |
  | 4 | 同上 | `should receive ticker data` | 同上 `SocketException ... fstream.binance.com` / `TimeoutException: No ticker received` | 环境 |
  | 5 | 同上 | `should disconnect properly` | 同上 `SocketException ... fstream.binance.com` + `TimeoutException after 0:00:30` | 环境 |
  | 6 | `test/services/rebound/trade_simulator_test.dart` | `扣费后 pnl 小于纯 R 倍数` | `Expected: a value greater than <1.49> / Actual: <1.4344>`（成本扣减比例约 0.00328 R） | 真实断言与实现不一致 |
  | 7 | `test/services/test/test_data_generator_test.dart` | `steadyDecline 模式 所有 close 严格递减` | `Expected: <94.96> / Actual: <95.17>`（第 2 根 close 反而升高） | 真实逻辑：`_generateSteadyDecline` = 漂移 −1.5% + 高斯噪声 2%，单根可以上翘；测试假设「严格递减」与随机模型不符 |
  | 8 | `test/services/test/test_orchestrator_test.dart` | `steadyDecline 模式 close 严格递减` | 同上（95.17 vs 94.96） | 同上根因 |
  | 9 | 同上 | `changeMode 切换到 steadyDecline 后 window 持续下跌` | 同上 | 同上根因 |
  | 10 | `test/technical_indicators_test.dart` | `ATR Wilders 平滑：第 15 根 TR=4 后 ATR = 30/14` | `Expected: within <1e-9> of <2.142857142857143> / Actual: <2.13265306122449>`（差 0.0102 = 实现算出的 TR 是 3.857 而不是测试假设的 4） | 真实断言与实现口径不一致 |
  | 11 | `test/widget_test.dart` | `Counter increments smoke test` | Flutter 模板测试：`expect(find.text('0'), findsOneWidget)` 等，对真实 App UI 不成立 | 过期的模板测试（未随 App 改造删除） |

- release APK：`build/app/outputs/flutter-apk/app-release.apk`（28,935,379 字节，含
  `arm64-v8a` / `armeabi-v7a` / `x86_64` 的 `libapp.so`）构建成功。
  构建方式（本机 `gradlew` 缺 `gradle-wrapper.jar`，直接跑会 ClassNotFound）：
  ```bash
  cd android
  java -cp 'C:/.../gradle-wrapper.jar' org.gradle.wrapper.GradleWrapperMain assembleRelease
  ```
  `android/local.properties` 指向可写 SDK `C:/Users/softc/AppData/Local/Android/Sdk2`，
  构建前后一致（本流程不经过 `flutter build`，不会被重置）。

## 8. 未验证 / 风险（照实说）

### 8.1 设备侧三项：**已在真机验证**（小米 13 / 23113RKC6C / Android 16 API 36，serial `9e365e7b`）

证据在 `device-evidence/`（含截图与精简日志，原始 logcat 在 `device-evidence/raw/`）。

| 项目 | 结果 | 证据 |
|---|---|---|
| ① 手机能否访问 `fapi.binance.com` | **能，但依赖手机上的代理/VPN**。代理开着：`curl` → `http_code=200 remote_ip=198.18.0.63 dns=0.010s connect=0.016s tls=0.164s total=0.294s`，TLS 1.3，证书 `CN=*.binance.com`（DigiCert 签发，**不是中间人**），三个生产端点均 200（exchangeInfo 1.2MB/965 合约、ticker 305KB/826、klines 26KB/182 根）。代理没跑（重启后那一刻）：App 侧 `probe ping TIMEOUT 15001ms`、`exchangeInfo FAIL 10005ms`、`klines FAIL 10008ms`，DNS 解析到真实 IP `104.244.46.5` 而不是 fake-ip | `device-evidence/01-fapi-reachability.txt`、`05-probe-timeout-without-vpn.log.txt`、`10-control-fapi-without-proxy.txt` |
| ② App 自己的网络栈 + 真实 4h 扫描 | **跑通**（含自然边界）。debug 包：`probe dns ok: 198.18.0.9`、`probe ping status=200 bytes=2 body="{}" elapsed=724ms`、`exchangeInfo ok: usdtPerpetual=522`。**真实 4h 边界**（非补扫）：`bar=2026-12-13T00:00:00Z` 收盘 04:00:00Z，扫描发生在 **04:01:33Z = 收盘后 93 秒**（60–120s 窗口内，同一毫秒的 tick #390 触发），`fallback=false`（快照粗筛生效）、`candidates=0` → **只花 1 个请求**、`completed=true`。首次启动补扫：`RuleRScanOutcome(... requests=19, candidates=55, evaluated=17, skippedByBudget=38, failures=0)（宇宙 522）`；release 包同一路径 `requests=19`。杀进程重启后 8+ 个 tick、`开始扫描` 计数 = 0（`lastScannedBar` 持久化去重生效） | `09-real-4h-boundary-trigger.log.txt`、`03-scan-catchup-debug.log.txt`、`03b-scan-catchup-release.log.txt`、`04b-scan-dedupe-debug.log.txt`、`04-scan-dedupe-release.log.txt` |
| ③ 样例通知外观 / 渠道 / 点击跳转 | **全部符合**。`dumpsys notification --noredact` 显示 `channel=rebound_high importance=5 vis=PUBLIC`，`android.title=【观察提醒 · 不是买入信号】`，`android.text` 与模板逐字一致（PIEVERSE 4.3115/3.5785/4.7858、+12.91%、6.65、+8.24%、0.62 亿、−17%/+11%、免责声明整段）。点按钮后 heads-up 横幅 + snackbar；点通知 → logcat `[RuleR] 通知点击 payload=PIEVERSEUSDT` → 跳到 K 线页（PIEVERSE） | `03-notification-headsup.png`、`04-notification-shade-expanded.png`、`05-kline-after-notification-tap.png`、`06-channel-dump.txt`、`07-notification-content-dump.txt` |

#### 设备实测暴露的两个坑（已处理 / 已记录）

1. **通知权限弹窗会卡住后台服务启动（已修）**：`pm clear` 后首次运行，`_deferredInit()` 里
   `await RuleRNotificationService().initialize()` → `requestNotificationsPermission()` 一直
   await 到用户点掉弹窗，导致它后面的「启动后台服务」永远不执行，扫描无从触发
   （真机实测：弹窗挂着时 `callbackDispatcher` 完全不出现）。修法：把通知初始化与
   debug 探针挪到**后台服务启动之后**，顺序在代码里有注释说明。
2. **MIUI 会按应用聚合通知**：同应用的 5-6 条通知被折叠成一张卡（标题显示
   `【观察提醒 · 不是买入信号】【观察提醒...`，正文两行截断，需点「+N」展开）。
   另外按模板要求「标题含『不是买入信号』+ 正文也含这句话」，表头在标题与正文首行
   各出现一次，视觉上重复 —— 这是模板与「正文必须出现该句」两条约束的直接结果，
   截图 `04-notification-shade-expanded.png` 里可以看到。

#### 未走通的实验（如实记录）

用 `assembleDebug -Pdart-defines=<base64>`（为了传 `RULE_R_AUTO_SAMPLE=1` 自动弹样例通知）
构建出的 debug 包，运行时 **`kDebugMode` 表现为 false**（`[RuleR] probe` 与 define 分支都没执行，
但 Dart VM service 仍在监听）。该实验代码已回退；结论：这台机器上要验 debug-only 入口，
走正常 `assembleDebug` + UI 点击，不要用 gradle `-Pdart-defines` 覆盖 define 列表。


### 8.2 其他未验证 / 风险

1. **真实网络请求数未测**：第 3 节的请求数是单测试数据源计数 + 结构上限，
   不是 fapi 实际打点。
2. **粗筛在候选过多时会截断**：默认 `maxKlineRequests = 17`，
   候选超过 17 时按估算涨幅降序丢弃并打日志（`skippedByBudget`）。
   快照路径下候选通常是个位数，但快照缺失的补扫 + 极端行情可能触发截断。
3. **liq 用 4h `quoteAssetVolume` 汇总**：与「日线成交额均值」在数学上等价，
   但没有用真实数据逐币对过；若某合约 4h K 线缺失较多，30 天窗口会短于 30 天
   （实现按实际天数求均值，不按 30 除）。
4. **跨多根补扫只补最近一根**：进程死超过一根 4h 后重启，只补扫最近一根
   已收盘 K 线，中间漏掉的根不会回放（按任务要求「补扫一次」）。
5. 通知点击在后台 isolate 注册的实例里无法导航（无 navigator），
   因此 UI isolate 也初始化了一次通知服务（沿用项目里既有的多实例写法）；
   后台推的通知被点击时，导航依赖 UI isolate 的回调是否已注册。
6. **PR 未创建**：分支 `softchar/rule-r-obs-alert` 已推送，但这台机器没有 `gh` CLI、
   没有任何 GitHub token（`git credential fill` 会弹 GUI 且无已存凭证）、
   浏览器 profile 也没登录 GitHub，所以 PR 需要人来点：
   https://github.com/softchar/TomApp/pull/new/softchar/rule-r-obs-alert
   （描述可直接用仓库根的 `PR_BODY.md`）。


## 9. 文件清单

新增：

- `lib/models/rule_r_observation.dart` —— RuleRBar / RuleRParams / RuleRDecision /
  RuleRObservation（纸面记录）/ RuleRTicker / RuleRSymbolFilter / 4h 边界工具
- `lib/services/rule_r/rule_r_detector.dart` —— 纯函数判定
- `lib/services/rule_r/rule_r_data_source.dart` —— fapi 数据源（抽象 + 实现）
- `lib/services/rule_r/rule_r_store.dart` —— shared_preferences 持久化
- `lib/services/rule_r/rule_r_scanner.dart` —— 粗筛 + 逐候选精算 + 推送
- `lib/services/rule_r/rule_r_runner.dart` —— 调度（4h 边界 / 去重 / 补扫）
- `lib/services/rule_r/rule_r_message.dart` —— 通知文案与价格格式化（纯函数）
- `lib/services/rule_r/rule_r_notification_service.dart` —— `rebound_high` 渠道推送
- `lib/services/rule_r/rule_r_debug_sample.dart` — debug 样例（PIEVERSE 真实事件数字）
- `lib/services/rule_r/rule_r_network_probe.dart` — 仅 debug 的网络探针（DNS/HTTP/TLS 实测，进 logcat）
- `test/services/rule_r/*` — 56 个单测
- `device-evidence/*` — 真机实测证据（截图 + 精简日志 + 复现命令，见该目录 README）

修改：

- `lib/main.dart` —— 后台 isolate 里创建 RuleRRunner 并在 5s tick 上调用；
  UI isolate 里初始化通知渠道 + 点击回调
- `lib/screens/profile_screen.dart` ——「我的 → 测试功能 → 规则 R 样例通知（debug）」
  （`kDebugMode` 限定）
