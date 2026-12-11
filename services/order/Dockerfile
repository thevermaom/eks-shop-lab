# Build from the repo root (shared code + schema live outside this folder):
#   docker build -f services/order/Dockerfile -t order .
# One image, two commands: the API (default CMD) and the SQS worker (python worker.py).
# Official python image from AWS's public mirror: CodeBuild pulls from Docker Hub hit its rate limit.
FROM public.ecr.aws/docker/library/python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app

COPY services/order/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY services/common/shop_common.py db/schema.sql ./
COPY services/order/app.py services/order/worker.py ./
COPY services/order/templates ./templates

RUN useradd --uid 10001 --no-create-home app
USER 10001

EXPOSE 8000
CMD ["gunicorn", "--bind", "0.0.0.0:8000", "--workers", "2", "--threads", "4", "--access-logfile", "-", "app:app"]
