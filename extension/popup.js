const statusPill = document.getElementById("statusPill");
const statusText = document.getElementById("statusText");
const tokenStatus = document.getElementById("tokenStatus");
const reqCount = document.getElementById("reqCount");
const turnCount = document.getElementById("turnCount");
const errBox = document.getElementById("errBox");
const chkClean = document.getElementById("chkClean");
const chkStateless = document.getElementById("chkStateless");
const btnCopy = document.getElementById("btnCopy");
const btnRefresh = document.getElementById("btnRefresh");

function refreshStatus() {
  chrome.runtime.sendMessage({ type: "get_status" }, (res) => {
    if (!res) return;
    statusPill.className = "pill " + (res.connected ? "ok" : "err");
    statusText.textContent = res.connected ? "已连接" : "未连接";
    tokenStatus.textContent = res.tokenReady ? "就绪（免标签）" : "待获取";
    reqCount.textContent = String(res.totalRequests || 0);
    turnCount.textContent = `${res.currentTurns || 0} / ${res.rotateEvery || 15}`;
    chkClean.checked = res.autoCleanHistory !== false;
    chkStateless.checked = Boolean(res.statelessPerTurn);
    if (res.lastError) {
      errBox.style.display = "block";
      errBox.textContent = res.lastError;
    } else {
      errBox.style.display = "none";
    }
  });
}

chkClean.addEventListener("change", () => {
  chrome.runtime.sendMessage({
    type: "set_settings",
    patch: { autoCleanHistory: chkClean.checked },
  });
});

chkStateless.addEventListener("change", () => {
  chrome.runtime.sendMessage({
    type: "set_settings",
    patch: { statelessPerTurn: chkStateless.checked },
  });
});

btnCopy.addEventListener("click", async () => {
  await navigator.clipboard.writeText("http://127.0.0.1:8799/v1");
  btnCopy.textContent = "已复制";
  setTimeout(() => { btnCopy.textContent = "复制 API 地址"; }, 1200);
});

btnRefresh.addEventListener("click", () => {
  btnRefresh.textContent = "刷新中...";
  chrome.runtime.sendMessage({ type: "refresh_tokens" }, () => {
    btnRefresh.textContent = "刷新凭证";
    refreshStatus();
  });
});

refreshStatus();
setInterval(refreshStatus, 2000);
