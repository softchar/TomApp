package com.example.tomapp

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log

/**
 * 规则 R 的 4h 边界闹钟（系统级）。
 *
 * 为什么需要它：App 内 5 秒 tick 依赖「进程还活着」。真机 2026-12-13 16:00 那根
 * 收盘时 App 进程根本不在（pidof 空、logcat 零条 [RuleR]），整根 bar 被静默漏掉。
 * 所以改成 AlarmManager 精确唤醒：进程不在也能被 BroadcastReceiver 拉起来。
 *
 * 权限：Android 12+ 用 setExactAndAllowWhileIdle 需要 SCHEDULE_EXACT_ALARM。
 * Android 14+ 该权限默认不授予，[canScheduleExact] 会返回 false，
 * 此时退化为 setAndAllowWhileIdle（不精确、可能延迟几分钟，但绝不丢）。
 */
object RuleRAlarm {
    const val CHANNEL = "com.example.tomapp/rule_r_alarm"
    const val ACTION = "com.example.tomapp.RULE_R_ALARM"
    const val EXTRA_KIND = "kind"
    const val KIND_BOUNDARY = "boundary"
    const val KIND_RETRY = "retry"

    private const val TAG = "RuleRAlarm"
    private const val REQUEST_CODE = 4101

    /** 收盘后多久唤醒，与 Dart 侧 RuleRRunner.postCloseDelay 保持一致。 */
    const val POST_CLOSE_DELAY_MS = 90_000L

    /** 同一根 bar 没评完时的重试间隔。 */
    const val RETRY_INTERVAL_MS = 10 * 60 * 1000L

    /** 4h 根长度。 */
    const val BAR_MS = 4 * 60 * 60 * 1000L

    private const val PREFS = "FlutterSharedPreferences"
    private const val PREF_WAKE_AT = "flutter.rule_r_alarm_wake_at"
    private const val PREF_WAKE_KIND = "flutter.rule_r_alarm_wake_kind"

    /** Dart 侧待评队列的 prefs key（存在即代表本根还没评完）。 */
    private const val PREF_PENDING_QUEUE = "flutter.rule_r_pending_queue_v2"

    data class ScheduleResult(
        val scheduled: Boolean,
        val exact: Boolean,
        val canExact: Boolean,
        val triggerAtMs: Long,
        val kind: String,
    ) {
        fun toMap(): Map<String, Any?> = mapOf(
            "scheduled" to scheduled,
            "exact" to exact,
            "canExact" to canExact,
            "triggerAtMs" to triggerAtMs,
            "kind" to kind,
        )
    }

    /** Android 12+ 才能精确排期；低于 12 视为可以。 */
    fun canScheduleExact(ctx: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        val am = ctx.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        return am.canScheduleExactAlarms()
    }

    fun isIgnoringBatteryOptimizationsInfo(ctx: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        val pm = ctx.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
        return pm.isIgnoringBatteryOptimizations(ctx.packageName)
    }

    private fun pendingIntent(ctx: Context): PendingIntent {
        val intent = Intent(ctx, RuleRAlarmReceiver::class.java).apply {
            action = ACTION
            putExtra(EXTRA_KIND, KIND_BOUNDARY)
        }
        var flags = PendingIntent.FLAG_UPDATE_CURRENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            // 显式 intent（指定了组件），不需要 mutable
            flags = flags or PendingIntent.FLAG_IMMUTABLE
        }
        return PendingIntent.getBroadcast(ctx, REQUEST_CODE, intent, flags)
    }

    /**
     * 排一个唤醒。[kind] 只用于日志/统计：`boundary`（4h 边界）或 `retry`（10 分钟重试）。
     */
    fun schedule(ctx: Context, triggerAtMs: Long, kind: String): ScheduleResult {
        val am = ctx.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pi = pendingIntent(ctx)
        val canExact = canScheduleExact(ctx)
        var exact = canExact
        try {
            if (canExact) {
                am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMs, pi)
            } else {
                am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMs, pi)
            }
        } catch (e: SecurityException) {
            // 权限可能在 canScheduleExactAlarms() 之后被撤销
            Log.w(TAG, "setExact 被拒（${e.message}），退化为 setAndAllowWhileIdle")
            am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMs, pi)
            exact = false
        }
        Log.i(TAG, "scheduled kind=$kind at=$triggerAtMs exact=$exact canExact=$canExact")
        return ScheduleResult(true, exact, canExact, triggerAtMs, kind)
    }

    fun cancel(ctx: Context) {
        val am = ctx.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        am.cancel(pendingIntent(ctx))
        Log.i(TAG, "cancelled")
    }

    fun status(ctx: Context): Map<String, Any?> {
        val pi = pendingIntent(ctx)
        // AlarmManager 没有公开的「查询已排内容」API；用 FLAG_NO_CREATE 反查是否存在
        val exists = PendingIntent.getBroadcast(
            ctx, REQUEST_CODE,
            Intent(ctx, RuleRAlarmReceiver::class.java).apply { action = ACTION },
            PendingIntent.FLAG_NO_CREATE or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_IMMUTABLE else 0),
        ) != null
        return mapOf(
            "scheduled" to exists,
            "canExact" to canScheduleExact(ctx),
            "ignoringBatteryOptimizations" to isIgnoringBatteryOptimizationsInfo(ctx),
            "pendingIntentHash" to pi.hashCode(),
        )
    }

    /** 下一根 4h 边界（UTC 00/04/08/12/16/20）+ 90s，严格晚于 [nowMs]。 */
    fun nextBoundaryWakeMs(nowMs: Long): Long {
        val barrierBounds = longArrayOf(0L, 4L, 8L, 12L, 16L, 20L)
        var dayStart = nowMs / 86_400_000L * 86_400_000L
        while (true) {
            for (h in barrierBounds) {
                val wake = dayStart + h * 3_600_000L + POST_CLOSE_DELAY_MS
                if (wake > nowMs) return wake
            }
            dayStart += 86_400_000L
        }
    }

    /** Dart 侧待评队列是否还有内容（存在 = 本根没评完，需要 10 分钟后重试）。 */
    fun hasPendingQueue(ctx: Context): Boolean {
        val prefs = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        return prefs.contains(PREF_PENDING_QUEUE)
    }

    /** 写唤醒标记，供 Dart 侧判断「这次是闹钟叫醒的」。 */
    fun markWake(ctx: Context, kind: String) {
        val prefs = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        prefs.edit()
            .putLong(PREF_WAKE_AT, System.currentTimeMillis())
            .putString(PREF_WAKE_KIND, kind)
            .apply()
    }
}
