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

## 3. 数据源与请求预算

只用 fapi 三个公开接口，沿用项目现有写法（`http` 包 +
`BinanceApiService.currentBaseUrl` + 10s 超时，不新增依赖）：

1. `GET /fapi/v1/exchangeInfo` —— 宇宙（`contractType=PERPETUAL` &&
   `status=TRADING` && `quoteAsset=USDT`）与 `PRICE_FILTER.tickSize`，
   **本地缓存 24h**（一天最多 1 次请求）。
2. `GET /fapi/v1/ticker/24hr` —— 全市场快照，**每次扫描 1 次**。
3. `GET /fapi/v1/klines?interval=4h&limit=182` —— **每个候选 1 次**，
   一次请求同时拿到：事件根与前 21 根（move / vr / prior20）、
   以及 `quoteAssetVolume` 汇总出的 30 天日均成交额（liq）。
   `limit=182` → fapi weight = 2。

**为什么 liq 不再单独拉 `interval=1d&limit=30`**：fapi 的每根 4h K 线自带
`quoteAssetVolume`（USDT 计价成交额）。事件根之前 180 根 4h = 整 30 天，
`Σ quoteAssetVolume ÷ 天数` 就是「前 30 天日均成交额」，与日线口径等价，
但省掉每个候选 1 次请求。

**请求数上限**：`1 (ticker) + 1 (exchangeInfo, 多数扫描命中缓存为 0)
+ maxKlineRequests (默认 17) ≤ 19 < 20`。

单测实测（假数据源计数，`rule_r_scanner_test.dart`）：

| 场景 | 请求数 |
|---|---|
| 正常扫描（1 个候选命中、1 个冷却、1 个被粗筛挡掉） | **2**（ticker + klines） |
| 候选 30 个、预算 4 | **5**（ticker + 4 klines，26 个按估算涨幅排序后丢弃并打日志） |
| exchangeInfo 冷缓存（当天第一次） | +1 |

⚠ 真实网络下的请求数没有在本机验证（本机连不上 fapi，见第 7 节）。

## 4. 粗筛阈值与「可证明是超集」论证

触发条件要求 `lastPrice ≥ 1.08 × 上一根 4h 收盘`。

**A. 首选（有快照时）**：每次扫描把全市场 `lastPrice` 落盘，标注为
「刚收盘那根 4h 根的开盘时间」。下一次扫描时
`估算涨幅 = lastPrice_now / 快照_上一根 − 1 ≥ 6%`。
- 快照取在收盘后约 90 秒，存在价格漂移 δ；触发事件满足
  `lastPrice / 真实上一根收盘 ≥ 1.08`，而快照 ≈ 真实收盘 × (1+δ)，
  所以 `lastPrice / 快照 ≥ 1.08 / (1+δ)`。
- δ ≤ 2% 时下界为 1.059，**6% 阈值仍然安全**（本实现留的余量是 2pp，
  即允许 90 秒内 2% 的漂移）。

**B. 退化（快照缺失：全新安装 / 清过数据后的补扫）**：
`lastPrice ≥ 1.06 × 24hLow` **且** `24hHigh / 24hLow ≥ 1.08`。
- 必然性 1：「上一根 4h 收盘」一定落在最近 24h 内，所以
  `上一根收盘 ≥ 24hLow`，于是 `lastPrice ≥ 1.08 × 24hLow` 是必要条件。
