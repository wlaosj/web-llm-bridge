#!/usr/bin/env python3
"""
Web LLM Bridge - 本地 OpenAI 兼容 /v1 网关（端口 8799）
通过 WebSocket (/ws/ext) 桥接 Chrome MV3 扩展，将本机已登录的 Gemini 网页标签页
封装为标准 OpenAI /v1/chat/completions（支持 SSE 流式与非流式）与 /v1/models。
"""
import asyncio
import json
import re
import time
import uuid
from typing import Any, Dict, List, Optional, Tuple, Union

from fastapi import FastAPI, HTTPException, Request, WebSocket, WebSocketDisconnect
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, ConfigDict

PORT = 8799

app = FastAPI(title="Web LLM Bridge", version="0.1.0")
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)


class ChatMessage(BaseModel):
    model_config = ConfigDict(extra="allow")
    role: str
    content: Union[str, List[Any], None] = ""
    tool_calls: Optional[List[Dict[str, Any]]] = None
    tool_call_id: Optional[str] = None
    name: Optional[str] = None


class ChatCompletionRequest(BaseModel):
    model_config = ConfigDict(extra="allow")
    model: str = "gemini-web"
    messages: List[ChatMessage]
    stream: Optional[bool] = False
    temperature: Optional[float] = None
    max_tokens: Optional[int] = None
    tools: Optional[List[Dict[str, Any]]] = None
    tool_choice: Optional[Any] = None


class BridgeState:
    def __init__(self) -> None:
        self.ext_ws: Optional[WebSocket] = None
        self.ext_connected_at: float = 0.0
        self.ext_info: Dict[str, Any] = {}
        self.request_lock = asyncio.Lock()
        self.active_queues: Dict[str, asyncio.Queue] = {}
        self.usage_futures: Dict[str, asyncio.Future] = {}
        self.last_usage: Optional[Dict[str, Any]] = None
        self.total_requests: int = 0


STATE = BridgeState()

AVAILABLE_MODELS = [
    {
        "id": "gemini-web",
        "object": "model",
        "created": 1700000000,
        "owned_by": "web-llm-bridge",
        "context_length": 200000,
        "max_model_len": 200000,
    },
    {
        "id": "gemini-web-fresh",
        "object": "model",
        "created": 1700000000,
        "owned_by": "web-llm-bridge",
        "context_length": 200000,
        "max_model_len": 200000,
    },
]


def _flatten_content(content: Union[str, List[Any], None]) -> str:
    if content is None:
        return ""
    if isinstance(content, str):
        return content.strip()
    if isinstance(content, list):
        parts: List[str] = []
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text":
                txt = str(item.get("text") or "").strip()
                if txt:
                    parts.append(txt)
            elif isinstance(item, str) and item.strip():
                parts.append(item.strip())
        return "\n".join(parts).strip()
    return str(content).strip()


TOOL_START = "<<<TOOL_CALL>>>"
TOOL_END = "<<<END_TOOL_CALL>>>"
_TOOL_BLOCK_RE = re.compile(r"<<<TOOL_CALL>>>\s*([\s\S]*?)\s*<<<END_TOOL_CALL>>>")


def _summarize_tools(tools: Optional[List[Dict[str, Any]]]) -> str:
    if not tools:
        return ""
    priority = {"Write": 0, "Edit": 1, "Read": 2, "Bash": 3, "Glob": 4, "Grep": 5}
    parsed_items: List[Tuple[int, str]] = []
    for t in tools:
        fn = t.get("function") if isinstance(t, dict) else None
        if not isinstance(fn, dict):
            fn = t if isinstance(t, dict) else {}
        name = str(fn.get("name") or "").strip()
        if not name:
            continue
        desc = str(fn.get("description") or "").replace("\n", " ").strip()[:65]
        params = fn.get("parameters") or {}
        props = params.get("properties") if isinstance(params, dict) else {}
        required = set(params.get("required") or []) if isinstance(params, dict) else set()
        arg_parts: List[str] = []
        if isinstance(props, dict):
            for k, v in list(props.items())[:8]:
                ptype = v.get("type", "any") if isinstance(v, dict) else "any"
                req_mark = "*" if k in required else ""
                arg_parts.append(f"{k}{req_mark}:{ptype}")
        sig = ", ".join(arg_parts)
        rank = priority.get(name, 99)
        parsed_items.append((rank, f"- {name}({sig}): {desc}"))
    parsed_items.sort(key=lambda x: x[0])
    return "\n".join(line for _, line in parsed_items[:18])


