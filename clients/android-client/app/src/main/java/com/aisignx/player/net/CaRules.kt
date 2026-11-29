package com.aisignx.player.net

import org.json.JSONObject

/**
 * Moving an already paired app from a pinned leaf certificate to the server's own CA, as plain Kotlin
 * (JVM unit tests). The server's manifest (and heartbeat) answer carries "ca_sha256" and "ca_pem". The
 * app reads it only from its own native GET of the manifest over the connection it already trusts (never
 * from the page, never from the heartbeat, which the page sends), and only over https.
 */
object CaRules {

    /** ("ca_sha256", "ca_pem") from a server answer, or null when it has none. */
    fun offered(json: String?): Pair<String, String>? {
        if (json == null) return null
        val o = try { JSONObject(json) } catch (_: Exception) { return null }
        val sha = o.opt("ca_sha256") as? String ?: return null
        val pem = o.opt("ca_pem") as? String ?: return null
        return sha to pem
    }

    /** Only the fingerprint (the page's copy of the manifest is just a hint to ask the server natively). */
    fun offeredSha(json: String?): String? = try {
        json?.let { Tls.normalizeSha256(JSONObject(it).opt("ca_sha256") as? String) }
    } catch (_: Exception) { null }

    sealed class Decision {
        /** Trust this CA from now on (sha256 is normalized, pem matches it). */
        class Adopt(val sha256: String, val pem: String) : Decision()
        object Keep : Decision()
        class Refuse(val reason: String) : Decision()
    }

    /**
     * [origin]: the configured server. [current]: what the app trusts now. A CA is learned once: a server
     * that later offers a different CA is refused (that needs a new set-up on the device).
     */
    fun decide(origin: String, current: Tls.Trust, offeredSha: String?, offeredPem: String?): Decision {
        if (!origin.startsWith("https://")) return Decision.Keep
        val sha = Tls.normalizeSha256(offeredSha) ?: return if (offeredSha == null) Decision.Keep else Decision.Refuse("bad fingerprint")
        val ca = Tls.parseCa(offeredPem, sha) ?: return Decision.Refuse("ca_pem is not the CA named by ca_sha256")
        val have = current.caSha256
        if (have == sha) return Decision.Keep
        if (have != null) return Decision.Refuse("the server offers a different CA")
        return Decision.Adopt(sha, Tls.toPem(ca))
    }

    /** Ask the server natively when the page's manifest names a CA the app does not have yet. */
    fun shouldAsk(origin: String?, current: Tls.Trust, hintSha: String?): Boolean =
        origin != null && origin.startsWith("https://") && hintSha != null && current.caSha256 == null

    /** With the CA learned and a leaf pin still kept: try the CA alone now and then; drop the pin once that works. */
    fun shouldProbe(current: Tls.Trust, lastProbeMs: Long, nowMs: Long): Boolean =
        current.ca != null && current.leafPin != null && (lastProbeMs == 0L || nowMs - lastProbeMs >= PROBE_EVERY_MS || nowMs < lastProbeMs)

    const val PROBE_EVERY_MS = 60 * 60_000L
    /** Without a hint, ask anyway this often (an older page may not pass the fields on). */
    const val ASK_EVERY_MS = 6 * 60 * 60_000L
}
