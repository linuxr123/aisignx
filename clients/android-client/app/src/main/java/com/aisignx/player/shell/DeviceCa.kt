package com.aisignx.player.shell

import android.app.admin.DevicePolicyManager
import android.content.Context
import com.aisignx.player.AiSignXApp
import com.aisignx.player.FileLog
import com.aisignx.player.net.Tls
import com.aisignx.player.ui.LockTask

/**
 * Device Owner only, and only when the QR set-up asked for it ("ca_device_wide": true, Config.caDeviceWide):
 * the server's CA in Android's own certificate store, so Chrome and other apps on the tablet trust the server
 * too (DevicePolicyManager.installCaCert, no prompt). Otherwise the app trusts the CA only for itself (Tls);
 * an ordinary app cannot add a CA for the device anyway.
 * Removed again when the server is forgotten, the QR set-up is abandoned, or Device Owner is removed (whatever
 * the setting, so a CA put there earlier never stays behind). Unit-tested only (the extra's parsing); not yet
 * confirmed on a real tablet.
 */
object DeviceCa {
    private const val TAG = "DeviceCa"

    private fun dpm(ctx: Context) = ctx.getSystemService(Context.DEVICE_POLICY_SERVICE) as? DevicePolicyManager

    private fun der(pem: String?): ByteArray? =
        pem?.let { Tls.parseCertificate(it.toByteArray(Charsets.US_ASCII)) }?.encoded

    /**
     * Installs [pem] for the whole device when the set-up asked for it and this app is Device Owner.
     * True when it is there afterwards.
     */
    fun install(ctx: Context, pem: String?): Boolean {
        if (!AiSignXApp.from(ctx).config.caDeviceWide) return false // app-only trust (the default)
        val der = der(pem) ?: return false
        if (!LockTask.isDeviceOwner(ctx)) return false
        val dpm = dpm(ctx) ?: return false
        val admin = LockTask.admin(ctx)
        return try {
            if (dpm.hasCaCertInstalled(admin, der)) return true
            val ok = dpm.installCaCert(admin, der)
            FileLog.i(TAG, if (ok) "server CA installed for the device" else "installing the server CA failed")
            ok
        } catch (e: Exception) {
            FileLog.w(TAG, "installing the server CA failed: ${e.javaClass.simpleName}")
            false
        }
    }

    /** Removes [pem] from the device store (Device Owner only; nothing to do otherwise). */
    fun remove(ctx: Context, pem: String?) {
        val der = der(pem) ?: return
        if (!LockTask.isDeviceOwner(ctx)) return
        val dpm = dpm(ctx) ?: return
        val admin = LockTask.admin(ctx)
        try {
            if (dpm.hasCaCertInstalled(admin, der)) {
                dpm.uninstallCaCert(admin, der)
                FileLog.i(TAG, "server CA removed from the device")
            }
        } catch (e: Exception) {
            FileLog.w(TAG, "removing the server CA failed: ${e.javaClass.simpleName}")
        }
    }
}
