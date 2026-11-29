package com.aisignx.player.net

import okhttp3.internal.tls.OkHostnameVerifier
import java.io.ByteArrayInputStream
import java.net.InetSocketAddress
import java.net.URI
import java.security.KeyStore
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import javax.net.ssl.HostnameVerifier
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.TrustManager
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509TrustManager

/**
 * TLS trust for the configured server.
 *
 * Order of trust: the platform trust store (system and user CAs) first; then the server's own CA
 * (CA pinning: any certificate that CA issued, with the normal hostname check); then, only while an
 * older install still has one, the single leaf certificate the user accepted in setup (TOFU leaf pin,
 * no hostname check). Nothing is accepted without one of these. A certificate the server's CA issued must also
 * keep to that CA's NameConstraints ([NameConstraints], checked by the app). The only "accept anything" trust
 * manager is [FetchOnlyTrust], used for one download whose result is then checked against a known
 * fingerprint (CaFetch).
 */
object Tls {

    /** SHA-256 of a DER certificate as lowercase hex without separators. */
    fun fingerprint(der: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(der).joinToString("") { "%02x".format(it.toInt() and 0xff) }

    /** "AB:CD:..." for display (matches openssl x509 -fingerprint -sha256). */
    fun colonHex(hex: String): String = hex.uppercase(Locale.ROOT).chunked(2).joinToString(":")

    private val SHA_RE = Regex("^[0-9a-f]{64}$")

    /** A CA fingerprint as given (64 hex, colons and upper case tolerated) -> 64 lowercase hex, or null. */
    fun normalizeSha256(text: String?): String? {
        val s = text?.trim()?.replace(":", "")?.lowercase(Locale.ROOT) ?: return null
        return s.takeIf { SHA_RE.matches(it) }
    }

    fun platformTrustManager(): X509TrustManager {
        val tmf = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
        tmf.init(null as KeyStore?)
        return tmf.trustManagers.filterIsInstance<X509TrustManager>().first()
    }

    // ---- the server's CA ------------------------------------------------------------------

    /** The first certificate in PEM or DER bytes, or null. */
    fun parseCertificate(bytes: ByteArray): X509Certificate? = try {
        CertificateFactory.getInstance("X.509").generateCertificate(ByteArrayInputStream(bytes)) as? X509Certificate
    } catch (_: Exception) {
        null
    }

    /**
     * The CA certificate in [pem], only when it is a CA (basic constraints) and its SHA-256 equals
     * [expectedSha256]. Anything else is null: a wrong file, a leaf, or a different CA.
     */
    fun parseCa(pem: String?, expectedSha256: String?): X509Certificate? {
        val want = normalizeSha256(expectedSha256) ?: return null
        if (pem == null || pem.length > MAX_PEM) return null
        val cert = parseCertificate(pem.toByteArray(Charsets.US_ASCII)) ?: return null
        if (cert.basicConstraints < 0) return null
        return cert.takeIf { fingerprint(it.encoded) == want }
    }

    fun toPem(cert: X509Certificate): String {
        val b64 = java.util.Base64.getMimeEncoder(64, "\n".toByteArray()).encodeToString(cert.encoded)
        return "-----BEGIN CERTIFICATE-----\n$b64\n-----END CERTIFICATE-----\n"
    }

    /** A standard PKIX trust manager whose only anchor is [ca]: path, signature, dates and constraints. */
    fun caTrustManager(ca: X509Certificate): X509TrustManager {
        val ks = KeyStore.getInstance(KeyStore.getDefaultType()).apply { load(null, null); setCertificateEntry("aisignx-ca", ca) }
        val tmf = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
        tmf.init(ks)
        return tmf.trustManagers.filterIsInstance<X509TrustManager>().first()
    }

    /**
     * For the WebView (it reports only the leaf): [leaf] was signed by [ca], is valid at [nowMs], is not a CA
     * itself, and names [host]. Hostnames are always checked for CA-issued certificates.
     */
    fun issuedBy(leaf: X509Certificate, ca: X509Certificate, host: String, nowMs: Long = System.currentTimeMillis()): Boolean =
        caCheck(leaf, ca, host, nowMs) == CaCheck.OK

    /** Would a CA pin accept [leaf] at [host]? OK, HOST (issued and valid, but it does not name [host]) or FAILED. */
    enum class CaCheck { OK, HOST, FAILED }

    fun caCheck(leaf: X509Certificate, ca: X509Certificate, host: String, nowMs: Long = System.currentTimeMillis()): CaCheck {
        val issued = try {
            leaf.verify(ca.publicKey)
            leaf.checkValidity(java.util.Date(nowMs))
            leaf.issuerX500Principal == ca.subjectX500Principal && leaf.basicConstraints < 0 &&
                NameConstraints.violation(leaf, ca) == null
        } catch (_: Exception) {
            false
        }
        return when {
            !issued -> CaCheck.FAILED
            OkHostnameVerifier.verify(host, leaf) -> CaCheck.OK
            else -> CaCheck.HOST
        }
    }

    /** True when [leaf] was signed by [ca] (same issuer name and key). */
    private fun signedBy(leaf: X509Certificate, ca: X509Certificate): Boolean =
        leaf.issuerX500Principal == ca.subjectX500Principal && try { leaf.verify(ca.publicKey); true } catch (_: Exception) { false }

    /**
     * The WebView's decision after a TLS error (it gives only the leaf): the older leaf pin matches, or the leaf
     * was issued by the server's CA for [host] ([issuedBy]).
     */
    fun acceptsLeaf(der: ByteArray, host: String, trust: Trust, nowMs: Long = System.currentTimeMillis()): Boolean {
        val pin = trust.leafPin
        if (pin != null && fingerprint(der) == pin) return true
        val ca = trust.ca ?: return false
        val leaf = parseCertificate(der) ?: return false
        return issuedBy(leaf, ca, host, nowMs)
    }

    /** What the app trusts for its server besides the platform: the server's CA and/or an old leaf pin. */
    class Trust(val leafPin: String?, val ca: X509Certificate?) {
        val caSha256: String? = ca?.let { fingerprint(it.encoded) }
        /** Cache key: equal keys give equal trust. */
        val key: String = "${leafPin.orEmpty()}|${caSha256.orEmpty()}"
        val isEmpty: Boolean get() = leafPin == null && ca == null
        override fun equals(other: Any?) = other is Trust && other.key == key
        override fun hashCode() = key.hashCode()
        override fun toString() = "Trust(leafPin=${leafPin != null}, ca=${caSha256?.take(16)})"

        companion object {
            val NONE = Trust(null, null)
            fun leaf(pin: String?) = Trust(pin, null)
        }
    }

    /** Platform trust first; then a chain that ends at the server's CA; then a leaf whose SHA-256 equals the pin. */
    class PinningTrustManager(
        private val trust: Trust,
        private val base: X509TrustManager = platformTrustManager(),
    ) : X509TrustManager {
        constructor(pin: String?) : this(Trust.leaf(pin))

        private val caTm: X509TrustManager? = trust.ca?.let { caTrustManager(it) }

        override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) =
            base.checkClientTrusted(chain, authType)

        override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
            try {
                base.checkServerTrusted(chain, authType)
                constraints(chain) // the CA may also be in the device store (Device Owner)
            } catch (e: CertificateException) {
                if (caTm != null) {
                    try { caTm.checkServerTrusted(chain, authType); constraints(chain); return } catch (_: CertificateException) { }
                }
                val pin = trust.leafPin
                if (pin != null && chain.isNotEmpty() && fingerprint(chain[0].encoded) == pin) return
                throw e
            }
        }

