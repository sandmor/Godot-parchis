FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY parques_server ./parques_server
VOLUME /data
EXPOSE 8765
HEALTHCHECK --interval=30s --timeout=3s CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8765/health').read()==b'ok\n' else 1)"
CMD ["python", "-m", "parques_server", "--host", "0.0.0.0", "--port", "8765", "--db", "/data/parques.sqlite3"]
