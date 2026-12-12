# Recipe for the cart service's Docker image (a packaged, runnable copy of the app).
# Build from the repo root (shared code + schema live outside this folder):
#   docker build -f services/cart/Dockerfile -t cart .

# Start from the official slim Python 3.12 image, pulled from AWS's public mirror
# (Docker Hub rate-limits shared build machines such as GitHub's).
FROM public.ecr.aws/docker/library/python:3.12-slim

# Don't write .pyc files, and print logs immediately instead of buffering them (so kubectl logs is live).
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
# Work inside /app in the image; following commands run there.
WORKDIR /app

# Copy the list of libraries first, so Docker can reuse this layer when only the code changes.
COPY services/cart/requirements.txt .
# Install the libraries; --no-cache-dir keeps the image smaller.
RUN pip install --no-cache-dir -r requirements.txt

# Copy the shared helper and the database schema into /app.
COPY services/common/shop_common.py db/schema.sql ./
# Copy the cart service code.
COPY services/cart/app.py ./
# Copy the HTML page template.
COPY services/cart/templates ./templates

# Create a normal user (ID 10001) with no home folder...
RUN useradd --uid 10001 --no-create-home app
# ...and run as that user, not root (safer if the app is ever compromised).
USER 10001

# Document that the app listens on port 8000.
EXPOSE 8000
# Start command: gunicorn (a production web server) runs app.py's "app" on port 8000,
# 1 process × 8 threads per pod; access log to stdout so kubectl logs shows each request.
# One process (not two) so the Prometheus counters for /metrics live in one place.
CMD ["gunicorn", "--bind", "0.0.0.0:8000", "--workers", "1", "--threads", "8", "--access-logfile", "-", "app:app"]
