package com.example.tomapp

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings

class MainActivity : FlutterActivity() {

    /**
     * 规则 R 闹钟的 Dart↔原生桥（StandardMethodCodec）。
     *
     * 注意：这个 channel 只注册在 **UI isolate** 的引擎上。后台 isolate
     * （flutter_background_service 自建的 FlutterEngine）拿不到它，所以：
     * - UI isolate 用它来排闹钟 / 查权限 / 触发 debug 测试闹钟；
     * - 4h 链条本身由 RuleRAlarmReceiver 在原生侧自我延续（进程死了也能排），
     *   不依赖 Dart 回调，否则进程被杀时链条就断了。
     */
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, RuleRAlarm.CHANNEL)
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "schedule" -> {
                            val at = call.argument<Number>("triggerAtMs")?.toLong()
                            if (at == null) {
                                result.error("bad_args", "triggerAtMs 必填", null)
                                return@setMethodCallHandler
                            }
                            val kind = call.argument<String>("kind") ?: RuleRAlarm.KIND_BOUNDARY
                            result.success(RuleRAlarm.schedule(this, at, kind).toMap())
                        }

                        "scheduleNextBoundary" -> {
                            val now = System.currentTimeMillis()
                            val pending = RuleRAlarm.hasPendingQueue(this)
                            val at = if (pending) now + RuleRAlarm.RETRY_INTERVAL_MS
                            else RuleRAlarm.nextBoundaryWakeMs(now)
                            val kind =
                                if (pending) RuleRAlarm.KIND_RETRY else RuleRAlarm.KIND_BOUNDARY
                            result.success(RuleRAlarm.schedule(this, at, kind).toMap())
                        }

                        "scheduleTest" -> {
                            // 仅 debug 用：Dart 侧用 kDebugMode 把关。
                            // 刻意用 KIND_BOUNDARY：这个测试闹钟就是为了验收
                            // 「4h 边界闹钟能在进程被杀后把扫描拉起来」这条路径，
                            // 日志里应该出现 boundary=true。
                            val delaySec = call.argument<Number>("delaySeconds")?.toLong() ?: 300L
                            val at = System.currentTimeMillis() + delaySec * 1000L
                            result.success(
                                RuleRAlarm.schedule(this, at, RuleRAlarm.KIND_BOUNDARY).toMap()
                            )
                        }

                        "cancel" -> {
                            RuleRAlarm.cancel(this)
                            result.success(true)
                        }

                        "status" -> result.success(RuleRAlarm.status(this))

                        // 打开系统的电池优化列表（用户把我们设为「不限制」）
                        "openBatteryOptimizationSettings" -> {
                            try {
                                startActivity(
                                    Intent(
                                        Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS
                                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                )
                                result.success(true)
                            } catch (e: Exception) {
                                result.error("no_settings", e.message, null)
                            }
                        }

                        // 打开系统「闹钟与提醒」授权页（Android 12+ 精确闹钟专用权限）
                        "openExactAlarmSettings" -> {
                            try {
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                                    startActivity(
                                        Intent(
                                            android.provider.Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
                                            android.net.Uri.parse("package:$packageName"),
                                        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    )
                                    result.success(true)
                                } else {
                                    result.success(false)
                                }
                            } catch (e: Exception) {
                                result.error("no_settings", e.message, null)
                            }
                        }

                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("rule_r_alarm_error", e.message, null)
                }
            }
    }
}

