FROM python:3.13-slim

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY parques_server ./parques_server

ENV PORT=8765
EXPOSE 8765

CMD ["python", "-m", "parques_server", "--host", "0.0.0.0"]
