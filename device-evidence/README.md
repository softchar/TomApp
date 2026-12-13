# 设备侧实测证据（小米 13 / 23113RKC6C / Android 16 API 36）

- 设备：`adb devices` → `9e365e7b device product:vermeer model:23113RKC6C device:vermeer`
- 采集时间：2026-12-13 10:39–11:22（UTC+8）
- 大体积原始 logcat 在 `raw/`（`raw/.gitignore` 已排除，只在本地保留）；
  本目录放可复核的精简日志与截图。

## 结论（一句话版）

**设备能访问 fapi，但前提是手机上那个 TUN 模式代理/VPN（`vpn.soon.network.soonify`）在跑**：
代理开着 → HTTP 200 / TLS 1.3 / 真实 Binance 证书；代理关着 → App 侧 15 秒超时，和开发机一样。
规则 R 的扫描、请求预算、去重、通知文案、点击跳 K 线全部在真机跑通。

## 文件与对应结论

| 文件 | 结论 |
|---|---|
| `01-fapi-reachability.txt` | `curl` 直连 fapi：`http_code=200 remote_ip=198.18.0.63 dns=0.010s connect=0.016s tls=0.164s total=0.294s`；TLS 1.3，`subject=CN=*.binance.com / issuer=DigiCert GeoTrust`（**非中间人**）；三个生产端点均 200（exchangeInfo 1.2MB/965 合约、ticker 305KB/826、klines 26KB/182 根）；负向对照 `--resolve 1.2.3.4` → `TLS connect error, http=000, 5.2s`；设备网络：`http_proxy=null`、`tun0` UP(MTU 9000)、装有 `vpn.soon.network.soonify`、DNS 被解析成 fake-ip `198.18.0.x` |
| `02-probe-with-vpn.log.txt` | **App 自己的网络栈**（Dart `HttpClient` + `http` 包）：`probe dns ok: 198.18.0.9`、`probe ping status=200 bytes=2 body="{}" elapsed=724ms`、`exchangeInfo ok: usdtPerpetual=522 btcTickSize=0.10 (525ms)`、`klines ok: bars=2` |
| `03-scan-catchup-debug.log.txt` | debug 包首次启动（无 `lastScannedBar`）→ 立即补扫：`[RuleR] 开始扫描 bar=2026-12-12T20:00:00Z（补扫）`、`⚠ 候选数 55 超过本根预算 17，丢弃 38 个`、`RuleRScanOutcome(... requests=19 ...)（宇宙 522）` |
| `03b-scan-catchup-release.log.txt` | **release 包**同样跑通：`requests=19`、`candidates=51 evaluated=17 failures=0`（`debugPrint` 在 release 下同样进 logcat） |
| `04b-scan-dedupe-debug.log.txt` / `04-scan-dedupe-release.log.txt` | `am force-stop` 杀进程（`ps` 确认进程数为 0）后重启，定时器 tick 8+ 次、**`开始扫描` 计数 = 0** → `lastScannedBar` 持久化去重生效 |
| `08-permission-dialog-does-not-block-scan.log.txt` | **修复验证**：`pm clear` 后首次运行、通知权限弹窗还挂在最上层（`GrantPermissionsActivity`）时，后台服务照样在 11:26:34 起来、11:26:39 扫描（`requests=19`）。修复前这种情况下 `callbackDispatcher` 根本不出现 |
| `03c-scan-final-release.log.txt` | 最终 release 包（含 `_deferredInit` 顺序修复）真机复跑：`开始扫描（补扫）` → `requests=19, candidates=52, evaluated=17, failures=0` |
| `09-real-4h-boundary-trigger.log.txt` | **真实 4h 边界触发（非补扫）**：`bar=2026-12-13T00:00:00Z` 收盘 04:00:00Z，扫描发生在 **04:01:33Z（收盘后 93s，落在 60–120s 窗口内）**，日志无「补扫」标记；`fallback=false`（快照粗筛生效）、`candidates=0` → **只花 1 个请求**（ticker），`completed=true failures=0`；同一毫秒的 tick #390 直接触发 |
| `05-probe-timeout-without-vpn.log.txt` | **对照实验**：重启后代理未恢复时，App 侧 `probe dns ok: 104.244.46.5`（真实 IP，无 fake-ip）、`probe ping TIMEOUT 15001ms`、`exchangeInfo FAIL 10005ms`、`klines FAIL 10008ms` → **没有代理就完全不可达** |
| `10-control-fapi-without-proxy.txt` | 同一时段 `curl` 对照 + 代理恢复后的对照（`tun0` 计数 1、fake-ip 回来、`http=200`） |
| `06-channel-dump.txt` | 复用渠道在设备上已存在：`NotificationChannel{mId='rebound_high', mImportance=5, mVibrationPattern=[0,500,200,500], mVibrationEnabled=true}` |
| `07-notification-content-dump.txt` | 通知原文（`dumpsys notification --noredact`）：`channel=rebound_high importance=5 vis=PUBLIC`、`android.title=【观察提醒 · 不是买入信号】`、`android.text` 与模板**逐字一致**（含 PIEVERSE 四个数字、−17%/+11%、免责声明整段） |
| `01-permission-dialog-fresh-install.png` | `pm clear` 后首次运行的通知权限弹窗（Android 13+ 必须；此弹窗会阻塞 `_deferredInit`，见报告「发现的坑」） |
| `02-debug-button-in-profile.png` | 「我的 → 测试功能 → 规则 R 样例通知（debug）」按钮在真机可见（`kDebugMode` 生效） |
| `03-notification-headsup.png` | 点按钮后 heads-up 横幅弹出 + 底部 snackbar「已发送规则 R 样例通知」 |
| `04-notification-shade-expanded.png` / `06-notification-shade-grouped.png` | 通知栏里 MIUI 按应用聚合的卡片（标题含「观察提醒 · 不是买入信号」），展开后是独立卡片 |
| `05-kline-after-notification-tap.png` | 点通知后跳到 K 线页（底部「5 分钟多空比 - PIEVERSE」），logcat 同时有 `[RuleR] 通知点击 payload=PIEVERSEUSDT` |

