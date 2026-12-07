from functools import lru_cache

from pydantic import model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict
from sqlalchemy import URL

LOCAL_DATABASE_URL = "postgresql+psycopg://bakemagic:bakemagic@localhost:5432/bakemagic"


class Settings(BaseSettings):
    """App settings, read from environment variables or a `.env` file.

    The database is either one `DATABASE_URL`, or separate `DB_*` parts (set `DB_HOST`
    to use them). With the parts, credentials are either `DB_USER`/`DB_PASSWORD`, or
    `DB_SECRET_ARN`: a Secrets Manager secret with `username` and `password` keys (as
    RDS manages), read on every new connection so a rotated password is picked up
    without a restart. That's how it runs on AWS.
    """

    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    app_name: str = "BakeMagic"
    database_url: str | None = None
    db_host: str | None = None
    db_port: int = 5432
    db_name: str = "bakemagic"
    db_user: str | None = None
    db_password: str | None = None
    db_secret_arn: str | None = None
    # Applies to the DB_* parts only; RDS Postgres requires TLS, so default to it.
    db_sslmode: str = "require"
    sql_echo: bool = False

    @model_validator(mode="after")
    def resolve_database_url(self) -> "Settings":
        if self.db_host is None:
            self.database_url = self.database_url or LOCAL_DATABASE_URL
            return self
        if self.database_url is not None:
            raise ValueError("Set DATABASE_URL or DB_HOST (with DB_USER etc.), not both")
        if self.db_secret_arn:
            if self.db_user or self.db_password:
                raise ValueError("Set DB_SECRET_ARN or DB_USER/DB_PASSWORD, not both")
        elif not self.db_user or not self.db_password:
            raise ValueError(
                "DB_HOST is set, so DB_USER and DB_PASSWORD (or DB_SECRET_ARN) are required too"
            )
        # URL.create escapes the parts: RDS-generated passwords contain @ / % and such.
        # With a secret, the URL has no credentials; the engine adds them per connection.
        self.database_url = URL.create(
            "postgresql+psycopg",
            username=self.db_user,
            password=self.db_password,
            host=self.db_host,
            port=self.db_port,
            database=self.db_name,
            query={"sslmode": self.db_sslmode},
        ).render_as_string(hide_password=False)
        return self


@lru_cache
def get_settings() -> Settings:
    return Settings()
