from flask import abort, flash, redirect, render_template, request, url_for
from flask_login import login_user

from ..audit import service as audit
from ..extensions import db
from ..models import Setting, User
from ..models.user import ROLE_ADMIN
from ..settings.forms import timezone_choices
from . import bp
from .forms import SetupForm
from .service import finish, setup_required, wizard_access


@bp.before_app_request
def hide_from_strangers():
    """Until an admin exists, a client that may not use the wizard gets 404 everywhere the
    setup guard would send it to /setup/, so it gets no redirect and no hint. Runs before
    that guard (blueprints are registered first)."""
    from .. import _SETUP_EXEMPT, _SETUP_EXEMPT_BLUEPRINTS, _is_api_request

    if request.endpoint == "setup.wizard":
        return None  # the view checks itself
    if (request.endpoint in _SETUP_EXEMPT or request.blueprint in _SETUP_EXEMPT_BLUEPRINTS
            or _is_api_request()):
        return None
    if setup_required() and wizard_access() is None:
        abort(404)
    return None


@bp.route("/", methods=["GET", "POST"])
def wizard():
    if not setup_required():
        abort(404)
    access = wizard_access()
    if access is None:
        abort(404)

    form = SetupForm()
    form.timezone.choices = timezone_choices()
    if form.validate_on_submit():
        admin = User(
            username=form.username.data.strip(),
            email=(form.email.data or "").strip() or None,
            role=ROLE_ADMIN,
        )
        admin.set_password(form.password.data)
        db.session.add(admin)
        Setting.set("org_name", form.org_name.data.strip())
        Setting.set("timezone", form.timezone.data)
        audit.record("setup.admin_created", admin, user=admin,
                     detail={"org_name": form.org_name.data.strip(),
                             "timezone": form.timezone.data,
                             "access": access})
        db.session.commit()
        finish()
        login_user(admin)
        flash("Setup complete. Welcome to AiSignX!", "success")
        return redirect(url_for("main.dashboard"))
    return render_template("setup/wizard.html", form=form)
