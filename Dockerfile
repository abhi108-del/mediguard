# ---------- base: runtime dependencies only ----------
FROM python:3.12-slim AS base

WORKDIR /app

# Apply Debian security updates on top of the base image so OS packages
# (e.g. libzstd1, CVE-2026-124851) are patched; the Trivy gate fails otherwise.
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && rm -rf /var/lib/apt/lists/*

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

# Tests + coverage gate: the build fails if the tests cover less than 90% of
# the application code (line + branch coverage).
CMD ["pytest", "-v", "--junitxml=reports/junit.xml", \
     "--cov=app", "--cov-branch", "--cov-report=term-missing", \
     "--cov-report=xml:reports/coverage.xml", "--cov-report=html:reports/coverage-html", \
     "--cov-fail-under=90"]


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
