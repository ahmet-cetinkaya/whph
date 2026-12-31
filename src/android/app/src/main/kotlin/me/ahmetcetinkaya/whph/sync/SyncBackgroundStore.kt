package me.ahmetcetinkaya.whph.sync

import android.app.ActivityManager
import android.content.Context
import android.os.Build

private const val PREFERENCES_FILE = "sync_background"
private const val KEY_SERVER_MODE = "server_mode_enabled"
private const val KEY_ACTIVE_SINCE = "service_active_since"
private const val KEY_ACTIVE_APP_UPDATE_TIME = "service_active_app_update_time"

/**
 * What this device alone knows about background sync. The file is left out of backups (see
 * backup_rules.xml), so the choice never reaches another phone.
 */
class SyncBackgroundStore(private val context: Context) {
  private val preferences = context.getSharedPreferences(PREFERENCES_FILE, Context.MODE_PRIVATE)

  /** Null while the user has made no choice on this device. */
  fun readServerMode(): Boolean? {
    if (!SyncForegroundService.isRunning) applyUserStop()
    if (!preferences.contains(KEY_SERVER_MODE)) return null

    return preferences.getBoolean(KEY_SERVER_MODE, false)
  }

  // commit(), not apply(): the process may be killed right after a Stop or a swipe.
  fun saveServerMode(isEnabled: Boolean) {
    preferences.edit().putBoolean(KEY_SERVER_MODE, isEnabled).commit()
  }

  fun markServiceActive() {
    preferences
      .edit()
      .putLong(KEY_ACTIVE_SINCE, System.currentTimeMillis())
      .putLong(KEY_ACTIVE_APP_UPDATE_TIME, appUpdateTime())
      .commit()
  }

  fun markServiceStopped() {
    preferences.edit().remove(KEY_ACTIVE_SINCE).commit()
  }

  /** Turns server mode off when the last run ended by the user stopping the app. */
  private fun applyUserStop() {
    val activeSince = preferences.getLong(KEY_ACTIVE_SINCE, 0)
    if (activeSince == 0L) return

    val isUserStop =
      UserStopCheck.isUserStop(
        sdkVersion = Build.VERSION.SDK_INT,
        serviceActiveSince = activeSince,
        isAppUpdatedSince =
          preferences.getLong(KEY_ACTIVE_APP_UPDATE_TIME, 0) != appUpdateTime(),
        exits = exitRecords(),
      )
    if (isUserStop) saveServerMode(false)
    markServiceStopped()
  }

  private fun exitRecords(): List<ExitRecord> {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()

    val activityManager = context.getSystemService(ActivityManager::class.java)
    return activityManager
      .getHistoricalProcessExitReasons(context.packageName, 0, 0)
      .filter { it.processName == context.packageName }
      .map { ExitRecord(it.reason, it.timestamp) }
  }

  private fun appUpdateTime(): Long =
    context.packageManager.getPackageInfo(context.packageName, 0).lastUpdateTime
}
