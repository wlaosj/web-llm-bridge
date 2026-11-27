const WS_URL = "ws://127.0.0.1:8799/ws/ext";
const EXT_VERSION = "0.3.0";
const TOKEN_TTL_MS = 20 * 60 * 1000;
const ROTATE_EVERY = 15;

let ws = null;
let isConnected = false;
let reconnectTimer = null;
let pingTimer = null;
let totalRequests = 0;
let lastError = "";
let activeAbortController = null;

// 缓存从 https://gemini.google.com/app 提取的会话凭证（复用真实 Chrome Cookie，无需打开标签页）
let cachedTokens = null; // { snlm0e, bl, sid, fetchedAt }
let reqCounter = Math.floor(Math.random() * 800000) + 100000;

// 滚动单会话上下文（持久化到 storage.local，重启扩展/休眠唤醒后仍锁定同一条会话）
let rollingCtx = { cid: "", rid: "", rcid: "", turns: 0 };
let rollingLoaded = false;

async function loadRollingCtx() {
  if (rollingLoaded) return rollingCtx;
  const res = await chrome.storage.local.get({
    rollingCtx: { cid: "", rid: "", rcid: "", turns: 0 },
  });
  if (res.rollingCtx && typeof res.rollingCtx === "object") {
    rollingCtx = {
      cid: String(res.rollingCtx.cid || ""),
      rid: String(res.rollingCtx.rid || ""),
      rcid: String(res.rollingCtx.rcid || ""),
      turns: Number(res.rollingCtx.turns || 0),
    };
  }
  rollingLoaded = true;
  return rollingCtx;
}

async function saveRollingCtx() {
  rollingLoaded = true;
  await chrome.storage.local.set({ rollingCtx });
}

async function getSettings() {
  return await chrome.storage.local.get({
    autoCleanHistory: true,
    statelessPerTurn: false,
  });
}

function sendWs(obj) {
  if (ws && ws.readyState === WebSocket.OPEN) {
    ws.send(JSON.stringify(obj));
  }
}

function pushHello() {
  sendWs({
    type: "hello",
    version: EXT_VERSION,
    mode: "direct_rpc",
    gemini_tabs: cachedTokens ? 1 : 0,
    token_ready: Boolean(cachedTokens),
  });
}

async function fetchSessionTokens(force = false) {
  if (
    !force &&
    cachedTokens &&
    Date.now() - cachedTokens.fetchedAt < TOKEN_TTL_MS
  ) {
    return cachedTokens;
  }

  const resp = await fetch("https://gemini.google.com/app", {
    method: "GET",
    credentials: "include",
    cache: "no-store",
  });
  if (!resp.ok) {
    throw new Error(`获取 Gemini 会话页失败 (HTTP ${resp.status})`);
  }
  const html = await resp.text();

  const snlm0eMatch = html.match(/"SNlM0e":"([^"]+)"/);
  if (!snlm0eMatch) {
    cachedTokens = null;
    throw new Error("未检测到 Gemini 登录态（缺少 SNlM0e），请先在 Chrome 登录 gemini.google.com");
  }
  const blMatch = html.match(/"cfb2h":"([^"]+)"/);
  const sidMatch = html.match(/"FdrFJe":"([^"]+)"/);
  const plan = /\bULTRA\b/i.test(html) ? "ULTRA" : (/\bADVANCED\b|\bPRO\b/i.test(html) ? "PRO" : "GEMINI");

  cachedTokens = {
    snlm0e: snlm0eMatch[1],
    bl: blMatch ? blMatch[1] : "boq_assistant-bard-web-server_20260101.00_p0",
    sid: sidMatch ? sidMatch[1] : "",
    plan,
    fetchedAt: Date.now(),
  };
  pushHello();
  return cachedTokens;
}

