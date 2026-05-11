import os
import time
from flask import Flask, request, jsonify
from flask_cors import CORS
import mysql.connector
from prometheus_client import Counter, Histogram, generate_latest, CONTENT_TYPE_LATEST
import logging

logging.basicConfig(level=logging.INFO)
app = Flask(__name__)
CORS(app)

# Prometheus metrics
REQUEST_COUNT = Counter("http_requests_total", "Total HTTP requests", ["method", "endpoint", "status"])
REQUEST_LATENCY = Histogram("http_request_duration_seconds", "HTTP request latency", ["endpoint"])

def get_db():
    return mysql.connector.connect(
        host=os.environ["DB_HOST"],
        user=os.environ["DB_USER"],
        password=os.environ["DB_PASSWORD"],
        database=os.environ.get("DB_NAME", "tododb"),
        connect_timeout=5,
    )

def init_db():
    for _ in range(10):
        try:
            conn = get_db()
            cursor = conn.cursor()
            cursor.execute("""
                CREATE TABLE IF NOT EXISTS todos (
                    id INT AUTO_INCREMENT PRIMARY KEY,
                    text VARCHAR(500) NOT NULL,
                    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                )
            """)
            conn.commit()
            conn.close()
            logging.info("DB initialized")
            return
        except Exception as e:
            logging.warning(f"DB not ready: {e}, retrying...")
            time.sleep(5)

@app.before_request
def start_timer():
    request._start = time.time()

@app.after_request
def record_metrics(response):
    latency = time.time() - getattr(request, "_start", time.time())
    REQUEST_COUNT.labels(method=request.method, endpoint=request.path, status=response.status_code).inc()
    REQUEST_LATENCY.labels(endpoint=request.path).observe(latency)
    return response

@app.route("/health")
def health():
    return jsonify({"status": "ok"})

@app.route("/todos", methods=["GET"])
def get_todos():
    conn = get_db()
    cursor = conn.cursor(dictionary=True)
    cursor.execute("SELECT id, text FROM todos ORDER BY created_at DESC")
    todos = cursor.fetchall()
    conn.close()
    return jsonify(todos)

@app.route("/todos", methods=["POST"])
def add_todo():
    data = request.get_json()
    conn = get_db()
    cursor = conn.cursor()
    cursor.execute("INSERT INTO todos (text) VALUES (%s)", (data["text"],))
    conn.commit()
    conn.close()
    return jsonify({"id": cursor.lastrowid}), 201

@app.route("/todos/<int:todo_id>", methods=["DELETE"])
def delete_todo(todo_id):
    conn = get_db()
    cursor = conn.cursor()
    cursor.execute("DELETE FROM todos WHERE id = %s", (todo_id,))
    conn.commit()
    conn.close()
    return jsonify({"deleted": todo_id})

@app.route("/metrics")
def metrics():
    return generate_latest(), 200, {"Content-Type": CONTENT_TYPE_LATEST}

if __name__ == "__main__":
    init_db()
    app.run(host="0.0.0.0", port=5000)
