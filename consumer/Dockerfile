# cp315 wheels lag for several deps (aiohttp), so dependencies are compiled in
# a builder stage; only the finished .venv reaches the runtime image.
FROM python:3.15-slim@sha256:08a4c22c92b79ec821a7ad49768480039ee5b7accac3955228e75366e30abc8e AS builder

# uv is the package manager for this project (pyproject.toml + uv.lock).
# uv 0.9.30
COPY --from=ghcr.io/astral-sh/uv@sha256:538e0b39736e7feae937a65983e49d2ab75e1559d35041f9878b7b7e51de91e4 /uv /bin/uv

WORKDIR /app

RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential \
    && rm -rf /var/lib/apt/lists/*

ENV UV_LINK_MODE=copy
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-install-project --no-dev

FROM python:3.15-slim@sha256:08a4c22c92b79ec821a7ad49768480039ee5b7accac3955228e75366e30abc8e

COPY --from=ghcr.io/astral-sh/uv@sha256:538e0b39736e7feae937a65983e49d2ab75e1559d35041f9878b7b7e51de91e4 /uv /bin/uv

WORKDIR /app

COPY pyproject.toml uv.lock ./
COPY --from=builder /app/.venv ./.venv
COPY src ./src
# Create the runtime user and the volume mountpoint. The compose init service
# chowns the bind mount before this container starts; the app itself runs as
# uid 10001 from the first instruction.
RUN useradd --create-home --uid 10001 --shell /usr/sbin/nologin app \
    && chown -R app:app /app \
    && mkdir -p /state \
    && chown app:app /state

ENV HOME=/home/app \
    UV_CACHE_DIR=/tmp/uv-cache
USER app
CMD ["uv", "run", "python", "-m", "src.consumer"]
