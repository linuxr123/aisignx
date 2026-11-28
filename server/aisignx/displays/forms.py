from flask_wtf import FlaskForm
from wtforms import (BooleanField, IntegerField, PasswordField, SelectField, StringField,
                     TextAreaField)
from wtforms.fields.choices import SelectChoice
from wtforms.validators import DataRequired, InputRequired, Length, NumberRange, Optional, Regexp

from ..models import Display, DisplayGroup, Playlist
from .options import normalize_pin

NO_PLAYLIST = SelectChoice(0, "No playlist")
NEW_DISPLAY = SelectChoice(0, "New display")
NO_GROUP = SelectChoice(0, "No group")
DEFAULT_PLAYLIST_LABEL = "Default playlist"
DEFAULT_PLAYLIST_HELP = "Plays when no schedule matches."
ORIENTATION_CHOICES = [
    SelectChoice(0, "Landscape (normal)"),
    SelectChoice(90, "Portrait (rotated 90°)"),
    SelectChoice(180, "Landscape upside down (180°)"),
    SelectChoice(270, "Portrait (rotated 270°)"),
]
FIT_CHOICES = [
    SelectChoice("", "Per item (default)"),
    SelectChoice("fit", "Fit (letterbox)"),
    SelectChoice("fill", "Fill (crop)"),
    SelectChoice("stretch", "Stretch"),
]


def playlist_choices() -> list[SelectChoice]:
    return [NO_PLAYLIST] + [SelectChoice(p.id, p.name)
                            for p in Playlist.query.order_by(Playlist.name)]


def group_choices() -> list[SelectChoice]:
    return [NO_GROUP] + [SelectChoice(g.id, g.name)
                         for g in DisplayGroup.query.order_by(DisplayGroup.name)]


def display_choices() -> list[SelectChoice]:
    return [NEW_DISPLAY] + [SelectChoice(d.id, d.name)
                            for d in Display.query.order_by(Display.name)]


class PairForm(FlaskForm):
    code = StringField("Code shown on the screen", validators=[DataRequired(), Length(max=20)],
                       render_kw={"placeholder": "K7P-Q4X", "autocomplete": "off",
                                  "autocapitalize": "characters", "spellcheck": "false"})
    pair_as = SelectField("Pair as", coerce=int, default=0)
    name = StringField("Name", validators=[Optional(), Length(max=100)],
                       render_kw={"placeholder": "e.g. Lobby"})
    playlist = SelectField(DEFAULT_PLAYLIST_LABEL, coerce=int, default=0,
                           description=DEFAULT_PLAYLIST_HELP)
    enable_agent = BooleanField("Also approve the privileged agent that the setup program installed on this PC (Windows, admins only)",
                                default=False)

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.pair_as.choices = display_choices()
        self.playlist.choices = playlist_choices()

    def validate(self, extra_validators=None) -> bool:
        ok = super().validate(extra_validators)
        if not self.pair_as.data and not (self.name.data or "").strip():
            self.name.errors = [*self.name.errors, "Give the new display a name."]
            ok = False
        return ok


