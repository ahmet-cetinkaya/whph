package me.ahmetcetinkaya.whph

import android.app.AlarmManager
import android.app.PendingIntent
import android.os.Build

/**
 * Sets the alarm of a reminder: exact when the system allows it, else inexact. Without the permission the exact call
 * throws, and Android 14 does not grant the permission to new installs.
 */
internal fun AlarmManager.setReminder(triggerTimeMillis: Long, operation: PendingIntent) {
  if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S || canScheduleExactAlarms()) {
    setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerTimeMillis, operation)
  } else {
    setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerTimeMillis, operation)
  }
}
