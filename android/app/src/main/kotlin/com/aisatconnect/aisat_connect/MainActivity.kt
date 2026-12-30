package com.aisatconnect.aisat_connect

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.view.WindowManager
import androidx.annotation.NonNull
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val CHANNEL = "mndo/screen_security"
    private var methodChannel: MethodChannel? = null
    private var backgroundChannel: MethodChannel? = null

    companion object {
        private const val ENGINE_ID = "mndo_background"

        // Outlives the activity, like the engine may: a new window starts
        // without protection while Dart still expects it.
        private var isScreenSecure = false
    }

    // With "Stay connected" on, the engine is kept here when the app is swiped
    // away, and used again when it is reopened.
    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        FlutterEngineCache.getInstance().get(ENGINE_ID)

    override fun shouldDestroyEngineWithHost(): Boolean =
        !FlutterEngineCache.getInstance().contains(ENGINE_ID)
    private var screenCaptureCallback: Activity.ScreenCaptureCallback? = null

    override fun configureFlutterEngine(@NonNull flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        methodChannel = channel

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "setScreenSecurity" -> {
                    val enable = call.argument<Boolean>("enable") ?: true
                    setScreenSecurity(enable)
                    result.success(true)
                }
                "isScreenCaptureSupported" -> {
                    result.success(Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
                }
                else -> result.notImplemented()
            }
        }

        val background = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "mndo/background")
        backgroundChannel = background
        background.setMethodCallHandler { call, result ->
            when (call.method) {
                "setKeepRunning" -> {
                    if (call.argument<Boolean>("keep") == true) {
                        FlutterEngineCache.getInstance().put(ENGINE_ID, flutterEngine)
                    } else {
                        FlutterEngineCache.getInstance().remove(ENGINE_ID)
                    }
                    result.success(null)
                }
                "requestIgnoreBatteryOptimizations" -> {
                    requestIgnoreBatteryOptimizations()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        if (isScreenSecure) setScreenSecurity(true)
        setupScreenCaptureCallback()
    }

    @SuppressLint("BatteryLife")
    private fun requestIgnoreBatteryOptimizations() {
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        if (power.isIgnoringBatteryOptimizations(packageName)) return
        startActivity(
            Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName")
            )
        )
    }

    private fun setScreenSecurity(enable: Boolean) {
        isScreenSecure = enable
        runOnUiThread {
            if (enable) {
                window.setFlags(
                    WindowManager.LayoutParams.FLAG_SECURE,
                    WindowManager.LayoutParams.FLAG_SECURE
                )
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
            }
        }
    }

    private fun setupScreenCaptureCallback() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            try {
                val callback = Activity.ScreenCaptureCallback {
                    runOnUiThread {
                        methodChannel?.invokeMethod("onScreenshotDetected", null)
                    }
                }
                screenCaptureCallback = callback
                registerScreenCaptureCallback(mainExecutor, callback)
            } catch (e: Throwable) {
                android.util.Log.w("MainActivity", "Failed to register screen capture callback: ${e.message}")
            }
        }
    }

    override fun onDestroy() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            try {
                screenCaptureCallback?.let {
                    unregisterScreenCaptureCallback(it)
                }
            } catch (e: Throwable) {
                android.util.Log.w("MainActivity", "Failed to unregister screen capture callback: ${e.message}")
            }
        }
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        backgroundChannel?.setMethodCallHandler(null)
        backgroundChannel = null
        super.onDestroy()
    }
}
