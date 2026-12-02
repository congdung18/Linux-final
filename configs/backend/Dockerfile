# syntax=docker/dockerfile:1

# --- Stage 1: Builder (dependencies + virtualenv) ---
FROM python:3.12-slim AS builder

ENV PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /build

RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"

COPY configs/backend/requirements.txt .
RUN pip install -r requirements.txt && \
    pip install gunicorn==23.0.0

# --- Stage 2: Runtime (minimal non-root image) ---
FROM python:3.12-slim AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PATH="/opt/venv/bin:$PATH" \
    APP_PORT=5000

RUN useradd --system --uid 10001 --create-home appuser

WORKDIR /opt/myapp

COPY --from=builder /opt/venv /opt/venv
COPY --chown=appuser:appuser configs/backend/app.py .

USER appuser

EXPOSE 5000

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5000/health', timeout=2)" || exit 1

CMD ["gunicorn", "--workers", "2", "--bind", "0.0.0.0:5000", "--access-logfile", "-", "--error-logfile", "-", "app:app"]
