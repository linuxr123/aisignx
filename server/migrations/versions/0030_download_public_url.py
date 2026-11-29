"""downloads.public_url: a checked public HTTPS copy of the file (GitHub Releases) for the Android QR and install link

Revision ID: f6c9d1e35a70
Revises: e5b8c0d24f69
Create Date: 2026-11-29 10:00:00.000000

Plain ADD COLUMN, never batch_alter_table (see 0009). Existing files have no public copy (NULL).
"""
from alembic import op
import sqlalchemy as sa


# revision identifiers, used by Alembic.
revision = 'f6c9d1e35a70'
down_revision = 'e5b8c0d24f69'
branch_labels = None
depends_on = None


def upgrade():
    op.add_column('downloads', sa.Column('public_url', sa.String(length=500), nullable=True))
    op.add_column('downloads', sa.Column('public_url_checked_at', sa.DateTime(timezone=True), nullable=True))


def downgrade():
    op.drop_column('downloads', 'public_url_checked_at')
    op.drop_column('downloads', 'public_url')
