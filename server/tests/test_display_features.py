"""Each display's pages offer only what its client can use (displays/platform.py FEATURES)."""
import json

import pytest

from aisignx.displays import platform
from aisignx.extensions import db
from aisignx.models import Display
from aisignx.player import diag as player_diag

from .conftest import login, make_user
from .test_display_platform import AND, BROWSER, LIN, WIN

LOCK = 'name="kiosk_lock"'
PIN = 'name="unlock_pin"'
WATCHDOG = 'name="agent_watchdog"'
REBOOT = 'name="agent_allow_reboot"'
RESTART = 'name="agent_allow_restart"'


@pytest.fixture
def admin(app, configured):
    make_user(app, "boss", "admin")
    c = app.test_client()
    login(c, "boss")
    return c


def _set(app, did, diag=None, **cols):
    with app.app_context():
        d = db.session.get(Display, did)
        if diag is not None:
            d.diagnostics = json.dumps(diag)
        for k, v in cols.items():
            setattr(d, k, v)
        db.session.commit()


def _get(app, did):
    with app.app_context():
        return db.session.get(Display, did)


@pytest.mark.parametrize("diag,shown,hidden", [
    (WIN, [LOCK, PIN, WATCHDOG, REBOOT, RESTART], []),
    (AND, [LOCK, PIN, WATCHDOG, REBOOT, RESTART], []),
    (LIN, [LOCK, PIN, RESTART], [WATCHDOG, REBOOT]),
    (BROWSER, [], [LOCK, PIN, WATCHDOG, REBOOT, RESTART]),
    ({}, [LOCK, PIN, WATCHDOG, REBOOT, RESTART], []),
])
def test_the_edit_page_shows_only_what_the_client_can_use(app, admin, paired_display, diag, shown, hidden):
    did = paired_display[0]
    _set(app, did, diag)
    page = admin.get(f"/displays/{did}/edit").get_data(as_text=True)
    for needle in shown:
        assert needle in page, needle
    for needle in hidden:
        assert needle not in page, needle
    assert 'name="allow_input"' in page          # controls work in every player
    assert ("lock-task mode" in page) == (diag is AND)   # Android wording only on Android


def _form(**over):
    data = {"name": "Lobby", "playlist": "0", "group": "0", "orientation": "0", "fit_override": "",
            "volume": "100", "brightness": "100", "show_offline_banner": "y", "resume_after_min": "5"}
    data.update(over)
    return data


def test_saving_a_browser_display_keeps_the_switches_it_cannot_show(app, admin, paired_display):
    did = paired_display[0]
    _set(app, did, BROWSER, kiosk_lock=True, agent_watchdog=True, agent_allow_restart=True)
    page = admin.get(f"/displays/{did}/edit").get_data(as_text=True)
    assert "data-unused-on" in page and "Lock player" in page and "Watchdog" in page
    # A post without the hidden fields (as the browser sends it), or even with them, changes nothing.
    assert admin.post(f"/displays/{did}/edit", data=_form(volume="50")).status_code == 302
    admin.post(f"/displays/{did}/edit", data=_form(volume="50", kiosk_lock="", agent_watchdog="", agent_allow_reboot="y"))
    d = _get(app, did)
    assert (d.volume, d.kiosk_lock, d.agent_watchdog, d.agent_allow_restart, d.agent_allow_reboot) == (50, True, True, True, False)
    assert "data-unused-on" in admin.get(f"/displays/{did}").get_data(as_text=True)
    # The admin can still turn them off on purpose.
    admin.post(f"/displays/{did}/edit", data=_form(turn_off_unused="y"))
    d = _get(app, did)
    assert (d.kiosk_lock, d.agent_watchdog, d.agent_allow_restart) == (False, False, False)
    assert "data-unused-on" not in admin.get(f"/displays/{did}/edit").get_data(as_text=True)


def test_linux_save_keeps_the_watchdog_but_changes_restart(app, admin, paired_display):
    did = paired_display[0]
    _set(app, did, LIN, agent_watchdog=True)
    admin.post(f"/displays/{did}/edit", data=_form(agent_allow_restart="y"))
    d = _get(app, did)
    assert d.agent_watchdog is True and d.agent_allow_restart is True


AGENT = {"version": "3.0.12", "tier": "plain", "can_restart": True, "can_collect_logs": True,
         "can_set_startup": True, "startup": {"autostart": True, "mode": "app", "shell_capable": True}}


def _with_agent(base, **startup):
    agent = dict(AGENT, startup=dict(AGENT["startup"], **startup))
    return dict(base, agent=agent)


@pytest.mark.parametrize("diag,priv", [(WIN, True), (AND, False), (LIN, False), (BROWSER, False), ({}, True)])
def test_the_privileged_agent_and_automatic_sign_in_are_windows_only(app, admin, paired_display, diag, priv):
    did = paired_display[0]
    _set(app, did, diag)
    page = admin.get(f"/displays/{did}").get_data(as_text=True)
    assert ("automatic sign-in" in page) == priv
    assert ("Enroll the privileged agent" in page) == priv


@pytest.mark.parametrize("boot,warn,note", [("needs_permission", True, False), ("allowed", False, False),
                                            ("home", False, False), (None, False, True)])
def test_android_auto_start_warns_when_android_would_block_it(app, admin, paired_display, boot, warn, note):
    did = paired_display[0]
    diag = _with_agent(AND, boot_start=boot) if boot else _with_agent(AND)
    _set(app, did, diag, agent_allow_startup=True)
    page = admin.get(f"/displays/{did}").get_data(as_text=True)
    assert "Application with auto-start" in page
    assert ('data-boot-start="needs_permission"' in page) == warn
    assert ('data-boot-start="unknown"' in page) == note


def test_windows_run_modes_have_no_android_boot_note_and_browser_has_no_agent_card(app, admin, paired_display):
    did = paired_display[0]
    _set(app, did, _with_agent(WIN), agent_allow_startup=True, agent_allow_restart=True)
    page = admin.get(f"/displays/{did}").get_data(as_text=True)
    assert "Shell: takes over the computer" in page and "data-boot-start" not in page
    _set(app, did, _with_agent(BROWSER))
    page = admin.get(f"/displays/{did}").get_data(as_text=True)
    assert "Device agent</h2>" not in page and "Restart the player</button>" not in page


def test_the_player_diag_keeps_boot_start():
    clean = json.loads(player_diag.clean({"agent": {"startup": {"autostart": True, "boot_start": "needs_permission"}}}))
    assert clean["agent"]["startup"]["boot_start"] == "needs_permission"
    clean = json.loads(player_diag.clean({"agent": {"startup": {"autostart": True, "boot_start": "root"}}}))
    assert "boot_start" not in clean["agent"]["startup"]


def test_bulk_edit_offers_only_switches_one_of_the_screens_can_use(app, admin, paired_display):
    did = paired_display[0]
    _set(app, did, BROWSER)
    page = admin.get(f"/displays/bulk?ids={did}").get_data(as_text=True)
    assert 'name="allow_input"' in page and 'name="agent_watchdog"' not in page
    _set(app, did, LIN)
    page = admin.get(f"/displays/bulk?ids={did}").get_data(as_text=True)
    assert 'name="agent_allow_restart"' in page and 'name="agent_allow_reboot"' not in page


def test_feature_table_covers_every_type():
    assert set(platform.FEATURES) == set(platform.WORDS)
    assert platform.supports("windows", "privileged") and not platform.supports("android", "privileged")
    assert platform.hidden_fields("browser") >= {"kiosk_lock", "unlock_pin", "agent_watchdog"}
    assert platform.hidden_fields("unknown") == set()
