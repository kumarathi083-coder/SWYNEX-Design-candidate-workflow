"""Run from repository root: py start_local.py (or python start_local.py)."""
import argparse
import csv
import json
import threading
import webbrowser
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.request import ProxyHandler, build_opener

PROJECT_ROOT = Path(__file__).resolve().parent
WORKFLOW_PATH = PROJECT_ROOT / "workflow" / "candidate-recruiter-workflow.json"
RECORDS_PATH = PROJECT_ROOT / "output" / "working-output.json"
AUDIT_PATH = PROJECT_ROOT / "output" / "audit-summary.json"
VALIDATION_CSV_PATH = PROJECT_ROOT / "validation" / "validation-results.csv"
INDEX_HTML_PATH = PROJECT_ROOT / "web" / "index.html"

VERIFY_PATHS = (
    "web/index.html",
    "data/original/practice-data.csv",
    "data/original/data-dictionary.csv",
    "data/original/validation-template.csv",
    "README.md",
)


def load_workflow():
    with WORKFLOW_PATH.open("r", encoding="utf-8") as f:
        return json.load(f)


def check_transition(workflow, from_state, to_state, actor_role, reason):
    if actor_role == "viewer":
        return {"allowed": False, "transition_id": None, "reason": "Denied: viewer role is read-only across all states."}
    if from_state == "closed" and to_state == "pending":
        return {"allowed": False, "transition_id": None, "reason": "Denied: prohibited transition closed -> pending."}
    if from_state == to_state:
        return {"allowed": False, "transition_id": None, "reason": f"Denied: application is already in '{from_state}'."}

    matched = next(
        (t for t in workflow["transitions"] if t["from_state"] == from_state and t["to_state"] == to_state),
        None,
    )
    if not matched:
        return {"allowed": False, "transition_id": None, "reason": f"Denied: no transition defined for '{from_state}' -> '{to_state}'."}
    if actor_role not in matched["allowed_actors"]:
        return {
            "allowed": False,
            "transition_id": matched["transition_id"],
            "reason": f"Denied: actor '{actor_role}' lacks permission for {matched['transition_id']} ({from_state} -> {to_state}).",
        }
    if matched.get("requires_reason") and not str(reason or "").strip():
        return {
            "allowed": False,
            "transition_id": matched["transition_id"],
            "reason": f"Denied: {matched['transition_id']} requires a non-empty audit reason.",
        }
    return {
        "allowed": True,
        "transition_id": matched["transition_id"],
        "reason": f"Allowed: {matched['transition_id']} ({matched['action']}) permitted for '{actor_role}'.",
        "updated_state": workflow["states"][to_state],
    }


class QuietPortalHandler(SimpleHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def _send_bytes(self, status, content_type, data):
        self.send_response(status)
        self.send_header("Content-Type", f"{content_type}; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _send_json(self, status, payload):
        self._send_bytes(status, "application/json", json.dumps(payload).encode("utf-8"))

    def do_GET(self):
        route = self.path.split("?", 1)[0]
        try:
            if route in ("/", "/index.html"):
                self._send_bytes(200, "text/html", INDEX_HTML_PATH.read_bytes())
            elif route == "/api/workflow":
                self._send_bytes(200, "application/json", WORKFLOW_PATH.read_bytes())
            elif route == "/api/records":
                self._send_bytes(200, "application/json", RECORDS_PATH.read_bytes())
            elif route == "/api/audit":
                self._send_bytes(200, "application/json", AUDIT_PATH.read_bytes())
            elif route == "/api/validation":
                with VALIDATION_CSV_PATH.open("r", encoding="utf-8-sig", newline="") as f:
                    rows = list(csv.DictReader(f))
                self._send_json(200, rows)
            else:
                super().do_GET()
        except Exception as exc:
            self._send_json(500, {"error": str(exc)})

    def do_POST(self):
        route = self.path.split("?", 1)[0]
        if route != "/api/transition":
            self._send_json(404, {"error": "Not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            workflow = load_workflow()
            decision = check_transition(
                workflow,
                str(payload.get("from_state", "")),
                str(payload.get("to_state", "")),
                str(payload.get("actor_role", "")),
                str(payload.get("reason", "")),
            )
            self._send_json(200 if decision["allowed"] else 403, decision)
        except Exception as exc:
            self._send_json(500, {"error": str(exc)})


def verify(url):
    client = build_opener(ProxyHandler({}))
    for path in VERIFY_PATHS:
        with client.open(url + path, timeout=5) as response:
            if response.status != 200 or not response.read().strip():
                raise RuntimeError("Missing or empty file: " + path)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true", help="Test local files and exit")
    parser.add_argument("--no-browser", action="store_true")
    parser.add_argument("--port", type=int, default=0, help="Port to bind (0 for auto)")
    args = parser.parse_args()

    handler = partial(QuietPortalHandler, directory=str(PROJECT_ROOT))
    with ThreadingHTTPServer(("127.0.0.1", args.port), handler) as server:
        url = f"http://127.0.0.1:{server.server_port}/"
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            verify(url)
            print("All 5 local files passed.", url, flush=True)
            if args.check:
                return
            print("Keep this terminal open. Press Ctrl+C to stop.", flush=True)
            if not args.no_browser:
                webbrowser.open(url)
            while worker.is_alive():
                worker.join(0.5)
        except KeyboardInterrupt:
            pass
        finally:
            server.shutdown()


if __name__ == "__main__":
    main()