## 复现命令

```bash
ADB=/c/Users/softc/AppData/Local/Android/Sdk2/platform-tools/adb
D=9e365e7b

# fapi 可达性
$ADB -s $D shell 'curl -sS -m 15 -o /tmp/p -w "http=%{http_code} remote=%{remote_ip} dns=%{time_namelookup} connect=%{time_connect} tls=%{time_appconnect} total=%{time_total}\n" https://fapi.binance.com/fapi/v1/ping'
$ADB -s $D shell 'curl -v -sS -m 15 -o /dev/null https://fapi.binance.com/fapi/v1/ping 2>&1 | grep -iE "subject:|issuer:|SSL connection"'
$ADB -s $D shell 'settings get global http_proxy; ip link | grep -i tun; pm list packages | grep -iE "vpn|proxy"'

# App 内探针 + 4h 扫描（debug 包启动时自动跑探针）
$ADB -s $D logcat -v time | grep -E "RuleR"

# 去重：杀进程再起
$ADB -s $D shell am force-stop com.example.tomapp
$ADB -s $D logcat -c && $ADB -s $D shell am start -n com.example.tomapp/.MainActivity
```

## 测试期间对设备做过的改动（已全部还原）

| 改动 | 原因 | 还原 |
|---|---|---|
| `locksettings set-disabled true` + 重启 | 锁屏需要生物识别/PIN，adb 无法解锁，锁屏会挡住截图与点击 | 已 `locksettings set-disabled false`（锁屏恢复） |
| `svc power stayon true` | 防止测试中息屏 | 已 `svc power stayon false` |
| `pm grant com.example.tomapp android.permission.POST_NOTIFICATIONS` | `pm clear` 会清掉通知权限 | 保持 granted（App 本来就该有） |
| 安装 debug / release APK | 测试 | 设备上最终留 release 包（与原来一致） |
