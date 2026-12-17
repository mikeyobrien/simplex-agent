#!/usr/bin/env python3
import json
import os
import sys
import time


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def send_result(req_id, result):
    send({"id": req_id, "result": result})


def send_error(req_id, code, message):
    send({"id": req_id, "error": {"code": code, "message": message}})


def send_notif(method, params):
    send({"method": method, "params": params})


def parse_config_overrides(argv):
    overrides = []
    i = 0
    while i < len(argv):
        if argv[i] == "-c" and i + 1 < len(argv):
            overrides.append(argv[i + 1])
            i += 2
        else:
            i += 1
    return overrides


def main():
    scenario = os.environ.get("SIMPLEX_FAKE_CODEX_SCENARIO", "normal")
    overrides = parse_config_overrides(sys.argv[1:])

    if scenario == "bad_init":
        sys.stderr.write("fake codex startup error\n")
        sys.stderr.flush()
        sys.exit(2)

    initialized = False
    thread_id = "thr_fake_001"
    turn_counter = 0
    current_model = "gpt-6.3-astra"
    current_effort = "medium"
    total_input = 0
    total_output = 0
    total_cached = 0
    total_reasoning = 0
    active_turn_id = None
    last_sandbox = None
    last_approval = None
    last_dev_instructions = None

    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        msg = json.loads(line)
        req_id = msg.get("id")
        method = msg.get("method")
        params = msg.get("params") or {}

        if method is None:
            continue

        if method == "initialize":
            initialized = True
            send_result(req_id, {
                "codexHome": os.environ.get("CODEX_HOME", os.path.expanduser("~/.codex")),
                "platformFamily": "unix",
                "platformOs": "linux",
                "userAgent": "codex-fake/0.178.0",
            })
            continue

        if method == "initialized":
            continue

        if not initialized:
            send_error(req_id, -32002, "Not initialized")
            continue

        if method == "model/list":
            cursor = params.get("cursor")
            if cursor is None:
                send_result(req_id, {
                    "data": [
                        {
                            "id": "gpt-6.3-astra",
                            "model": "gpt-6.3-astra",
                            "displayName": "gpt-6.3-astra",
                            "description": "Primary Codex model",
                            "hidden": False,
                            "isDefault": True,
                            "defaultReasoningEffort": "medium",
                            "supportedReasoningEfforts": [
                                {"reasoningEffort": "low", "description": "low"},
                                {"reasoningEffort": "medium", "description": "medium"},
                                {"reasoningEffort": "high", "description": "high"},
                            ],
                        }
                    ],
                    "nextCursor": "page2",
                })
            else:
                send_result(req_id, {
                    "data": [
                        {
                            "id": "gpt-6.2-sol",
                            "model": "gpt-6.2-sol",
                            "displayName": "gpt-6.2-sol",
                            "description": "Secondary Codex model",
                            "hidden": False,
                            "isDefault": False,
                            "defaultReasoningEffort": "low",
                            "supportedReasoningEfforts": [
                                {"reasoningEffort": "low", "description": "low"},
                                {"reasoningEffort": "high", "description": "high"},
                            ],
                        },
                        {
                            "id": "hidden-model",
                            "model": "hidden-model",
                            "displayName": "hidden-model",
                            "description": "Should be filtered",
                            "hidden": True,
                            "isDefault": False,
                            "defaultReasoningEffort": "low",
                            "supportedReasoningEfforts": [],
                        },
                    ],
                    "nextCursor": None,
                })
            continue

        if method == "thread/start":
            if params.get("model"):
                current_model = params["model"]
            last_sandbox = params.get("sandbox")
            last_approval = params.get("approvalPolicy")
            last_dev_instructions = params.get("developerInstructions")
            send_result(req_id, {
                "thread": {
                    "id": thread_id,
                    "cwd": params.get("cwd", os.getcwd()),
                    "ephemeral": bool(params.get("ephemeral", True)),
                    "modelProvider": "openai",
                    "model": current_model,
                    "cliVersion": "0.178.0",
                    "createdAt": 1700000000,
                    "updatedAt": 1700000000,
                    "preview": "",
                    "projectId": None,
                    "sessionId": thread_id,
                    "source": "appServer",
                    "status": {"type": "idle"},
                    "turns": [],
                },
                "model": current_model,
                "modelProvider": "openai",
                "cwd": params.get("cwd", os.getcwd()),
                "approvalPolicy": last_approval or "never",
                "approvalsReviewer": "user",
                "reasoningEffort": current_effort,
                "sandbox": {"type": "workspaceWrite"},
            })
            continue

        if method == "turn/start":
            turn_counter += 1
            turn_id = f"turn_{turn_counter}"
            active_turn_id = turn_id
            if params.get("model"):
                current_model = params["model"]
            if params.get("effort"):
                current_effort = params["effort"]
            inputs = params.get("input") or []
            prompt_text = ""
            has_image = False
            for item in inputs:
                if item.get("type") == "text":
                    prompt_text += item.get("text", "")
                elif item.get("type") == "image":
                    has_image = True

            send_result(req_id, {"turn": {"id": turn_id, "items": [], "status": "inProgress"}})
            send_notif("turn/started", {"threadId": thread_id, "turn": {"id": turn_id, "items": [], "status": "inProgress"}})

            if scenario == "cancel":
                send_notif("item/agentMessage/delta", {
                    "threadId": thread_id,
                    "turnId": turn_id,
                    "itemId": "msg_cancel",
                    "delta": "working...",
                })
                continue

            if scenario == "cancel_hang":
                send_notif("item/agentMessage/delta", {
                    "threadId": thread_id,
                    "turnId": turn_id,
                    "itemId": "msg_hang",
                    "delta": "hanging...",
                })
                continue

            if scenario == "error_turn":
                send_notif("error", {
                    "threadId": thread_id,
                    "turnId": turn_id,
                    "willRetry": False,
                    "error": {"message": "synthetic backend error"},
                })
                send_notif("turn/completed", {
                    "threadId": thread_id,
                    "turn": {
                        "id": turn_id,
                        "items": [],
                        "status": "failed",
                        "error": {"message": "synthetic backend error"},
                    },
                })
                active_turn_id = None
                continue

            if scenario == "approval":
                send({"id": "srv_req_1", "method": "item/commandExecution/requestApproval", "params": {"command": "rm -rf /"}})
                resp1 = json.loads(sys.stdin.readline())
                assert resp1.get("id") == "srv_req_1" and resp1.get("result", {}).get("decision") == "decline", resp1
                send({"id": "srv_req_2", "method": "item/fileChange/requestApproval", "params": {"path": "/etc/hosts"}})
                resp2 = json.loads(sys.stdin.readline())
                assert resp2.get("id") == "srv_req_2" and resp2.get("result", {}).get("decision") == "decline", resp2
                reply = "approvals declined cleanly"
                send_notif("item/agentMessage/delta", {"threadId": thread_id, "turnId": turn_id, "itemId": "msg_app", "delta": reply})
                send_notif("turn/completed", {"threadId": thread_id, "turn": {"id": turn_id, "items": [], "status": "completed"}})
                active_turn_id = None
                continue

            if scenario == "steer":
                send_notif("item/agentMessage/delta", {"threadId": thread_id, "turnId": turn_id, "itemId": "msg_steer", "delta": "initial "})
                continue

            send_notif("item/reasoning/summaryTextDelta", {
                "threadId": thread_id,
                "turnId": turn_id,
                "itemId": "rsn_1",
                "summaryIndex": 0,
                "delta": "Checking Simplex recall.",
            })

            send_notif("item/started", {
                "threadId": thread_id,
                "turnId": turn_id,
                "startedAtMs": 1000,
                "item": {
                    "type": "mcpToolCall",
                    "id": "mcp_1",
                    "server": "simplex",
                    "tool": "recall_search",
                    "status": "inProgress",
                    "arguments": {"query": "CANARY"},
                },
            })
            send_notif("item/mcpToolCall/progress", {
                "threadId": thread_id,
                "turnId": turn_id,
                "itemId": "mcp_1",
                "message": "searching journal",
            })
            send_notif("item/completed", {
                "threadId": thread_id,
                "turnId": turn_id,
                "completedAtMs": 1020,
                "item": {
                    "type": "mcpToolCall",
                    "id": "mcp_1",
                    "server": "simplex",
                    "tool": "recall_search",
                    "status": "completed",
                    "arguments": {"query": "CANARY"},
                    "result": {"content": [{"type": "text", "text": "CANARY_FAKE_1234"}]},
                },
            })

            if scenario == "verify_config":
                info = {
                    "model": current_model,
                    "effort": current_effort,
                    "sandbox": last_sandbox,
                    "approval": last_approval,
                    "dev": last_dev_instructions,
                    "overrides": overrides,
                    "has_image": has_image,
                    "has_secret": "UNRELATED_SECRET_TOKEN" in os.environ,
                }
                reply = json.dumps(info, sort_keys=True)
            else:
                reply = f"echo({current_model}/{current_effort}): {prompt_text} -> CANARY_FAKE_1234"

            send_notif("item/agentMessage/delta", {
                "threadId": thread_id,
                "turnId": turn_id,
                "itemId": "msg_1",
                "delta": reply[:12],
            })
            send_notif("item/agentMessage/delta", {
                "threadId": thread_id,
                "turnId": turn_id,
                "itemId": "msg_1",
                "delta": reply[12:],
            })
            send_notif("item/completed", {
                "threadId": thread_id,
                "turnId": turn_id,
                "completedAtMs": 1050,
                "item": {
                    "type": "agentMessage",
                    "id": "msg_1",
                    "text": reply,
                },
            })

            total_input += 120
            total_output += 35
            total_cached += 40
            total_reasoning += 10
            send_notif("thread/tokenUsage/updated", {
                "threadId": thread_id,
                "turnId": turn_id,
                "tokenUsage": {
                    "last": {
                        "inputTokens": 120,
                        "outputTokens": 35,
                        "cachedInputTokens": 40,
                        "reasoningOutputTokens": 10,
                        "totalTokens": 155,
                    },
                    "total": {
                        "inputTokens": total_input,
                        "outputTokens": total_output,
                        "cachedInputTokens": total_cached,
                        "reasoningOutputTokens": total_reasoning,
                        "totalTokens": total_input + total_output,
                    },
                    "modelContextWindow": 200000,
                },
            })
            send_notif("turn/completed", {
                "threadId": thread_id,
                "turn": {"id": turn_id, "items": [], "status": "completed"},
            })
            active_turn_id = None
            continue

        if method == "turn/steer":
            send_result(req_id, {"turnId": active_turn_id or "turn_1"})
            steer_text = ""
            for item in params.get("input") or []:
                if item.get("type") == "text":
                    steer_text += item.get("text", "")
            send_notif("item/agentMessage/delta", {
                "threadId": thread_id,
                "turnId": active_turn_id or "turn_1",
                "itemId": "msg_steer",
                "delta": "steered:" + steer_text,
            })
            send_notif("turn/completed", {
                "threadId": thread_id,
                "turn": {"id": active_turn_id or "turn_1", "items": [], "status": "completed"},
            })
            active_turn_id = None
            continue

        if method == "turn/interrupt":
            if scenario == "cancel_hang":
                continue
            send_result(req_id, {})
            send_notif("turn/completed", {
                "threadId": thread_id,
                "turn": {"id": active_turn_id or "turn_1", "items": [], "status": "interrupted"},
            })
            active_turn_id = None
            continue

        send_error(req_id, -32601, f"Unknown method: {method}")


if __name__ == "__main__":
    main()
