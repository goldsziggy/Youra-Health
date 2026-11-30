FROM python:3.12-slim
WORKDIR /app
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 SQLITE_PATH=/data/youra.sqlite3 PUID=10001 PGID=10001
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py schema.sql entrypoint.py ./
RUN mkdir -p /data && chown 10001:10001 /data
VOLUME ["/data"]
EXPOSE 8080
ENTRYPOINT ["python", "/app/entrypoint.py"]
CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8080"]
