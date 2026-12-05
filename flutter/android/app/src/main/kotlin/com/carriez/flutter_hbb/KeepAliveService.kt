package com.carriez.flutter_hbb

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * On-demand Foreground Service (active ONLY during a live remote session or an
 * active Watchdog task). Uses IMPORTANCE_MIN + VISIBILITY_SECRET so it stays
 * hidden from the lockscreen and status bar, while running a native Kotlin
 * alert poller thread that delivers Watchdog notifications immediately even
 * when the user is on the phone Home screen or screen-locked.
 */
class KeepAliveService : Service() {
    companion object {
        private const val TAG = "KeepAliveService"
        private const val CHANNEL_ID = "zeroframe_keep_alive_min"
        private const val ALERT_CHANNEL_ID = "zeroframe_watchdog"
        private const val NOTIFICATION_ID = 1099
        const val EXTRA_IN_SESSION = "in_session"
        const val EXTRA_HAS_WATCHDOG = "has_watchdog"
        const val EXTRA_TEXT = "text"
        const val EXTRA_TOKEN = "token"
        const val EXTRA_BASE_URL = "base_url"
        const val EXTRA_SINCE_ID = "since_id"

        val lastNativeAlertId = AtomicLong(-1L)

        fun startOrUpdate(
            context: Context,
            inSession: Boolean,
            hasWatchdog: Boolean,
            text: String,
            token: String,
            baseUrl: String,
            sinceId: Long
        ) {
            val intent = Intent(context, KeepAliveService::class.java).apply {
                putExtra(EXTRA_IN_SESSION, inSession)
                putExtra(EXTRA_HAS_WATCHDOG, hasWatchdog)
                putExtra(EXTRA_TEXT, text)
                putExtra(EXTRA_TOKEN, token)
                putExtra(EXTRA_BASE_URL, baseUrl)
                putExtra(EXTRA_SINCE_ID, sinceId)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                Log.w(TAG, "Failed to start KeepAliveService: ${e.message}")
            }
        }

        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, KeepAliveService::class.java))
            } catch (e: Exception) {
                Log.w(TAG, "Failed to stop KeepAliveService: ${e.message}")
            }
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    @Volatile private var inSession: Boolean = false
    @Volatile private var hasWatchdog: Boolean = false
    @Volatile private var authToken: String = ""
    @Volatile private var apiBaseUrl: String = ""
    private val pollerRunning = AtomicBoolean(false)
    private var pollerThread: Thread? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        inSession = intent?.getBooleanExtra(EXTRA_IN_SESSION, false) ?: false
        hasWatchdog = intent?.getBooleanExtra(EXTRA_HAS_WATCHDOG, false) ?: false
        val token = intent?.getStringExtra(EXTRA_TOKEN).orEmpty().trim()
        val baseUrl = intent?.getStringExtra(EXTRA_BASE_URL).orEmpty().trim().trimEnd('/')
        val sinceId = intent?.getLongExtra(EXTRA_SINCE_ID, -1L) ?: -1L

        if (token.isNotEmpty()) authToken = token
        if (baseUrl.isNotEmpty()) apiBaseUrl = baseUrl
        if (sinceId >= 0L && sinceId > lastNativeAlertId.get()) {
            lastNativeAlertId.set(sinceId)
        }

        if (!inSession && !hasWatchdog) {
            stopSelf()
            return START_NOT_STICKY
        }

        val text = intent?.getStringExtra(EXTRA_TEXT)?.takeIf { it.isNotBlank() }
            ?: if (inSession) "远控连接保护中" else "智能盯屏后台监听中"

        val notification = buildMinimalNotification(text)
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: Exception) {
            Log.e(TAG, "startForeground failed: ${e.message}", e)
            stopSelf()
            return START_NOT_STICKY
        }

        if (inSession) {
            acquireSessionLocks()
        } else {
            releaseSessionLocks()
        }

        if (hasWatchdog && authToken.isNotEmpty() && apiBaseUrl.isNotEmpty()) {
            ensurePollerRunning()
        } else {
            stopPoller()
        }
        return START_STICKY
    }

    override fun onDestroy() {
        stopPoller()
        releaseSessionLocks()
        super.onDestroy()
    }

    private fun ensurePollerRunning() {
        if (!pollerRunning.compareAndSet(false, true)) return
        val t = Thread({
            Log.i(TAG, "Native watchdog alert poller started (sinceId=${lastNativeAlertId.get()})")
            while (pollerRunning.get() && hasWatchdog && authToken.isNotEmpty()) {
                try {
                    pollOnce()
                } catch (e: Exception) {
                    Log.w(TAG, "Native watchdog poll error: ${e.message}")
                }
                try {
                    Thread.sleep(4000L)
                } catch (_: InterruptedException) {
                    break
                }
            }
            pollerRunning.set(false)
            Log.i(TAG, "Native watchdog alert poller stopped")
        }, "ZeroFrameWatchdogPoller")
        t.isDaemon = true
        pollerThread = t
        t.start()
    }

    private fun stopPoller() {
        pollerRunning.set(false)
        pollerThread?.interrupt()
        pollerThread = null
    }

    private fun pollOnce() {
        val token = authToken
        val base = apiBaseUrl
        if (token.isEmpty() || base.isEmpty()) return
        val since = lastNativeAlertId.get()
        val url = URL("$base/api/rp/watchdog/alerts?since_id=$since")
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = 5000
            readTimeout = 5000
            setRequestProperty("Authorization", "Bearer $token")
        }
        try {
            if (conn.responseCode != 200) return
            val body = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            val json = JSONObject(body)
            if (!json.optBoolean("ok", false)) return
            val latestId = json.optLong("latest_id", since)
            val wasInit = since < 0L
            if (latestId > lastNativeAlertId.get()) {
                lastNativeAlertId.set(latestId)
            }
            if (wasInit) return
            val alerts = json.optJSONArray("alerts") ?: return
            var postedAny = false
            for (i in 0 until alerts.length()) {
                val item = alerts.optJSONObject(i) ?: continue
                val id = item.optLong("id", 0L)
                if (id > lastNativeAlertId.get()) {
                    lastNativeAlertId.set(id)
                }
                val title = item.optString("title", "ZeroFrame 智能盯屏提醒")
                    .ifBlank { "ZeroFrame 智能盯屏提醒" }
                val text = item.optString("body", "")
                if (text.isNotBlank()) {
                    postHighPriorityAlert(id.toInt(), title, text)
                    postedAny = true
                }
            }
            if (postedAny) {
                // Check if any active tasks remain; if not and not in session, auto-stop service.
                val stillHasTasks = checkHasActiveTasks(base, token)
                if (!stillHasTasks) {
                    hasWatchdog = false
                    if (!inSession) {
                        stopPoller()
                        stopSelf()
                    }
                }
            }
        } finally {
            conn.disconnect()
        }
    }

    private fun checkHasActiveTasks(base: String, token: String): Boolean {
        return try {
            val conn = (URL("$base/api/rp/watchdog/tasks").openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = 4000
                readTimeout = 4000
                setRequestProperty("Authorization", "Bearer $token")
            }
            try {
                if (conn.responseCode != 200) return true
                val body = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                val arr = JSONObject(body).optJSONArray("tasks")
                arr != null && arr.length() > 0
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            true
        }
    }

    private fun postHighPriorityAlert(alertId: Int, title: String, body: String) {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    ALERT_CHANNEL_ID,
                    "零帧远控 · 智能盯屏提醒",
                    NotificationManager.IMPORTANCE_HIGH
                ).apply {
                    description = "电脑画面变化、静止超时或进程结束提醒"
                    enableVibration(true)
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                }
                nm.createNotificationChannel(channel)
            }
            val launchIntent = Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
                action = Intent.ACTION_MAIN
                addCategory(Intent.CATEGORY_LAUNCHER)
            }
            val pendingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }
            val pi = PendingIntent.getActivity(this, 3000 + (alertId and 0x7FFF), launchIntent, pendingFlags)
            val notification = NotificationCompat.Builder(this, ALERT_CHANNEL_ID)
                .setSmallIcon(R.mipmap.ic_stat_logo)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(NotificationCompat.BigTextStyle().bigText(body))
                .setDefaults(Notification.DEFAULT_ALL)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()
            nm.notify(3000 + (alertId and 0x7FFF), notification)
            Log.i(TAG, "Posted native background watchdog alert id=$alertId title=$title")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to post native alert: ${e.message}", e)
        }
    }

    private fun buildMinimalNotification(text: String): Notification {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            // Remove older visible channel if present so user doesn't see lockscreen card.
            try {
                nm.deleteNotificationChannel("zeroframe_keep_alive")
            } catch (_: Exception) {}
            val channel = NotificationChannel(
                CHANNEL_ID,
                "零帧远控 · 后台连接保护",
                NotificationManager.IMPORTANCE_MIN
            ).apply {
                description = "仅在远控中或开启智能盯屏时按需运行（锁屏不显示）"
                setShowBadge(false)
                setSound(null, null)
                enableVibration(false)
                lockscreenVisibility = Notification.VISIBILITY_SECRET
            }
            nm.createNotificationChannel(channel)
        }
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
        }
        val pendingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pi = PendingIntent.getActivity(this, NOTIFICATION_ID, launchIntent, pendingFlags)
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_stat_logo)
            .setContentTitle("零帧远控")
            .setContentText(text)
            .setOngoing(true)
            .setSilent(true)
            .setShowWhen(false)
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .setVisibility(NotificationCompat.VISIBILITY_SECRET)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setContentIntent(pi)
            .build()
    }

    @Suppress("DEPRECATION")
    private fun acquireSessionLocks() {
        try {
            if (wakeLock == null) {
                val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                wakeLock = pm.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "ZeroFrame:RemoteSessionKeepAlive"
                ).apply { setReferenceCounted(false) }
            }
            if (wakeLock?.isHeld != true) {
                wakeLock?.acquire(4 * 60 * 60 * 1000L)
            }
        } catch (e: Exception) {
            Log.w(TAG, "acquire wakeLock failed: ${e.message}")
        }
        try {
            if (wifiLock == null) {
                val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wm.createWifiLock(mode, "ZeroFrame:RemoteSessionWifi")
                    .apply { setReferenceCounted(false) }
            }
            if (wifiLock?.isHeld != true) {
                wifiLock?.acquire()
            }
        } catch (e: Exception) {
            Log.w(TAG, "acquire wifiLock failed: ${e.message}")
        }
    }

    private fun releaseSessionLocks() {
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Exception) {}
        try {
            if (wifiLock?.isHeld == true) wifiLock?.release()
        } catch (_: Exception) {}
    }
}
