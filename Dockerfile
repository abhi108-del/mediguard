# ---------- base: runtime dependencies only ----------
FROM python:3.12-slim AS base

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt


# ---------- test: base + dev deps + tests (used only by CI) ----------
# Jenkins builds this stage with `docker build --target test` and runs pytest in it.
# It is never shipped: the runtime stage below does not copy tests or dev tools.
FROM base AS test

COPY requirements-dev.txt pytest.ini ./
RUN pip install --no-cache-dir -r requirements-dev.txt

COPY app ./app
COPY tests ./tests

CMD ["pytest", "-v", "--junitxml=reports/junit.xml"]


# ---------- runtime: the image that gets pushed and deployed ----------
FROM base AS runtime

COPY app ./app

RUN useradd --create-home appuser
USER appuser

# Jenkins passes --build-arg BUILD_VERSION=<build number>, so /version and the
# web page show exactly which pipeline run produced this image.
ARG BUILD_VERSION=dev
ENV BUILD_VERSION=${BUILD_VERSION}

EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s \
  CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://localhost:8000/health').status==200 else 1)"

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
