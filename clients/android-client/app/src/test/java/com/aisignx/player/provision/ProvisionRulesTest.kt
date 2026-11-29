package com.aisignx.player.provision

import com.aisignx.player.provision.ProvisionRules.Claim
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ProvisionRulesTest {

    @Test fun provisioningModeIsFullyManagedOrNothing() {
        assertEquals(1, ProvisionRules.chooseMode(listOf(1, 2)))
        assertEquals(1, ProvisionRules.chooseMode(listOf(1)))
        assertEquals(1, ProvisionRules.chooseMode(null))
        assertEquals(1, ProvisionRules.chooseMode(emptyList()))
        assertNull(ProvisionRules.chooseMode(listOf(2)))
        assertNull(ProvisionRules.chooseMode(listOf(2, 3)))
    }

    @Test fun parsesTheExtrasBundle() {
        val e = ProvisionRules.parseExtras("http://192.168.1.20:5000", "AbC-123_xyz")!!
        assertEquals("http://192.168.1.20:5000", e.serverUrl)
        assertEquals("AbC-123_xyz", e.secret)
        assertEquals("https://signage.example.lan", ProvisionRules.parseExtras("https://signage.example.lan/", "s3cret")!!.serverUrl)
    }

    @Test fun rejectsBadExtras() {
        assertNull(ProvisionRules.parseExtras(null, "s3cret"))
        assertNull(ProvisionRules.parseExtras("", "s3cret"))
        assertNull(ProvisionRules.parseExtras("ftp://host", "s3cret"))
        assertNull(ProvisionRules.parseExtras("http://host/path", "s3cret"))
        assertNull(ProvisionRules.parseExtras("http://host", null))
        assertNull(ProvisionRules.parseExtras("http://host", ""))
        assertNull(ProvisionRules.parseExtras("http://host", "has space"))
        assertNull(ProvisionRules.parseExtras("http://host", "line\nbreak"))
        assertNull(ProvisionRules.parseExtras("http://host", "x".repeat(129)))
        assertNotNull(ProvisionRules.parseExtras("http://host", "x".repeat(128)))
    }

    @Test fun theSecretIsNeverPrinted() {
        val e = ProvisionRules.parseExtras("http://host:5000", "TopSecretValue")!!
        assertFalse(e.toString().contains("TopSecretValue"))
    }

    @Test fun classifiesTheClaimAnswer() {
        assertEquals(Claim.PAIRED, ProvisionRules.classify(200, "paired"))
        assertEquals(Claim.RETRY, ProvisionRules.classify(200, "pending"))
        assertEquals(Claim.RETRY, ProvisionRules.classify(200, null))
        assertEquals(Claim.RETRY, ProvisionRules.classify(429, null))
        assertEquals(Claim.RETRY, ProvisionRules.classify(500, null))
        assertEquals(Claim.RETRY, ProvisionRules.classify(503, null))
        assertEquals(Claim.GIVE_UP, ProvisionRules.classify(404, null))
        assertEquals(Claim.GIVE_UP, ProvisionRules.classify(400, null))
        assertEquals(Claim.GIVE_UP, ProvisionRules.classify(401, null))
        assertEquals(Claim.GIVE_UP, ProvisionRules.classify(302, null))
    }

    @Test fun readsTheStatusMember() {
        assertEquals("paired", ProvisionRules.statusOf("""{"status":"paired","display":{"id":1}}"""))
        assertNull(ProvisionRules.statusOf("""{"status":5}"""))
        assertNull(ProvisionRules.statusOf("nope"))
    }

    @Test fun retryDelayGrowsThenStays() {
        assertEquals(listOf(3_000L, 5_000L, 10_000L, 20_000L, 30_000L, 30_000L), (1..6).map { ProvisionRules.delayMs(it) })
        assertEquals(3_000L, ProvisionRules.delayMs(0))
    }

    @Test fun onlyTheDisplayCookieIsKept() {
        val kept = ProvisionRules.displayCookies(
            listOf("aisignx_display=abc; Max-Age=100; Path=/; HttpOnly; SameSite=Strict", "session=zzz; Path=/", "evil=1"),
        )
        assertEquals(1, kept.size)
        assertTrue(kept[0].startsWith("aisignx_display="))
        assertTrue(ProvisionRules.displayCookies(emptyList()).isEmpty())
    }

    private val KEY_B64 = java.util.Base64.getEncoder().encodeToString(ByteArray(32) { it.toByte() })

    @Test fun parsesAndValidatesTheCommandKey() {
        val e = ProvisionRules.parseExtras("http://host:5000", "s3cret", KEY_B64)!!
        assertEquals(32, e.commandKey!!.size)
        assertNull(ProvisionRules.parseExtras("http://host", "s3cret")!!.commandKey)
        assertNull("31 bytes", ProvisionRules.parseCommandKey(java.util.Base64.getEncoder().encodeToString(ByteArray(31))))
        assertNull("33 bytes", ProvisionRules.parseCommandKey(java.util.Base64.getEncoder().encodeToString(ByteArray(33))))
        assertNull("not base64", ProvisionRules.parseCommandKey("not base64!!"))
        assertNull(ProvisionRules.parseCommandKey(""))
        assertNull(ProvisionRules.parseCommandKey("A".repeat(65)))
        // a bad key never rejects the set-up; it only falls back to pinning on first contact
        assertNull(ProvisionRules.parseExtras("http://host", "s3cret", "junk")!!.commandKey)
    }

    @Test fun pathsAreRejectedExactlyLikeTheServerDoes() {
        // server/aisignx/provision clean_base_url rejects a path; both sides must agree (no path).
        for (u in listOf("http://host/signage", "https://host/a/b", "http://host/?x=1", "http://user@host", "http://host#f")) {
            assertNull(u, ProvisionRules.parseExtras(u, "s3cret"))
        }
        assertNotNull(ProvisionRules.parseExtras("http://host/", "s3cret"))
    }

    @Test fun onlyRealCertificateProblemsGiveUp() {
        fun ssl(cause: Throwable?) = javax.net.ssl.SSLHandshakeException("x").also { if (cause != null) it.initCause(cause) }
        assertEquals(Claim.GIVE_UP, ProvisionRules.classifyFailure(javax.net.ssl.SSLPeerUnverifiedException("host")))
        assertEquals(Claim.GIVE_UP, ProvisionRules.classifyFailure(ssl(java.security.cert.CertificateException("untrusted"))))
        assertEquals(Claim.GIVE_UP, ProvisionRules.classifyFailure(ssl(java.security.cert.CertPathValidatorException("path"))))
        assertEquals("interrupted handshake", Claim.RETRY, ProvisionRules.classifyFailure(ssl(null)))
        assertEquals("closed by peer", Claim.RETRY, ProvisionRules.classifyFailure(javax.net.ssl.SSLException("Connection closed by peer")))
        assertEquals(
            "a reset tablet's clock is behind",
            Claim.RETRY,
            ProvisionRules.classifyFailure(ssl(java.security.cert.CertPathValidatorException("v", java.security.cert.CertificateNotYetValidException("not yet")))),
        )
        assertEquals(Claim.RETRY, ProvisionRules.classifyFailure(ssl(java.security.cert.CertificateNotYetValidException())))
    }

    @Test fun setUpIsBoundedInTime() {
        assertFalse(ProvisionRules.timedOut(0, 9 * 60_000L))
        assertTrue(ProvisionRules.timedOut(0, 10 * 60_000L))
    }

    @Test fun sevenQuickTapsLeave() {
        val c = ProvisionRules.TapCounter()
        for (i in 0 until 6) assertFalse(c.tap(i * 500L))
        assertTrue(c.tap(3_000L))
        assertFalse("counter starts over", c.tap(3_100L))
    }

    @Test fun slowTapsNeverLeave() {
        val c = ProvisionRules.TapCounter()
        for (i in 0 until 30) assertFalse(c.tap(i * 3_000L))
    }

    // The server sets the display cookie for the path /api/player (server player/auth.py). Reading it back at the
    // site root never returns it, which made the first real tablet retry the pairing forever.
    @Test fun theDisplayCookieIsSetAndReadAtItsOwnPath() {
        assertEquals("http://192.168.1.19:5000/api/player/", ProvisionRules.cookieUrl("http://192.168.1.19:5000"))
        assertEquals("https://signs.example.com/api/player/", ProvisionRules.cookieUrl("https://signs.example.com/"))
    }

    private val goodSecret = "a".repeat(30)

    @Test
    fun `the install page link carries the server, the secret and the key`() {
        val l = ProvisionRules.parsePairLink(
            "aisignx://pair?server=http%3A%2F%2F192.168.1.19%3A5000&secret=$goodSecret&key=abc%2Bdef%3D")!!
        assertEquals("http://192.168.1.19:5000", l.server)
        assertEquals(goodSecret, l.secret)
        assertEquals("abc+def=", l.key)
    }

    @Test
    fun `anything that is not that link is refused`() {
        for (bad in listOf(null, "", "http://pair?server=x", "aisignx://other?server=x", "aisignx://pair", "intent://pair?x",
            "aisignx://pair?" + "a=".repeat(600))) assertNull(bad, ProvisionRules.parsePairLink(bad))
    }

    @Test
    fun `a repeated name cannot override the first value`() {
        val l = ProvisionRules.parsePairLink("aisignx://pair?server=http%3A%2F%2Fgood.example&server=http%3A%2F%2Fevil.example")!!
        assertEquals("http://good.example", l.server)
    }

    @Test
    fun `a link only pairs a device that has no server and no set-up in progress`() {
        val ok = ProvisionRules.parseExtras("http://192.168.1.19:5000", goodSecret)
        assertTrue(ProvisionRules.canPairFromLink(false, false, ok))
        assertFalse(ProvisionRules.canPairFromLink(true, false, ok))    // already set up: never switches server this way
        assertFalse(ProvisionRules.canPairFromLink(false, true, ok))    // a set-up is already running
        assertFalse(ProvisionRules.canPairFromLink(false, false, ProvisionRules.parseExtras("ftp://192.168.1.19", goodSecret)))
        assertFalse(ProvisionRules.canPairFromLink(false, false, ProvisionRules.parseExtras("http://192.168.1.19:5000", "has a space")))
    }

    @Test fun caFingerprintFromTheQrCodeOrLink() {
        val sha = "ab".repeat(32)
        assertEquals(sha, ProvisionRules.parseExtras("https://s.lan:8443", "secret1", null, sha)!!.caSha256)
        assertEquals(sha, ProvisionRules.parseExtras("https://s.lan:8443", "secret1", null, sha.uppercase())!!.caSha256)
        // A bad or missing fingerprint does not stop the set-up; it is just not used.
        assertNull(ProvisionRules.parseExtras("https://s.lan:8443", "secret1", null, "abc")!!.caSha256)
        assertNull(ProvisionRules.parseExtras("https://s.lan:8443", "secret1")!!.caSha256)
        // Plain http has no certificate to check.
        assertNull(ProvisionRules.parseExtras("http://s.lan:5000", "secret1", null, sha)!!.caSha256)
        val link = ProvisionRules.parsePairLink("aisignx://pair?server=https%3A%2F%2Fs.lan%3A8443&secret=x1&ca=$sha&ca=${"cd".repeat(32)}")!!
        assertEquals(sha, link.ca) // the first one wins
        assertNull(ProvisionRules.parsePairLink("aisignx://pair?server=https%3A%2F%2Fs.lan")!!.ca)
        assertTrue(ProvisionRules.parseExtras("https://s.lan", "secret1", null, sha).toString().contains("ca=abababab"))
    }

    @Test fun deviceWideCaOnlyWhenTheQrCodeAsksForIt() {
        val sha = "ab".repeat(32)
        // Off by default: no extra, or anything but true.
        assertFalse(ProvisionRules.parseExtras("https://s.lan:8443", "secret1", null, sha)!!.caDeviceWide)
        for (v in listOf(null, false, "false", "", "yes", "1", 1, "truex")) {
            assertFalse(v.toString(), ProvisionRules.parseExtras("https://s.lan:8443", "secret1", null, sha, v)!!.caDeviceWide)
        }
        // A JSON true, or the same as text.
        for (v in listOf(true, "true", "TRUE", " true ")) {
            assertTrue(v.toString(), ProvisionRules.parseExtras("https://s.lan:8443", "secret1", null, sha, v)!!.caDeviceWide)
        }
        // Never without a usable CA fingerprint, and never for plain http.
        assertFalse(ProvisionRules.parseExtras("https://s.lan:8443", "secret1", null, null, true)!!.caDeviceWide)
        assertFalse(ProvisionRules.parseExtras("https://s.lan:8443", "secret1", null, "abc", true)!!.caDeviceWide)
        assertFalse(ProvisionRules.parseExtras("http://s.lan:5000", "secret1", null, sha, true)!!.caDeviceWide)
        assertTrue(ProvisionRules.parseExtras("https://s.lan", "secret1", null, sha, true).toString().contains("deviceWide=true"))
    }

    @Test fun theCaIsFetchedBeforeTheClaimOnlyWhenNeeded() {
        val sha = "ab".repeat(32)
        assertTrue(ProvisionRules.needsCa("https://s.lan", sha, null))
        assertFalse(ProvisionRules.needsCa("https://s.lan", sha, sha))
        assertTrue(ProvisionRules.needsCa("https://s.lan", sha, "cd".repeat(32)))
        assertFalse(ProvisionRules.needsCa("https://s.lan", null, null))
        assertFalse(ProvisionRules.needsCa("http://s.lan:5000", sha, null))
    }
}
