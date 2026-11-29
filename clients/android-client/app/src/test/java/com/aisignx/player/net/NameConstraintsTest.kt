package com.aisignx.player.net

import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.security.cert.CertificateException
import java.security.cert.X509Certificate

/**
 * A server CA with critical NameConstraints (permitted 192.168.0.0/16 and .local; fixtures in resources/nc, made by
 * gen.js), and setup's CA check before a CA pin is saved. JVM only: Conscrypt on a device is not tested here.
 */
class NameConstraintsTest {

    private fun cert(name: String): X509Certificate =
        Tls.parseCertificate(javaClass.getResourceAsStream("/nc/$name.pem")!!.readBytes())!!

    private val ca = cert("ca")
    private val lan = cert("lan")       // 192.168.1.19, aisignx.local
    private val public = cert("public") // 8.8.8.8
    private val bare = cert("bare")     // 192.168.1.19, signserver

    @Test fun parsesPermittedSubtrees() {
        val nc = NameConstraints.parse(ca)!!
        assertEquals(listOf(".local"), nc.permitted.dns)
        assertEquals(1, nc.permitted.ip.size)
        assertEquals(listOf(192, 168, 0, 0), nc.permitted.ip[0].first.map { it.toInt() and 0xff })
        assertEquals(listOf(255, 255, 0, 0), nc.permitted.ip[0].second.map { it.toInt() and 0xff })
        assertNull(NameConstraints.parse(lan))
        assertNotNull(Tls.parseCa(Tls.toPem(ca), Tls.fingerprint(ca.encoded))) // a CA with the extension is still a CA
    }

    @Test fun checksNames() {
        val nc = NameConstraints.parse(ca)
        assertNull(NameConstraints.check(lan, nc))
        assertTrue(NameConstraints.check(public, nc)!!.contains("8.8.8.8"))
        assertTrue(NameConstraints.check(bare, nc)!!.contains("signserver"))
        assertNull(NameConstraints.check(public, null))
        assertTrue(NameConstraints.dnsMatch("a.local", ".local"))
        assertFalse(NameConstraints.dnsMatch("local", ".local"))
        assertTrue(NameConstraints.dnsMatch("a.b.local", "local"))
        assertFalse(NameConstraints.dnsMatch("evillocal", "local"))
    }

    @Test fun pinnedCaAcceptsPermittedLeafAndRejectsTheRest() {
        val tm = Tls.PinningTrustManager(Tls.Trust(null, ca))
        tm.checkServerTrusted(arrayOf(lan, ca), "RSA")
        tm.checkServerTrusted(arrayOf(lan), "RSA") // the server sends only its leaf
        for (bad in listOf(public, bare)) {
            try {
                tm.checkServerTrusted(arrayOf(bad, ca), "RSA")
                fail("outside the name constraints: ${bad.subjectAlternativeNames}")
            } catch (_: CertificateException) { }
        }
    }

    @Test fun webViewPathKeepsTheConstraints() {
        val trust = Tls.Trust(null, ca)
        assertTrue(Tls.acceptsLeaf(lan.encoded, "192.168.1.19", trust))
        assertTrue(Tls.acceptsLeaf(lan.encoded, "aisignx.local", trust))
        assertFalse(Tls.acceptsLeaf(public.encoded, "8.8.8.8", trust))
        assertFalse(Tls.acceptsLeaf(bare.encoded, "192.168.1.19", trust))
    }

    @Test fun caCheckTellsHostFromOtherFailures() {
        assertEquals(Tls.CaCheck.OK, Tls.caCheck(lan, ca, "192.168.1.19"))
        assertEquals(Tls.CaCheck.HOST, Tls.caCheck(lan, ca, "192.168.1.50"))
        assertEquals(Tls.CaCheck.FAILED, Tls.caCheck(public, ca, "8.8.8.8"))
        val other = HeldCertificate.Builder().certificateAuthority(0).commonName("Other").build()
        assertEquals(Tls.CaCheck.FAILED, Tls.caCheck(lan, other.certificate, "192.168.1.19"))
    }

    /** Finding A: a CA pin fails on an address the certificate does not name; the chosen leaf pin connects. */
    @Test fun unnamedAddressFailsWithCaPinButNotWithChosenLeafPin() {
        val held = HeldCertificate.Builder().certificateAuthority(0).commonName("AiSignX CA").build()
        val leaf = HeldCertificate.Builder().commonName("signage.invalid").addSubjectAlternativeName("signage.invalid")
            .signedBy(held).build()
        val server = MockWebServer()
        try {
            server.useHttps(HandshakeCertificates.Builder().heldCertificate(leaf, held.certificate).build().sslSocketFactory(), false)
            repeat(3) { server.enqueue(MockResponse().setBody("""{"status":"ok","app":"aisignx","api":1}""")) }
            server.start()
            val origin = "https://127.0.0.1:${server.port}"
            val card = Tls.capture(origin)!!
            assertEquals(Tls.fingerprint(held.certificate.encoded), card.caSha256)
            assertEquals(Tls.CaCheck.HOST, Tls.caCheck(card.leaf!!, card.ca!!, card.host))
            assertTrue(Http.health(Http.build(Tls.Trust(null, card.ca)), origin) is Http.Health.Untrusted)
            assertTrue(Http.health(Http.build(Tls.Trust(card.sha256, null)), origin) is Http.Health.Ok)
        } finally {
            server.shutdown()
        }
    }
}