function findFieldDeep(obj, key) {
  if (!obj || typeof obj !== "object") return undefined;
  if (Object.prototype.hasOwnProperty.call(obj, key) && obj[key] !== undefined && obj[key] !== null) {
    return obj[key];
  }
  if (Array.isArray(obj)) {
    for (const item of obj) {
      const found = findFieldDeep(item, key);
      if (found !== undefined) return found;
    }
  } else {
    for (const v of Object.values(obj)) {
      const found = findFieldDeep(v, key);
      if (found !== undefined) return found;
    }
  }
  return undefined;
}

let cachedGraphqlXsrf = null; // { token, fetchedAt }

async function fetchGraphqlXsrfToken(force = false) {
  if (!force && cachedGraphqlXsrf && Date.now() - cachedGraphqlXsrf.fetchedAt < TOKEN_TTL_MS) {
    return cachedGraphqlXsrf.token;
  }
  const r = await fetch("https://gemini.google.com/_/BardChatUi/graphql/xsrfToken", {
    method: "GET",
    credentials: "include",
    headers: { Accept: "text/plain" },
  });
  if (!r.ok) {
    throw new Error(`获取 GraphQL XSRF 令牌失败 (HTTP ${r.status})`);
  }
  const token = (await r.text()).trim();
  if (!token) {
    throw new Error("Gemini 未返回有效 GraphQL XSRF 令牌");
  }
  cachedGraphqlXsrf = { token, fetchedAt: Date.now() };
  return token;
}

function extractJsonCandidates(rawText) {
  const cleaned = rawText.replace(/^\)\]\}'\s*/, "").trim();
  const objs = [];
  try {
    objs.push(JSON.parse(cleaned));
    return objs;
  } catch {}
  for (const line of cleaned.split(/\r?\n/)) {
    const t = line.trim();
    if (!t.startsWith("{") && !t.startsWith("[")) continue;
    try {
      objs.push(JSON.parse(t));
    } catch {}
  }
  return objs;
}

async function fetchUsageData() {
  const tokens = await fetchSessionTokens(false);
  const querySigs = [
    "2/oee4e7iJB+YlSRDtGuxpv36rfWVddgii370z2JvCuVM=", // UsagePageQuery
    "2/zVD7SCWMtztY2bUcQjS0lbVG6hHjwQA/Z1rS9LvrnY4=", // UsagePageRefetchQuery
  ];

  let lastRawSnippet = "";
  let pools = null;
  let foundJson = null;

  const queryVariables = {
    g1Request: {},
    workspaceRequest: {
      recommendationsForSurfaceRequests: [
        {
          recommendationSurface: {
            rpOnramp: "GEMINI_CHAT_USAGE_LIMITS_UPSELL",
            version: "1",
          },
          maxRecommendationCount: 1,
        },
      ],
    },
  };

  for (const querySig of querySigs) {
    const qs = new URLSearchParams({
      query_signature: querySig,
      variables: JSON.stringify(queryVariables),
    });
    const getUrl = `https://gemini.google.com/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?${qs.toString()}`;

    let resp = await fetch(getUrl, {
      method: "GET",
      credentials: "include",
      headers: { Accept: "application/json" },
    });

    if (!resp.ok) {
      const xsrf = await fetchGraphqlXsrfToken(true);
      resp = await fetch("https://gemini.google.com/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery", {
        method: "POST",
        credentials: "include",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          "X-Framework-XSRF-Token": xsrf,
        },
        body: JSON.stringify({ querySignature: querySig, variables: queryVariables }),
      });
    }

    const rawText = await resp.text();
    lastRawSnippet = `HTTP ${resp.status}: ${rawText.slice(0, 320)}`;
    if (!resp.ok) continue;

    const candidates = extractJsonCandidates(rawText);
    for (const obj of candidates) {
      const p = findFieldDeep(obj, "pools");
      if (Array.isArray(p) && p.length > 0) {
        pools = p;
        foundJson = obj;
        break;
      }
    }
    if (pools) break;
  }

  if (!Array.isArray(pools) || pools.length === 0) {
    throw new Error(`Gemini 用量响应中未包含 pools 数据 (${lastRawSnippet})`);
  }

  const fiveHour = pools.find((p) => p && p.poolType === "GXU_FIVE_HOURLY");
  const weekly = pools.find((p) => p && p.poolType === "GXU_WEEKLY");
  const rawTier = String(findFieldDeep(foundJson, "subscriptionTier") || tokens.plan || "GEMINI");
  const plan = /ULTRA/i.test(rawTier) ? "ULTRA" : (/PRO|ADVANCED/i.test(rawTier) ? "PRO" : (tokens.plan || "GEMINI"));

  const parsePool = (p) => {
    if (!p || typeof p.percentageUsed !== "number") return null;
    const pct = Math.max(0, Math.min(100, Math.round(p.percentageUsed * 100)));
    const iso = p.gxu && p.gxu.windowRefreshesAt ? String(p.gxu.windowRefreshesAt) : "";
    const ms = iso ? Date.parse(iso) : NaN;
    return {
      used_pct: pct,
      remaining_pct: Math.max(0, 100 - pct),
      reset_ts: Number.isFinite(ms) ? Math.floor(ms / 1000) : 0,
    };
  };

  const cur = parsePool(fiveHour);
  const wk = parsePool(weekly);

  const result = {
    plan,
    used_pct: cur ? cur.used_pct : 0,
    remaining_pct: cur ? cur.remaining_pct : 100,
    reset_ts: cur ? cur.reset_ts : 0,
    weekly_used_pct: wk ? wk.used_pct : null,
    weekly_remaining_pct: wk ? wk.remaining_pct : null,
    weekly_reset_ts: wk ? wk.reset_ts : null,
    updated_at: Math.floor(Date.now() / 1000),
  };
  sendWs({ type: "usage_update", data: result });
  return result;
}

