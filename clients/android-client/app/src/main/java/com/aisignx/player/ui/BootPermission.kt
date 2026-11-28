package com.aisignx.player.ui

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.appcompat.app.AlertDialog
import com.aisignx.player.AiSignXApp
import com.aisignx.player.FileLog
import com.aisignx.player.R
import com.aisignx.player.shell.BootStart
import com.aisignx.player.shell.Installer

/**
 * "Display over other apps" (SYSTEM_ALERT_WINDOW): with it Android 10+ lets the boot receiver start the
 * player after a reboot. The rules are in [BootStart]; this file reads the device and asks the person.
 */
object BootPermission {
    private const val TAG = "BootStart"

    /** diag.agent.startup.boot_start (any thread). */
    fun state(ctx: Context): String = BootStart.decide(
        sdkInt = Build.VERSION.SDK_INT,
        autostart = Installer.autostart(ctx),
        // Home mode counts only once this app really is the default launcher (the person may not have
        // answered the launcher chooser yet); the Device Owner lockdown always counts.
        homeOrLockdown = LockdownApplier.engaged(ctx) || (AiSignXApp.from(ctx).config.homeMode && isDefaultHome(ctx)),
        deviceOwner = LockTask.isDeviceOwner(ctx),
        canDrawOverlays = canDrawOverlays(ctx),
    )

    private fun isDefaultHome(ctx: Context): Boolean = try {
        val home = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
        ctx.packageManager.resolveActivity(home, android.content.pm.PackageManager.MATCH_DEFAULT_ONLY)
            ?.activityInfo?.packageName == ctx.packageName
    } catch (_: Exception) {
        false
    }

    private fun canDrawOverlays(ctx: Context): Boolean = try {
        Settings.canDrawOverlays(ctx)
    } catch (_: Exception) {
        false
    }

    /** A short explanation first; "Open settings" then opens Android's page for this app. Main thread. */
    fun ask(activity: Activity) {
        if (activity.isFinishing || activity.isDestroyed) return
        FileLog.i(TAG, "asking for Display over other apps (start after reboot)")
        AlertDialog.Builder(activity)
            .setTitle(R.string.boot_perm_title)
            .setMessage(R.string.boot_perm_message)
            .setNegativeButton(R.string.boot_perm_later, null)
            .setPositiveButton(R.string.boot_perm_open) { _, _ -> open(activity) }
            .show()
    }

    /** Opens Settings > Display over other apps for this app. Many TV boxes do not have that page. */
    private fun open(activity: Activity) {
        val intent = Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:${activity.packageName}"))
        try {
            activity.startActivity(intent)
        } catch (e: ActivityNotFoundException) {
            missingScreen(activity, "no settings screen for it")
        } catch (e: Exception) {
            missingScreen(activity, e.javaClass.simpleName)
        }
    }

    private fun missingScreen(activity: Activity, why: String) {
        val adb = BootStart.adbCommand(activity.packageName)
        FileLog.w(TAG, "could not open Display over other apps ($why); grant it from a PC with: $adb")
        if (activity.isFinishing || activity.isDestroyed) return
        AlertDialog.Builder(activity)
            .setMessage(activity.getString(R.string.boot_perm_missing, adb))
            .setPositiveButton(android.R.string.ok, null)
            .show()
    }
}