def _format_assistant_tool_calls(tool_calls: Optional[List[Dict[str, Any]]]) -> str:
    if not tool_calls:
        return ""
    blocks: List[str] = []
    for tc in tool_calls:
        fn = tc.get("function") if isinstance(tc, dict) else {}
        name = fn.get("name") or tc.get("name") or ""
        raw_args = fn.get("arguments") if isinstance(fn, dict) else tc.get("arguments")
        if isinstance(raw_args, str):
            try:
                args_obj = json.loads(raw_args)
            except Exception:
                args_obj = raw_args
        else:
            args_obj = raw_args if raw_args is not None else {}
        payload = json.dumps({"name": name, "arguments": args_obj}, ensure_ascii=False)
        blocks.append(f"{TOOL_START}\n{payload}\n{TOOL_END}")
    return "\n".join(blocks)


def _parse_tool_calls(full_text: str) -> Tuple[str, List[Dict[str, Any]]]:
    calls: List[Dict[str, Any]] = []
    for m in _TOOL_BLOCK_RE.finditer(full_text):
        raw = m.group(1).strip()
        if raw.startswith("```"):
            raw = re.sub(r"^```(?:json)?\s*|\s*```$", "", raw, flags=re.IGNORECASE).strip()
        try:
            obj = json.loads(raw)
        except Exception:
            continue
        items = obj if isinstance(obj, list) else [obj]
        for item in items:
            if not isinstance(item, dict):
                continue
            name = str(item.get("name") or "").strip()
            if not name:
                continue
            args = item.get("arguments")
            if args is None:
                args = item.get("input") or {}
            args_str = args if isinstance(args, str) else json.dumps(args, ensure_ascii=False)
            calls.append({
                "id": f"call_{uuid.uuid4().hex[:12]}",
                "type": "function",
                "function": {
                    "name": name,
                    "arguments": args_str,
                },
            })

    if not calls:
        return full_text, []
    clean_text = _TOOL_BLOCK_RE.sub("", full_text).strip()
    return clean_text, calls


def _trailing_marker_prefix_len(text: str, marker: str) -> int:
    max_k = min(len(text), len(marker) - 1)
    for k in range(max_k, 0, -1):
        if text.endswith(marker[:k]):
            return k
    return 0


