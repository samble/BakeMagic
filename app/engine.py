"""Create the database engine, with credentials from Secrets Manager when configured.

With `DB_SECRET_ARN` set, the URL carries no username or password. Instead, each new
connection reads the secret first, so a password RDS has just rotated is used without
restarting the app. Pooled connections are reused, so that's one Secrets Manager call
per connection opened, not per query.
"""

import json
from typing import Any

from sqlalchemy import Engine, event
from sqlmodel import create_engine

from app.config import Settings


def create_db_engine(settings: Settings, secrets_client: Any = None, **kwargs: Any) -> Engine:
    """The app's engine; `kwargs` go to `create_engine` (e.g. poolclass for Alembic).

    `secrets_client` is a boto3 Secrets Manager client, made on first need if not given.
    """
    engine = create_engine(settings.database_url, **kwargs)
    if settings.db_secret_arn:
        _use_secret_credentials(engine, settings.db_secret_arn, secrets_client)
    return engine


def _use_secret_credentials(engine: Engine, secret_arn: str, client: Any) -> None:
    if client is None:
        # Imported here so local runs and tests (no secret) don't load boto3.
        import boto3
        from botocore.config import Config

        client = boto3.client(
            "secretsmanager",
            # The secret's own Region, from its ARN: arn:aws:secretsmanager:REGION:...
            region_name=secret_arn.split(":")[3],
            # Fail fast: a request waiting on a new connection waits on this too.
            config=Config(
                connect_timeout=3,
                read_timeout=5,
                retries={"total_max_attempts": 3, "mode": "standard"},
            ),
        )

    @event.listens_for(engine, "do_connect")
    def add_credentials(dialect, conn_rec, cargs, cparams):
        secret = json.loads(client.get_secret_value(SecretId=secret_arn)["SecretString"])
        cparams["user"] = secret["username"]
        cparams["password"] = secret["password"]