class DisplayForm(FlaskForm):
    name = StringField("Name", validators=[DataRequired(), Length(max=100)])
    playlist = SelectField(DEFAULT_PLAYLIST_LABEL, coerce=int, default=0,
                           description=DEFAULT_PLAYLIST_HELP)
    group = SelectField("Group", coerce=int, default=0)
    location = StringField("Location", validators=[Optional(), Length(max=100)],
                           render_kw={"placeholder": "e.g. Ground floor, reception"})
    description = TextAreaField("Notes", validators=[Optional(), Length(max=2000)],
                                render_kw={"rows": 3})

    # Screen
    orientation = SelectField("Orientation", coerce=int, default=0,
                              choices=ORIENTATION_CHOICES)
    fit_override = SelectField("Fit", default="", choices=FIT_CHOICES)
    volume = IntegerField("Volume (0-100)", default=100,
                          validators=[InputRequired(), NumberRange(0, 100)],
                          render_kw={"min": 0, "max": 100})
    show_offline_banner = BooleanField("Show a small banner when the screen is offline",
                                       default=True)
    brightness = IntegerField("Brightness (10-100 %)", default=100, validators=[InputRequired(), NumberRange(10, 100)],
                              render_kw={"min": 10, "max": 100})
    dim_level = IntegerField("Night brightness (10-100 %)", default=40, validators=[Optional(), NumberRange(10, 100)],
                             render_kw={"min": 10, "max": 100})
    dim_from = StringField("Dim from", validators=[Optional(), Regexp(r"^([01]\d|2[0-3]):[0-5]\d$", message="Use HH:MM, for example 22:00")],
                           render_kw={"placeholder": "22:00", "maxlength": 5})
    dim_to = StringField("until", validators=[Optional(), Regexp(r"^([01]\d|2[0-3]):[0-5]\d$", message="Use HH:MM, for example 06:00")],
                         render_kw={"placeholder": "06:00", "maxlength": 5})

    # Kiosk lock: admins only. Removed from the form for everyone else, so an editor
    # posting these fields changes nothing.
    allow_input = BooleanField("Player controls (touch, mouse, keyboard, remote)")
    group_controls = BooleanField("Controls move the whole group (synchronized playback)")
    # Optional so a post without it (an older form or script) keeps the stored value.
    resume_after_min = IntegerField("Resume after a pause (minutes)", default=5,
                                    validators=[Optional(), NumberRange(1, 60)],
                                    render_kw={"min": 1, "max": 60})
    kiosk_lock = BooleanField("Lock player")
    unlock_pin = PasswordField(
        "New unlock PIN",
        # ASCII digits only (\d would accept e.g. Arabic-Indic digits the kiosk keypads
        # cannot type) and \Z, since $ also matches before a trailing newline.
        # Full-width digits from an IME are folded to ASCII first.
        filters=[normalize_pin],
        validators=[Optional(), Regexp(r"^[0-9]{4,8}\Z", message="4 to 8 digits")],
        render_kw={"autocomplete": "new-password", "inputmode": "numeric"})
    clear_pin = BooleanField("Remove the unlock PIN")

    # Device agent (admins only; docs/device-agent-design.md). All off unless switched on here.
    agent_watchdog = BooleanField("Watchdog: restart the player when it crashes or hangs")
    agent_allow_restart = BooleanField("Allow \"Restart the player\" from this page")
    agent_allow_logs = BooleanField("Allow \"Collect logs\" from this page")
    agent_allow_reboot = BooleanField("Allow \"Reboot the device\" from this page (signed command)")
    agent_allow_startup = BooleanField("Allow changing the startup settings from this page (signed command)")
    agent_allow_update = BooleanField("Allow pushing app updates from this page (signed command)")

    # Shown only when a switch this screen's client cannot use is still on (platform.hidden_on).
    turn_off_unused = BooleanField("Turn these off")

    KIOSK_FIELDS = ("allow_input", "group_controls", "unlock_pin", "clear_pin", "kiosk_lock",
                    "resume_after_min", "agent_watchdog", "agent_allow_restart",
                    "agent_allow_logs", "agent_allow_reboot", "agent_allow_startup", "agent_allow_update",
                    "turn_off_unused")

    def __init__(self, *args, admin: bool = False, has_pin: bool = False, hide=(), **kwargs):
        """`hide`: admin fields the screen's client cannot use (platform.hidden_fields). They are
        removed, like the admin fields for an editor, so saving keeps their stored values."""
        super().__init__(*args, **kwargs)
        self.playlist.choices = playlist_choices()
        self.group.choices = group_choices()
        self.is_admin_form = admin
        self.has_pin = has_pin
        for name in (self.KIOSK_FIELDS if not admin else hide):
            if name in self:
                delattr(self, name)

    def validate(self, extra_validators=None) -> bool:
        ok = super().validate(extra_validators)
        if bool(self.dim_from.data) != bool(self.dim_to.data):
            self.dim_to.errors = [*self.dim_to.errors, "Give both times (or neither) for night dimming."]
            ok = False
        elif self.dim_from.data and self.dim_from.data == self.dim_to.data:
            self.dim_to.errors = [*self.dim_to.errors, "The two times must differ."]
            ok = False
        if "clear_pin" in self and self.clear_pin.data and self.unlock_pin.data:
            self.unlock_pin.errors = [*self.unlock_pin.errors,
                                      "Either remove the PIN or set a new one."]
            ok = False
        if "kiosk_lock" in self and self.kiosk_lock.data:
            # A locked player without a PIN could never be left on the device.
            pin_after = ((self.has_pin and not self.clear_pin.data)
                         or bool(self.unlock_pin.data))
            if self.clear_pin.data:
                self.clear_pin.errors = [*self.clear_pin.errors,
                                         "Turn off Lock player before removing the PIN."]
                ok = False
            elif not pin_after:
                self.kiosk_lock.errors = [
                    *self.kiosk_lock.errors,
                    "Set an unlock PIN first: without it nobody can leave a locked player."]
                ok = False
        return ok


class ActionForm(FlaskForm):
    """Empty form used only for its CSRF token."""


class UnlockForm(FlaskForm):
    """Remote unlock of a locked player: how long it stays unlocked."""
    minutes = SelectField("Unlock for", coerce=int, default=15, validators=[InputRequired()],
                          choices=[SelectChoice(5, "5 minutes"), SelectChoice(15, "15 minutes"),
                                   SelectChoice(30, "30 minutes"), SelectChoice(60, "1 hour")])
