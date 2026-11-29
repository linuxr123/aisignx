package com.aisignx.player.ui

import android.content.Intent
import android.os.Bundle
import android.text.Editable
import android.text.TextWatcher
import android.text.InputType
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import androidx.appcompat.app.AlertDialog
import android.view.inputmethod.EditorInfo
import androidx.activity.OnBackPressedCallback
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import com.aisignx.player.AiSignXApp
import com.aisignx.player.BuildConfig
import com.aisignx.player.Config
import com.aisignx.player.FileLog
import com.aisignx.player.R
import com.aisignx.player.ServerUrl
import com.aisignx.player.databinding.ActivitySetupBinding
import com.aisignx.player.net.CaFetch
import com.aisignx.player.net.Http
import com.aisignx.player.net.Tls
import com.aisignx.player.provision.ProvisionActivity
import com.aisignx.player.provision.ProvisionRules
import com.aisignx.player.provision.Provisioning
import com.aisignx.player.shell.BootStart
import com.aisignx.player.shell.DeviceCa
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Server address, connection test and certificate trust. D-pad friendly.
 * Trust, best first: a CA fingerprint from the admin's install link (pasted here, or the link that opened the
 * app), checked against the server's /ca.crt; the server's CA shown on the trust card for a person to compare
 * (System > HTTPS); for a server without its own CA, the single leaf certificate (TOFU pin).
 * No password, token or code is ever typed on the device: pairing happens in the
 * browser player with a short code shown on screen.
 */
class SetupActivity : AppCompatActivity() {

    private lateinit var b: ActivitySetupBinding
    private lateinit var config: Config
    private val scope = MainScope()
    private var testJob: Job? = null

    /** What the last successful test used; Save needs it. [ca]: (sha256, pem) of the server's CA to keep. */
    private class Tested(val url: String, val pin: String?, val ca: Pair<String, String>?)
    private var tested: Tested? = null
    private var captured: Tls.CertInfo? = null
    /** Would the CA on the trust card work at this address? Not OK: the card offers only this certificate. */
    private var capturedCheck: Tls.CaCheck? = null
    private val leafOnly: Boolean get() = captured?.ca != null && capturedCheck != null && capturedCheck != Tls.CaCheck.OK
    /** CA fingerprint from an install link or the PC install script; the CA downloaded for it, by host. */
    private var linkCa: String? = null
    private var fetchedCa: Pair<String, CaFetch.Result.Ok>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        config = AiSignXApp.from(this).config
        val reconfigure = intent.getBooleanExtra(EXTRA_RECONFIGURE, false)
        if (Provisioning.pending(this)) { // QR set-up not finished: it claims the pairing first
            startActivity(Intent(this, ProvisionActivity::class.java))
            finish()
            return
        }
        if (config.isConfigured && !reconfigure) {
            startPlayer()
            return
        }
        b = ActivitySetupBinding.inflate(layoutInflater)
        setContentView(b.root)

