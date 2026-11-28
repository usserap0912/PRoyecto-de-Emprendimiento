package com.safezone.safezone

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager

/**
 * Mantiene la alarma del S.O.S. sonando y vibrando aunque la app pase a
 * segundo plano, se navegue a otra pantalla o se apague la pantalla.
 *
 * Se ejecuta como servicio en primer plano para que Android no suspenda el
 * audio. Fuerza el volumen del canal de alarmas al máximo y usa una vibración
 * continua de máxima amplitud, tal como pidió el vecino para una emergencia.
 */
class SosAlarmService : Service() {

    companion object {
        const val CHANNEL_ID = "safezone_sos_alarm"
        const val NOTIFICATION_ID = 7701
        const val ACTION_START = "com.safezone.safezone.SOS_ALARM_START"
        const val ACTION_STOP = "com.safezone.safezone.SOS_ALARM_STOP"

        @Volatile
        var isRunning: Boolean = false
            private set

        /** Vibración fuerte y constante para el aviso recibido. */
        fun pulseVibration(context: Context) {
            if (isRunning) return
            try {
                val vibrator = vibratorFor(context) ?: return
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    vibrator.vibrate(
                        VibrationEffect.createOneShot(2_500L, VibrationEffect.DEFAULT_AMPLITUDE)
                    )
                } else {
                    @Suppress("DEPRECATION")
                    vibrator.vibrate(2_500L)
                }
            } catch (_: Throwable) {
                // Dispositivos sin vibrador o con el servicio restringido.
            }
        }

        private fun vibratorFor(context: Context): Vibrator? {
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val manager = context.getSystemService(VibratorManager::class.java)
                manager?.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
            }
        }
    }

    private var player: MediaPlayer? = null
    private var vibrator: Vibrator? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private val handler = Handler(Looper.getMainLooper())
    private val enforceVolume = object : Runnable {
        override fun run() {
            forceMaxAlarmVolume()
            handler.postDelayed(this, 1_000L)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopEverything()
            stopSelf()
            return START_NOT_STICKY
        }

        startAlarm()
        return START_STICKY
    }

    private fun startAlarm() {
        if (isRunning) return
        try {
            createChannel()
            startForeground(NOTIFICATION_ID, buildNotification())
        } catch (_: Throwable) {
            // Si el sistema rechaza el primer plano igual intentamos el audio.
        }

        acquireWakeLock()
        forceMaxAlarmVolume()
        startAudio()
        startVibration()
        isRunning = true
        handler.post(enforceVolume)
    }

    private fun startAudio() {
        try {
            player = MediaPlayer.create(this, R.raw.alarma_activacion)?.apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_ALARM)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                )
                isLooping = true
                setVolume(1f, 1f)
                start()
            }
        } catch (_: Throwable) {
            player = null
        }
    }

    private fun startVibration() {
        try {
            val current = vibratorFor(this) ?: return
            vibrator = current
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                // Sin pausas: 1,2 s encendido y repetición inmediata, amplitud máxima.
                current.vibrate(
                    VibrationEffect.createWaveform(
                        longArrayOf(0L, 1_200L),
                        intArrayOf(0, 255),
                        0
                    )
                )
            } else {
                @Suppress("DEPRECATION")
                current.vibrate(longArrayOf(0L, 1_200L), 0)
            }
        } catch (_: Throwable) {
            vibrator = null
        }
    }

    private fun forceMaxAlarmVolume() {
        try {
            val audio = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val max = audio.getStreamMaxVolume(AudioManager.STREAM_ALARM)
            if (audio.getStreamVolume(AudioManager.STREAM_ALARM) != max) {
                audio.setStreamVolume(AudioManager.STREAM_ALARM, max, 0)
            }
        } catch (_: Throwable) {
            // Algunos equipos restringen el cambio de volumen; el audio sigue.
        }
    }

    private fun acquireWakeLock() {
        try {
            val power = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = power.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "SafeZone::SosAlarm"
            ).apply {
                setReferenceCounted(false)
                acquire(10 * 60 * 1_000L)
            }
        } catch (_: Throwable) {
            wakeLock = null
        }
    }

    private fun stopEverything() {
        isRunning = false
        handler.removeCallbacksAndMessages(null)

        try {
            player?.let { media ->
                if (media.isPlaying) media.stop()
                media.release()
            }
        } catch (_: Throwable) {
        }
        player = null

        try {
            vibrator?.cancel()
        } catch (_: Throwable) {
        }
        vibrator = null

        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (_: Throwable) {
        }
        wakeLock = null

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Throwable) {
        }
    }

    override fun onDestroy() {
        stopEverything()
        super.onDestroy()
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Alarma S.O.S. activa",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "Mantiene la alarma del S.O.S. sonando en segundo plano"
            setSound(null, null)
            enableVibration(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val openApp = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("🚨 Alerta S.O.S. activa")
            .setContentText("La alarma sonará hasta que finalice el S.O.S.")
            .setContentIntent(openApp)
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .build()
    }
}
