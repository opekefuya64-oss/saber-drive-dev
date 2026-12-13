package com.adilhanney.saber

import android.app.ActivityManager
import android.content.Intent.FLAG_ACTIVITY_NEW_TASK
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import androidx.core.view.WindowCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity: FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val app = applicationContext
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "saber.drive/device")
            .setMethodCallHandler { call, result ->
                if (call.method != "readStatus") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val services = try {
                    @Suppress("DEPRECATION")
                    val info = app.packageManager.getApplicationInfo("com.google.android.gms", 0)
                    if (info.enabled) "enabled" else "disabled"
                } catch (_: PackageManager.NameNotFoundException) {
                    "missing"
                } catch (_: SecurityException) {
                    "unknown"
                }
                val restricted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    app.getSystemService(ActivityManager::class.java)?.isBackgroundRestricted
                } else null
                val power = app.getSystemService(PowerManager::class.java)
                result.success(mapOf(
                    "api" to Build.VERSION.SDK_INT,
                    "services" to services,
                    "restricted" to restricted,
                    "powerExempt" to power?.isIgnoringBatteryOptimizations(app.packageName),
                    "powerSaver" to power?.isPowerSaveMode,
                ))
            }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        if (intent.getIntExtra("org.chromium.chrome.extra.TASK_ID", -1) == this.taskId) {
            this.finish()
            intent.addFlags(FLAG_ACTIVITY_NEW_TASK);
            startActivity(intent);
        }
        super.onCreate(savedInstanceState)

        WindowCompat.setDecorFitsSystemWindows(window, false)

        val windowInsetsController = WindowCompat.getInsetsController(window, window.decorView)
        windowInsetsController.isAppearanceLightNavigationBars = true
    }
}
