"""Provisioning page (admin) and the time-limited link the tablet downloads the app from."""
from flask import abort, current_app, flash, make_response, redirect, render_template, request, send_file, url_for
from flask_login import current_user
from flask_wtf import FlaskForm
from packaging.version import Version
from wtforms import BooleanField, PasswordField, SelectField, StringField
from wtforms.fields.choices import SelectChoice
from wtforms.validators import DataRequired, Length, Optional

from ..audit import service as audit
from ..auth.decorators import admin_required
from ..displays import pairing
from ..downloads.routes import downloads_dir
from ..downloads.service import _parse, latest_download
from ..extensions import db
from ..models import Download, Playlist
from ..timeutil import org_tz
from . import bp, get_bp, service, trust

SECRET_TTL_S = 24 * 3600


class ProvisionForm(FlaskForm):
    name = StringField("Name for this screen", validators=[DataRequired(), Length(max=100)],
                       render_kw={"placeholder": "Lobby tablet"})
    playlist = SelectField("Playlist", coerce=int, default=0)
    server_url = StringField("Address the tablet will use to reach this server", validators=[DataRequired(), Length(max=200)])
    lock = BooleanField("Lock the tablet down as a kiosk (recommended)", default=True)
    manage = BooleanField("Allow restart, reboot, log collection and app updates from the web page", default=True)
    wifi_ssid = StringField("Wi-Fi name (optional)", validators=[Optional(), Length(max=64)])
    wifi_security = SelectField("Wi-Fi security", choices=[SelectChoice("WPA", "WPA / WPA2 / WPA3"),
                                                          SelectChoice("WEP", "WEP"), SelectChoice("NONE", "Open (no password)")])
    wifi_password = PasswordField("Wi-Fi password", validators=[Optional(), Length(max=64)],
                                  render_kw={"autocomplete": "new-password"})
    plain_http = BooleanField("This site has no internet: use plain HTTP on the LAN for the app download", default=False,
                              description="Only when the tablet cannot reach the public copy. The tablet still checks the "
                                          "file against the checksum in the code.")
    ca_device_wide = BooleanField("Also trust this server in Chrome and other apps on the tablet (installs the CA for the "
                                  "whole device; Android does not limit it to local names)", default=False,
                                  description="Kiosk code only. Off: only the AiSignX app trusts this server's CA.")

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.playlist.choices = [SelectChoice(0, "None yet")] + [SelectChoice(p.id, p.name)
                                                                  for p in Playlist.query.order_by(Playlist.name)]


def _installer():
    """The APK a new device is given: the newest release build when the page has one, else the newest Android app.
    The page may list a debug and a release build side by side (each screen updates from the one with its own key),
    and a device installed from one can never update to the other, so new devices get the release build."""
    best = None
    zero = Version("0")
    for row in Download.query.filter_by(kind="android-player").all():
        if not row.filename.lower().endswith(".apk") or service.detect_package(downloads_dir() / row.stored_name) != service.PACKAGES[0]:
            continue
        key = (_parse(row.version) or zero, row.id)
        if best is None or key > best[0]:
            best = (key, row)
    return best[1] if best else latest_download("android-player")


def _page(form, download, package, problem, result, status=200, typed=None):
    base = trust.https_base() or _base_url()
    return render_template("provision/android.html", form=form, download=download, package=package, problem=problem,
                           result=result, link=install_link_info(), link_form=InstallLinkForm(),
                           public=service.public_apk_url(download) if download else None,
                           trust_notice=trust.notice(base), uncovered=trust.uncovered(typed or base)), status


