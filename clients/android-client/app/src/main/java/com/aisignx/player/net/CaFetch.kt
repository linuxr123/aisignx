package com.aisignx.player.net

import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.URI
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit

/**
 * Downloads the server's CA certificate (GET /ca.crt) and keeps it only when its SHA-256 equals the
 * fingerprint the app was given (QR code, install link, or the server over the already trusted
 * connection). The download itself is not trusted: first https on the server's own address with
 * certificate checks off for this one request, then plain http on the server's http port (5000 by
 * default). The fingerprint check is what makes either safe. No cookie or token is sent.
 */
object CaFetch {

    const val DEFAULT_HTTP_PORT = 5000
    private const val MAX_BYTES = 16L * 1024

    sealed class Result {
        class Ok(val ca: X509Certificate, val pem: String) : Result()
        /** A certificate came back but it is not the expected CA. */
        object Mismatch : Result()
        class Failed(val reason: String) : Result()
    }

    /** The addresses tried, in order. */
    fun candidates(origin: String, httpPort: Int = DEFAULT_HTTP_PORT): List<String> {
        val uri = try { URI(origin) } catch (_: Exception) { return emptyList() }
        val host = uri.host ?: return emptyList()
        val bare = host.removePrefix("[").removeSuffix("]")
        val h = if (bare.contains(':')) "[$bare]" else bare
        return listOf(origin.trimEnd('/') + "/ca.crt", "http://$h:$httpPort/ca.crt").distinct()
    }

    /** The certificate in [body] when it is a CA whose SHA-256 is [sha256]; Mismatch when it is anything else. */
    fun judge(body: ByteArray, sha256: String): Result {
        val want = Tls.normalizeSha256(sha256) ?: return Result.Failed("bad fingerprint")
        val cert = Tls.parseCertificate(body) ?: return Result.Mismatch
        if (cert.basicConstraints < 0 || Tls.fingerprint(cert.encoded) != want) return Result.Mismatch
        return Result.Ok(cert, Tls.toPem(cert))
    }

    private fun client(): OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(5, TimeUnit.SECONDS)
        .readTimeout(10, TimeUnit.SECONDS)
        .followRedirects(false)
        .followSslRedirects(false)
        .sslSocketFactory(Tls.sslContext(Tls.FetchOnlyTrust).socketFactory, Tls.FetchOnlyTrust)
        .hostnameVerifier { _, _ -> true } // the fingerprint check below decides, not the connection
        .build()

    /** Blocking; call off the main thread. */
    fun fetch(origin: String, sha256: String, httpPort: Int = DEFAULT_HTTP_PORT, urls: List<String> = candidates(origin, httpPort)): Result {
        if (Tls.normalizeSha256(sha256) == null) return Result.Failed("bad fingerprint")
        val http = client()
        var mismatch = false
        var reason = "no address to try"
        for (url in urls) {
            try {
                val req = Request.Builder().url(url).header("Accept", "application/x-x509-ca-cert").build()
                http.newCall(req).execute().use { r ->
                    if (!r.isSuccessful) {
                        reason = "HTTP ${r.code}"
                        return@use
                    }
                    when (val j = judge(r.peekBody(MAX_BYTES).bytes(), sha256)) {
                        is Result.Ok -> return j
                        is Result.Mismatch -> mismatch = true
                        is Result.Failed -> reason = j.reason
                    }
                }
            } catch (e: Exception) {
                reason = e.message ?: e.javaClass.simpleName
            }
        }
        return if (mismatch) Result.Mismatch else Result.Failed(reason)
    }
}
