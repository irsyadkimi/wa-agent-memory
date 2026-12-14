FROM python:3.12-slim
RUN pip install --no-cache-dir anthropic==2.13.0
WORKDIR /app
COPY app/ /app/
ENV PYTHONUNBUFFERED=1
USER 1000:1000
CMD ["python", "/app/otak.py"]
