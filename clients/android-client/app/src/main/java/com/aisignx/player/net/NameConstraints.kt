package com.aisignx.player.net

import java.net.InetAddress
import java.security.cert.X509Certificate
import java.util.Locale

/**
 * NameConstraints of the server's own CA (RFC 5280 4.2.1.10), checked by the app itself.
 *
 * The server's CA may carry a critical NameConstraints extension (private IP ranges, local DNS names). Java's
 * PKIX does not apply the name constraints of a trust anchor (TrustAnchor(cert, null)), and the WebView path
 * ([Tls.issuedBy]) checks the leaf by hand, so the app checks them here for DNS names and IP addresses, every
 * time it trusts a certificate through that CA. A constraint of any other type is refused (fail closed).
 */
object NameConstraints {

    class Subtrees(val dns: List<String>, val ip: List<Pair<ByteArray, ByteArray>>, val other: Int) {
        companion object { val NONE = Subtrees(emptyList(), emptyList(), 0) }
    }

    class Parsed(val permitted: Subtrees, val excluded: Subtrees)

    private const val OID = "2.5.29.30"

    /** One DER element: [tag], the value in [b] from [start] to [end]. */
    private class Tlv(val b: ByteArray, val tag: Int, val start: Int, val end: Int) {
        val bytes: ByteArray get() = b.copyOfRange(start, end)
        fun children(): List<Tlv> {
            val out = ArrayList<Tlv>()
            var off = start
            while (off < end) { val c = read(b, off, end); out += c; off = c.end }
            return out
        }
    }

    private fun read(b: ByteArray, off: Int, limit: Int = b.size): Tlv {
        require(off + 2 <= limit) { "DER: truncated" }
        val tag = b[off].toInt() and 0xff
        var len = b[off + 1].toInt() and 0xff
        var hdr = 2
        if (len and 0x80 != 0) {
            val n = len and 0x7f
            require(n in 1..3 && off + 2 + n <= limit) { "DER: bad length" }
            len = 0
            for (i in 0 until n) len = len * 256 + (b[off + 2 + i].toInt() and 0xff)
            hdr += n
        }
        require(off + hdr + len <= limit) { "DER: truncated" }
        return Tlv(b, tag, off + hdr, off + hdr + len)
    }

    private fun subtrees(node: Tlv): Subtrees {
        val dns = ArrayList<String>()
        val ip = ArrayList<Pair<ByteArray, ByteArray>>()
        var other = 0
        for (st in node.children()) {
            val name = st.children().firstOrNull() ?: continue
            val v = name.bytes
            when {
                name.tag == 0x82 -> dns += String(v, Charsets.US_ASCII).lowercase(Locale.ROOT)
                name.tag == 0x87 && (v.size == 8 || v.size == 32) ->
                    ip += v.copyOfRange(0, v.size / 2) to v.copyOfRange(v.size / 2, v.size)
                else -> other++
            }
        }
        return Subtrees(dns, ip, other)
    }

    /** The CA's NameConstraints, or null when it has none. Throws IllegalArgumentException when malformed. */
    fun parse(ca: X509Certificate): Parsed? {
        val ext = ca.getExtensionValue(OID) ?: return null // an OCTET STRING around the extension value
        val octet = read(ext, 0)
        val seq = read(ext, octet.start, octet.end)
        require(seq.tag == 0x30) { "NameConstraints: not a sequence" }
        var permitted = Subtrees.NONE
        var excluded = Subtrees.NONE
        for (k in seq.children()) {
            when (k.tag) {
                0xa0 -> permitted = subtrees(k)
                0xa1 -> excluded = subtrees(k)
            }
        }
        return Parsed(permitted, excluded)
    }

    /** "local" matches local and *.local; ".local" matches only names under local; "" matches all. */
    fun dnsMatch(name: String, c: String): Boolean = when {
        c.isEmpty() -> true
        c.startsWith(".") -> name.length > c.length && name.endsWith(c)
        else -> name == c || name.endsWith(".$c")
    }

    private fun ipMatch(ip: ByteArray, c: Pair<ByteArray, ByteArray>): Boolean {
        val (base, mask) = c
        if (ip.size != base.size) return false
        return ip.indices.all { (ip[it].toInt() and mask[it].toInt()) == (base[it].toInt() and mask[it].toInt()) }
    }

    private val IP_LITERAL = Regex("^[0-9A-Fa-f:.]+$")

    /** [leaf] against [nc]: null when allowed, else the reason. */
    fun check(leaf: X509Certificate, nc: Parsed?): String? {
        if (nc == null) return null
        if (nc.permitted.other > 0 || nc.excluded.other > 0) return "the CA has a name constraint type the app does not check"
        val sans = try { leaf.subjectAlternativeNames } catch (_: Exception) { null } ?: emptyList()
        val dns = sans.filter { it[0] == 2 }.mapNotNull { (it[1] as? String)?.lowercase(Locale.ROOT)?.removeSuffix(".") }
        val ips = sans.filter { it[0] == 7 }.mapNotNull { it[1] as? String }
        if (dns.isEmpty() && ips.isEmpty()) return "the certificate has no subject alternative names"
        for (d in dns) {
            if (nc.permitted.dns.isNotEmpty() && nc.permitted.dns.none { dnsMatch(d, it) }) return "$d is outside the names the CA may issue"
            if (nc.excluded.dns.any { dnsMatch(d, it) }) return "$d is excluded by the CA"
        }
        for (text in ips) {
            // Only a literal reaches getByName, so it never looks a name up.
            if (!IP_LITERAL.matches(text)) return "bad IP address in the certificate"
            val ip = try { InetAddress.getByName(text).address } catch (_: Exception) { return "bad IP address in the certificate" }
            if (nc.permitted.ip.isNotEmpty() && nc.permitted.ip.none { ipMatch(ip, it) }) return "$text is outside the addresses the CA may issue"
            if (nc.excluded.ip.any { ipMatch(ip, it) }) return "$text is excluded by the CA"
        }
        return null
    }

    /** Null when [leaf] may be issued by [ca] under its name constraints (or it has none); else the reason. */
    fun violation(leaf: X509Certificate, ca: X509Certificate): String? = try {
        check(leaf, parse(ca))
    } catch (e: IllegalArgumentException) {
        "the CA's name constraints cannot be read"
    }
}
