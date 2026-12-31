package me.ahmetcetinkaya.whph.sync

import android.app.ApplicationExitInfo
import android.os.Build
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

private const val ACTIVE_SINCE = 1_000L
private const val AFTER_ACTIVE = 2_000L
private const val LATER = 3_000L
private const val BEFORE_ACTIVE = 500L

class UserStopCheckTest {
  private val userStop = ExitRecord(ApplicationExitInfo.REASON_USER_REQUESTED, AFTER_ACTIVE)

  private fun isUserStop(
    sdkVersion: Int = Build.VERSION_CODES.TIRAMISU,
    serviceActiveSince: Long = ACTIVE_SINCE,
    isAppUpdatedSince: Boolean = false,
    exits: List<ExitRecord> = listOf(userStop),
  ) = UserStopCheck.isUserStop(sdkVersion, serviceActiveSince, isAppUpdatedSince, exits)

  @Test
  fun userStopWhileTheServiceRanCounts() {
    assertTrue(isUserStop())
  }

  @Test
  fun laterExitOfABackgroundRestartDoesNotHideTheUserStop() {
    val lowMemory = ExitRecord(ApplicationExitInfo.REASON_LOW_MEMORY, LATER)

    assertTrue(isUserStop(exits = listOf(lowMemory, userStop)))
  }

  @Test
  fun userStopAfterTheProcessHadAlreadyEndedDoesNotCount() {
    val crash = ExitRecord(ApplicationExitInfo.REASON_CRASH, AFTER_ACTIVE)
    val laterStop = ExitRecord(ApplicationExitInfo.REASON_USER_REQUESTED, LATER)

    assertFalse(isUserStop(exits = listOf(laterStop, crash)))
  }

  @Test
  fun recordOlderThanTheServiceStartDoesNotCount() {
    val older = ExitRecord(ApplicationExitInfo.REASON_USER_REQUESTED, BEFORE_ACTIVE)

    assertFalse(isUserStop(exits = listOf(older)))
  }

  @Test
  fun serviceThatWasStoppedInOrderDoesNotCount() {
    assertFalse(isUserStop(serviceActiveSince = 0))
  }

  @Test
  fun noRecordDoesNotCount() {
    assertFalse(isUserStop(exits = emptyList()))
  }

  @Test
  fun appUpdateDoesNotCount() {
    assertFalse(isUserStop(isAppUpdatedSince = true))
  }

  @Test
  fun beforeAndroid13NothingCounts() {
    assertFalse(isUserStop(sdkVersion = Build.VERSION_CODES.S_V2))
  }
}
