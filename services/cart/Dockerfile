# Build from the repo root (shared code + schema live outside this folder):
#   docker build -f services/cart/Dockerfile -t cart .
# Official python image from AWS's public mirror: CodeBuild pulls from Docker Hub hit its rate limit.
FROM public.ecr.aws/docker/library/python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app

COPY services/cart/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY services/common/shop_common.py db/schema.sql ./
COPY services/cart/app.py ./
COPY services/cart/templates ./templates

# Run as a normal user, not root
RUN useradd --uid 10001 --no-create-home app
USER 10001

EXPOSE 8000
# 2 processes × 4 threads per pod; access log to stdout so kubectl logs shows each request
CMD ["gunicorn", "--bind", "0.0.0.0:8000", "--workers", "2", "--threads", "4", "--access-logfile", "-", "app:app"]