@bp.route("/android", methods=["GET", "POST"])
@admin_required
def android():
    download = _installer()
    package = service.detect_package(downloads_dir() / download.stored_name) if download else None
    form = ProvisionForm()
    if request.method == "GET":
        form.server_url.data = trust.https_base() or _base_url()
    problem = None
    if download is None:
        problem = "Upload the Android app (an APK) on the Downloads page first, as kind \"Android player app\"."
    elif package is None:
        problem = "This does not look like an AiSignX Android app (its package is not com.aisignx.player)."
    if request.method == "POST" and not problem and form.validate_on_submit():
        base = service.clean_base_url(form.server_url.data)
        if base is None:
            flash("Enter the server address like https://192.168.1.50:8443", "danger")
            return _page(form, download, package, problem, None, 400)
        if trust.uncovered(base):          # the app could never connect: no QR code until the certificate names it
            return _page(form, download, package, problem, None, 409, typed=base)
        public = service.public_apk_url(download)
        plain_http = bool(form.plain_http.data)
        if public is None and not plain_http:
            flash("The QR code needs a public HTTPS copy of the app. Add its address next to the app on the Downloads "
                  "page, or tick \"This site has no internet\".", "danger")
            return _page(form, download, package, problem, None, 400)
        plain = trust.plain_base(base) or base
        download_url = public if public and not plain_http else service.lan_apk_url(plain, download)
        ca_sha, ca_url = trust.for_base(base)
        display, secret = pairing.preapprove(form.name.data, form.playlist.data or None, SECRET_TTL_S)
        display.kiosk_lock = bool(form.lock.data)
        if form.manage.data:
            display.agent_watchdog = display.agent_allow_restart = display.agent_allow_logs = True
            display.agent_allow_reboot = display.agent_allow_startup = display.agent_allow_update = True
        wifi = {"ssid": form.wifi_ssid.data, "security": form.wifi_security.data,
                "password": form.wifi_password.data} if form.wifi_ssid.data else None
        as_app = request.form.get("mode") == "app"
        device_wide = bool(form.ca_device_wide.data) and not as_app and bool(ca_sha)
        audit.record("display.provision", display, detail={"package": package, "lock": bool(form.lock.data),
                                                           "managed": bool(form.manage.data), "as_app": as_app,
                                                           "plain_http": plain_http, "ca_device_wide": device_wide})
        db.session.commit()
        common = {"display": display, "base": base, "http": base.startswith("http://"), "ca_sha256": ca_sha,
                  "download_url": download_url, "plain_download": download_url.startswith("http://")}
        if as_app:
            # A device that is not factory reset: the QR code opens a page on this server that gives the app and a
            # button that opens it already paired. No Device Owner, so no silent installs or reboots.
            link = f"{base}/get/p/{service.pair_token(secret, download.id, plain_http)}"
            result = {"svg": service.qr_svg_text(link), "app": True, "link": link, **common}
        else:
            payload = service.build_payload(base_url=base, download=download, package=package, pairing_secret=secret,
                                            wifi=wifi, timezone=org_tz().key, download_url=download_url,
                                            ca_sha256=ca_sha, ca_url=ca_url, ca_device_wide=device_wide)
            result = {"svg": service.qr_svg(payload), "app": False, **common}
        current_app.logger.info("provisioning QR made for display %s by user %s", display.id, current_user.id)
        return _page(form, download, package, None, result)
    return _page(form, download, package, problem, None)


@bp.route("/apk/<token>")
def apk(token: str):
    """The app, for the device that is being provisioned. No login (the tablet has no account yet): the link is
    unguessable and expires, and the device checks the file against the checksum in the QR code anyway."""
    data = service.read_token(token)
    if data is None:
        abort(404)
    row = db.session.get(Download, data["d"])
    path = downloads_dir() / row.stored_name if row else None
    if row is None or not path.is_file():
        abort(404)
    resp = send_file(path, mimetype="application/vnd.android.package-archive", as_attachment=True,
                     download_name="aisignx.apk", max_age=0)
    resp.headers["X-Content-Type-Options"] = "nosniff"
    return resp


class InstallLinkForm(FlaskForm):
    plain_http = BooleanField("This site has no internet: offer the app over plain HTTP on the LAN", default=False)


PLAIN_HTTP_SETTING = "install_link.plain_http"


@bp.route("/install-link", methods=["POST"])
@admin_required
def install_link():
    """Make (or replace) the install link for phones that are already set up and for Android TV boxes."""
    from ..models import Setting

    form = InstallLinkForm()
    if not form.validate_on_submit():
        abort(400)
    service.make_install_link()
    Setting.set(PLAIN_HTTP_SETTING, "1" if form.plain_http.data else "0")
    audit.record("provision.install_link", detail={"plain_http": bool(form.plain_http.data)})
    db.session.commit()
    return redirect(url_for("provision.android") + "#install-link")


def install_link_info():
    """The current link for the admin page: {"url", "code", "svg"} or None. The link is https:// when the server has
    an HTTPS address; the short plain-HTTP form (open on restricted HTTP) is easier to type with a TV remote."""
    from ..models import Setting
    from ..timeutil import utcnow

    code = Setting.get("install_link.code") or ""
    expires = Setting.get_datetime("install_link.expires")
    if not code or expires is None or expires <= utcnow():
        return None
    base = trust.https_base() or _base_url()
    url = f"{base}/get/{code}"
    plain = trust.plain_base(base)
    typed = f"{plain}/get/{code}".split("://", 1)[-1] if plain and plain != base else None
    return {"url": url, "short": url if url.startswith("https://") else url.split("://", 1)[-1], "typed": typed,
            "code": code, "svg": service.qr_svg_text(url), "expires": expires, "base": base,
            "tv_script": f"{base}/get/{code}/tv.ps1", "plain_http": Setting.get_bool(PLAIN_HTTP_SETTING)}


