"""Database settings: one DATABASE_URL, or DB_* parts (with a password or a secret)."""

import json

import boto3
import pytest
from botocore.stub import Stubber
from pydantic import ValidationError
from sqlalchemy import make_url

from app.config import LOCAL_DATABASE_URL, Settings
from app.engine import create_db_engine

SECRET_ARN = "arn:aws:secretsmanager:us-east-2:123456789012:secret:rds!db-abc-123456"


@pytest.fixture(autouse=True)
def clean_env(monkeypatch):
    # Ignore the developer's .env and shell so each test sets exactly what it needs.
    monkeypatch.setitem(Settings.model_config, "env_file", None)
    for name in (
        "DATABASE_URL",
        "DB_HOST",
        "DB_PORT",
        "DB_NAME",
        "DB_USER",
        "DB_PASSWORD",
        "DB_SSLMODE",
        "DB_SECRET_ARN",
    ):
        monkeypatch.delenv(name, raising=False)


def test_defaults_to_local_database():
    assert Settings().database_url == LOCAL_DATABASE_URL


def test_database_url_is_used_as_is(monkeypatch):
    monkeypatch.setenv("DATABASE_URL", "postgresql+psycopg://u:p@db:5432/x")
    assert Settings().database_url == "postgresql+psycopg://u:p@db:5432/x"


def test_parts_build_an_escaped_tls_url(monkeypatch):
    password = "p@ss/w:rd%#?"  # RDS-generated passwords contain characters like these
    monkeypatch.setenv("DB_HOST", "bakemagic-db.abc.us-east-2.rds.amazonaws.com")
    monkeypatch.setenv("DB_USER", "bakemagic_admin")
    monkeypatch.setenv("DB_PASSWORD", password)

    url = make_url(Settings().database_url)
    assert url.drivername == "postgresql+psycopg"
    assert url.host == "bakemagic-db.abc.us-east-2.rds.amazonaws.com"
    assert url.port == 5432
    assert url.database == "bakemagic"
    assert url.username == "bakemagic_admin"
    assert url.password == password
    assert url.query == {"sslmode": "require"}


def test_sslmode_can_be_overridden(monkeypatch):
    monkeypatch.setenv("DB_HOST", "localhost")
    monkeypatch.setenv("DB_USER", "u")
    monkeypatch.setenv("DB_PASSWORD", "p")
    monkeypatch.setenv("DB_SSLMODE", "disable")
    assert make_url(Settings().database_url).query == {"sslmode": "disable"}


def test_both_styles_at_once_is_an_error(monkeypatch):
    monkeypatch.setenv("DATABASE_URL", "postgresql+psycopg://u:p@db/x")
    monkeypatch.setenv("DB_HOST", "db")
    with pytest.raises(ValidationError, match="not both"):
        Settings()


def test_host_without_credentials_is_an_error(monkeypatch):
    monkeypatch.setenv("DB_HOST", "db")
    with pytest.raises(ValidationError, match="DB_USER and DB_PASSWORD .or DB_SECRET_ARN."):
        Settings()


def test_secret_arn_leaves_credentials_out_of_the_url(monkeypatch):
    monkeypatch.setenv("DB_HOST", "db")
    monkeypatch.setenv("DB_SECRET_ARN", SECRET_ARN)
    url = make_url(Settings().database_url)
    assert url.host == "db"
    assert url.username is None
    assert url.password is None


def test_secret_arn_and_password_at_once_is_an_error(monkeypatch):
    monkeypatch.setenv("DB_HOST", "db")
    monkeypatch.setenv("DB_SECRET_ARN", SECRET_ARN)
    monkeypatch.setenv("DB_USER", "u")
    monkeypatch.setenv("DB_PASSWORD", "p")
    with pytest.raises(ValidationError, match="DB_SECRET_ARN or DB_USER/DB_PASSWORD, not both"):
        Settings()


def test_each_new_connection_reads_the_current_secret(monkeypatch):
    """Two connections, with a rotation in between: the second gets the new password."""
    monkeypatch.setenv("DB_HOST", "db")
    monkeypatch.setenv("DB_SECRET_ARN", SECRET_ARN)
    client = boto3.client(
        "secretsmanager", region_name="us-east-2", aws_access_key_id="x", aws_secret_access_key="x"
    )
    engine = create_db_engine(Settings(), secrets_client=client)

    with Stubber(client) as stub:
        for password in ("before-rotation", "after-rotation"):
            stub.add_response(
                "get_secret_value",
                {"SecretString": json.dumps({"username": "bakemagic_admin", "password": password})},
                {"SecretId": SECRET_ARN},
            )
        seen = []
        for _ in range(2):
            cparams = {}
            # Fire the engine's do_connect hooks, as SQLAlchemy does before connecting.
            engine.dialect.dispatch.do_connect(engine.dialect, None, [], cparams)
            seen.append((cparams["user"], cparams["password"]))
        stub.assert_no_pending_responses()

    assert seen == [("bakemagic_admin", "before-rotation"), ("bakemagic_admin", "after-rotation")]


def test_no_secret_means_no_hook(monkeypatch):
    monkeypatch.setenv("DATABASE_URL", "postgresql+psycopg://u:p@db/x")
    engine = create_db_engine(Settings())
    cparams = {}
    engine.dialect.dispatch.do_connect(engine.dialect, None, [], cparams)
    assert cparams == {}
