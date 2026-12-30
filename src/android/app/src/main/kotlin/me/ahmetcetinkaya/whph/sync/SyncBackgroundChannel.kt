package me.ahmetcetinkaya.whph.sync

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import me.ahmetcetinkaya.whph.Constants

/**
 * The Dart side's access to the sync service and to this device's server mode choice. A share from
 * another app runs a second Flutter engine beside the first, so everything is kept per engine.
 */
object SyncBackgroundChannel {
  private val channels = mutableMapOf<BinaryMessenger, MethodChannel>()
  // The engines that asked for the service and have not let go of it.
  private val holders = mutableSetOf<BinaryMessenger>()

  fun attach(context: Context, messenger: BinaryMessenger) {
    val appContext = context.applicationContext
    val store = SyncBackgroundStore(appContext)
    val channel = MethodChannel(messenger, Constants.Channels.BACKGROUND_SYNC)
    channel.setMethodCallHandler { call, result ->
      when (call.method) {
        "start" -> {
          holders.add(messenger)
          result.success(SyncForegroundService.start(appContext))
        }
        "stop" -> {
          release(appContext, messenger)
          result.success(null)
        }
        "readServerMode" -> result.success(store.readServerMode())
        "saveServerMode" -> {
          val isEnabled = call.arguments as? Boolean
          if (isEnabled == null) {
            result.error("INVALID_ARGS", "a boolean is required", null)
          } else {
            store.saveServerMode(isEnabled)
            result.success(null)
          }
        }
        else -> result.notImplemented()
      }
    }
    channels[messenger] = channel
  }

  /** An engine is going away: without it nothing of its can sync. */
  fun detach(context: Context, messenger: BinaryMessenger) {
    channels.remove(messenger)?.setMethodCallHandler(null)
    release(context.applicationContext, messenger)
  }

  private fun release(context: Context, messenger: BinaryMessenger) {
    holders.remove(messenger)
    if (holders.isEmpty()) SyncForegroundService.stop(context)
  }

  /** Tells every holding engine that the user pressed Stop. [onHandled] runs once all are done. */
  fun requestStop(onHandled: () -> Unit) {
    val holding = holders.mapNotNull { channels[it] }
    holders.clear()
    if (holding.isEmpty()) return onHandled()

    var pendingCount = holding.size
    val reply =
      object : MethodChannel.Result {
        override fun success(result: Any?) = countDown()

        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) =
          countDown()

        override fun notImplemented() = countDown()

        private fun countDown() {
          if (--pendingCount == 0) onHandled()
        }
      }
    holding.forEach { it.invokeMethod("stopRequested", null, reply) }
  }
}
