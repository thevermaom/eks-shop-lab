"""Shared helpers for cart and order: logging, Postgres pool, schema.

Copied into both images (see the Dockerfiles), so each service stays a single small app.
"""
import logging
import os
import socket
from pathlib import Path

from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

POD = os.environ.get("HOSTNAME", socket.gethostname())


def setup_logging(service: str) -> logging.Logger:
    """One line per event: time, pod name, level, message. kubectl logs shows which pod did what."""
    logging.basicConfig(
        level=os.environ.get("LOG_LEVEL", "INFO"),
        format=f"%(asctime)s {POD} %(levelname)s %(message)s",
    )
    logging.getLogger("botocore").setLevel(logging.WARNING)
    return logging.getLogger(service)


def make_pool() -> ConnectionPool:
    """Postgres connection pool from env vars.

    DB_USER / DB_PASSWORD come from the K8s Secret db-credentials (External Secrets ← RDS-managed secret);
    DB_HOST / DB_NAME / DB_SSLMODE from the ConfigMap. RDS PostgreSQL 17 requires TLS → DB_SSLMODE=require.
    """
    conninfo = (
        f"host={os.environ['DB_HOST']} port={os.environ.get('DB_PORT', '5432')} "
        f"dbname={os.environ['DB_NAME']} user={os.environ['DB_USER']} "
        f"password={os.environ['DB_PASSWORD']} sslmode={os.environ.get('DB_SSLMODE', 'prefer')} "
        f"connect_timeout=5"
    )
    # open=False: the app starts even if the DB is down; /readyz reports it instead of crash-looping.
    pool = ConnectionPool(conninfo, min_size=1, max_size=5, open=False, kwargs={"row_factory": dict_row})
    pool.open(wait=False)
    return pool


SCHEMA_FILE = Path(__file__).with_name("schema.sql")
_schema_ready = False


def ensure_schema(pool: ConnectionPool, log: logging.Logger) -> None:
    """Create tables once per process. The advisory lock stops 4 pods racing on a fresh database."""
    global _schema_ready
    if _schema_ready:
        return
    with pool.connection() as conn:
        conn.execute("SELECT pg_advisory_lock(7001)")
        try:
            conn.execute(SCHEMA_FILE.read_text())
        finally:
            conn.execute("SELECT pg_advisory_unlock(7001)")
    _schema_ready = True
    log.info("schema ready")
