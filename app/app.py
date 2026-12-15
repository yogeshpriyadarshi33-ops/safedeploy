import os, random, time
from flask import Flask, Response
from prometheus_client import Counter, Histogram, generate_latest, CONTENT_TYPE_LATEST

app = Flask(__name__)
VERSION = os.getenv("APP_VERSION", "v1")
ERROR_RATE = float(os.getenv("ERROR_RATE", "0"))          # 0.3 = 30% of requests fail
EXTRA_LATENCY_MS = int(os.getenv("EXTRA_LATENCY_MS", "0"))

REQUESTS = Counter("http_requests_total", "HTTP requests", ["code", "version"])
LATENCY = Histogram("http_request_duration_seconds", "Request latency", ["version"],
                    buckets=(.01, .025, .05, .1, .25, .5, 1, 2.5))

@app.route("/")
def index():
    start = time.time()
    if EXTRA_LATENCY_MS:
        time.sleep(EXTRA_LATENCY_MS / 1000)
    if random.random() < ERROR_RATE:
        code, body = 500, f"error from {VERSION}\n"
    else:
        code, body = 200, f"hello from SafeDeploy {VERSION}\n"
    REQUESTS.labels(code=str(code), version=VERSION).inc()
    LATENCY.labels(version=VERSION).observe(time.time() - start)
    return body, code

@app.route("/healthz")
def healthz():
    return "ok\n"

@app.route("/metrics")
def metrics():
    return Response(generate_latest(), mimetype=CONTENT_TYPE_LATEST)
