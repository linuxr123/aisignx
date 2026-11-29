package com.aisignx.player.shell

import android.content.Context
import android.os.SystemClock
import com.aisignx.player.AiSignXApp
import com.aisignx.player.FileLog
import com.aisignx.player.net.CaRules
import com.aisignx.player.net.Http
import com.aisignx.player.net.Tls
import okhttp3.Request
import java.util.concurrent.TimeUnit

/**
 * Teaches an already paired app the server's CA (step 8c, docs/android-kiosk.md). Runs on the agent thread.
 *
 * 1. The app has no CA yet: GET /api/player/v1/manifest natively, over the connection it already trusts
 *    (its pinned leaf, or the platform), with its display token. A "ca_pem" whose SHA-256 is "ca_sha256" is
 *    kept (CaRules.decide). Asked when the page's manifest names a CA, and every few hours anyway.
 * 2. The app has the CA and still a leaf pin: now and then test the server with the CA alone; once that works,
 *    the leaf pin is dropped, so a later certificate renewal cannot cut the screen off.
 * 3. Device Owner, when the QR set-up asked for it: the CA is also in the device's certificate store (DeviceCa).
 */
class CaSync(context: Context) {
    private val ctx = context.applicationContext
    private val app = AiSignXApp.from(ctx)
    @Volatile private var hinted = false
    private var lastAsk = 0L
    private var lastProbe = 0L
    private var deviceChecked = false

    /** Any thread: the page's copy of the manifest (a hint only; nothing in it is trusted). */
    fun onManifest(json: String) {
        if (CaRules.shouldAsk(app.config.serverUrl, app.config.trust(), CaRules.offeredSha(json))) hinted = true
    }

    /** Agent thread. Never throws. */
    fun tick() {
        try {
            step()
        } catch (e: Exception) {
            FileLog.w(TAG, "CA sync failed: ${e.javaClass.simpleName}")
        }
    }

    private fun step() {
        val config = app.config
        val origin = config.serverUrl ?: return
        if (!origin.startsWith("https://")) return
        val now = SystemClock.elapsedRealtime()
        var trust = config.trust()
        if (trust.ca == null && (hinted || lastAsk == 0L || now - lastAsk >= CaRules.ASK_EVERY_MS)) {
            hinted = false
            lastAsk = now
            ask(origin, trust)
            trust = config.trust()
        }
        if (CaRules.shouldProbe(trust, lastProbe, now)) {
            lastProbe = now
            val ca = Tls.Trust(null, trust.ca)
            if (Http.health(Http.build(ca), origin) is Http.Health.Ok) {
                config.dropLeafPin()
                FileLog.i(TAG, "the server's certificate is issued by its CA: the old leaf pin is no longer used")
            }
        }
        if (!deviceChecked && trust.ca != null) {
            deviceChecked = true
            DeviceCa.install(ctx, config.caPem)
        }
    }

    private fun ask(origin: String, trust: Tls.Trust) {
        val base = "$origin/api/player/v1"
        val token = LogPrep.tokenFromCookies(Http.cookieFor("$base/commands")) ?: return // not paired yet
        val req = Request.Builder().url("$base/manifest").header("Accept", "application/json")
            .header("Authorization", "Bearer $token").build()
        val client = Http.client(trust).newBuilder().followRedirects(false).readTimeout(30, TimeUnit.SECONDS).build()
        val body = client.newCall(req).execute().use { r -> if (r.isSuccessful) r.peekBody(MAX_BODY).string() else null } ?: return
        val offer = CaRules.offered(body) ?: return
        when (val d = CaRules.decide(origin, trust, offer.first, offer.second)) {
            is CaRules.Decision.Adopt -> {
                app.config.saveCa(d.sha256, d.pem)
                FileLog.i(TAG, "learned the server's CA ${d.sha256.take(16)} over the trusted connection")
                DeviceCa.install(ctx, d.pem)
            }
            is CaRules.Decision.Refuse -> FileLog.w(TAG, "server CA not taken: ${d.reason}")
            CaRules.Decision.Keep -> Unit
        }
    }

    companion object {
        private const val TAG = "CaSync"
        private const val MAX_BODY = 2L * 1024 * 1024
    }
}