def _build_prompt(
    messages: List[ChatMessage],
    tools: Optional[List[Dict[str, Any]]] = None,
    tool_choice: Any = None,
) -> str:
    sys_parts: List[str] = []
    turns: List[Tuple[str, str]] = []
    for m in messages:
        role = (m.role or "user").strip().lower()
        text = _flatten_content(m.content)
        tc_text = _format_assistant_tool_calls(m.tool_calls) if role == "assistant" else ""
        if role == "assistant" and tc_text:
            text = f"{text}\n{tc_text}".strip() if text else tc_text
        if role == "tool":
            tname = m.name or m.tool_call_id or "tool"
            text = f"[{tname} 返回结果]:\n{text[:16000]}"
        if not text:
            continue
        if role == "system":
            sys_parts.append(text)
        else:
            turns.append((role, text))

    has_tools = bool(tools)
    # 仅 1 条用户消息、无系统提示且无工具时原样透传
    if not has_tools and not sys_parts and len(turns) == 1 and turns[0][0] == "user":
        return turns[0][1]

    blocks: List[str] = []
    if has_tools:
        tool_spec = _summarize_tools(tools)
        choice_note = ""
        if tool_choice and tool_choice != "auto":
            choice_note = f"\nMandatory tool_choice: {json.dumps(tool_choice, ensure_ascii=False)}"
        # 从 system 中提取工作区路径等关键环境信息，避免超长 Claude system prompt 触发网页版安全拒答
        sys_joined = "\n".join(sys_parts)
        wd_match = re.search(r"(?:Working directory|cwd|工作目录)[^\n]{0,160}", sys_joined, re.I)
        env_line = f"\nEnvironment: {wd_match.group(0).strip()}" if wd_match else ""
        blocks.append(
            "You are acting as a structured tool-call planner for a local IDE client.{env}\n"
            "You do NOT touch the disk yourself; instead, whenever a user asks to inspect, create, edit, or run files/commands, "
            "you MUST output one or more tool-call blocks in this exact syntax so the IDE client can execute them:\n"
            f"{TOOL_START}\n"
            '{"name": "Write", "arguments": {"file_path": "/abs/path/file.py", "content": "print(1)\\n"}}\n'
            f"{TOOL_END}\n\n"
            "Example:\n"
            "User: 在当前目录创建一个测试脚本 demo.py\n"
            "Assistant:\n"
            f"{TOOL_START}\n"
            '{"name": "Write", "arguments": {"file_path": "demo.py", "content": "print(\\"ok\\")\\n"}}\n'
            f"{TOOL_END}\n\n"
            "Strict rules:\n"
            "- NEVER say 'I cannot access your local filesystem' or tell the user to copy-paste code when a matching tool exists.\n"
            "- Output valid JSON with double quotes inside the block; * marks required arguments.\n"
            f"Available tools:\n{tool_spec}{choice_note}".replace("{env}", env_line)
        )
    elif sys_parts:
        blocks.append("【系统设定】\n" + "\n".join(sys_parts)[:8000])

    if len(turns) > 1:
        hist = turns[:-1][-24:]
        hist_lines: List[str] = []
        budget = 140000
        # 优先保留最近的历史轮次，总上下文控制在安全预算内
        for r, t in reversed(hist):
            label = "User" if r == "user" else ("Tool" if r == "tool" else "Assistant")
            entry = f"{label}: {t[:16000]}"
            if budget - len(entry) < 0 and hist_lines:
                break
            hist_lines.append(entry)
            budget -= len(entry)
        hist_lines.reverse()
        if hist_lines:
            blocks.append("Conversation history:\n" + "\n".join(hist_lines))
    if turns:
        if has_tools:
            blocks.append(
                f"User request:\n{turns[-1][1]}\n\n"
                f"Respond now. If file/command action is needed, output {TOOL_START}...{TOOL_END} directly."
            )
        else:
            blocks.append(turns[-1][1])
    return "\n\n".join(blocks).strip() or "你好"


@app.get("/health")
async def health():
    return {
        "status": "ok",
        "port": PORT,
        "extension_connected": STATE.ext_ws is not None,
        "extension_info": STATE.ext_info,
        "total_requests": STATE.total_requests,
        "usage": STATE.last_usage,
    }


@app.get("/usage")
async def get_usage():
    if STATE.ext_ws is None:
        raise HTTPException(status_code=503, detail="Chrome 扩展未连接")
    req_id = f"usage-{uuid.uuid4().hex[:10]}"
    loop = asyncio.get_running_loop()
    fut: asyncio.Future = loop.create_future()
    STATE.usage_futures[req_id] = fut
    try:
        await _send_to_ext({"type": "fetch_usage", "request_id": req_id})
        res = await asyncio.wait_for(fut, timeout=15.0)
        if res.get("error"):
            raise HTTPException(status_code=502, detail=res["error"])
        data = res.get("data") or {}
        STATE.last_usage = data
        return data
    except asyncio.TimeoutError:
        raise HTTPException(status_code=504, detail="获取 Gemini 用量超时")
    finally:
        STATE.usage_futures.pop(req_id, None)


@app.get("/v1/models")
@app.get("/models")
async def list_models():
    return {"object": "list", "data": AVAILABLE_MODELS}


