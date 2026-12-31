# A stand-in model server for Wingsuit's control self-test. It plays a fixed task in
# Anthropic's or the chat-completions format, and checks each request Wingsuit sends.
#
# Wingsuit asks for streamed replies, so the replies are sent as
# server-sent events, the way both APIs stream: tool arguments arrive in pieces and a call is only
# whole when its block ends. The self-test adds words mid-task ("and make the text big") while the
# first action runs, so the second request of each format must carry them. With each new picture
# Wingsuit also says how old it is, how long the last reply took and what became of each command,
# first in the same block as the task record.
import json, re, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

problems = []
step = {"anthropic": 0, "chat": 0}
ADDED = "and make the text big"

def check(condition, message):
    if not condition:
        problems.append(message)
        print("PROBLEM:", message, flush=True)

def pieces(text, size=7):
    return [text[i:i + size] for i in range(0, len(text), size)] or [""]

def anthropic_events(content, stop_reason):
    events = [{"type": "message_start", "message": {"role": "assistant", "content": []}}]
    for index, block in enumerate(content):
        kind = block["type"]
        if kind == "thinking":
            events.append({"type": "content_block_start", "index": index, "content_block": {"type": "thinking", "thinking": ""}})
            if block["thinking"]:
                events.append({"type": "content_block_delta", "index": index, "delta": {"type": "thinking_delta", "thinking": block["thinking"]}})
            events.append({"type": "content_block_delta", "index": index, "delta": {"type": "signature_delta", "signature": block["signature"]}})
        elif kind == "text":
            events.append({"type": "content_block_start", "index": index, "content_block": {"type": "text", "text": ""}})
            for piece in pieces(block["text"]):
                events.append({"type": "content_block_delta", "index": index, "delta": {"type": "text_delta", "text": piece}})
        elif kind == "tool_use":
            events.append({"type": "content_block_start", "index": index,
                           "content_block": {"type": "tool_use", "id": block["id"], "name": block["name"], "input": {}}})
            for piece in pieces(json.dumps(block["input"])):
                events.append({"type": "content_block_delta", "index": index, "delta": {"type": "input_json_delta", "partial_json": piece}})
        events.append({"type": "content_block_stop", "index": index})
    events.append({"type": "message_delta", "delta": {"stop_reason": stop_reason}})
    events.append({"type": "message_stop"})
    return events

def chat_events(text, calls):
    events = [{"choices": [{"index": 0, "delta": {"role": "assistant"}}]}]
    for piece in (pieces(text) if text else []):
        events.append({"choices": [{"index": 0, "delta": {"content": piece}}]})
    for index, call in enumerate(calls):
        arguments = call["arguments"]
        if isinstance(arguments, str):
            parts = pieces(arguments)
            events.append({"choices": [{"index": 0, "delta": {"tool_calls": [
                {"index": index, "id": call["id"], "type": "function", "function": {"name": call["name"], "arguments": parts[0]}}]}}]})
            for part in parts[1:]:
                events.append({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": index, "function": {"arguments": part}}]}}]})
        else:
            # The arguments as an object, as some local servers send them.
            events.append({"choices": [{"index": 0, "delta": {"tool_calls": [
                {"index": index, "id": call["id"], "type": "function", "function": {"name": call["name"], "arguments": arguments}}]}}]})
    events.append({"choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls" if calls else "stop"}]})
    return events

def last_user(messages):
    return [m for m in messages if m["role"] == "user"][-1]

TIMING = r"At [0-9.]+ s into the task: (this picture was taken|the screen was read) [0-9.]+ s ago; your last reply took [0-9.]+ s\."

def reported(text, commands, pictured=True):
    """The step's report opens the block: the timing line, then the command line."""
    match = re.search(TIMING + r"\n(Commands since your last picture: [^\n]*)", text)
    if not match:
        return False
    return match.group(1) == ("this picture was taken" if pictured else "the screen was read") and match.group(2) == commands