        b.serverInput.setText(config.serverUrl.orEmpty())
        // Started with an address (adb from the PC install script): fill it in and test it, Save stays a person's choice.
        val link = ProvisionRules.parsePairLink(intent.dataString)
        val prefilled = ServerUrl.prefill(config.isConfigured, intent.getStringExtra(EXTRA_SERVER) ?: link?.server)
        if (prefilled != null) b.serverInput.setText(prefilled)
        val pairSecret = intent.getStringExtra(EXTRA_PAIR_SECRET) ?: link?.secret
        val pairKey = intent.getStringExtra(EXTRA_COMMAND_KEY) ?: link?.key
        linkCa = Tls.normalizeSha256(intent.getStringExtra(EXTRA_CA_SHA256) ?: link?.ca)
        b.homeCheck.isChecked = config.homeMode
        b.deviceInfo.text = getString(R.string.device_info, BuildConfig.VERSION_NAME, config.clientId)
        b.serverInput.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) = onAddressEdited()
        })
        b.serverInput.setOnEditorActionListener { _, actionId, _ ->
            if (actionId == EditorInfo.IME_ACTION_GO || actionId == EditorInfo.IME_ACTION_DONE) {
                runTest(); true
            } else false
        }
        b.testButton.setOnClickListener { runTest() }
        b.trustCheck.setOnCheckedChangeListener { _, checked ->
            tested = null
            if (checked) runTest()
        }
        b.saveButton.setOnClickListener { save() }
        b.forgetButton.setOnClickListener { forget() }
        b.removeOwnerButton.setOnClickListener { removeOwner() }
        buildSettingsButtons()
        b.endUnlockButton.setOnClickListener { endUnlockWindow() }
        b.bootPermButton.setOnClickListener { BootPermission.ask(this) }
        val owner = LockTask.isDeviceOwner(this)
        b.ownerCard.visibility = if (owner) View.VISIBLE else View.GONE
        b.factoryResetButton.visibility = if (FactoryReset.offered(owner)) View.VISIBLE else View.GONE
        b.factoryResetButton.setOnClickListener { confirmFactoryReset() }
        SetupFlags.log(this, "setup screen")
        if (owner) SetupFlags.tryMarkComplete(this)
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (config.isConfigured) startPlayer() else finish()
            }
        })
        onAddressEdited()
        b.serverInput.requestFocus()
        if (prefilled != null) runTest()
        if (prefilled != null && pairSecret != null) offerPairing(prefilled, pairSecret, pairKey, linkCa)
    }

    /**
     * The install page of the admin opened the app with a server and a pairing secret ("install as an app", a phone that
     * is not factory reset). A person confirms, then the app claims the pairing like the managed tablets do.
     */
    private fun offerPairing(server: String, secret: String, commandKey: String?, caSha256: String?) {
        val extras = ProvisionRules.parseExtras(server, secret, commandKey, caSha256)
        if (!ProvisionRules.canPairFromLink(config.isConfigured, Provisioning.pending(this), extras)) return
        AlertDialog.Builder(this)
            .setTitle(R.string.pair_link_title)
            .setMessage(getString(R.string.pair_link_message, server))
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.pair_link_yes) { _, _ ->
                if (Provisioning.accept(this, server, secret, commandKey, homeMode = false, caSha256 = caSha256)) {
                    startActivity(Intent(this, ProvisionActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    finish()
                } else {
                    showResult(getString(R.string.pair_link_failed), R.color.warn)
                }
            }
            .show()
    }

    override fun onResume() {
        super.onResume()
        if (!::b.isInitialized) return
        LocalUnlockWindow.setupInFront = true // never engage the lockdown under this screen
        tickWindow()
        // Back from Android's settings page: hide the card once the permission is there.
        val needs = BootPermission.state(this) == BootStart.NEEDS_PERMISSION
        b.bootCard.visibility = if (needs) View.VISIBLE else View.GONE
    }

    override fun onPause() {
        LocalUnlockWindow.setupInFront = false
        if (::b.isInitialized) b.root.removeCallbacks(tick)
        super.onPause()
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }

    private fun currentUrl(): String? = ServerUrl.normalize(b.serverInput.text?.toString())

    private fun onAddressEdited() {
        tested = null
        val url = currentUrl()
        if (captured != null && (url == null || ServerUrl.hostOf(url) != captured?.host)) {
            captured = null
            capturedCheck = null
            b.trustCard.visibility = View.GONE
            b.trustCheck.isChecked = false
        }
        val warn = url != null && url.startsWith("http://") && !ServerUrl.isPrivateHost(ServerUrl.hostOf(url))
        b.httpWarning.visibility = if (warn) View.VISIBLE else View.GONE
    }

    /** What to test with: a CA from the link, a freshly trusted CA or certificate, or what is saved for this server. */
    private fun candidate(url: String): Tested {
        val host = ServerUrl.hostOf(url)
        val cert = captured
        val chosen = cert != null && b.trustCheck.isChecked && host == cert.host
        // The CA cannot work here (the certificate does not name this address) and the person chose this certificate.
        if (chosen && leafOnly) return Tested(url, cert!!.sha256, null)
        fetchedCa?.let { (h, ok) -> if (h == host && url.startsWith("https://")) return Tested(url, null, Tls.fingerprint(ok.ca.encoded) to ok.pem) }
        if (cert != null && chosen) {
            val ca = cert.ca
            return if (ca != null) Tested(url, null, Tls.fingerprint(ca.encoded) to Tls.toPem(ca)) else Tested(url, cert.sha256, null)
        }
        if (url != config.serverUrl) return Tested(url, null, null)
        val sha = config.caSha256
        val pem = config.caPem
        return Tested(url, config.certPin, if (sha != null && pem != null) sha to pem else null)
    }

    private fun trustOf(t: Tested): Tls.Trust = Tls.Trust(t.pin, t.ca?.let { Tls.parseCa(it.second, it.first) })

    /** An install link pasted into the address field: take its address and CA fingerprint; offer its pairing. */
    private fun takePastedLink(): Boolean {
        val link = ProvisionRules.parsePairLink(b.serverInput.text?.toString()?.trim()) ?: return false
        val server = ServerUrl.normalize(link.server) ?: return false
        linkCa = Tls.normalizeSha256(link.ca)
        fetchedCa = null
        b.serverInput.setText(server)
        link.secret?.let { offerPairing(server, it, link.key, linkCa) }
        return true
    }

    private fun runTest() {
        takePastedLink()
        val url = currentUrl()
        if (url == null) {
            showResult(getString(R.string.result_invalid), R.color.error)
            return
        }
        tested = null
        showResult(getString(R.string.testing), R.color.setup_muted)
        testJob?.cancel()
        testJob = scope.launch {
            val want = linkCa
            val host = ServerUrl.hostOf(url)
            if (want != null && url.startsWith("https://") && fetchedCa?.first != host && config.caSha256 != want) {
                when (val r = withContext(Dispatchers.IO) { CaFetch.fetch(url, want) }) {
                    is CaFetch.Result.Ok -> fetchedCa = host to r
                    is CaFetch.Result.Mismatch -> { showResult(getString(R.string.result_ca_mismatch), R.color.error); return@launch }
                    is CaFetch.Result.Failed -> { showResult(getString(R.string.result_ca_unreachable, r.reason), R.color.error); return@launch }
                }
                if (currentUrl() != url) return@launch
            }
            val t = candidate(url)
            val health = withContext(Dispatchers.IO) { Http.health(Http.build(trustOf(t)), url) }
            if (currentUrl() != url) return@launch
            when (health) {
                is Http.Health.Ok -> {
                    tested = t
                    val viaLink = fetchedCa?.first == host
                    showResult(getString(if (viaLink) R.string.result_ca_ok else R.string.result_ok), R.color.ok)
                }
                is Http.Health.NotAiSignX -> showResult(getString(R.string.result_not_aisignx), R.color.error)
                is Http.Health.Unreachable -> showResult(getString(R.string.result_unreachable, health.reason), R.color.error)
                is Http.Health.Untrusted -> onUntrusted(url, t.pin, health.reason)
            }
        }
    }

    private suspend fun onUntrusted(url: String, pin: String?, reason: String) {
        val cert = withContext(Dispatchers.IO) { Tls.capture(url) }
        if (currentUrl() != url) return
        if (cert == null) {
            showResult(getString(R.string.result_unreachable, reason), R.color.error)
            return
        }
        val changed = (pin != null && pin != cert.sha256) || (config.caSha256 != null && url == config.serverUrl)
        if (captured?.sha256 != cert.sha256) b.trustCheck.isChecked = false
        // The CA the chain carried (or the one from the install link): a CA pin checks the host name, so test it first.
        val knownCa = cert.ca ?: fetchedCa?.takeIf { it.first == cert.host }?.second?.ca
        val leaf = cert.leaf
        capturedCheck = if (knownCa != null && leaf != null) Tls.caCheck(leaf, knownCa, cert.host) else null
        captured = if (knownCa != null) cert.copy(ca = knownCa) else cert
        val caSha = captured?.caSha256
        if (leafOnly) {
            // No endless trust card: say why the CA cannot work here; trusting only this certificate is the person's choice.
            b.trustTitle.setText(R.string.trust_title_leaf_only)
            b.trustHint.setText(R.string.trust_hint_leaf_only)
            b.trustCheck.setText(R.string.trust_check_leaf_only)
            b.trustFingerprint.text = Tls.colonHex(cert.sha256).chunked(48).joinToString("\n")
            b.trustDetails.text = getString(R.string.trust_details, cert.host, cert.subject, cert.validTo)
            b.trustCard.visibility = View.VISIBLE
            val msg = if (capturedCheck == Tls.CaCheck.HOST) R.string.result_ca_host else R.string.result_ca_failed
            showResult(getString(msg), R.color.warn)
            FileLog.i(TAG, "the server CA cannot be used for ${cert.host} ($capturedCheck): $reason")
            return
        }
        if (caSha != null) {
            // The server sent its CA with the certificate: trust the CA, so a renewed certificate is trusted too.
            b.trustTitle.setText(R.string.trust_title_ca)
            b.trustHint.setText(R.string.trust_hint_ca)
            b.trustCheck.setText(R.string.trust_check_ca)
            b.trustFingerprint.text = Tls.colonHex(caSha).chunked(48).joinToString("\n")
            b.trustDetails.text = getString(R.string.trust_details_ca, cert.host, captured!!.ca!!.subjectX500Principal.name, captured!!.caValidTo)
        } else {
            b.trustTitle.setText(R.string.trust_title)
            b.trustHint.setText(R.string.trust_hint)
            b.trustCheck.setText(R.string.trust_check)
            b.trustFingerprint.text = Tls.colonHex(cert.sha256).chunked(48).joinToString("\n")
            b.trustDetails.text = getString(R.string.trust_details, cert.host, cert.subject, cert.validTo)
        }
        b.trustCard.visibility = View.VISIBLE
        showResult(getString(if (changed) R.string.result_pin_mismatch else R.string.result_untrusted), R.color.warn)
        FileLog.i(TAG, "untrusted certificate for ${cert.host}: $reason")
    }

    private fun showResult(text: String, colorRes: Int) {
        b.resultText.text = text
        b.resultText.setTextColor(ContextCompat.getColor(this, colorRes))
    }

    private fun save() {
        val url = currentUrl()
        val ok = tested
        if (url == null || ok == null || ok.url != url) {
            showResult(getString(R.string.need_test), R.color.warn)
            return
        }
        val app = AiSignXApp.from(this)
        if (config.serverUrl != url) {
            // A different server: the old origin's cookie, storage and caches must go.
            app.clearServerData()
        }
        config.saveServer(url, ok.pin, ok.ca)
        // Device Owner set up by a QR code with "ca_device_wide" (same server): Chrome on the tablet trusts it too.
        ok.ca?.let { DeviceCa.install(this, it.second) }
        applyHomeMode(b.homeCheck.isChecked)
        FileLog.i(TAG, "saved server ${ServerUrl.hostOf(url)} (leaf pin=${ok.pin != null}, ca=${ok.ca?.first?.take(16)})")
        startPlayer()
    }

    private fun forget() {
        AiSignXApp.from(this).clearServerData()
        config.forgetServer()
        tested = null
        captured = null
        capturedCheck = null
        fetchedCa = null
        linkCa = null
        b.trustCheck.isChecked = false
        b.trustCard.visibility = View.GONE
        b.serverInput.setText("")
        showResult(getString(R.string.forgotten), R.color.warn)
        FileLog.i(TAG, "server forgotten")
    }

    private val tick = Runnable { tickWindow() }

    /** Shows how long the local unlock window still runs (hidden when it is over or never opened). */
    private fun tickWindow() {
        val left = LocalUnlockWindow.remainingMs(this)
        b.unlockCard.visibility = if (left > 0) View.VISIBLE else View.GONE
        if (left > 0) {
            b.unlockText.text = getString(R.string.unlock_window, LocalUnlock.minutesLeft(left))
            b.root.postDelayed(tick, 5_000L)
        }
    }

    private fun endUnlockWindow() {
        LocalUnlockWindow.end(this)
        startPlayer() // the player engages the lockdown again as soon as it is in front
    }

    private fun buildSettingsButtons() {
        val labels = mapOf(
            "wifi" to R.string.page_wifi, "display" to R.string.page_display, "date" to R.string.page_date,
            "sound" to R.string.page_sound, "apps" to R.string.page_apps, "about" to R.string.page_about,
            "main" to R.string.btn_android_settings,
        )
        for (page in SettingsPages.ALL) {
            val button = Button(this, null, android.R.attr.buttonBarButtonStyle).apply {
                setText(labels.getValue(page.id))
                setBackgroundResource(R.drawable.field_bg)
                setTextColor(ContextCompat.getColor(this@SetupActivity, R.color.accent))
                minimumHeight = (48 * resources.displayMetrics.density).toInt()
                setOnClickListener { openPage(page) }
            }
            val lp = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            lp.topMargin = (8 * resources.displayMetrics.density).toInt()
            b.settingsPages.addView(button, lp)
        }
    }

    /** The setup screen is only reachable after the unlock, so Android's own settings are fair game here. */
    private fun openPage(page: SettingsPages.Page) {
        val result = SettingsPages.open(page) { action ->
            try {
                startActivity(Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                true
            } catch (e: Exception) {
                FileLog.w(TAG, "could not open $action: ${e.javaClass.simpleName}")
                false
            }
        }
        when (result) {
            SettingsPages.Result.OPENED -> Unit
            SettingsPages.Result.FALLBACK -> showResult(getString(R.string.page_fallback), R.color.warn)
            SettingsPages.Result.FAILED -> showResult(getString(R.string.page_failed), R.color.error)
        }
    }

    /** Two steps: a warning, then the word RESET typed. Device Owner only (the button is hidden otherwise). */
    private fun confirmFactoryReset() {
        FileLog.i(TAG, "factory reset button pressed (owner=${LockTask.isDeviceOwner(this)})")
        if (!FactoryReset.offered(LockTask.isDeviceOwner(this))) {
            notice(R.string.reset_not_owner)
            return
        }
        AlertDialog.Builder(this)
            .setTitle(R.string.reset_title)
            .setMessage(R.string.reset_message)
            .setNegativeButton(R.string.reset_cancel, null)
            .setPositiveButton(R.string.reset_continue) { _, _ -> askResetWord() }
            .show()
    }

    private fun askResetWord() {
        val field = EditText(this).apply {
            setHint(R.string.reset_type_hint)
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        }
        AlertDialog.Builder(this)
            .setTitle(R.string.reset_type_title)
            .setView(field)
            .setNegativeButton(R.string.reset_cancel, null)
            .setPositiveButton(R.string.reset_erase) { _, _ ->
                if (!FactoryReset.confirmed(field.text.toString())) {
                    FileLog.i(TAG, "factory reset: the word did not match")
                    notice(R.string.reset_wrong)
                } else if (!LockTask.wipeDevice(this, config.homeMode)) {
                    notice(R.string.reset_failed)
                } else {
                    // Android erases and restarts by itself. If that has not started after a while, say so.
                    val waiting = AlertDialog.Builder(this).setTitle(R.string.reset_title)
                        .setMessage(R.string.reset_started).setCancelable(false).show()
                    b.root.postDelayed({
                        if (!isFinishing && !isDestroyed) {
                            waiting.dismiss()
                            FileLog.w(TAG, "factory reset: Android did not start erasing within 20 s")
                            notice(R.string.reset_silent)
                        }
                    }, 20_000)
                }
            }
            .show()
    }

    /** A message that cannot be missed (the result line at the top of this screen is out of sight when scrolled down). */
    private fun notice(message: Int) {
        showResult(getString(message), R.color.warn)
        AlertDialog.Builder(this).setMessage(message).setPositiveButton(android.R.string.ok, null).show()
    }

    private fun applyHomeMode(enabled: Boolean) {
        // Same code path as the set_startup command (mode shell/app). As Device Owner with Lock player on,
        // the alias stays enabled as the persistent Home; the player sets it again on its next start.
        HomeMode.apply(this, enabled)
    }

    /** Reached only through the PIN-gated exit, so a viewer cannot do this. */
    private fun removeOwner() {
        val ok = LockTask.removeOwner(this, config.homeMode)
        if (ok) b.ownerCard.visibility = View.GONE
        showResult(getString(if (ok) R.string.owner_removed else R.string.owner_remove_failed), if (ok) R.color.ok else R.color.error)
    }

    private fun startPlayer() {
        startActivity(Intent(this, PlayerActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        finish()
    }

    companion object {
        private const val TAG = "Setup"
        const val EXTRA_RECONFIGURE = "com.aisignx.player.RECONFIGURE"
        /** A server address to prefill on a first set-up (see ServerUrl.prefill). */
        const val EXTRA_SERVER = "com.aisignx.player.SERVER"
        /** With EXTRA_SERVER: a pairing secret from the admin's install page (confirmed by a person, first set-up only). */
        const val EXTRA_PAIR_SECRET = "com.aisignx.player.PAIR_SECRET"
        const val EXTRA_COMMAND_KEY = "com.aisignx.player.COMMAND_KEY"
        /** With EXTRA_SERVER: SHA-256 of the server's CA (64 hex); the app downloads /ca.crt and keeps it only if it matches. */
        const val EXTRA_CA_SHA256 = "com.aisignx.player.CA_SHA256"
    }
}