async function deleteConversationQuietly(cid, tokens) {
  if (!cid || !tokens || !tokens.snlm0e) return false;
  try {
    reqCounter += 100000;
    const params = new URLSearchParams({
      rpcids: "GzXR5e",
      "source-path": "/app",
      bl: tokens.bl,
      _reqid: String(reqCounter),
      rt: "c",
    });
    if (tokens.sid) params.set("f.sid", tokens.sid);

    const fReq = JSON.stringify([
      [["GzXR5e", JSON.stringify([cid]), null, "generic"]],
    ]);
    const body = new URLSearchParams({
      "f.req": fReq,
      at: tokens.snlm0e,
    });

    const resp = await fetch(
      `https://gemini.google.com/_/BardChatUi/data/batchexecute?${params.toString()}`,
      {
        method: "POST",
        credentials: "include",
        headers: {
          "Content-Type": "application/x-www-form-urlencoded;charset=UTF-8",
          "X-Same-Domain": "1",
        },
        body: body.toString(),
      }
    );
    return resp.ok;
  } catch {
    return false;
  }
}

function extractFrameUpdate(line) {
  const trimmed = line.trim();
  if (!trimmed.startsWith("[")) return null;
  let outer;
  try {
    outer = JSON.parse(trimmed);
  } catch {
    return null;
  }
  if (!Array.isArray(outer)) return null;

  for (const item of outer) {
    if (!Array.isArray(item) || item[0] !== "wrb.fr" || typeof item[2] !== "string") {
      continue;
    }
    let inner;
    try {
      inner = JSON.parse(item[2]);
    } catch {
      continue;
    }
    if (!Array.isArray(inner)) continue;

    const meta = Array.isArray(inner[1]) ? inner[1] : [];
    const cid = typeof meta[0] === "string" ? meta[0] : "";
    const rid = typeof meta[1] === "string" ? meta[1] : "";
    const candidates = Array.isArray(inner[4]) ? inner[4] : [];
    if (candidates.length === 0) continue;

    const first = candidates[0];
    if (!Array.isArray(first)) continue;
    const rcid = typeof first[0] === "string" ? first[0] : "";
    const textArr = Array.isArray(first[1]) ? first[1] : [];
    const text = typeof textArr[0] === "string" ? textArr[0] : "";

    if (text || cid || rid || rcid) {
      return { text, cid, rid, rcid };
    }
  }
  return null;
}

