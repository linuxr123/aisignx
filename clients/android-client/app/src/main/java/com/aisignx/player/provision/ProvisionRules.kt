package com.aisignx.player.provision

import com.aisignx.player.ServerUrl
import com.aisignx.player.net.Tls
import org.json.JSONObject

/**
 * The decisions of QR provisioning (a factory-reset tablet set up as a fully managed device), as plain
 * Kotlin without Android calls (JVM unit tests). See docs/android-kiosk.md.
 */
object ProvisionRules {

    /** DevicePolicyManager.PROVISIONING_MODE_FULLY_MANAGED_DEVICE (Android 12+). */
    const val MODE_FULLY_MANAGED = 1

    /** The mode to answer GET_PROVISIONING_MODE with, or null (cancel) when fully managed is not offered. */
    fun chooseMode(allowed: List<Int>?): Int? =
        if (allowed.isNullOrEmpty() || MODE_FULLY_MANAGED in allowed) MODE_FULLY_MANAGED else null

    /**
     * [commandKey]: the server's public command key (32 raw bytes) to pin, or null when absent or unusable.
     * [caSha256]: SHA-256 of the server's own CA (64 lowercase hex), or null when absent or unusable.
     */
    class Extras(
        val serverUrl: String, val secret: String, val commandKey: ByteArray? = null, val caSha256: String? = null,
        /** The QR code asked for the CA in the device's certificate store (Device Owner). Never without [caSha256]. */
        val caDeviceWide: Boolean = false,
    ) {
        override fun toString() = // never print the secret
            "Extras($serverUrl, secret=[hidden], commandKey=${commandKey != null}, ca=${caSha256?.take(16)}, deviceWide=$caDeviceWide)"
    }

    /**
     * The "ca_device_wide" admin extra: true only for a boolean true or the text "true" (the QR reader may hand JSON
     * values over as text). Anything else, or a missing extra, keeps the CA for the app only (the default).
     */
    fun deviceWideFlag(value: Any?): Boolean = when (value) {
        is Boolean -> value
        is String -> value.trim().equals("true", ignoreCase = true)
        else -> false
    }

    private val SECRET_RE = Regex("^[\\x21-\\x7e]{1,128}$")

    /**
     * The admin extras bundle {server_url, pairing_secret, command_key, ca_sha256}; null when the address or the
     * secret is missing or unusable. A missing or malformed command key does not stop provisioning (the device then
     * pins the key on first contact instead); it is never half-accepted. The same for ca_sha256: without it an https
     * server must be trusted by the platform (or in setup). The address must be a plain origin (no path), exactly
     * as the server's clean_base_url requires, so both sides agree.
     * [caDeviceWide]: the raw "ca_device_wide" extra (QR code only; see [deviceWideFlag]). It counts only with a
     * usable CA fingerprint.
     */
    fun parseExtras(
        serverUrl: String?, secret: String?, commandKey: String? = null, caSha256: String? = null, caDeviceWide: Any? = null,
    ): Extras? {
        val url = ServerUrl.normalize(serverUrl) ?: return null
        if (secret == null || !SECRET_RE.matches(secret)) return null
        val ca = if (url.startsWith("https://")) Tls.normalizeSha256(caSha256) else null
        return Extras(url, secret, parseCommandKey(commandKey), ca, ca != null && deviceWideFlag(caDeviceWide))
    }

    /**
     * The install page of the admin ("install as an app on a phone", no factory reset) opens the app with a server address
     * and a pairing secret. Only a device that has neither a server nor a set-up in progress takes it, and a person
     * still has to confirm; a device that is already set up never changes servers this way.
     */
    fun canPairFromLink(alreadyConfigured: Boolean, setupPending: Boolean, extras: Extras?): Boolean =
        !alreadyConfigured && !setupPending && extras != null

    /** What aisignx://pair?server=..&secret=..&key=..&ca=.. carries; each part is checked again by [parseExtras]. */
    class PairLink(val server: String?, val secret: String?, val key: String?, val ca: String? = null)

    /** Parses the link of the admin's "install as an app" page. Null for anything that is not that link. */
    fun parsePairLink(text: String?): PairLink? {
        val prefix = "aisignx://pair?"
        if (text == null || text.length > 1000 || !text.startsWith(prefix)) return null
        val q = HashMap<String, String>()
        for (part in text.substring(prefix.length).split('&')) {
            val i = part.indexOf('=')
            if (i <= 0) continue
            val name = part.substring(0, i)
            val value = try { java.net.URLDecoder.decode(part.substring(i + 1), "UTF-8") } catch (_: Exception) { return null }
            if (name !in q) q[name] = value   // the first one wins: a repeated name cannot override it
        }
        return PairLink(q["server"], q["secret"], q["key"], q["ca"])
    }

