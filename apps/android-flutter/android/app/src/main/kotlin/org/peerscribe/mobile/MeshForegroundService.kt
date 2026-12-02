package org.peerscribe.mobile

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/**
 * Keeps the app process at foreground priority while FIELD/EMERGENCY networking is active, so
 * store-and-forward sync keeps running with the screen off (PS-024). It does no work itself:
 * the Flutter engine in the same process runs the sync scheduler. Stopped in DORMANT mode.
 *
 * Android 14+ requires a foreground-service type; "connectedDevice" is used because the app
 * maintains links to nearby devices, which requires the Bluetooth runtime permissions.
 */
class MeshForegroundService : Service() {
    companion object {
        private const val CHANNEL_ID = "peerscribe_mesh_sync"
        private const val NOTIFICATION_ID = 4322

        fun canStart(ctx: Context): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return true
            fun granted(p: String) = ContextCompat.checkSelfPermission(ctx, p) == PackageManager.PERMISSION_GRANTED
            return granted(Manifest.permission.BLUETOOTH_CONNECT) || granted(Manifest.permission.BLUETOOTH_SCAN) ||
                granted(Manifest.permission.BLUETOOTH_ADVERTISE)
        }

        fun start(ctx: Context): Boolean {
            if (!canStart(ctx)) return false
            return try {
                ContextCompat.startForegroundService(ctx, Intent(ctx, MeshForegroundService::class.java))
                true
            } catch (e: Exception) {
                false
            }
        }

        fun stop(ctx: Context) {
            ctx.stopService(Intent(ctx, MeshForegroundService::class.java))
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Peer sync", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "Shown while PeerScribe keeps syncing with paired devices"
                }
            )
        }
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val notification: Notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setContentTitle("PeerScribe sync active")
            .setContentText("Syncing with paired devices nearby. Switch to DORMANT to stop.")
            .setOngoing(true)
            .setContentIntent(open)
            .build()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: Exception) {
            stopSelf()
        }
        return START_STICKY
    }
}
