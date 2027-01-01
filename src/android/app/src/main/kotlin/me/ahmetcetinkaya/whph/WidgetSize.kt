package me.ahmetcetinkaya.whph

import android.appwidget.AppWidgetManager

/** About three home screen cells. A narrower widget has no room for the date label. */
private const val MIN_WIDTH_WITH_DATE_LABEL_DP = 180

/** Whether the widget is too narrow for the date label. A width of 0 means not reported yet. */
fun AppWidgetManager.isNarrowWidget(appWidgetId: Int): Boolean {
  val width = getAppWidgetOptions(appWidgetId).getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH)
  return width in 1 until MIN_WIDTH_WITH_DATE_LABEL_DP
}
