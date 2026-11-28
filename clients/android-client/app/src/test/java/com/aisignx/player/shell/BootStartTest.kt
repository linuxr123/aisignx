package com.aisignx.player.shell

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BootStartTest {
    private fun decide(
        sdk: Int = 34, autostart: Boolean = true, home: Boolean = false, owner: Boolean = false, overlay: Boolean = false,
    ) = BootStart.decide(sdk, autostart, home, owner, overlay)

    @Test fun reportedKeyAndValuesMatchTheServerContract() {
        assertEquals("boot_start", BootStart.KEY)
        assertEquals(setOf("home", "allowed", "needs_permission", "off"), BootStart.ALL)
    }

    @Test fun homeAppWinsEvenWithAutostartOff() {
        assertEquals("home", decide(home = true))
        assertEquals("home", decide(home = true, autostart = false))
        assertEquals("home", decide(sdk = 26, home = true))
    }

    @Test fun autostartOffIsOff() {
        assertEquals("off", decide(autostart = false))
        assertEquals("off", decide(autostart = false, overlay = true, owner = true))
        assertEquals("off", decide(sdk = 28, autostart = false))
    }

    @Test fun android10AndNewerNeedsThePermission() {
        assertEquals("needs_permission", decide(sdk = 29))
        assertEquals("needs_permission", decide(sdk = 35))
    }

    @Test fun permissionOrDeviceOwnerOrOldAndroidIsAllowed() {
        assertEquals("allowed", decide(overlay = true))
        assertEquals("allowed", decide(owner = true))
        assertEquals("allowed", decide(sdk = 28))
        assertEquals("allowed", decide(sdk = 26))
    }

    @Test fun asksOnlyOnceAndOnlyWhenNeeded() {
        assertTrue(BootStart.shouldAsk("needs_permission", askedBefore = false))
        assertFalse(BootStart.shouldAsk("needs_permission", askedBefore = true))
        for (s in listOf("home", "allowed", "off")) assertFalse(s, BootStart.shouldAsk(s, askedBefore = false))
    }

    @Test fun turningAutostartOffForgetsTheAskedMark() {
        assertFalse(BootStart.askedAfter(false, askedBefore = true))
        assertTrue(BootStart.askedAfter(true, askedBefore = true))
        assertTrue(BootStart.askedAfter(null, askedBefore = true))
        assertFalse(BootStart.askedAfter(true, askedBefore = false))
    }

    @Test fun adbCommandNamesThePackage() {
        assertEquals("adb shell appops set com.aisignx.player SYSTEM_ALERT_WINDOW allow", BootStart.adbCommand("com.aisignx.player"))
    }
}
