package com.example.tomapp

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat

/**
 * 规则 R 的闹钟接收器：进程已被系统收走时靠它把扫描拉起来。
 *
 * 处理顺序（每一步都不能让链条断掉）：
 * 1. 先排下一次唤醒 —— 即使后面启动服务失败，4h 链条也不会断；
 *    待评队列还有内容（本根没评完）就排 10 分钟后的重试，否则排下一根边界 + 90s。
 * 2. 写「闹钟唤醒」标记，Dart 侧据此打 `boundary=true` 日志并在扫完后退出服务。
 * 3. 拉起已有的前台服务（`flutter_background_service`），Dart 的 callbackDispatcher
 *    会在里面跑 5s tick → 立刻命中「到点该扫」→ 扫描。
 *
 * 已知限制：`am force-stop` 会取消所有闹钟（Android 行为），所以验收要用 `am kill`
 * 或正常后台被杀的场景。
 */
class RuleRAlarmReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        val kind = intent.getStringExtra(RuleRAlarm.EXTRA_KIND) ?: RuleRAlarm.KIND_BOUNDARY
        val now = System.currentTimeMillis()
        val pending = RuleRAlarm.hasPendingQueue(context)

        // ── 1. 先把下一次唤醒排上（待评未清空 → 10 分钟重试；否则下一根边界）──
        val nextAt = if (pending) now + RuleRAlarm.RETRY_INTERVAL_MS
        else RuleRAlarm.nextBoundaryWakeMs(now)
        val nextKind = if (pending) RuleRAlarm.KIND_RETRY else RuleRAlarm.KIND_BOUNDARY
        val result = RuleRAlarm.schedule(context, nextAt, nextKind)

        // ── 2. 唤醒标记（Dart 侧读 flutter.rule_r_alarm_wake_at）──
        RuleRAlarm.markWake(context, kind)

        Log.i(
            "RuleRAlarm",
            "fired kind=$kind pending=$pending -> next=$nextKind@${nextAt} exact=${result.exact}"
        )

        // ── 3. 拉起前台服务（精确闹钟的广播带 10s allowlist，允许后台启动 FGS）──
        try {
            val svc = Intent(context, id.flutter.flutter_background_service.BackgroundService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(svc)
            } else {
                context.startService(svc)
            }
            Log.i("RuleRAlarm", "started background service for scan")
        } catch (e: Exception) {
            // 退化路径：canScheduleExactAlarms() == false 时用的是 setAndAllowWhileIdle，
            // 它的广播不带 allowlist，Android 12+ 会拒绝后台启动 FGS
            // （真机 logcat: "Background started FGS: Disallowed ... code:DENIED"）。
            // 绝不能静默：发一条普通通知让用户知道「这次没跑，打开 App 会补扫」。
            Log.e("RuleRAlarm", "start service failed: ${e.message}")
            postBlockedNotification(context)
        }
    }

    /**
     * 退化路径的兜底通知：告诉用户「这次没自动扫描」，并引导去授权精确闹钟。
     *
     * 用 NotificationManager 直接发（不依赖 Flutter 引擎），渠道与 Dart 侧同名
     * `rule_r_status`；如果渠道还不存在（首次安装未走过 UI），这里补建一个无声渠道。
     */
    private fun postBlockedNotification(context: Context) {
        try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (nm.getNotificationChannel(CHANNEL_STATUS) == null) {
                    nm.createNotificationChannel(
                        NotificationChannel(
                            CHANNEL_STATUS,
                            "观察提醒状态",
                            NotificationManager.IMPORTANCE_DEFAULT,
                        ).apply {
                            description = "规则 R 观察提醒的暂停/恢复提示（无声）"
                            setSound(null, null)
                            enableVibration(false)
                        }
                    )
                }
            }

            val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
            var flags = PendingIntent.FLAG_UPDATE_CURRENT
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                flags = flags or PendingIntent.FLAG_IMMUTABLE
            }
            val pi = PendingIntent.getActivity(context, 4102, launch, flags)

            val builder = NotificationCompat.Builder(context, CHANNEL_STATUS)
                .setSmallIcon(android.R.drawable.stat_notify_sync)
                .setContentTitle("观察提醒未能自动扫描")
                .setContentText("系统未授予「精确闹钟」权限，本次到点的扫描没能启动；打开 App 会自动补扫。")
                .setStyle(
                    NotificationCompat.BigTextStyle().bigText(
                        "系统未授予「精确闹钟」权限（设置 → 应用 → TomApp → 闹钟与提醒），" +
                            "本次到点的扫描没能自动启动。打开 App 会自动补扫这一根，不会丢数据。"
                    )
                )
                .setAutoCancel(true)
                .setContentIntent(pi)
                .setPriority(NotificationCompat.PRIORITY_DEFAULT)

            nm.notify(NOTIFICATION_ID_BLOCKED, builder.build())
            Log.i("RuleRAlarm", "posted fallback notification (exact alarm not granted)")
        } catch (e: Exception) {
            Log.e("RuleRAlarm", "post fallback notification failed: ${e.message}")
        }
    }

    companion object {
        private const val CHANNEL_STATUS = "rule_r_status"
        private const val NOTIFICATION_ID_BLOCKED = 20261215
    }
}
