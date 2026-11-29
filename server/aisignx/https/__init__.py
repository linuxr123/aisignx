"""HTTPS for the web page: this server's own CA, certificates (self-signed or bought), the nginx configuration,
and the admin page for them."""
from flask import Blueprint

bp = Blueprint("https", __name__, url_prefix="/admin/https")
ca_bp = Blueprint("https_ca", __name__)     # /ca.crt: public, on both listeners

from . import routes  # noqa: E402,F401
