"""Database settings: one DATABASE_URL, or DB_* parts as injected on ECS."""

import pytest
from pydantic import ValidationError
from sqlalchemy import make_url

from app.config import LOCAL_DATABASE_URL, Settings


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
    with pytest.raises(ValidationError, match="DB_USER and DB_PASSWORD"):
        Settings()
