package me.ahmetcetinkaya.whph.sync

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import me.ahmetcetinkaya.whph.Constants
import me.ahmetcetinkaya.whph.R

private const val TAG = "SyncForegroundService"
private const val ACTION_STOP_BY_USER = "${Constants.PACKAGE_NAME}.SYNC_STOP_BY_USER"
private const val NOTIFICATION_ID = 10343
private const val WAKE_LOCK_TAG = "whph:sync"
// How long Dart may take to stop the server after the Stop action, before the service ends anyway.
private const val DART_STOP_TIMEOUT_MS = 5_000L

/**
 * Keeps the app process, and with it the Dart sync code, running while the screen is off or another
 * app is in front. It does no sync work itself.
 */
class SyncForegroundService : Service() {
  private val mainHandler = Handler(Looper.getMainLooper())
  private val store by lazy { SyncBackgroundStore(applicationContext) }
  private var wakeLock: PowerManager.WakeLock? = null

  override fun onBind(intent: Intent?): IBinder? = null

  override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    if (intent?.action == ACTION_STOP_BY_USER) stopByUser(startId) else enterForeground()
    return START_NOT_STICKY
  }

  override fun onTaskRemoved(rootIntent: Intent?) {
    // Swiping away a share card leaves the app itself open. A card that was the only engine
    // releases the service when that engine is cleaned up.
    if (rootIntent?.action == Intent.ACTION_SEND) return

    store.markServiceStopped()
    stopSelf()
  }

  override fun onDestroy() {
    mainHandler.removeCallbacksAndMessages(null)
    wakeLock?.release()
    wakeLock = null
    store.markServiceStopped()
    isRunning = false
    super.onDestroy()
  }

  private fun enterForeground() {
    // A start after a Stop wins over the Stop's pending timeout.
    mainHandler.removeCallbacksAndMessages(null)
    try {
      ServiceCompat.startForeground(
        this,
        NOTIFICATION_ID,
        buildNotification(),
        ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
      )
    } catch (e: IllegalStateException) {
      // Android 12+ refuses when the app is no longer in front.
      onForegroundRefused(e)
      return
    } catch (e: SecurityException) {
      onForegroundRefused(e)
      return
    }
    isRunning = true
    store.markServiceActive()
    holdWakeLock()
  }

  private fun onForegroundRefused(e: Exception) {
    Log.w(TAG, "Foreground start refused: ${e.message}")
    // A refused repeat start leaves the running service as it is.
    if (!isRunning) stopSelf()
  }

  // stopSelf(startId) does nothing once a newer start has arrived.
  private fun stopByUser(startId: Int) {
    store.saveServerMode(false)
    mainHandler.postDelayed({ stopSelf(startId) }, DART_STOP_TIMEOUT_MS)
    SyncBackgroundChannel.requestStop(onHandled = { stopSelf(startId) })
  }

  private fun holdWakeLock() {
    if (wakeLock != null) return

    wakeLock =
      getSystemService(PowerManager::class.java)
        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, WAKE_LOCK_TAG)
        .apply {
          setReferenceCounted(false)
          acquire()
        }
  }

  private fun buildNotification() =
    NotificationCompat.Builder(this, createNotificationChannel())
      .setSmallIcon(R.drawable.ic_notification)
      .setContentTitle(getString(R.string.sync_service_title))
      .setContentText(getString(R.string.sync_service_text))
      .setContentIntent(openAppIntent())
      .addAction(0, getString(R.string.sync_service_stop), stopIntent())
      .setOngoing(true)
      .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
      .build()

  private fun createNotificationChannel(): String {
    val channelId = Constants.NotificationChannels.SYNC_CHANNEL_ID
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      getSystemService(NotificationManager::class.java)
        .createNotificationChannel(
          NotificationChannel(
            channelId,
            Constants.NotificationChannels.SYNC_CHANNEL_NAME,
            NotificationManager.IMPORTANCE_LOW,
          )
        )
    }
    return channelId
  }

  private fun openAppIntent(): PendingIntent? =
    packageManager.getLaunchIntentForPackage(packageName)?.let {
      PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE)
    }

  private fun stopIntent(): PendingIntent =
    PendingIntent.getService(
      this,
      0,
      Intent(this, SyncForegroundService::class.java).setAction(ACTION_STOP_BY_USER),
      PendingIntent.FLAG_IMMUTABLE,
    )

  companion object {
    var isRunning = false
      private set

    /**
     * Returns false when Android refuses the start. Only call while the app is visible: a plain
     * startService carries no deadline, so a stop that follows at once cannot crash the app.
     */
    fun start(context: Context): Boolean =
      try {
        context.startService(Intent(context, SyncForegroundService::class.java)) != null
      } catch (e: IllegalStateException) {
        Log.w(TAG, "Service start refused: ${e.message}")
        false
      }

    fun stop(context: Context) {
      context.stopService(Intent(context, SyncForegroundService::class.java))
    }
  }
}