async function uploadImageToGemini(img, signal) {
  const b64 = String((img && img.data) || "");
  if (!b64) {
    throw new Error("图片数据为空");
  }
  const mimeType = String((img && img.mime_type) || "image/png");
  const filename = String((img && img.filename) || "image.png");
  const binStr = atob(b64);
  const bytes = new Uint8Array(binStr.length);
  for (let i = 0; i < binStr.length; i++) {
    bytes[i] = binStr.charCodeAt(i);
  }
  const blob = new Blob([bytes], { type: mimeType });
  const form = new FormData();
  form.append("file", blob, filename);

  const resp = await fetch("https://content-push.googleapis.com/upload", {
    method: "POST",
    credentials: "include",
    headers: {
      "Push-ID": "feeds/mcudyrk2a4khkz",
    },
    body: form,
    signal,
  });
  if (!resp.ok) {
    const errText = await resp.text().catch(() => "");
    throw new Error(`图片上传失败 (HTTP ${resp.status}) ${errText.slice(0, 120)}`);
  }
  const uploadPath = (await resp.text()).trim();
  if (!uploadPath) {
    throw new Error("图片上传返回路径为空");
  }
  return [[uploadPath, 1], filename];
}

async function runDirectStream(requestId, promptText, newChat, retried = false, images = []) {
  if (activeAbortController) {
    try {
      activeAbortController.abort();
    } catch {}
  }
  const controller = new AbortController();
  activeAbortController = controller;

  await loadRollingCtx();
  const settings = await getSettings();
  const tokens = await fetchSessionTokens(retried);

  const shouldReset =
    Boolean(newChat) ||
    Boolean(settings.statelessPerTurn) ||
    rollingCtx.turns >= ROTATE_EVERY;

  if (shouldReset) {
    // 轮换或开启新会话前，先删除旧的桥接会话，确保左侧历史列表始终最多只保留 1 条
    if (settings.autoCleanHistory && rollingCtx.cid) {
      await deleteConversationQuietly(rollingCtx.cid, tokens);
    }
    rollingCtx = { cid: "", rid: "", rcid: "", turns: 0 };
    await saveRollingCtx();
  }

  let uploadedAttachments = null;
  if (Array.isArray(images) && images.length > 0) {
    uploadedAttachments = [];
    for (const img of images) {
      const ref = await uploadImageToGemini(img, controller.signal);
      uploadedAttachments.push(ref);
    }
  }

  reqCounter += 100000;
  const params = new URLSearchParams({
    bl: tokens.bl,
    _reqid: String(reqCounter),
    rt: "c",
  });
  if (tokens.sid) params.set("f.sid", tokens.sid);

  const messagePayload = uploadedAttachments
    ? [promptText, 0, null, uploadedAttachments]
    : [promptText];
  const innerPayload = JSON.stringify([
    messagePayload,
    null,
    [rollingCtx.cid || "", rollingCtx.rid || "", rollingCtx.rcid || ""],
  ]);
  const fReq = JSON.stringify([null, innerPayload]);
  const body = new URLSearchParams({
    "f.req": fReq,
    at: tokens.snlm0e,
  });

  const url = `https://gemini.google.com/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate?${params.toString()}`;

  const resp = await fetch(url, {
    method: "POST",
    credentials: "include",
    headers: {
      "Content-Type": "application/x-www-form-urlencoded;charset=UTF-8",
      "X-Same-Domain": "1",
    },
    body: body.toString(),
    signal: controller.signal,
  });

  if ((resp.status === 401 || resp.status === 403 || resp.status === 400) && !retried) {
    cachedTokens = null;
    return await runDirectStream(requestId, promptText, true, true, images);
  }
  if (!resp.ok || !resp.body) {
    throw new Error(`Gemini StreamGenerate 请求失败 (HTTP ${resp.status})`);
  }

  const reader = resp.body.getReader();
  const decoder = new TextDecoder("utf-8");
  let buffer = "";
  let lastSentText = "";
  let latestCid = rollingCtx.cid;
  let latestRid = rollingCtx.rid;
  let latestRcid = rollingCtx.rcid;

  const stripGeminiInternalArtifacts = (raw) => {
    if (!raw) return "";
    return raw
      .replace(/\n*https?:\/\/googleusercontent\.com\/(?:lmdx_content|immersive_entry_chip|youtube_content|image_generation_content)\/[^\s)\]]*/gi, "")
      .replace(/\n{3,}/g, "\n\n")
      .trimEnd();
  };

  const processLine = (line) => {
    const upd = extractFrameUpdate(line);
    if (!upd) return;
    if (upd.cid) latestCid = upd.cid;
    if (upd.rid) latestRid = upd.rid;
    if (upd.rcid) latestRcid = upd.rcid;

    const cur = stripGeminiInternalArtifacts(upd.text || "");
    if (!cur || cur === lastSentText) return;

    if (cur.startsWith(lastSentText)) {
      const delta = cur.slice(lastSentText.length);
      if (delta) {
        sendWs({ type: "delta", request_id: requestId, text: delta });
      }
      lastSentText = cur;
    } else if (cur.length > lastSentText.length) {
      let emitFrom = lastSentText.length;
      const searchStart = Math.max(0, lastSentText.length - 48);
      for (const anchorLen of [16, 10, 6, 3]) {
        if (lastSentText.length < anchorLen) continue;
        const tail = lastSentText.slice(-anchorLen);
        const idx = cur.indexOf(tail, searchStart);
        if (idx !== -1) {
          emitFrom = idx + anchorLen;
          break;
        }
      }
      if (emitFrom < cur.length) {
        sendWs({ type: "delta", request_id: requestId, text: cur.slice(emitFrom) });
      }
      lastSentText = cur;
    }
  };

  while (true) {
    const { value, done } = await reader.read();
    if (done) break;
    buffer += decoder.decode(value, { stream: true });
    let nlIdx = buffer.indexOf("\n");
    while (nlIdx !== -1) {
      const line = buffer.slice(0, nlIdx);
      buffer = buffer.slice(nlIdx + 1);
      processLine(line);
      nlIdx = buffer.indexOf("\n");
    }
  }
  buffer += decoder.decode();
  if (buffer.trim()) {
    for (const line of buffer.split("\n")) {
      processLine(line);
    }
  }

  if (!lastSentText) {
    if (!retried) {
      cachedTokens = null;
      return await runDirectStream(requestId, promptText, true, true);
    }
    throw new Error("Gemini 接口未返回有效文本，可能登录态已过期，请在 Chrome 打开一次 gemini.google.com 确认登录");
  }

  sendWs({
    type: "done",
    request_id: requestId,
    full_text: lastSentText,
  });

  // 维护滚动会话（持久化）或单轮即焚清理
  if (settings.statelessPerTurn) {
    if (settings.autoCleanHistory && latestCid) {
      await deleteConversationQuietly(latestCid, tokens);
    }
    rollingCtx = { cid: "", rid: "", rcid: "", turns: 0 };
  } else {
    rollingCtx = {
      cid: latestCid,
      rid: latestRid,
      rcid: latestRcid,
      turns: rollingCtx.turns + 1,
    };
  }
  await saveRollingCtx();
  // 每轮对话结束后后台静默刷新一次额度，保证菜单栏实时同步
  fetchUsageData().catch(() => {});
}

