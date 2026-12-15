FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app

# Install the package (README.md is required by pyproject's readme field).
COPY pyproject.toml README.md ./
COPY director/ ./director/
RUN pip install --no-cache-dir .

COPY npcs/ ./npcs/

RUN useradd --create-home --uid 1000 showrunner \
    && mkdir -p /data \
    && chown -R showrunner:showrunner /data /app

ENV OLLAMA_URL=http://host.docker.internal:11434 \
    DB_PATH=/data/showrunner_memory.db \
    NPCS_DIR=/app/npcs

USER showrunner

VOLUME /data
EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=4).status == 200 else 1)"

CMD ["uvicorn", "director.main:app", "--host", "0.0.0.0", "--port", "8000"]
