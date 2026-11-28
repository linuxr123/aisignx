package com.aisignx.player.shell

/**
 * Will the player start by itself after a reboot? Plain Kotlin without Android calls (JVM unit tests).
 * Reported as diag.agent.startup.boot_start.
 *
 * Android 10 (API 29) and newer block an activity start from the background, which is what the boot
 * receiver does. Android lets it through when the app may "Display over other apps"
 * (SYSTEM_ALERT_WINDOW), when it is Device Owner, or when it is the Home app (then Android starts it anyway).
 */
object BootStart {
    /** The app is the Home app (Home mode, or the Device Owner lockdown holds it): starting at boot is reliable. */
    const val HOME = "home"
    /** Autostart is on and Android lets the app start itself after boot. */
    const val ALLOWED = "allowed"
    /** Autostart is on, but Android 10+ will block the start: "Display over other apps" is missing. */
    const val NEEDS_PERMISSION = "needs_permission"
    /** Autostart is off. */
    const val OFF = "off"

    /** The key inside diag.agent.startup (next to autostart, mode, shell_capable). */
    const val KEY = "boot_start"

    /** Every value the server may receive (the shared contract with the server). */
    val ALL = setOf(HOME, ALLOWED, NEEDS_PERMISSION, OFF)

    /** Android 10: background activity starts are blocked from here on. */
    const val Q = 29

    /**
     * The Home app wins over autostart: Android starts the Home app at boot whatever the boot receiver
     * does. Android TV is not a special case: Android TV 10+ blocks the start too (only the way to grant
     * the permission differs, see [adbCommand]).
     */
    fun decide(
        sdkInt: Int,
        autostart: Boolean,
        homeOrLockdown: Boolean,
        deviceOwner: Boolean,
        canDrawOverlays: Boolean,
    ): String = when {
        homeOrLockdown -> HOME
        !autostart -> OFF
        sdkInt < Q || deviceOwner || canDrawOverlays -> ALLOWED
        else -> NEEDS_PERMISSION
    }

    /**
     * Ask the person at the device? Only when the permission is missing and they were not asked yet for
     * this change of autostart. Never in a loop: the caller marks it asked before showing anything.
     */
    fun shouldAsk(state: String, askedBefore: Boolean): Boolean = state == NEEDS_PERMISSION && !askedBefore

    /**
     * The "asked" mark after a set_startup command. Turning autostart off forgets it, so the next
     * time it is turned on counts as a new change and the person is asked once more.
     */
    fun askedAfter(autostart: Boolean?, askedBefore: Boolean): Boolean = when (autostart) {
        false -> false
        else -> askedBefore
    }

    /** The adb command that grants the permission on a device without the settings screen (many TV boxes). */
    fun adbCommand(packageName: String): String = "adb shell appops set $packageName SYSTEM_ALERT_WINDOW allow"
}
