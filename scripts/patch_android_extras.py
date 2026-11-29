import json
import re
import sys
from pathlib import Path

src_main = Path("android/app/src/main")
if src_main.exists():
    for kt in src_main.rglob("MainActivity.kt"):
        txt = kt.read_text(encoding="utf-8", errors="ignore")
        m_pkg = re.search(r"^\s*package\s+([A-Za-z0-9_.]+)", txt, re.M)
        pkg_name = m_pkg.group(1) if m_pkg else "jp.tsunagarucall.tsunagaru_call"

        keep_alive_kt = f"""package {pkg_name}

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

class CallKeepAliveService : Service() {{
    companion object {{
        private const val CHANNEL_ID = "tsunagaru_keepalive_ch"
        private const val NOTIF_ID = 41091
    }}

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {{
        try {{
            val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {{
                val ch = NotificationChannel(
                    CHANNEL_ID,
                    "着信待機サービス",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {{
                    description = "画面消灯中・アプリ外でも着信を受け取るための待機通知"
                    setSound(null, null)
                    enableVibration(false)
                }}
                nm.createNotificationChannel(ch)
            }}
            val launchIntent = Intent(this, MainActivity::class.java).apply {{
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            }}
            val pi = PendingIntent.getActivity(
                this,
                0,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {{
                Notification.Builder(this, CHANNEL_ID)
            }} else {{
                @Suppress("DEPRECATION")
                Notification.Builder(this)
            }}
            val notif = builder
                .setContentTitle("trancefer 着信待機中")
                .setContentText("画面消灯中も着信を受け取れます")
                .setSmallIcon(android.R.drawable.stat_sys_phone_call)
                .setContentIntent(pi)
                .setOngoing(true)
                .build()

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {{
                startForeground(
                    NOTIF_ID,
                    notif,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING
                )
            }} else {{
                startForeground(NOTIF_ID, notif)
            }}
        }} catch (_: Throwable) {{
        }}
        return START_STICKY
    }}
}}
"""
        (kt.parent / "CallKeepAliveService.kt").write_text(keep_alive_kt, encoding="utf-8")

        audio_helper_kt = f"""package {pkg_name}

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Person
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.media.AudioAttributes
import android.media.Ringtone
import android.media.RingtoneManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager

object CallAudioHelper {{
    private const val INCOMING_CHANNEL_ID = "tsunagaru_incoming_call_v3"
    private const val INCOMING_NOTIF_ID = 41092

    private var activeRingtone: Ringtone? = null
    private var screenWakeLock: PowerManager.WakeLock? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var ringLoopRunnable: Runnable? = null

    private fun getVibrator(context: Context): Vibrator? {{
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {{
            val vm = context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
            vm?.defaultVibrator
        }} else {{
            @Suppress("DEPRECATION")
            context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
        }}
    }}

    fun startRingtoneAndWake(context: Context) {{
        stopRingtone(context)
        val appCtx = context.applicationContext
        try {{
            val pm = appCtx.getSystemService(Context.POWER_SERVICE) as? PowerManager
            if (pm != null) {{
                @Suppress("DEPRECATION")
                val wl = pm.newWakeLock(
                    PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
                    "tsunagaru:incoming_call_wake"
                )
                wl.setReferenceCounted(false)
                wl.acquire(25_000L)
                screenWakeLock = wl
            }}
        }} catch (_: Throwable) {{
        }}

        try {{
            val uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
            val rt = RingtoneManager.getRingtone(appCtx, uri)
            if (rt != null) {{
                rt.audioAttributes = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {{
                    rt.isLooping = true
                }}
                rt.play()
                activeRingtone = rt
                val loop = object : Runnable {{
                    override fun run() {{
                        val current = activeRingtone ?: return
                        try {{
                            if (!current.isPlaying) {{
                                current.play()
                            }}
                        }} catch (_: Throwable) {{
                        }}
                        mainHandler.postDelayed(this, 3000L)
                    }}
                }}
                ringLoopRunnable = loop
                mainHandler.postDelayed(loop, 3000L)
            }}
        }} catch (_: Throwable) {{
        }}

        try {{
            val vib = getVibrator(appCtx)
            if (vib != null && vib.hasVibrator()) {{
                val timings = longArrayOf(0L, 600L, 600L, 600L, 1200L)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {{
                    vib.vibrate(VibrationEffect.createWaveform(timings, 0))
                }} else {{
                    @Suppress("DEPRECATION")
                    vib.vibrate(timings, 0)
                }}
            }}
        }} catch (_: Throwable) {{
        }}
    }}

    fun stopRingtone(context: Context) {{
        ringLoopRunnable?.let {{ mainHandler.removeCallbacks(it) }}
        ringLoopRunnable = null
        try {{
            activeRingtone?.stop()
        }} catch (_: Throwable) {{
        }}
        activeRingtone = null
        try {{
            getVibrator(context.applicationContext)?.cancel()
        }} catch (_: Throwable) {{
        }}
        try {{
            screenWakeLock?.let {{ if (it.isHeld) it.release() }}
        }} catch (_: Throwable) {{
        }}
        screenWakeLock = null
    }}

    fun showIncomingCallPopup(
        context: Context,
        callId: String,
        groupId: String,
        groupName: String,
        callerName: String,
        isVideo: Boolean,
        ringtone: String
    ) {{
        val appCtx = context.applicationContext
        startRingtoneAndWake(appCtx)

        try {{
            val nm = appCtx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {{
                val ch = NotificationChannel(
                    INCOMING_CHANNEL_ID,
                    "着信ポップアップ",
                    NotificationManager.IMPORTANCE_HIGH
                ).apply {{
                    description = "画面消灯中や他アプリ使用中でも着信を表示するチャンネル"
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                    enableVibration(true)
                    setSound(null, null)
                }}
                nm.createNotificationChannel(ch)
            }}

            val safeCaller = if (callerName.isBlank()) "着信" else callerName
            val callTypeLabel = if (isVideo) "ビデオ通話の着信" else "音声通話の着信"

            fun buildMainIntent(actionName: String): Intent {{
                return Intent(appCtx, MainActivity::class.java).apply {{
                    addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or
                            Intent.FLAG_ACTIVITY_SINGLE_TOP or
                            Intent.FLAG_ACTIVITY_CLEAR_TOP
                    )
                    putExtra("incoming_call_action", actionName)
                    putExtra("call_id", callId)
                    putExtra("group_id", groupId)
                    putExtra("group_name", groupName)
                    putExtra("caller_name", safeCaller)
                    putExtra("is_video", isVideo)
                    putExtra("ringtone", ringtone)
                }}
            }}

            val fullScreenPi = PendingIntent.getActivity(
                appCtx,
                1001,
                buildMainIntent("show"),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val acceptPi = PendingIntent.getActivity(
                appCtx,
                1002,
                buildMainIntent("accept"),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val declineIntent = Intent(appCtx, IncomingCallActionReceiver::class.java).apply {{
                putExtra("incoming_call_action", "reject")
                putExtra("call_id", callId)
            }}
            val declinePi = PendingIntent.getBroadcast(
                appCtx,
                1003,
                declineIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {{
                Notification.Builder(appCtx, INCOMING_CHANNEL_ID)
            }} else {{
                @Suppress("DEPRECATION")
                Notification.Builder(appCtx)
            }}

            builder
                .setSmallIcon(android.R.drawable.sym_call_incoming)
                .setContentTitle(safeCaller)
                .setContentText("$callTypeLabel（$groupName）")
                .setCategory(Notification.CATEGORY_CALL)
                .setVisibility(Notification.VISIBILITY_PUBLIC)
                .setOngoing(true)
                .setAutoCancel(false)
                .setContentIntent(fullScreenPi)
                .setFullScreenIntent(fullScreenPi, true)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {{
                val callerPerson = Person.Builder()
                    .setName(safeCaller)
                    .setImportant(true)
                    .build()
                builder.setStyle(
                    Notification.CallStyle.forIncomingCall(callerPerson, declinePi, acceptPi)
                )
            }} else {{
                val acceptAction = Notification.Action.Builder(
                    Icon.createWithResource(appCtx, android.R.drawable.sym_action_call),
                    "応答",
                    acceptPi
                ).build()
                val declineAction = Notification.Action.Builder(
                    Icon.createWithResource(appCtx, android.R.drawable.ic_menu_close_clear_cancel),
                    "拒否",
                    declinePi
                ).build()
                builder.addAction(declineAction)
                builder.addAction(acceptAction)
            }}

            val notif = builder.build()
            notif.flags = notif.flags or Notification.FLAG_INSISTENT
            nm.notify(INCOMING_NOTIF_ID, notif)
        }} catch (_: Throwable) {{
        }}
    }}

    fun dismissIncomingCallPopup(context: Context) {{
        stopRingtone(context)
        try {{
            val nm = context.applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.cancel(INCOMING_NOTIF_ID)
        }} catch (_: Throwable) {{
        }}
    }}
}}
"""
        (kt.parent / "CallAudioHelper.kt").write_text(audio_helper_kt, encoding="utf-8")

        receiver_kt = f"""package {pkg_name}

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class IncomingCallActionReceiver : BroadcastReceiver() {{
    override fun onReceive(context: Context, intent: Intent?) {{
        val action = intent?.getStringExtra("incoming_call_action") ?: return
        val callId = intent.getStringExtra("call_id") ?: ""
        CallAudioHelper.dismissIncomingCallPopup(context)
        if (action == "reject") {{
            MainActivity.dispatchCallAction(
                mapOf(
                    "action" to "reject",
                    "callId" to callId
                )
            )
        }}
    }}
}}
"""
        (kt.parent / "IncomingCallActionReceiver.kt").write_text(receiver_kt, encoding="utf-8")

        fcm_service_kt = f"""package {pkg_name}

import com.google.firebase.messaging.RemoteMessage
import io.flutter.plugins.firebase.messaging.FlutterFirebaseMessagingService
import kotlin.math.abs

class TsunagaruFcmService : FlutterFirebaseMessagingService() {{
    override fun onMessageReceived(remoteMessage: RemoteMessage) {{
        val data = remoteMessage.data
        val type = data["type"] ?: ""
        if (type == "incoming_call") {{
            val sentMs = data["sentAtEpochMs"]?.toLongOrNull() ?: System.currentTimeMillis()
            if (abs(System.currentTimeMillis() - sentMs) <= 120_000L) {{
                CallAudioHelper.showIncomingCallPopup(
                    context = applicationContext,
                    callId = data["callId"] ?: "",
                    groupId = data["groupId"] ?: "family",
                    groupName = data["groupName"] ?: "着信",
                    callerName = data["callerName"] ?: "相手",
                    isVideo = (data["isVideo"] ?: "false") == "true",
                    ringtone = data["ringtone"] ?: "家族ベル"
                )
            }}
            return
        }} else if (type == "cancel_call") {{
            CallAudioHelper.dismissIncomingCallPopup(applicationContext)
            return
        }}
        super.onMessageReceived(remoteMessage)
    }}
}}
"""
        (kt.parent / "TsunagaruFcmService.kt").write_text(fcm_service_kt, encoding="utf-8")

        main_kt = f"""package {pkg_name}

import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {{
    companion object {{
        private var activeChannel: MethodChannel? = null
        private var pendingAction: Map<String, Any>? = null
        private val staticHandler = Handler(Looper.getMainLooper())

        fun dispatchCallAction(payload: Map<String, Any>) {{
            staticHandler.post {{
                val ch = activeChannel
                if (ch != null) {{
                    try {{
                        ch.invokeMethod("onCallAction", payload)
                        return@post
                    }} catch (_: Throwable) {{
                    }}
                }}
                pendingAction = payload
            }}
        }}
    }}

    private val channelName = "jp.tsunagarucall.tsunagaru_call/call_native"
    private var localChannel: MethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {{
        super.onCreate(savedInstanceState)
        enableLockScreenWake()
        handleCallIntent(intent)
    }}

    override fun onNewIntent(intent: Intent) {{
        super.onNewIntent(intent)
        setIntent(intent)
        enableLockScreenWake()
        handleCallIntent(intent)
    }}

    private fun enableLockScreenWake() {{
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {{
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        }} else {{
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            )
        }}
    }}

    private fun handleCallIntent(intent: Intent?) {{
        val action = intent?.getStringExtra("incoming_call_action") ?: return
        if (action.isEmpty()) return
        val callId = intent.getStringExtra("call_id") ?: ""
        val groupId = intent.getStringExtra("group_id") ?: "family"
        val groupName = intent.getStringExtra("group_name") ?: "着信"
        val callerName = intent.getStringExtra("caller_name") ?: "相手"
        val isVideo = intent.getBooleanExtra("is_video", false)
        val ringtone = intent.getStringExtra("ringtone") ?: "家族ベル"
        intent.removeExtra("incoming_call_action")

        if (action == "accept") {{
            CallAudioHelper.dismissIncomingCallPopup(this)
            try {{
                val km = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && km != null && km.isKeyguardLocked) {{
                    km.requestDismissKeyguard(this, null)
                }}
            }} catch (_: Throwable) {{
            }}
            dispatchCallAction(
                mapOf(
                    "action" to "accept",
                    "callId" to callId,
                    "groupId" to groupId,
                    "groupName" to groupName,
                    "callerName" to callerName,
                    "isVideo" to isVideo,
                    "ringtone" to ringtone
                )
            )
        }} else if (action == "show") {{
            dispatchCallAction(
                mapOf(
                    "action" to "show",
                    "callId" to callId,
                    "groupId" to groupId,
                    "groupName" to groupName,
                    "callerName" to callerName,
                    "isVideo" to isVideo,
                    "ringtone" to ringtone
                )
            )
        }} else if (action == "reject") {{
            CallAudioHelper.dismissIncomingCallPopup(this)
            dispatchCallAction(mapOf("action" to "reject", "callId" to callId))
        }}
    }}

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {{
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        localChannel = channel
        activeChannel = channel
        channel.setMethodCallHandler {{ call, result ->
            when (call.method) {{
                "startKeepAlive" -> {{
                    startKeepAliveService()
                    result.success(null)
                }}
                "stopKeepAlive" -> {{
                    stopKeepAliveService()
                    result.success(null)
                }}
                "startRingtone" -> {{
                    CallAudioHelper.startRingtoneAndWake(this)
                    result.success(null)
                }}
                "stopRingtone" -> {{
                    CallAudioHelper.stopRingtone(this)
                    result.success(null)
                }}
                "showIncomingCallPopup" -> {{
                    val callId = call.argument<String>("callId") ?: ""
                    val groupId = call.argument<String>("groupId") ?: "family"
                    val groupName = call.argument<String>("groupName") ?: "着信"
                    val callerName = call.argument<String>("callerName") ?: "相手"
                    val isVideo = call.argument<Boolean>("isVideo") ?: false
                    val ringtone = call.argument<String>("ringtone") ?: "家族ベル"
                    CallAudioHelper.showIncomingCallPopup(
                        this,
                        callId,
                        groupId,
                        groupName,
                        callerName,
                        isVideo,
                        ringtone
                    )
                    result.success(null)
                }}
                "dismissIncomingCallPopup" -> {{
                    CallAudioHelper.dismissIncomingCallPopup(this)
                    result.success(null)
                }}
                "consumePendingCallAction" -> {{
                    val p = pendingAction
                    pendingAction = null
                    result.success(p)
                }}
                "getCallReadyStatus" -> {{
                    val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                    val ignoringBattery = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && pm != null) {{
                        pm.isIgnoringBatteryOptimizations(packageName)
                    }} else {{
                        true
                    }}
                    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                    val canFullScreen = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE && nm != null) {{
                        nm.canUseFullScreenIntent()
                    }} else {{
                        true
                    }}
                    result.success(
                        mapOf(
                            "ignoringBattery" to ignoringBattery,
                            "canFullScreen" to canFullScreen
                        )
                    )
                }}
                "openBatterySettings" -> {{
                    try {{
                        startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                    }} catch (_: Throwable) {{
                        try {{
                            startActivity(
                                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {{
                                    data = Uri.parse("package:$packageName")
                                }}
                            )
                        }} catch (_: Throwable) {{
                        }}
                    }}
                    result.success(null)
                }}
                "openFullScreenSettings" -> {{
                    try {{
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {{
                            startActivity(
                                Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT).apply {{
                                    data = Uri.parse("package:$packageName")
                                }}
                            )
                        }} else {{
                            startActivity(
                                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {{
                                    putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                                }}
                            )
                        }}
                    }} catch (_: Throwable) {{
                        try {{
                            startActivity(
                                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {{
                                    putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                                }}
                            )
                        }} catch (_: Throwable) {{
                        }}
                    }}
                    result.success(null)
                }}
                "setCallAudioMode" -> {{
                    val inCall = call.argument<Boolean>("inCall") ?: false
                    val speakerOn = call.argument<Boolean>("speakerOn") ?: false
                    setCallAudioMode(inCall, speakerOn)
                    result.success(null)
                }}
                else -> result.notImplemented()
            }}
        }}
    }}

    private fun startKeepAliveService() {{
        try {{
            val intent = Intent(this, CallKeepAliveService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {{
                startForegroundService(intent)
            }} else {{
                startService(intent)
            }}
        }} catch (_: Throwable) {{
        }}
    }}

    private fun stopKeepAliveService() {{
        try {{
            stopService(Intent(this, CallKeepAliveService::class.java))
        }} catch (_: Throwable) {{
        }}
    }}

    private fun setCallAudioMode(inCall: Boolean, speakerOn: Boolean) {{
        try {{
            val am = getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
            if (inCall) {{
                CallAudioHelper.dismissIncomingCallPopup(this)
                am.mode = AudioManager.MODE_IN_COMMUNICATION
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {{
                    val targetType = if (speakerOn) {{
                        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                    }} else {{
                        AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
                    }}
                    val device = am.availableCommunicationDevices.firstOrNull {{ it.type == targetType }}
                    if (device != null) {{
                        am.setCommunicationDevice(device)
                    }}
                }} else {{
                    @Suppress("DEPRECATION")
                    am.isSpeakerphoneOn = speakerOn
                }}
            }} else {{
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {{
                    am.clearCommunicationDevice()
                }} else {{
                    @Suppress("DEPRECATION")
                    am.isSpeakerphoneOn = false
                }}
                am.mode = AudioManager.MODE_NORMAL
            }}
        }} catch (_: Throwable) {{
        }}
    }}

    override fun onDestroy() {{
        if (activeChannel === localChannel) {{
            activeChannel = null
        }}
        super.onDestroy()
    }}
}}
"""
        kt.write_text(main_kt, encoding="utf-8")
        print(f"[patch] Installed native call popup, audio & FCM service ({pkg_name})")

    for jv in src_main.rglob("MainActivity.java"):
        txt = jv.read_text(encoding="utf-8", errors="ignore")
        orig = txt
        txt = txt.replace(
            "io.flutter.embedding.android.FlutterActivity",
            "io.flutter.embedding.android.FlutterFragmentActivity",
        )
        txt = re.sub(r"extends\s+FlutterActivity\b", "extends FlutterFragmentActivity", txt)
        if txt != orig:
            jv.write_text(txt, encoding="utf-8")