def _base_url() -> str:
    """The address another device should use to reach this server: the one in the address bar, or this computer's
    LAN address when the admin is looking at the page as localhost."""
    if request.host.split(":")[0] in ("localhost", "127.0.0.1", "::1", "[::1]"):
        return service.lan_address(request.host.rsplit(":", 1)[-1] if ":" in request.host else 80)
    return request.host_url.rstrip("/")


@get_bp.route("/<code>")
def get(code: str):
    """The public install page. The code is the only thing that opens it."""
    from ..models import Setting

    if not service.install_link_valid(code):
        abort(404)
    download = _installer()
    package = service.detect_package(downloads_dir() / download.stored_name) if download else None
    link = plain = None
    if download is not None and package is not None:
        link = service.public_apk_url(download)
        if link is None and Setting.get_bool(PLAIN_HTTP_SETTING):
            link, plain = url_for("provision.apk", token=service.apk_token(download.id)), True
    base = trust.https_base() or _base_url()
    resp = make_response(render_template("provision/get.html", download=download, link=link, plain=plain,
                                         has_app=download is not None and package is not None, base=base,
                                         ca=_ca_for_page(trust.for_base(base)[0]), org=Setting.get("org_name")))
    resp.headers["Cache-Control"] = "no-store"
    return resp


def _ca_for_page(sha: str | None) -> dict | None:
    """The CA fingerprint as the public pages show it (full, and the short form to compare by eye)."""
    from ..https import ca as https_ca
    from ..https.certs import fingerprint_text

    if not sha:
        return None
    return {"sha256": sha, "text": fingerprint_text(sha.upper()), "short": https_ca.short_fingerprint(sha.upper())}


@get_bp.route("/p/<token>")
def pair_page(token: str):
    """Landing page of the "install as an app" QR code: the app, then a button that opens it already paired."""
    data = service.read_pair_token(token, SECRET_TTL_S)
    if data is None:
        abort(404)
    download = db.session.get(Download, data["d"])
    if download is None or not (downloads_dir() / download.stored_name).is_file():
        abort(404)
    base = trust.https_base() or _base_url()
    apk = service.public_apk_url(download)
    if apk is None and data.get("h"):     # the admin chose plain HTTP on the LAN (a site without internet)
        apk = url_for("provision.apk", token=service.apk_token(download.id))
    ca_sha, ca_url = trust.for_base(base)
    resp = make_response(render_template("provision/phone.html", download=download, base=base, apk=apk,
                                         plain=bool(apk and not apk.startswith("https://")), ca=_ca_for_page(ca_sha),
                                         open_link=service.app_link(base, data["s"], ca_sha, ca_url)))
    resp.headers["Cache-Control"] = "no-store"
    resp.headers["Referrer-Policy"] = "no-referrer"
    return resp


@get_bp.route("/<code>/tv.ps1")
def tv_script(code: str):
    """The PC install script for Android TV boxes (docs/android-tv.md). Opened by the same code as the install page."""
    from flask import Response

    from . import tvscript

    if not service.install_link_valid(code):
        abort(404)
    download = _installer()
    package = service.detect_package(downloads_dir() / download.stored_name) if download else None
    if download is None or package is None:
        abort(404)
    base = trust.https_base() or _base_url()
    # The script checks the app's SHA-256 itself, so the LAN copy over plain HTTP is fine when there is no public one.
    apk_url = service.public_apk_url(download) or service.lan_apk_url(trust.plain_base(base) or base, download)
    if trust.uncovered(base):              # the box could never connect; the admin page says what to do
        return Response("The server's HTTPS certificate does not name this address yet. Ask the admin to fix it on "
                        "the Android set-up page, then download the script again.\n", status=409,
                        mimetype="text/plain; charset=utf-8")
    try:
        ca_sha, ca_url = trust.for_base(base)
        text = tvscript.build(server=base, apk_url=apk_url, apk_sha256=download.sha256, package=package,
                              version=download.version, ca_sha256=ca_sha, ca_url=ca_url)
    except ValueError:
        abort(404)
    resp = Response(text, mimetype="text/plain; charset=utf-8")
    resp.headers["Content-Disposition"] = f'attachment; filename="{tvscript.SCRIPT_NAME}"'
    resp.headers["X-Content-Type-Options"] = "nosniff"
    resp.headers["Cache-Control"] = "no-store"
    return resp
