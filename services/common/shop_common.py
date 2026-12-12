"""Shared helpers for cart and order: logging, Postgres pool, schema, Prometheus metrics.

Copied into both images (see the Dockerfiles), so each service stays a single small app.
"""
# Python's built-in logging (prints timestamped lines).
import logging
# Read environment variables (settings passed in by Kubernetes).
import os
# Find this machine's hostname (in Kubernetes, the pod name).
import socket
# Work with file paths.
from pathlib import Path

# Flask pieces for the /metrics page: Response = a raw reply; request = the current request.
from flask import Response, request
# Prometheus library: Counter = a number that only goes up; generate_latest = all metrics as text.
from prometheus_client import CONTENT_TYPE_LATEST, Counter, generate_latest
# Make database rows come back as dictionaries ({"sku": "mug", ...}) instead of tuples.
from psycopg.rows import dict_row
# A pool of open database connections that requests borrow and return (faster than connecting each time).
from psycopg_pool import ConnectionPool

# The pod's name. Kubernetes sets HOSTNAME to it; fall back to the machine name when run locally.
POD = os.environ.get("HOSTNAME", socket.gethostname())


def setup_logging(service: str) -> logging.Logger:
    """One line per event: time, pod name, level, message. kubectl logs shows which pod did what."""
    # Configure the root logger once for the whole process.
    logging.basicConfig(
        # How chatty: INFO by default, change with the LOG_LEVEL env var.
        level=os.environ.get("LOG_LEVEL", "INFO"),
        # Line format, e.g. "2026-12-11 14:13:39 cart-7d9f-abcde INFO CACHE HIT key=cart:u1".
        format=f"%(asctime)s {POD} %(levelname)s %(message)s",
    )
    # The AWS SDK is very noisy at INFO; only show its warnings.
    logging.getLogger("botocore").setLevel(logging.WARNING)
    # Return a logger named after the service ("cart" or "order").
    return logging.getLogger(service)


def make_pool() -> ConnectionPool:
    """Postgres connection pool from env vars.

    DB_USER / DB_PASSWORD come from the K8s Secret db-credentials (External Secrets ← RDS-managed secret);
    DB_HOST / DB_NAME / DB_SSLMODE from the ConfigMap. RDS PostgreSQL 17 requires TLS → DB_SSLMODE=require.
    """
    # Build the connection string, e.g. "host=... port=5432 dbname=shop user=... password=... sslmode=require".
    conninfo = (
        f"host={os.environ['DB_HOST']} port={os.environ.get('DB_PORT', '5432')} "
        f"dbname={os.environ['DB_NAME']} user={os.environ['DB_USER']} "
        f"password={os.environ['DB_PASSWORD']} sslmode={os.environ.get('DB_SSLMODE', 'prefer')} "
        # Give up connecting after 5 seconds instead of hanging.
        f"connect_timeout=5"
    )
    # Keep 1 to 5 connections open. open=False: the app starts even if the DB is down;
    # /readyz reports it instead of crash-looping. Rows come back as dicts.
    pool = ConnectionPool(conninfo, min_size=1, max_size=5, open=False, kwargs={"row_factory": dict_row})
    # Start connecting in the background (don't wait for the database to answer).
    pool.open(wait=False)
    return pool


# schema.sql sits next to this file inside the image (the Dockerfile copies it there).
SCHEMA_FILE = Path(__file__).with_name("schema.sql")
# Remembers whether this process already created the tables.
_schema_ready = False


def ensure_schema(pool: ConnectionPool, log: logging.Logger) -> None:
    """Create tables once per process. The advisory lock stops 4 pods racing on a fresh database."""
    # We change the module-level flag, so declare it global.
    global _schema_ready
    # Already done in this process: nothing to do.
    if _schema_ready:
        return
    # Borrow a connection from the pool (returned automatically at the end of the block).
    with pool.connection() as conn:
        # Take a database-wide lock with an arbitrary number (7001). Other pods wait here until we're done.
        conn.execute("SELECT pg_advisory_lock(7001)")
        try:
            # Run schema.sql. It uses CREATE TABLE IF NOT EXISTS, so running it again is harmless.
            conn.execute(SCHEMA_FILE.read_text())
        finally:
            # Always release the lock, even if the SQL failed.
            conn.execute("SELECT pg_advisory_unlock(7001)")
    # Remember it's done, so later requests skip this.
    _schema_ready = True
    log.info("schema ready")


# ---------------- Metrics for Grafana ----------------
# Counts every HTTP answer, by service (cart/order) and status code (200, 404, 502...).
# Grafana uses it for "requests per second" and the 5xx error alert.
HTTP_REQUESTS = Counter("shop_http_requests_total", "HTTP requests answered", ["service", "status"])


def add_metrics(app, service: str) -> None:
    """Count every request, and add the page GET /metrics that Alloy reads every 30 seconds."""

    # after_request runs after every request, just before the answer is sent.
    @app.after_request
    def count_request(response):
        # Don't count health checks and Alloy's own visits (they happen every few seconds).
        if request.path not in ("/healthz", "/readyz", "/metrics"):
            # Add 1 to the counter for this service and status code, e.g. ("order", "200").
            HTTP_REQUESTS.labels(service, str(response.status_code)).inc()
        # Send the answer on unchanged.
        return response

    # The /metrics page. Only reachable inside the cluster: the ALB forwards /api/cart and /order only.
    @app.get("/metrics")
    def metrics():
        # All metrics of this process as text, e.g.  shop_payments_total{result="success"} 12.0
        return Response(generate_latest(), mimetype=CONTENT_TYPE_LATEST)
