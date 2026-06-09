FROM python:3.12-slim

WORKDIR /app

COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py bots.py ./

ENV PORT=8080
EXPOSE 8080

# IMPORTANT: single worker — call state is held in process memory keyed by CallSid.
# Multiple workers would split state and break the IVR mid-call.
CMD ["sh", "-c", "gunicorn -w 1 -k gthread --threads 8 -b 0.0.0.0:${PORT} app:app"]