- 必然性 2：4h 涨 8% 要求 24h 振幅至少 8%，故 `High/Low ≥ 1.08` 是必要条件。
- 这两条只做「不做就会漏」的必要条件过滤，不会排除真正触发的事件。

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
  `rule_r_snapshot_v1`（粗筛快照）/ `rule_r_exchange_info_v1`（tickSize 缓存）。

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
- `flutter test test/services/rule_r/`：**56 个用例全绿**
  - 判定函数 18：正常触发 / move 不足 / move 边界 8% / vr 不足 / vr 边界 3 倍 /
    prior20 <5% / prior20 ≥20% / prior20 恰好 20% / 大票排除 / 大票边界 4.99 亿 /
    24h 冷却（1h 拒绝 vs 25h 通过）/ 16–24 UTC 剔除（16、20 点）/ 其余档正常触发 /
    未收盘那根不参与（两种构造）/ 数据不足 / liq 窗口不含事件根
  - 文案 13：逐行对照模板 + 价格位数 + 百分比/亿 + UTC+8 跨日
  - 调度 8：4h 取整 / 收盘后 60、89、90s 边界 / 同一根去重 / 下一根 / 补扫
  - 扫描器 10：粗筛只拉候选 / 冷却省请求 / 同一根只扫一次 / 请求预算 /
    单合约失败隔离 / 全失败不推进 / ticker 不可用 / exchangeInfo 冷缓存 /
    快照缺失退化 / 推送失败不写冷却 / 非宇宙合约排除 / Runner.tick 到点才扫
  - 存储 7：lastScannedBar / 冷却清理 / 纸面记录（字段齐全 + 顺序）/
    快照 / exchangeInfo TTL / 损坏数据不抛
- `flutter test`（全量）：315 passed / 11 failed，**11 个失败全部与本改动无关且
  在 HEAD 上同样失败**（`binance_websocket_manager` 3、`pump_alert_service` 2、
  `test_data_generator` 1、`test_orchestrator` 2、`technical_indicators` 1、
  `trade_simulator` 1、`widget_test` 1；已用 `git stash` 在 HEAD 上复现）。
- release APK：`build/app/outputs/flutter-apk/app-release.apk`（28MB）构建成功。
  构建方式（本机 `gradlew` 缺 `gradle-wrapper.jar`，直接跑会 ClassNotFound）：
  ```bash
  cd android
  java -cp 'C:/.../gradle-wrapper.jar' org.gradle.wrapper.GradleWrapperMain assembleRelease
  ```
  `android/local.properties` 指向可写 SDK `C:/Users/softc/AppData/Local/Android/Sdk2`，
  构建前后一致（本流程不经过 `flutter build`，不会被重置）。

## 8. 未验证 / 风险（照实说）

1. **设备侧完全未验证**：本次开发期间 `adb devices` 一直没有设备。
   因此「手机能不能访问 fapi」「真实 4h 事件能不能推到手机」「样例通知长什么样」
   三件事都没有证据。
   本机（开发机）实测：`curl https://fapi.binance.com/fapi/v1/ping` 直连
   **12s 超时、HTTP 000**；本机也没有在跑的代理端口，所以开发机确定不通。
   手机是唯一能验证的地方，需要插上手机后补测。
2. **真实网络请求数未测**：第 3 节的请求数是单测试数据源计数 + 结构上限，
   不是 fapi 实际打点。
3. **粗筛在候选过多时会截断**：默认 `maxKlineRequests = 17`，
   候选超过 17 时按估算涨幅降序丢弃并打日志（`skippedByBudget`）。
   快照路径下候选通常是个位数，但快照缺失的补扫 + 极端行情可能触发截断。
4. **liq 用 4h `quoteAssetVolume` 汇总**：与「日线成交额均值」在数学上等价，
   但没有用真实数据逐币对过；若某合约 4h K 线缺失较多，30 天窗口会短于 30 天
   （实现按实际天数求均值，不按 30 除）。
5. **跨多根补扫只补最近一根**：进程死超过一根 4h 后重启，只补扫最近一根
   已收盘 K 线，中间漏掉的根不会回放（按任务要求「补扫一次」）。
6. 通知点击在后台 isolate 注册的实例里无法导航（无 navigator），
   因此 UI isolate 也初始化了一次通知服务（沿用项目里既有的多实例写法）；
   后台推的通知被点击时，导航依赖 UI isolate 的回调是否已注册。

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
- `lib/services/rule_r/rule_r_debug_sample.dart` —— debug 样例（PIEVERSE 真实事件数字）
- `test/services/rule_r/*` —— 56 个单测

修改：

- `lib/main.dart` —— 后台 isolate 里创建 RuleRRunner 并在 5s tick 上调用；
  UI isolate 里初始化通知渠道 + 点击回调
- `lib/screens/profile_screen.dart` ——「我的 → 测试功能 → 规则 R 样例通知（debug）」
  （`kDebugMode` 限定）
