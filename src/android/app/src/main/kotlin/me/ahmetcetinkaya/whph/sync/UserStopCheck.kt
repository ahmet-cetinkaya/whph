package me.ahmetcetinkaya.whph.sync

import android.app.ApplicationExitInfo
import android.os.Build

data class ExitRecord(val reason: Int, val timestamp: Long)

/**
 * Whether the user ended the app (Task Manager or "Force stop") while the sync service was running.
 * Android sends no callback then, so it is read from the exit record at the next start.
 */
object UserStopCheck {
  fun isUserStop(
    sdkVersion: Int,
    serviceActiveSince: Long,
    isAppUpdatedSince: Boolean,
    exits: List<ExitRecord>,
  ): Boolean {
    // There is no Task Manager stop before Android 13.
    if (sdkVersion < Build.VERSION_CODES.TIRAMISU) return false
    // Before Android 14 an app update is reported with the same reason.
    if (serviceActiveSince <= 0 || isAppUpdatedSince) return false

    // The first exit after the service started ended its process. Later ones belong to restarts in
    // the background (widgets, alarms, workers) and must not hide it.
    val endingExit =
      exits.filter { it.timestamp > serviceActiveSince }.minByOrNull { it.timestamp }
    return endingExit?.reason == ApplicationExitInfo.REASON_USER_REQUESTED
  }
}
