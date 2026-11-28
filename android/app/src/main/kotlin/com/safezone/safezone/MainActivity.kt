package com.safezone.safezone

import android.content.Intent
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private val channelName = "safezone/sos_alarm"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> result.success(startAlarm())
                    "stop" -> result.success(stopAlarm())
                    "isRunning" -> result.success(SosAlarmService.isRunning)
                    "pulseVibration" -> {
                        SosAlarmService.pulseVibration(applicationContext)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun startAlarm(): Boolean {
        return try {
            val intent = Intent(this, SosAlarmService::class.java)
                .setAction(SosAlarmService.ACTION_START)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun stopAlarm(): Boolean {
        return try {
            stopService(Intent(this, SosAlarmService::class.java))
            true
        } catch (_: Throwable) {
            false
        }
    }
}
