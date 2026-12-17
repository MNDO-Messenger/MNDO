package com.aisatconnect.aisat_connect

import android.app.Activity
import android.os.Build
import android.view.WindowManager
import androidx.annotation.NonNull
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val CHANNEL = "mndo/screen_security"
    private var methodChannel: MethodChannel? = null
    // CRITICAL: Type as Any? instead of Activity.ScreenCaptureCallback? so that Dalvik/ART
    // on Android 13 and below (API < 34) does NOT attempt to resolve the missing API 34 class
    // during MainActivity class verification, which causes a fatal NoClassDefFoundError on launch!
    private var screenCaptureCallback: Any? = null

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

        setupScreenCaptureCallback()
    }

    private fun setScreenSecurity(enable: Boolean) {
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
                screenCaptureCallback = ScreenCaptureApi34Helper.register(this) {
                    runOnUiThread {
                        methodChannel?.invokeMethod("onScreenshotDetected", null)
                    }
                }
            } catch (e: Throwable) {
                android.util.Log.w("MainActivity", "Failed to register screen capture callback: ${e.message}")
            }
        }
    }

    override fun onDestroy() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            try {
                screenCaptureCallback?.let {
                    ScreenCaptureApi34Helper.unregister(this, it)
                }
            } catch (e: Throwable) {
                android.util.Log.w("MainActivity", "Failed to unregister screen capture callback: ${e.message}")
            }
        }
        screenCaptureCallback = null
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        super.onDestroy()
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private object ScreenCaptureApi34Helper {
        fun register(activity: Activity, onScreenshot: () -> Unit): Any {
            val callback = Activity.ScreenCaptureCallback {
                onScreenshot()
            }
            activity.registerScreenCaptureCallback(activity.mainExecutor, callback)
            return callback
        }

        fun unregister(activity: Activity, callback: Any) {
            if (callback is Activity.ScreenCaptureCallback) {
                activity.unregisterScreenCaptureCallback(callback)
            }
        }
    }
}
