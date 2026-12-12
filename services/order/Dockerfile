# Recipe for the order service's Docker image.
# Build from the repo root (shared code + schema live outside this folder):
#   docker build -f services/order/Dockerfile -t order .
# One image, two commands: the API (default CMD below) and the SQS worker (python worker.py,
# set as the command in helm/shop/values.yaml).

# Start from the official slim Python 3.12 image, pulled from AWS's public mirror
# (Docker Hub rate-limits shared build machines such as GitHub's).
FROM public.ecr.aws/docker/library/python:3.12-slim

# No .pyc files; print logs immediately.
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
# Work inside /app.
WORKDIR /app

# Copy and install the libraries first (cached until requirements.txt changes).
COPY services/order/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# Shared helper and database schema.
COPY services/common/shop_common.py db/schema.sql ./
# The API and the worker.
COPY services/order/app.py services/order/worker.py ./
# The payment page template.
COPY services/order/templates ./templates

# Create and switch to a normal (non-root) user.
RUN useradd --uid 10001 --no-create-home app
USER 10001

# The API listens on port 8000.
EXPOSE 8000
# Default start command: the API under gunicorn, 1 process × 8 threads.
# One process (not two) so the Prometheus counters for /metrics live in one place.
CMD ["gunicorn", "--bind", "0.0.0.0:8000", "--workers", "1", "--threads", "8", "--access-logfile", "-", "app:app"]
