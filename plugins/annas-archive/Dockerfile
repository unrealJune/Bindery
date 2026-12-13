FROM python:3.15-slim

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 \
    BINDERY_PLUGIN_PORT=8080 BINDERY_PLUGIN_WORKDIR=/work

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt \
    && useradd --system --uid 10001 bindery \
    && install -d -o bindery -g bindery /work
COPY app ./app
USER 10001
VOLUME ["/work"]
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s \
    CMD python -c "import os, urllib.request; urllib.request.urlopen('http://127.0.0.1:%s/healthz' % os.environ['BINDERY_PLUGIN_PORT'], timeout=4)"
CMD ["python", "-m", "app.main"]