    /** Base64 of exactly 32 raw bytes (a public Ed25519 key), else null. */
    fun parseCommandKey(text: String?): ByteArray? {
        if (text == null || text.length > 64) return null
        val raw = try { java.util.Base64.getDecoder().decode(text) } catch (_: IllegalArgumentException) { return null }
        return raw.takeIf { it.size == com.aisignx.player.shell.Ed25519.KEY_BYTES }
    }

    enum class Claim { PAIRED, RETRY, GIVE_UP }

    /**
     * The answer of POST /api/player/v1/pair/status. [status] is the JSON "status" member when the body
     * could be read. 200 "paired" is done; "pending" and server trouble are tried again; an expired or
     * rejected secret (404, other 4xx) can never work, so the player falls back to its normal pairing code.
     */
    fun classify(httpCode: Int, status: String?): Claim = when {
        httpCode == 200 && status == "paired" -> Claim.PAIRED
        httpCode == 200 -> Claim.RETRY
        httpCode == 429 || httpCode >= 500 || httpCode == 408 -> Claim.RETRY
        else -> Claim.GIVE_UP
    }

    /** Stop retrying after this long and fall back to normal setup (a wrong address would retry for hours). */
    const val GIVE_UP_AFTER_MS = 10 * 60_000L

    fun timedOut(startedMs: Long, nowMs: Long): Boolean = nowMs - startedMs >= GIVE_UP_AFTER_MS

    /**
     * What a failed connection means. Only a genuine certificate problem gives up (a person must trust the
     * certificate in setup). Everything else is tried again: dropped connections, interrupted handshakes, and
     * a certificate that is "not yet valid" because a freshly reset tablet's clock is still wrong.
     */
    fun classifyFailure(e: Throwable): Claim {
        var t: Throwable? = e
        var certificate = false
        var depth = 0
        while (t != null && depth++ < 8) {
            if (t is java.security.cert.CertificateNotYetValidException) return Claim.RETRY
            if (t is javax.net.ssl.SSLPeerUnverifiedException || t is java.security.cert.CertificateException ||
                t is java.security.cert.CertPathValidatorException
            ) certificate = true
            t = t.cause
        }
        return if (certificate) Claim.GIVE_UP else Claim.RETRY
    }

    /** The hidden exit: [TAPS] quick taps, each within [TAP_GAP_MS] of the one before. */
    const val TAPS = 7
    const val TAP_GAP_MS = 2_000L

    class TapCounter {
        private var count = 0
        private var last = 0L
        /** Returns true when this tap completes the gesture. */
        fun tap(nowMs: Long): Boolean {
            count = if (count > 0 && nowMs - last <= TAP_GAP_MS && nowMs >= last) count + 1 else 1
            last = nowMs
            if (count >= TAPS) { count = 0; return true }
            return false
        }
    }

    /**
     * Before the claim: an https server named with a CA fingerprint whose CA the app does not have yet must first
     * hand out that CA (CaFetch). Plain http and set-ups without a fingerprint go straight to the claim.
     */
    fun needsCa(serverUrl: String, expectedCa: String?, haveCa: String?): Boolean =
        serverUrl.startsWith("https://") && expectedCa != null && expectedCa != haveCa

    fun statusOf(body: String): String? = try { JSONObject(body).opt("status") as? String } catch (_: Exception) { null }

    /** Waiting time before attempt number [attempt] (1 = first retry): 3, 5, 10, 20, then 30 seconds. */
    fun delayMs(attempt: Int): Long = when {
        attempt <= 1 -> 3_000L
        attempt == 2 -> 5_000L
        attempt == 3 -> 10_000L
        attempt == 4 -> 20_000L
        else -> 30_000L
    }

    /** Where the display cookie lives: the server sets it for the path /api/player (player/auth.py COOKIE path). */
    fun cookieUrl(origin: String): String = origin.trimEnd('/') + "/api/player/"

    /** Only the display credential cookie is taken from the answer; anything else is ignored. */
    fun displayCookies(setCookieHeaders: List<String>): List<String> =
        setCookieHeaders.filter { it.startsWith("aisignx_display=") }
}