        /** A leaf the server's CA issued must keep to the CA's NameConstraints (PKIX skips an anchor's own). */
        private fun constraints(chain: Array<X509Certificate>) {
            val ca = trust.ca ?: return
            val leaf = chain.firstOrNull() ?: return
            if (!signedBy(leaf, ca)) return
            NameConstraints.violation(leaf, ca)?.let { throw CertificateException("outside the CA name constraints: $it") }
        }

        override fun getAcceptedIssuers(): Array<X509Certificate> =
            trust.ca?.let { base.acceptedIssuers + it } ?: base.acceptedIssuers
    }

    /**
     * The default hostname check, or a pin match on the leaf the server presented. A certificate trusted
     * through the CA must pass the normal check (the server puts its names and LAN addresses in it).
     */
    fun hostnameVerifier(pin: String?): HostnameVerifier = HostnameVerifier { host, session ->
        if (OkHostnameVerifier.verify(host, session)) return@HostnameVerifier true
        if (pin == null) return@HostnameVerifier false
        val leaf = try { session.peerCertificates.firstOrNull() } catch (_: Exception) { null }
        leaf != null && fingerprint(leaf.encoded) == pin
    }

    fun sslContext(tm: TrustManager): SSLContext =
        SSLContext.getInstance("TLS").apply { init(null, arrayOf(tm), null) }

    /** Accepts any server. Only for one download that is checked against a fingerprint afterwards (CaFetch). */
    internal object FetchOnlyTrust : X509TrustManager {
        override fun checkClientTrusted(c: Array<X509Certificate>, a: String) = throw CertificateException("no client auth")
        @Suppress("TrustAllX509TrustManager")
        override fun checkServerTrusted(c: Array<X509Certificate>, a: String) = Unit
        override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
    }

    /** What setup shows on the trust card. [ca]: the CA in the chain that issued the leaf, when the server sent one. */
    data class CertInfo(
        val sha256: String,
        val subject: String,
        val issuer: String,
        val validTo: String,
        val host: String,
        val selfSigned: Boolean,
        val ca: X509Certificate? = null,
        val leaf: X509Certificate? = null,
    ) {
        val caSha256: String? get() = ca?.let { fingerprint(it.encoded) }
        val caValidTo: String? get() = ca?.let { isoDate(it.notAfter.time) }
    }

    private class CapturedException : CertificateException("captured")

    /**
     * Read the certificate an https server presents. The trust manager records the
     * chain and then throws, so the handshake never completes and no HTTP bytes are
     * sent. Returns null when nothing could be read (unreachable, not TLS).
     */
    fun capture(url: String, timeoutMs: Int = 5000): CertInfo? {
        val uri = try { URI(url) } catch (_: Exception) { return null }
        if (!uri.scheme.equals("https", ignoreCase = true)) return null
        val host = uri.host?.removePrefix("[")?.removeSuffix("]") ?: return null
        val port = if (uri.port == -1) 443 else uri.port
        var chain: Array<X509Certificate>? = null
        val recorder = object : X509TrustManager {
            override fun checkClientTrusted(c: Array<X509Certificate>, a: String) = throw CapturedException()
            override fun checkServerTrusted(c: Array<X509Certificate>, a: String) {
                chain = c
                throw CapturedException()
            }
            override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
        }
        val factory = sslContext(recorder).socketFactory
        try {
            java.net.Socket().use { raw ->
                raw.connect(InetSocketAddress(host, port), timeoutMs)
                raw.soTimeout = timeoutMs
                (factory.createSocket(raw, host, port, true) as SSLSocket).use { it.startHandshake() }
            }
        } catch (_: Exception) {
            // Expected: the recorder aborts the handshake.
        }
        val certs = chain ?: return null
        val leaf = certs.firstOrNull() ?: return null
        return CertInfo(
            sha256 = fingerprint(leaf.encoded),
            subject = leaf.subjectX500Principal.name,
            issuer = leaf.issuerX500Principal.name,
            validTo = isoDate(leaf.notAfter.time),
            host = host,
            selfSigned = leaf.subjectX500Principal == leaf.issuerX500Principal,
            ca = issuingCa(certs),
            leaf = leaf,
        )
    }

    /** The CA in a presented chain that signed the leaf (a self-signed leaf has none). */
    fun issuingCa(chain: Array<X509Certificate>): X509Certificate? {
        val leaf = chain.firstOrNull() ?: return null
        return chain.drop(1).firstOrNull { c ->
            c.basicConstraints >= 0 && leaf.issuerX500Principal == c.subjectX500Principal &&
                try { leaf.verify(c.publicKey); true } catch (_: Exception) { false }
        }
    }

    private const val MAX_PEM = 16 * 1024

    private fun isoDate(ms: Long): String =
        SimpleDateFormat("yyyy-MM-dd", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }
            .format(java.util.Date(ms))
}