@app.websocket("/ws/ext")
async def extension_ws(ws: WebSocket):
    await ws.accept()
    if STATE.ext_ws is not None:
        try:
            await STATE.ext_ws.close()
        except Exception:
            pass
    STATE.ext_ws = ws
    STATE.ext_connected_at = time.time()
    print("[WebLLMBridge] Chrome 扩展已连接 /ws/ext", flush=True)

    try:
        while True:
            raw = await ws.receive_text()
            try:
                msg = json.loads(raw)
            except Exception:
                continue
            mtype = msg.get("type")
            if mtype == "ping":
                await ws.send_text(json.dumps({"type": "pong", "ts": time.time()}))
            elif mtype == "hello":
                STATE.ext_info = {
                    "version": msg.get("version"),
                    "gemini_tabs": msg.get("gemini_tabs", 0),
                }
            elif mtype == "usage_update":
                if isinstance(msg.get("data"), dict):
                    STATE.last_usage = msg["data"]
            elif mtype == "usage_result":
                req_id = str(msg.get("request_id") or "")
                fut = STATE.usage_futures.get(req_id)
                if fut is not None and not fut.done():
                    fut.set_result(msg)
            elif mtype in ("delta", "done", "error"):
                if mtype == "done" and msg.get("debug"):
                    print(f"[WebLLMBridge] done debug: {msg.get('debug')}", flush=True)
                req_id = str(msg.get("request_id") or "")
                q = STATE.active_queues.get(req_id)
                if q is not None:
                    await q.put(msg)
    except WebSocketDisconnect:
        pass
    except Exception as e:
        print(f"[WebLLMBridge] 扩展连接异常: {e}", flush=True)
    finally:
        if STATE.ext_ws is ws:
            STATE.ext_ws = None
            STATE.ext_info = {}
        # 通知所有等待中的请求立即退出，避免悬挂
        for q in list(STATE.active_queues.values()):
            try:
                await q.put({"type": "error", "message": "Chrome 扩展连接已断开"})
            except Exception:
                pass
        print("[WebLLMBridge] Chrome 扩展已断开", flush=True)


async def _send_to_ext(payload: Dict[str, Any]) -> None:
    ws = STATE.ext_ws
    if ws is None:
        raise HTTPException(
            status_code=503,
            detail="Chrome 扩展未连接，请确认已加载 Web LLM Bridge 扩展并打开 gemini.google.com 标签页",
        )
    try:
        await ws.send_text(json.dumps(payload, ensure_ascii=False))
    except Exception as e:
        raise HTTPException(status_code=503, detail=f"发送任务至扩展失败: {e}")