function scheduleReconnect() {
  if (reconnectTimer) return;
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    connectWs();
  }, 3000);
}

function connectWs() {
  if (ws && (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)) {
    return;
  }
  try {
    ws = new WebSocket(WS_URL);
  } catch (e) {
    lastError = String(e);
    scheduleReconnect();
    return;
  }

  ws.onopen = async () => {
    isConnected = true;
    lastError = "";
    try {
      await fetchSessionTokens(false);
      fetchUsageData().catch(() => {});
    } catch (e) {
      lastError = String(e.message || e);
    }
    pushHello();
    if (pingTimer) clearInterval(pingTimer);
    pingTimer = setInterval(() => {
      sendWs({ type: "ping", ts: Date.now() });
    }, 20000);
  };

  ws.onmessage = async (event) => {
    let msg;
    try {
      msg = JSON.parse(event.data);
    } catch {
      return;
    }

    if (msg.type === "prompt") {
      totalRequests += 1;
      lastError = "";
      try {
        await runDirectStream(
          msg.request_id,
          msg.prompt,
          Boolean(msg.new_chat),
          false,
          Array.isArray(msg.images) ? msg.images : []
        );
      } catch (err) {
        if (err && err.name === "AbortError") {
          return;
        }
        lastError = String((err && err.message) || err || "Gemini 接口调用异常");
        sendWs({
          type: "error",
          request_id: msg.request_id,
          message: lastError,
        });
      } finally {
        activeAbortController = null;
      }
    } else if (msg.type === "abort") {
      if (activeAbortController) {
        try {
          activeAbortController.abort();
        } catch {}
        activeAbortController = null;
      }
    } else if (msg.type === "fetch_usage") {
      fetchUsageData(msg.opts || {})
        .then((data) => {
          sendWs({ type: "usage_result", request_id: msg.request_id, data });
        })
        .catch((err) => {
          sendWs({
            type: "usage_result",
            request_id: msg.request_id,
            error: String((err && err.message) || err || "获取用量失败"),
          });
        });
    }
  };

  ws.onclose = () => {
    isConnected = false;
    if (pingTimer) {
      clearInterval(pingTimer);
      pingTimer = null;
    }
    ws = null;
    scheduleReconnect();
  };

  ws.onerror = () => {
    isConnected = false;
  };
}

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  if (!msg || !msg.type) return;

  if (msg.type === "get_status") {
    Promise.all([getSettings(), loadRollingCtx()]).then(([settings]) => {
      sendResponse({
        connected: isConnected,
        tokenReady: Boolean(cachedTokens),
        totalRequests,
        currentTurns: rollingCtx.turns,
        rotateEvery: ROTATE_EVERY,
        lastError,
        autoCleanHistory: Boolean(settings.autoCleanHistory),
        statelessPerTurn: Boolean(settings.statelessPerTurn),
      });
    });
    return true;
  }

  if (msg.type === "set_settings") {
    chrome.storage.local.set(msg.patch || {}).then(() => sendResponse({ ok: true }));
    return true;
  }

  if (msg.type === "refresh_tokens") {
    fetchSessionTokens(true)
      .then(() => {
        lastError = "";
        sendResponse({ ok: true });
      })
      .catch((e) => {
        lastError = String((e && e.message) || e);
        sendResponse({ ok: false, error: lastError });
      });
    return true;
  }

  if (msg.type === "reconnect") {
    connectWs();
    sendResponse({ ok: true });
  }
});

chrome.alarms.create("ws-keepalive", { periodInMinutes: 0.4 });
chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === "ws-keepalive") {
    if (!isConnected) {
      connectWs();
    } else {
      sendWs({ type: "ping", ts: Date.now() });
    }
  }
});

chrome.runtime.onStartup.addListener(connectWs);
chrome.runtime.onInstalled.addListener(connectWs);
connectWs();
