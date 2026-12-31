# A stand-in for LM Studio, for Wingsuit's LM Studio checks (ModelChecks.lmStudio in
# Tests/WingsuitTests/Models/ModelsTests.swift starts it).
# Nothing here touches the real LM Studio: no model is loaded, nothing is started.
#
#   mock-lmstudio.py serve <port> <seconds>   the server: LM Studio's two model lists, plus /stub/
#                                             endpoints the self-test uses to set up each case
#   mock-lmstudio.py lms <port> <args...>     the command-line tool: `server start`, `load`,
#                                             `unload` act on the server's state, as `lms` does
#
# Synthetic inventory. The draft helper appears in /v1/models but is absent from
# /api/v1/models, matching how LM Studio handles speculative decoding.
import json, sys, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODELS = [
    {"type": "llm", "key": "sample-vision-24b-extended", "display_name": "Sample Vision 24B Extended",
     "size_bytes": 22200000000, "capabilities": {"vision": True, "trained_for_tool_use": True}},
    {"type": "llm", "key": "sample/vision-24b", "display_name": "Sample Vision 24B",
     "size_bytes": 18250000000, "capabilities": {"vision": True, "trained_for_tool_use": True}},
    {"type": "llm", "key": "sample-mini-mlx", "display_name": "Sample Mini",
     "size_bytes": 11500000000, "capabilities": {"vision": True, "trained_for_tool_use": True}},
    {"type": "llm", "key": "sample-mini-extended", "display_name": "Sample Mini Extended",
     "size_bytes": 13500000000, "capabilities": {"vision": True, "trained_for_tool_use": True}},
    {"type": "llm", "key": "sample-text-4b", "display_name": "Sample Text 4B",
     "size_bytes": 2500000000, "capabilities": {"vision": False, "trained_for_tool_use": True}},
    {"type": "embedding", "key": "text-embedding-sample-v1", "display_name": "Sample Text Embeddings",
     "size_bytes": 96200000},
]
HIDDEN = ["sample-vision-24b-draft"]

state = {}

def reset(scenario):
    state.clear()
    state.update({
        "up": not scenario.get("down", False),
        "loaded": list(scenario.get("loaded", [])),
        "load": scenario.get("load", "ok"),
        "load_seconds": scenario.get("load_seconds", 0.3),
        "ollama": scenario.get("ollama"),
        "starts": 0, "loads": [], "unloads": [],
    })

reset({})

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.startswith("/stub/state"):
            return self.reply(200, {k: state[k] for k in ("up", "loaded", "starts", "loads", "unloads")})
        if not state["up"]:
            # LM Studio closed: nothing answers. (A refused connection, as near as a server can.)
            return self.reply(503, {"error": "not running"})
        if self.path == "/v1/models":
            if state["ollama"] is not None:
                ids = list(state["ollama"].keys())
            else:
                ids = [m["key"] for m in MODELS] + HIDDEN
            return self.reply(200, {"object": "list", "data": [{"id": i, "object": "model"} for i in ids]})
        if self.path == "/api/v1/models":
            if state["ollama"] is not None:
                return self.reply(404, {"error": "not found"})
            models = []
            for m in MODELS:
                entry = dict(m)
                entry["loaded_instances"] = [{"id": m["key"], "config": {}}] if m["key"] in state["loaded"] else []
                models.append(entry)
            return self.reply(200, {"models": models})
        self.reply(404, {"error": "unknown path " + self.path})

    def do_POST(self):
        length = int(self.headers.get("content-length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        if self.path == "/stub/scenario":
            reset(body)
            return self.reply(200, {"ok": True})
        if self.path == "/stub/start":
            state["starts"] += 1
            state["up"] = True
            return self.reply(200, {"ok": True})
        if self.path == "/stub/load":
            state["loads"].append(body["args"])
            key = body["args"][1] if len(body["args"]) > 1 else ""
            if state["load"] == "memory":
                return self.reply(200, {"exit": 1, "sleep": 0.1, "output":
                    "\u001b[31mError:\u001b[0m Model loading aborted due to insufficient system resources. "
                    "Overloading the system will likely cause it to freeze.\n"})
            if state["load"] == "silent":
                return self.reply(200, {"exit": 0, "sleep": 0.1, "output": "Model loaded successfully.\n"})
            return self.reply(200, {"exit": 0, "sleep": state["load_seconds"], "key": key,
                                    "output": "Loading model \"%s\"...\r[====      ] 40%%\r[==========] 100%%\nModel loaded successfully.\n" % key})
        if self.path == "/stub/loaded":
            if body["key"] not in state["loaded"]:
                state["loaded"].append(body["key"])
            return self.reply(200, {"ok": True})
        if self.path == "/stub/unload":
            state["unloads"].append(body["id"])
            state["loaded"] = [k for k in state["loaded"] if k != body["id"]]
            return self.reply(200, {"ok": True})
        if self.path == "/api/show" and state["ollama"] is not None:
            capabilities = state["ollama"].get(body.get("model"))
            if capabilities is None:
                return self.reply(200, {"details": {}})
            return self.reply(200, {"capabilities": capabilities})
        self.reply(404, {"error": "unknown path " + self.path})

def post(port, path, body):
    request = urllib.request.Request("http://127.0.0.1:%d%s" % (port, path), data=json.dumps(body).encode(),
                                     headers={"content-type": "application/json"}, method="POST")
    with urllib.request.urlopen(request, timeout=5) as response:
        return json.loads(response.read())

def lms(port, args):
    if args[:2] == ["server", "start"]:
        time.sleep(0.2)
        post(port, "/stub/start", {})
        return 0
    if args[:1] == ["load"]:
        answer = post(port, "/stub/load", {"args": args})
        time.sleep(answer.get("sleep", 0))
        sys.stdout.write(answer.get("output", ""))
        sys.stdout.flush()
        if answer.get("key"):
            post(port, "/stub/loaded", {"key": answer["key"]})
        return answer["exit"]
    if args[:1] == ["unload"] and len(args) > 1:
        post(port, "/stub/unload", {"id": args[1]})
        return 0
    sys.stderr.write("stand-in lms: not handled: %s\n" % " ".join(args))
    return 2

if __name__ == "__main__":
    if sys.argv[1] == "lms":
        sys.exit(lms(int(sys.argv[2]), sys.argv[3:]))
    server = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[2])), Handler)
    server.timeout = 0.5
    deadline = time.time() + float(sys.argv[3])
    while time.time() < deadline:
        server.handle_request()
