(function () {
  const statusEl = document.getElementById("status");
  const authView = document.getElementById("auth-view");
  const sessionView = document.getElementById("session-view");
  const authForm = document.getElementById("auth-form");
  const tokenInput = document.getElementById("token-input");
  const authError = document.getElementById("auth-error");
  const transcriptEl = document.getElementById("transcript");

  function setStatus(text) {
    if (statusEl) statusEl.textContent = text;
  }

  function showError(msg) {
    if (!authError) return;
    authError.textContent = msg;
    authError.hidden = !msg;
  }

  function connectWs() {
    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    const ws = new WebSocket(proto + "//" + location.host + "/ws");
    ws.addEventListener("open", function () {
      setStatus("Connected");
      if (authView) authView.hidden = true;
      if (sessionView) sessionView.hidden = false;
    });
    ws.addEventListener("close", function () {
      setStatus("Disconnected");
    });
    ws.addEventListener("message", function (ev) {
      try {
        const msg = JSON.parse(ev.data);
        if (msg.type === "snapshot" && transcriptEl) {
          transcriptEl.textContent = "Session connected (seq " + (msg.seq || 0) + ")";
        }
      } catch (_) {}
    });
  }

  async function authenticate(token) {
    const resp = await fetch("/api/auth", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: token })
    });
    if (!resp.ok) {
      showError("Invalid token");
      return false;
    }
    showError("");
    connectWs();
    return true;
  }

  async function init() {
    if ("serviceWorker" in navigator) {
      navigator.serviceWorker.register("/sw.js").catch(function () {});
    }
    const hash = location.hash || "";
    if (hash.startsWith("#token=")) {
      const token = decodeURIComponent(hash.slice("#token=".length));
      history.replaceState(null, "", location.pathname + location.search);
      if (token) {
        await authenticate(token);
        return;
      }
    }
    const check = await fetch("/api/auth/check");
    if (check.ok) {
      connectWs();
    }
  }

  if (authForm) {
    authForm.addEventListener("submit", function (ev) {
      ev.preventDefault();
      if (tokenInput && tokenInput.value) {
        authenticate(tokenInput.value.trim());
      }
    });
  }

  init();
})();