def texts(message):
    content = message.get("content")
    if isinstance(content, str):
        return content
    return " ".join(p.get("text", "") for p in content if isinstance(p, dict))

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        check(body.get("stream") is True, "the request should ask for a streamed reply")
        anthropic = self.path.endswith("/messages")
        events = self.anthropic(body) if anthropic else self.chat(body)
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("cache-control", "no-cache")
        self.end_headers()
        for event in events:
            line = ""
            if anthropic:
                line += "event: " + event["type"] + "\n"
            line += "data: " + json.dumps(event) + "\n\n"
            self.wfile.write(line.encode()); self.wfile.flush()
        if not anthropic:
            self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()

    def anthropic(self, body):
        n = step["anthropic"]; step["anthropic"] += 1
        messages = body["messages"]
        tools = body["tools"]
        names = [t.get("name") for t in tools]
        check({"open_app", "show", "done", "update_task"}.issubset(names), "anthropic tools missing")
        check(not any(t.get("type", "").startswith("web_search") for t in tools),
              "by default searches happen in the owner's browser: built-in web search should not be offered")
        check(self.headers.get("x-api-key") == "test-key", "anthropic key header missing")
        check(isinstance(body.get("system"), list) and body["system"][0].get("cache_control") == {"type": "ephemeral"},
              "the system block should be marked for the prompt cache")
        check(tools[-1].get("cache_control") == {"type": "ephemeral"}, "the last tool should be marked for the prompt cache")
        check(body.get("max_tokens") == 1024, f"a step should allow 1024 tokens, not {body.get('max_tokens')}")
        # Append-only: each request starts with the previous one's messages, unchanged (Opus 5.5
        # checks the conversation before each thinking block; an edit also misses the cache).
        def plain(value):
            if isinstance(value, dict):
                return {k: plain(v) for k, v in value.items() if k != "cache_control"}
            if isinstance(value, list):
                return [plain(v) for v in value]
            return value
        previous = step.get("anthropic_messages")
        if previous is not None and n > 0:
            check(plain(messages[:len(previous)]) == previous, "an earlier message was changed: Claude's history must only grow")
        step["anthropic_messages"] = plain(messages)
        check(body.get("cache_control") == {"type": "ephemeral"}, "automatic caching should be on for the growing conversation")
        check(body.get("thinking") == {"type": "adaptive", "block_binding": {"prefix_mismatch_behavior": "drop_block"}},
              "Opus 5.5 requests should ask for drop_block on changed conversations")
        check("thinking-binding-controls-2026-08-01" in (self.headers.get("anthropic-beta") or ""), "thinking-binding beta header missing")
        if n == 0:
            check(len(messages) == 1 and messages[0]["content"][0]["type"] == "image", "first request should carry the screenshot")
            wait = [t for t in tools if t.get("name") == "wait"]
            check(wait and "after your latest screenshot was taken" in wait[0]["description"],
                  "the wait tool should say it counts from the screenshot")
            return anthropic_events([{"type": "thinking", "thinking": "", "signature": "sig-1"},
                                     {"type": "tool_use", "id": "t1", "name": "open_app", "input": {"name": "Safari"}}], "tool_use")
        if n == 1:
            check(messages[1]["content"][0] == {"type": "thinking", "thinking": "", "signature": "sig-1"}, "thinking block not sent back unchanged")
            results = [b for b in messages[2]["content"] if b["type"] == "tool_result"]
            check(len(results) == 1 and results[0]["tool_use_id"] == "t1", "tool result for t1 missing")
            print("result t1:", results[0]["content"][0]["text"], flush=True)
            check(any(b["type"] == "image" for b in messages[2]["content"]), "new screenshot missing after the action")
            check(reported(texts(messages[2]), "Commands since your last picture: open_app not run."),
                  "the results should open with the timing line and say open_app was not run")
            note = texts(messages[2])
            print("screen note t1:", json.dumps(note), flush=True)
            check(0 <= note.find("into the task") < note.find("Task record") and "Classify pending event 1" in note,
                  "the report should precede the task record and its pending event")
            # The test model is Opus 5.5: the owner's added words come as a system message after the results.
            check(len(messages) == 4 and messages[3]["role"] == "system" and ADDED in texts(messages[3]),
                  "the owner's added words should follow the results as a system message")
            return anthropic_events([{"type": "tool_use", "id": "te", "name": "update_task", "input": {"operation": "add", "event": 1}},
                                     {"type": "tool_use", "id": "t2", "name": "click", "input": {"x": 100, "y": 200, "item": 1}},
                                     {"type": "tool_use", "id": "t3", "name": "type_text", "input": {"text": "hello"}}], "tool_use")
        if n == 2:
            check(len(messages) == 6, f"the task should carry on in the same conversation, found {len(messages)} messages")
            results = {b["tool_use_id"]: b["content"][0]["text"] for b in last_user(messages)["content"] if b["type"] == "tool_result"}
            check(set(results) == {"te", "t2", "t3"} and "Classified event 1 as add" in results["te"],
                  "the classification and both tool results must come back")
            print("result t2:", results.get("t2"), flush=True); print("result t3:", results.get("t3"), flush=True)
            check("one action at a time" in results.get("t3", ""), "second action in one turn was not held back")
            check(reported(texts(last_user(messages)), "Commands since your last picture: update_task done; click done; type_text not run."),
                  "the report should say the click was done and type_text was not run")
            return anthropic_events([{"type": "tool_use", "id": "t4", "name": "show", "input": {"html": "<b style='font-size:28px;color:#98002E'>Hi</b>", "x": 10, "y": 10}}], "tool_use")
        if n == 3:
            check("Practice: would show" in json.dumps(last_user(messages)), "the greeting must be previewed first")
            return anthropic_events([{"type": "tool_use", "id": "tp1", "name": "update_task",
                                      "input": {"operation": "done", "item": 1, "evidence": "Greeting preview returned"}},
                                     {"type": "tool_use", "id": "tp2", "name": "update_task",
                                      "input": {"operation": "done", "item": 2, "evidence": "Preview uses 28 pixel type"}},
                                     {"type": "tool_use", "id": "t5", "name": "done", "input": {"message": "All set, and the text is big."}}], "tool_use")
        check(False, "anthropic: too many requests")
        return anthropic_events([{"type": "text", "text": "?"}], "end_turn")

    def chat(self, body):
        n = step["chat"]; step["chat"] += 1
        messages = body["messages"]
        check(body.get("tool_choice") == "auto" and any(t["function"]["name"] == "click" for t in body["tools"]), "chat tools missing")
        if n == 0:
            check(messages[0]["role"] == "system" and messages[1]["content"][1]["type"] == "image_url", "first request should carry the screenshot")
            check("Controls in the front window" in texts(messages[1]), "a local model should get the front window's controls as text")
            return chat_events("", [{"id": "c1", "name": "open_app", "arguments": json.dumps({"name": "Safari"})}])
        if n == 1:
            tool = [m for m in messages if m["role"] == "tool"]
            check(len(tool) == 1 and tool[0]["tool_call_id"] == "c1", "tool message for c1 missing")
            print("result c1:", tool[0]["content"], flush=True)
            last = messages[-1]
            check(last["role"] == "user" and any(p.get("type") == "image_url" for p in last["content"]), "new screenshot missing after the action")
            check(ADDED in texts(last), "the owner's added words should come in a user message after the tool messages")
            check(reported(texts(last), "Commands since your last picture: open_app not run."),
                  "the results should open with the timing line and say open_app was not run")
            check("Classify pending event 1" in texts(last), "missing pending event for the added words")
            return chat_events("", [{"id": "ce", "name": "update_task", "arguments": {"operation": "add", "event": 1}},
                                    {"id": "c2", "name": "press_keys", "arguments": {"keys": "cmd+l", "item": 1}}])
        if n == 2:
            tool = [m for m in messages if m["role"] == "tool"]
            print("result c2:", tool[-1]["content"], flush=True)
            images = sum(1 for m in messages if isinstance(m.get("content"), list) and any(p.get("type") == "image_url" for p in m["content"]))
            check(images == 1, f"only the newest screenshot should be a picture, found {images}")
            # The screen did not change after press_keys: only the list of controls is sent.
            last = messages[-1]
            check(last["role"] == "user" and not any(p.get("type") == "image_url" for p in last["content"])
                  and "Controls in the front window" in texts(last), "an unchanged screen should come as its controls, without a new picture")
            print("screen note c2:", json.dumps(texts(last)), flush=True)
            check(reported(texts(last), "Commands since your last picture: update_task done; press_keys done.", pictured=False),
                  "without a new picture the report should say when the screen was read")
            return chat_events("Safari is open.", [])
        if n == 3:
            note = texts(messages[-1])
            check("Task record" in note and ADDED in note and '"intent":"add"' in note and '"id":2' in note,
                  "a premature free-text reply should preserve both parts")
            return chat_events("", [{"id": "c3", "name": "show", "arguments": {
                "html": "<b style='font-size:28px'>Hi</b>", "x": 10, "y": 10}}])
        if n == 4:
            check(any(m.get("tool_call_id") == "c3" and "Practice: would show" in m.get("content", "")
                      for m in messages), "the local greeting must be previewed first")
            return chat_events("", [
                {"id": "cp1", "name": "update_task", "arguments": {"operation": "done", "item": 1, "evidence": "Greeting preview visible"}},
                {"id": "cp2", "name": "update_task", "arguments": {"operation": "done", "item": 2, "evidence": "Larger type visible"}},
                {"id": "c4", "name": "done", "arguments": {"message": "The greeting is in large type."}}])
        check(False, "chat: too many requests")
        return chat_events("?", [])

server = HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler)
server.timeout = 1
import time
deadline = time.time() + float(sys.argv[2])
while time.time() < deadline:
    server.handle_request()
print("problems:", len(problems), flush=True)
