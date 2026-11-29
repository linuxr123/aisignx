package com.aisignx.player.net

import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.security.cert.CertificateException

/** CA pinning (step 8c): fingerprint check, CA-issued leaves, hostname check, and the move from a leaf pin. */
class CaPinTest {

    private val ca = HeldCertificate.Builder().certificateAuthority(0).commonName("AiSignX test CA").build()
    private val otherCa = HeldCertificate.Builder().certificateAuthority(0).commonName("Other CA").build()
    private val caSha get() = Tls.fingerprint(ca.certificate.encoded)
    private val caPem get() = Tls.toPem(ca.certificate)

    private fun leaf(issuer: HeldCertificate, vararg names: String) =
        HeldCertificate.Builder().commonName(names.first()).apply { names.forEach { addSubjectAlternativeName(it) } }
            .signedBy(issuer).build()

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer() }
    @After fun tearDown() = server.shutdown()

    private fun serve(held: HeldCertificate, vararg chain: java.security.cert.X509Certificate) {
        server.useHttps(HandshakeCertificates.Builder().heldCertificate(held, *chain).build().sslSocketFactory(), false)
        repeat(4) {
            server.enqueue(MockResponse().setHeader("Content-Type", "application/json")
                .setBody("""{"status":"ok","app":"aisignx","api":1}"""))
        }
        server.start()
    }

    private val origin get() = "https://127.0.0.1:${server.port}"

    // ---- fingerprint -------------------------------------------------------------------------

    @Test fun normalizeFingerprint() {
        val sha = caSha
        assertEquals(sha, Tls.normalizeSha256(sha.uppercase()))
        assertEquals(sha, Tls.normalizeSha256(Tls.colonHex(sha)))
        assertNull(Tls.normalizeSha256(sha.drop(2)))
        assertNull(Tls.normalizeSha256("z".repeat(64)))
        assertNull(Tls.normalizeSha256(null))
    }

    @Test fun parseCaChecksFingerprintAndBasicConstraints() {
        assertNotNull(Tls.parseCa(caPem, caSha))
        assertNull(Tls.parseCa(caPem, Tls.fingerprint(otherCa.certificate.encoded)))
        assertNull(Tls.parseCa(Tls.toPem(otherCa.certificate), caSha))
        val l = leaf(ca, "signage.lan")
        assertNull("a leaf is not a CA", Tls.parseCa(Tls.toPem(l.certificate), Tls.fingerprint(l.certificate.encoded)))
        assertNull(Tls.parseCa("not a certificate", caSha))
    }

    @Test fun judgeDownloadedCa() {
        assertTrue(CaFetch.judge(caPem.toByteArray(), caSha) is CaFetch.Result.Ok)
        assertTrue(CaFetch.judge(ca.certificate.encoded, caSha) is CaFetch.Result.Ok) // DER works too
        assertTrue(CaFetch.judge(Tls.toPem(otherCa.certificate).toByteArray(), caSha) is CaFetch.Result.Mismatch)
        assertTrue(CaFetch.judge("<html>portal</html>".toByteArray(), caSha) is CaFetch.Result.Mismatch)
    }

    @Test fun candidatesTryHttpsThenHttpPort() {
        assertEquals(listOf("https://10.0.0.5:8443/ca.crt", "http://10.0.0.5:5000/ca.crt"),
            CaFetch.candidates("https://10.0.0.5:8443"))
        assertEquals(listOf("http://10.0.0.5:5000/ca.crt"), CaFetch.candidates("http://10.0.0.5:5000"))
        assertEquals(listOf("https://[fd00::5]:8443/ca.crt", "http://[fd00::5]:5000/ca.crt"),
            CaFetch.candidates("https://[fd00::5]:8443"))
    }

    // ---- CA-pinned connections ---------------------------------------------------------------

    @Test fun leafIssuedByCaIsAccepted() {
        serve(leaf(ca, "127.0.0.1"), ca.certificate)
        assertEquals(Http.Health.Ok, Http.health(Http.build(Tls.Trust(null, ca.certificate)), origin))
    }

    @Test fun leafFromAnotherCaIsRejected() {
        serve(leaf(otherCa, "127.0.0.1"), otherCa.certificate)
        assertTrue(Http.health(Http.build(Tls.Trust(null, ca.certificate)), origin) is Http.Health.Untrusted)
        assertEquals(0, server.requestCount)
    }

    @Test fun caIssuedLeafMustNameTheHost() {
        // Pinning the CA does not replace the hostname check (unlike the old leaf pin).
        serve(leaf(ca, "signage.invalid"), ca.certificate)
        assertTrue(Http.health(Http.build(Tls.Trust(null, ca.certificate)), origin) is Http.Health.Untrusted)
        assertEquals(0, server.requestCount)
    }

    @Test fun trustManagerAcceptsOnlyTheCaChain() {
        val tm = Tls.PinningTrustManager(Tls.Trust(null, ca.certificate))
        tm.checkServerTrusted(arrayOf(leaf(ca, "a.lan").certificate, ca.certificate), "ECDHE_ECDSA")
        try {
            tm.checkServerTrusted(arrayOf(leaf(otherCa, "a.lan").certificate, otherCa.certificate), "ECDHE_ECDSA")
            throw AssertionError("other CA accepted")
        } catch (_: CertificateException) {
        }
    }

    @Test fun webViewDecision() {
        val trust = Tls.Trust(null, ca.certificate)
        val good = leaf(ca, "192.168.1.20").certificate
        assertTrue(Tls.acceptsLeaf(good.encoded, "192.168.1.20", trust))
        assertFalse("wrong host", Tls.acceptsLeaf(good.encoded, "192.168.1.21", trust))
        assertFalse("other CA", Tls.acceptsLeaf(leaf(otherCa, "192.168.1.20").certificate.encoded, "192.168.1.20", trust))
        assertFalse("no trust", Tls.acceptsLeaf(good.encoded, "192.168.1.20", Tls.Trust.NONE))
        val expired = HeldCertificate.Builder().commonName("x").addSubjectAlternativeName("192.168.1.20")
            .validityInterval(1_000L, 2_000L).signedBy(ca).build().certificate
        assertFalse("expired", Tls.acceptsLeaf(expired.encoded, "192.168.1.20", trust))
        // The older leaf pin still works on its own (no hostname check, as before).
        assertTrue(Tls.acceptsLeaf(good.encoded, "other", Tls.Trust(Tls.fingerprint(good.encoded), null)))
    }

    @Test fun captureFindsTheIssuingCa() {
        serve(leaf(ca, "127.0.0.1"), ca.certificate)
        val info = Tls.capture(origin)!!
        assertEquals(caSha, info.caSha256)
        assertEquals(0, server.requestCount)
    }

    @Test fun captureOfSelfSignedHasNoCa() {
        serve(HeldCertificate.Builder().commonName("self").build())
        assertNull(Tls.capture(origin)!!.caSha256)
    }

    // ---- migration: leaf pin -> CA pin ---------------------------------------------------------

    @Test fun pinnedLeafAndCaTogetherDuringTheMove() {
        // Before the server switches: its old self-signed certificate is pinned, the CA is already learned.
        val old = HeldCertificate.Builder().commonName("old").addSubjectAlternativeName("signage.invalid").build()
        serve(old)
        val both = Tls.Trust(Tls.fingerprint(old.certificate.encoded), ca.certificate)
        assertEquals(Http.Health.Ok, Http.health(Http.build(both), origin))
        // The CA alone does not accept the old certificate, so the leaf pin is kept until the server switches.
        assertTrue(Http.health(Http.build(Tls.Trust(null, ca.certificate)), origin) is Http.Health.Untrusted)
    }

    @Test fun afterTheSwitchTheCaAloneWorks() {
        serve(leaf(ca, "127.0.0.1"), ca.certificate)
        val both = Tls.Trust("0".repeat(64), ca.certificate)
        assertEquals(Http.Health.Ok, Http.health(Http.build(both), origin))
        assertTrue(CaRules.shouldProbe(both, 0L, 1L))
        assertEquals(Http.Health.Ok, Http.health(Http.build(Tls.Trust(null, ca.certificate)), origin))
    }

    private fun offer(sha: String?, pem: String?) = JSONObject().apply {
        if (sha != null) put("ca_sha256", sha)
        if (pem != null) put("ca_pem", pem)
    }.toString()

    @Test fun decideAdoptsOnlyAMatchingCaOverHttps() {
        val pinned = Tls.Trust("a".repeat(64), null)
        val o = CaRules.offered(offer(caSha, caPem))!!
        val d = CaRules.decide("https://s.lan:8443", pinned, o.first, o.second)
        assertTrue(d is CaRules.Decision.Adopt)
        assertEquals(caSha, (d as CaRules.Decision.Adopt).sha256)
        assertNotNull(Tls.parseCa(d.pem, d.sha256))
        // Over plain http nothing is learned.
        assertEquals(CaRules.Decision.Keep, CaRules.decide("http://s.lan:5000", pinned, caSha, caPem))
        // A pem that is not the named CA is refused.
        assertTrue(CaRules.decide("https://s.lan", pinned, caSha, Tls.toPem(otherCa.certificate)) is CaRules.Decision.Refuse)
        assertTrue(CaRules.decide("https://s.lan", pinned, "nothex", caPem) is CaRules.Decision.Refuse)
        // No offer: nothing changes.
        assertNull(CaRules.offered("""{"version":"x"}"""))
        assertEquals(CaRules.Decision.Keep, CaRules.decide("https://s.lan", pinned, null, null))
    }

    @Test fun decideNeverReplacesALearnedCa() {
        val learned = Tls.Trust(null, ca.certificate)
        assertEquals(CaRules.Decision.Keep, CaRules.decide("https://s.lan", learned, caSha, caPem))
        val other = Tls.fingerprint(otherCa.certificate.encoded)
        assertTrue(CaRules.decide("https://s.lan", learned, other, Tls.toPem(otherCa.certificate)) is CaRules.Decision.Refuse)
    }

    @Test fun hintsAndProbes() {
        val pinned = Tls.Trust("a".repeat(64), null)
        assertTrue(CaRules.shouldAsk("https://s.lan", pinned, CaRules.offeredSha(offer(caSha, null))))
        assertFalse(CaRules.shouldAsk("http://s.lan", pinned, caSha))
        assertFalse(CaRules.shouldAsk("https://s.lan", Tls.Trust(null, ca.certificate), caSha))
        assertFalse(CaRules.shouldAsk("https://s.lan", pinned, null))
        val both = Tls.Trust("a".repeat(64), ca.certificate)
        assertFalse(CaRules.shouldProbe(pinned, 0L, 5L))
        assertFalse(CaRules.shouldProbe(Tls.Trust(null, ca.certificate), 0L, 5L))
        assertFalse(CaRules.shouldProbe(both, 1_000L, 1_000L + CaRules.PROBE_EVERY_MS - 1))
        assertTrue(CaRules.shouldProbe(both, 1_000L, 1_000L + CaRules.PROBE_EVERY_MS))
    }

    @Test fun trustKeyChangesWithCaAndPin() {
        val a = Tls.Trust("a".repeat(64), null)
        val b = Tls.Trust("a".repeat(64), ca.certificate)
        val c = Tls.Trust(null, ca.certificate)
        assertFalse(a == b)
        assertFalse(b == c)
        assertEquals(c, Tls.Trust(null, Tls.parseCa(caPem, caSha)))
    }

    // ---- the download of /ca.crt ---------------------------------------------------------------

    private fun serveCa(body: String) {
        server.useHttps(HandshakeCertificates.Builder().heldCertificate(leaf(ca, "signage.invalid"), ca.certificate)
            .build().sslSocketFactory(), false)
        server.enqueue(MockResponse().setHeader("Content-Type", "application/x-x509-ca-cert").setBody(body))
        server.start()
    }

    @Test fun fetchKeepsTheCaWhenTheFingerprintMatches() {
        // The certificate does not name 127.0.0.1 and is not trusted: the fingerprint is what counts.
        serveCa(caPem)
        val r = CaFetch.fetch(origin, caSha, urls = listOf("$origin/ca.crt"))
        assertTrue(r is CaFetch.Result.Ok)
        assertEquals(caSha, Tls.fingerprint((r as CaFetch.Result.Ok).ca.encoded))
        assertEquals("/ca.crt", server.takeRequest().path)
    }

    @Test fun fetchRefusesAnotherCa() {
        serveCa(Tls.toPem(otherCa.certificate))
        assertTrue(CaFetch.fetch(origin, caSha, urls = listOf("$origin/ca.crt")) is CaFetch.Result.Mismatch)
    }

    @Test fun fetchOfNothingFails() {
        assertTrue(CaFetch.fetch("https://127.0.0.1:1", caSha, urls = listOf("https://127.0.0.1:1/ca.crt")) is CaFetch.Result.Failed)
        assertTrue(CaFetch.fetch("https://127.0.0.1:1", "bad") is CaFetch.Result.Failed)
    }
}