# R8 保護ルールを android/app/ へ配置
pg_src = Path("scripts/proguard-rules.pro")
if pg_src.exists() and Path("android/app").exists():
    Path("android/app/proguard-rules.pro").write_text(pg_src.read_text(encoding="utf-8"), encoding="utf-8")
    print("[patch] Installed android/app/proguard-rules.pro")

# 外部の平文 HTTP は禁止しつつ、just_audio 等の端末内ループバック (127.0.0.1/localhost) のみ許可
xml_dir = Path("android/app/src/main/res/xml")
if Path("android/app/src/main").exists():
    xml_dir.mkdir(parents=True, exist_ok=True)
    (xml_dir / "network_security_config.xml").write_text(
        """<?xml version="1.0" encoding="utf-8"?>
<network-security-config>
    <base-config cleartextTrafficPermitted="false" />
    <domain-config cleartextTrafficPermitted="true">
        <domain includeSubdomains="false">127.0.0.1</domain>
        <domain includeSubdomains="false">localhost</domain>
    </domain-config>
</network-security-config>
""",
        encoding="utf-8",
    )

manifest = Path("android/app/src/main/AndroidManifest.xml")
if manifest.exists():
    mtxt = manifest.read_text(encoding="utf-8", errors="ignore")
    orig_m = mtxt

    # 既存の READ_EXTERNAL_STORAGE に maxSdkVersion="32" が無ければ強制付与
    def enforce_max_sdk32(match: re.Match) -> str:
        tag = match.group(0)
        if "android:maxSdkVersion" in tag:
            return tag
        return tag.replace("/>", ' android:maxSdkVersion="32" />')

    mtxt = re.sub(
        r'<uses-permission\b[^>]*android:name="android\.permission\.READ_EXTERNAL_STORAGE"[^>]*/>',
        enforce_max_sdk32,
        mtxt,
    )

    permissions = [
        ("android.permission.INTERNET", ""),
        ("android.permission.ACCESS_NETWORK_STATE", ""),
        ("android.permission.CAMERA", ""),
        ("android.permission.RECORD_AUDIO", ""),
        ("android.permission.MODIFY_AUDIO_SETTINGS", ""),
        ("android.permission.BLUETOOTH_CONNECT", ""),
        ("android.permission.POST_NOTIFICATIONS", ""),
        ("android.permission.USE_BIOMETRIC", ""),
        ("android.permission.USE_FINGERPRINT", ""),
        ("android.permission.REQUEST_INSTALL_PACKAGES", ""),
        ("android.permission.USE_FULL_SCREEN_INTENT", ""),
        ("android.permission.FOREGROUND_SERVICE", ""),
        ("android.permission.FOREGROUND_SERVICE_MICROPHONE", ""),
        ("android.permission.FOREGROUND_SERVICE_PHONE_CALL", ""),
        ("android.permission.FOREGROUND_SERVICE_REMOTE_MESSAGING", ""),
        ("android.permission.WAKE_LOCK", ""),
        ("android.permission.VIBRATE", ""),
        ("android.permission.READ_MEDIA_IMAGES", ""),
        ("android.permission.READ_MEDIA_VIDEO", ""),
        ("android.permission.READ_MEDIA_AUDIO", ""),
        ("android.permission.READ_EXTERNAL_STORAGE", ' android:maxSdkVersion="32"'),
    ]
    perm_inserts = [
        f'    <uses-permission android:name="{perm}"{extra} />'
        for perm, extra in permissions
        if f'android:name="{perm}"' not in mtxt
    ]
    if perm_inserts:
        mtxt = re.sub(r"(?m)^([ \t]*<application\b)", "\n".join(perm_inserts) + "\n" + r"\1", mtxt, count=1)

    # MainActivity に showWhenLocked と turnScreenOn を個別に保証
    def patch_main_activity(match: re.Match) -> str:
        tag = match.group(0)
        for attr in ("android:showWhenLocked", "android:turnScreenOn"):
            if attr not in tag:
                tag = tag.replace(
                    'android:name=".MainActivity"',
                    f'android:name=".MainActivity"\n            {attr}="true"',
                    1,
                )
        return tag

    mtxt = re.sub(r'<activity\b[^>]*android:name="\.MainActivity"[^>]*>', patch_main_activity, mtxt, count=1, flags=re.S)

    query_items = [
        ("works.jubilee.timetree", '        <package android:name="works.jubilee.timetree" />'),
        ("jp.naver.line.android", '        <package android:name="jp.naver.line.android" />'),
        ('android:scheme="timetree"', '        <intent>\n            <action android:name="android.intent.action.VIEW" />\n            <data android:scheme="timetree" />\n        </intent>'),
        ('android:scheme="line"', '        <intent>\n            <action android:name="android.intent.action.VIEW" />\n            <data android:scheme="line" />\n        </intent>'),
        ('android:scheme="https"', '        <intent>\n            <action android:name="android.intent.action.VIEW" />\n            <data android:scheme="https" />\n        </intent>'),
    ]
    missing_queries = [snippet for key, snippet in query_items if key not in mtxt]
    if missing_queries:
        q_body = "\n".join(missing_queries) + "\n"
        if "</queries>" in mtxt:
            mtxt = mtxt.replace("</queries>", q_body + "    </queries>", 1)
        else:
            mtxt = re.sub(r"(?m)^([ \t]*<application\b)", "    <queries>\n" + q_body + "    </queries>\n" + r"\1", mtxt, count=1)

    # XML コメントを避けて行頭インデント付きの <application ...> タグのみを硬化
    def harden_application_tag(match: re.Match) -> str:
        tag = match.group(0)
        attrs = {
            "android:label": "trancefer",
            "android:allowBackup": "false",
            "android:usesCleartextTraffic": "false",
            "android:networkSecurityConfig": "@xml/network_security_config",
        }
        for attr, val in attrs.items():
            pattern = rf'{re.escape(attr)}="[^"]*"'
            if re.search(pattern, tag):
                tag = re.sub(pattern, f'{attr}="{val}"', tag, count=1)
            else:
                tag = tag.replace("<application", f'<application\n        {attr}="{val}"', 1)
        return tag

    mtxt, app_hits = re.subn(r"(?ms)^[ \t]*<application\b[^>]*>", harden_application_tag, mtxt, count=1)
    if app_hits != 1:
        print("[error] Could not locate <application> tag in AndroidManifest.xml", file=sys.stderr)
        sys.exit(1)

    if "CallKeepAliveService" not in mtxt and "</application>" in mtxt:
        mtxt = mtxt.replace(
            "</application>",
            '        <service\n            android:name=".CallKeepAliveService"\n            android:exported="false"\n            android:stopWithTask="false"\n            android:foregroundServiceType="remoteMessaging" />\n        <receiver\n            android:name=".IncomingCallActionReceiver"\n            android:exported="false" />\n    </application>',
            1,
        )
    if "TsunagaruFcmService" not in mtxt and "</application>" in mtxt:
        mtxt = mtxt.replace(
            "</application>",
            '        <service\n            android:name=".TsunagaruFcmService"\n            android:exported="false">\n            <intent-filter android:priority="1000">\n                <action android:name="com.google.firebase.MESSAGING_EVENT" />\n            </intent-filter>\n        </service>\n    </application>',
            1,
        )

    if mtxt != orig_m:
        manifest.write_text(mtxt, encoding="utf-8")