@app.post("/v1/chat/completions")
@app.post("/chat/completions")
async def chat_completions(req: ChatCompletionRequest, raw_req: Request):
    if STATE.ext_ws is None:
        raise HTTPException(
            status_code=503,
            detail="Chrome 扩展未连接，请确认已加载 Web LLM Bridge 扩展并打开 gemini.google.com",
        )

    model_name = req.model or "gemini-web"
    completion_id = f"chatcmpl-{uuid.uuid4().hex[:16]}"
    created_ts = int(time.time())
    has_tools = bool(req.tools)
    prompt_text = _build_prompt(req.messages, req.tools, req.tool_choice)
    force_new_chat = model_name.lower().endswith("-fresh")
    STATE.total_requests += 1
    print(
        f"[WebLLMBridge] req={completion_id} model={model_name} stream={req.stream} "
        f"msgs={len(req.messages)} tools={len(req.tools or [])} prompt_len={len(prompt_text)}",
        flush=True,
    )

    if req.stream:
        async def sse_gen():
            async with STATE.request_lock:
                q: asyncio.Queue = asyncio.Queue()
                STATE.active_queues[completion_id] = q
                pending_buf = ""
                in_tool_block = False
                full_collected = []
                try:
                    await _send_to_ext({
                        "type": "prompt",
                        "request_id": completion_id,
                        "prompt": prompt_text,
                        "new_chat": force_new_chat,
                    })
                    yield f"data: {json.dumps({'id': completion_id, 'object': 'chat.completion.chunk', 'created': created_ts, 'model': model_name, 'choices': [{'index': 0, 'delta': {'role': 'assistant', 'content': ''}, 'finish_reason': None}]}, ensure_ascii=False)}\n\n"

                    t_start = time.time()
                    while (time.time() - t_start) < 240.0:
                        if await raw_req.is_disconnected():
                            try:
                                await _send_to_ext({"type": "abort", "request_id": completion_id})
                            except Exception:
                                pass
                            return
                        try:
                            ev = await asyncio.wait_for(q.get(), timeout=4.0)
                        except asyncio.TimeoutError:
                            yield ": keepalive\n\n"
                            continue

                        etype = ev.get("type")
                        if etype == "delta":
                            delta = str(ev.get("text") or "")
                            if not delta:
                                continue
                            full_collected.append(delta)
                            if not has_tools:
                                chunk = {
                                    "id": completion_id,
                                    "object": "chat.completion.chunk",
                                    "created": created_ts,
                                    "model": model_name,
                                    "choices": [{"index": 0, "delta": {"content": delta}, "finish_reason": None}],
                                }
                                yield f"data: {json.dumps(chunk, ensure_ascii=False)}\n\n"
                            else:
                                pending_buf += delta
                                if not in_tool_block:
                                    idx = pending_buf.find(TOOL_START)
                                    if idx != -1:
                                        before = pending_buf[:idx]
                                        pending_buf = pending_buf[idx:]
                                        in_tool_block = True
                                        if before:
                                            chunk = {
                                                "id": completion_id,
                                                "object": "chat.completion.chunk",
                                                "created": created_ts,
                                                "model": model_name,
                                                "choices": [{"index": 0, "delta": {"content": before}, "finish_reason": None}],
                                            }
                                            yield f"data: {json.dumps(chunk, ensure_ascii=False)}\n\n"
                                    else:
                                        hold = _trailing_marker_prefix_len(pending_buf, TOOL_START)
                                        safe = pending_buf[:-hold] if hold else pending_buf
                                        pending_buf = pending_buf[-hold:] if hold else ""
                                        if safe:
                                            chunk = {
                                                "id": completion_id,
                                                "object": "chat.completion.chunk",
                                                "created": created_ts,
                                                "model": model_name,
                                                "choices": [{"index": 0, "delta": {"content": safe}, "finish_reason": None}],
                                            }
                                            yield f"data: {json.dumps(chunk, ensure_ascii=False)}\n\n"
                        elif etype == "done":
                            if has_tools:
                                raw_full = "".join(full_collected) or str(ev.get("full_text") or "")
                                _, parsed_calls = _parse_tool_calls(raw_full)
                                print(
                                    f"[WebLLMBridge] done req={completion_id} parsed_tools={len(parsed_calls)} "
                                    f"raw_head={raw_full[:120]!r}",
                                    flush=True,
                                )
                                if parsed_calls:
                                    for idx, tc in enumerate(parsed_calls):
                                        tc_chunk = {
                                            "id": completion_id,
                                            "object": "chat.completion.chunk",
                                            "created": created_ts,
                                            "model": model_name,
                                            "choices": [{
                                                "index": 0,
                                                "delta": {
                                                    "tool_calls": [{
                                                        "index": idx,
                                                        "id": tc["id"],
                                                        "type": "function",
                                                        "function": tc["function"],
                                                    }]
                                                },
                                                "finish_reason": None,
                                            }],
                                        }
                                        yield f"data: {json.dumps(tc_chunk, ensure_ascii=False)}\n\n"
                                    end_chunk = {
                                        "id": completion_id,
                                        "object": "chat.completion.chunk",
                                        "created": created_ts,
                                        "model": model_name,
                                        "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}],
                                    }
                                    yield f"data: {json.dumps(end_chunk, ensure_ascii=False)}\n\n"
                                    yield "data: [DONE]\n\n"
                                    return
                                elif pending_buf:
                                    flush_chunk = {
                                        "id": completion_id,
                                        "object": "chat.completion.chunk",
                                        "created": created_ts,
                                        "model": model_name,
                                        "choices": [{"index": 0, "delta": {"content": pending_buf}, "finish_reason": None}],
                                    }
                                    yield f"data: {json.dumps(flush_chunk, ensure_ascii=False)}\n\n"

                            end_chunk = {
                                "id": completion_id,
                                "object": "chat.completion.chunk",
                                "created": created_ts,
                                "model": model_name,
                                "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                            }
                            yield f"data: {json.dumps(end_chunk, ensure_ascii=False)}\n\n"
                            yield "data: [DONE]\n\n"
                            return
                        elif etype == "error":
                            err_msg = str(ev.get("message") or "网页端生成失败")
                            err_chunk = {
                                "id": completion_id,
                                "object": "chat.completion.chunk",
                                "created": created_ts,
                                "model": model_name,
                                "choices": [{"index": 0, "delta": {"content": f"\n[WebLLMBridge 错误]: {err_msg}"}, "finish_reason": "stop"}],
                            }
                            yield f"data: {json.dumps(err_chunk, ensure_ascii=False)}\n\n"
                            yield "data: [DONE]\n\n"
                            return
                finally:
                    STATE.active_queues.pop(completion_id, None)

        return StreamingResponse(
            sse_gen(),
            media_type="text/event-stream",
            headers={
                "Cache-Control": "no-cache",
                "Connection": "keep-alive",
                "X-Accel-Buffering": "no",
            },
        )

    # 非流式模式
    async with STATE.request_lock:
        q = asyncio.Queue()
        STATE.active_queues[completion_id] = q
        parts: List[str] = []
        try:
            await _send_to_ext({
                "type": "prompt",
                "request_id": completion_id,
                "prompt": prompt_text,
                "new_chat": force_new_chat,
            })
            t_start = time.time()
            while (time.time() - t_start) < 240.0:
                ev = await asyncio.wait_for(q.get(), timeout=180.0)
                etype = ev.get("type")
                if etype == "delta":
                    parts.append(str(ev.get("text") or ""))
                elif etype == "done":
                    full_from_done = str(ev.get("full_text") or "")
                    final_text = "".join(parts).strip() or full_from_done.strip()
                    p_tok = max(1, len(prompt_text) // 4)
                    c_tok = max(1, len(final_text) // 4)
                    if has_tools:
                        clean_text, parsed_calls = _parse_tool_calls(final_text)
                        if parsed_calls:
                            msg_obj: Dict[str, Any] = {
                                "role": "assistant",
                                "content": clean_text or None,
                                "tool_calls": parsed_calls,
                            }
                            return {
                                "id": completion_id,
                                "object": "chat.completion",
                                "created": created_ts,
                                "model": model_name,
                                "choices": [
                                    {
                                        "index": 0,
                                        "message": msg_obj,
                                        "finish_reason": "tool_calls",
                                    }
                                ],
                                "usage": {
                                    "prompt_tokens": p_tok,
                                    "completion_tokens": c_tok,
                                    "total_tokens": p_tok + c_tok,
                                },
                            }
                    return {
                        "id": completion_id,
                        "object": "chat.completion",
                        "created": created_ts,
                        "model": model_name,
                        "choices": [
                            {
                                "index": 0,
                                "message": {"role": "assistant", "content": final_text},
                                "finish_reason": "stop",
                            }
                        ],
                        "usage": {
                            "prompt_tokens": p_tok,
                            "completion_tokens": c_tok,
                            "total_tokens": p_tok + c_tok,
                        },
                    }
                elif etype == "error":
                    raise HTTPException(status_code=502, detail=str(ev.get("message") or "网页端生成失败"))
            raise HTTPException(status_code=504, detail="等待 Gemini 网页响应超时")
        except asyncio.TimeoutError:
            raise HTTPException(status_code=504, detail="等待 Gemini 网页响应超时")
        finally:
            STATE.active_queues.pop(completion_id, None)


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="127.0.0.1", port=PORT, log_level="info")