gs_json = Path("android/app/google-services.json")
if gs_json.exists():
    try:
        gs_data = json.loads(gs_json.read_text(encoding="utf-8", errors="ignore"))
        pkgs = [
            c.get("client_info", {}).get("android_client_info", {}).get("package_name", "")
            for c in gs_data.get("client", [])
        ]
        print(f"[patch] google-services.json packages: {pkgs}")
    except Exception as exc:
        print(f"[error] Failed reading google-services.json: {exc}", file=sys.stderr)
        sys.exit(1)

    app_id = None
    for afile in (Path("android/app/build.gradle.kts"), Path("android/app/build.gradle")):
        if afile.exists():
            atxt = afile.read_text(encoding="utf-8", errors="ignore")
            m = re.search(r'applicationId\s*=?\s*["\']([^"\']+)["\']', atxt)
            if m:
                app_id = m.group(1)
                break
    if app_id and pkgs and app_id not in pkgs:
        print(f"[error] applicationId ({app_id}) not found in google-services.json ({pkgs})", file=sys.stderr)
        sys.exit(1)

    settings_applied = False
    for sfile in (Path("android/settings.gradle.kts"), Path("android/settings.gradle")):
        if sfile.exists():
            stxt = sfile.read_text(encoding="utf-8", errors="ignore")
            if "com.google.gms.google-services" in stxt:
                settings_applied = True
                break
            line = (
                '    id("com.google.gms.google-services") version "4.4.2" apply false'
                if sfile.suffix == ".kts"
                else '    id "com.google.gms.google-services" version "4.4.2" apply false'
            )
            new_stxt, n = re.subn(r"(?m)^(plugins\s*\{)", rf"\1\n{line}", stxt, count=1)
            if n > 0:
                sfile.write_text(new_stxt, encoding="utf-8")
                settings_applied = True
                break

    if not settings_applied:
        for bfile in (Path("android/build.gradle.kts"), Path("android/build.gradle")):
            if bfile.exists() and "com.google.gms:google-services" in bfile.read_text(encoding="utf-8", errors="ignore"):
                settings_applied = True
                break

    app_applied = False
    for afile in (Path("android/app/build.gradle.kts"), Path("android/app/build.gradle")):
        if afile.exists():
            atxt = afile.read_text(encoding="utf-8", errors="ignore")
            if "com.google.gms.google-services" in atxt:
                app_applied = True
                break
            line = (
                '    id("com.google.gms.google-services")'
                if afile.suffix == ".kts"
                else '    id "com.google.gms.google-services"'
            )
            new_atxt, n = re.subn(r"(?m)^(plugins\s*\{)", rf"\1\n{line}", atxt, count=1)
            if n > 0:
                afile.write_text(new_atxt, encoding="utf-8")
                app_applied = True
                break

    if not (settings_applied and app_applied):
        print(
            f"[error] Google Services plugin could not be enabled (settings={settings_applied}, app={app_applied})",
            file=sys.stderr,
        )
        sys.exit(1)
    print("[patch] Google Services plugin verified/enabled.")
