// Web approval dialog: polls the same-origin file-broker routes and resolves one pending request.
// Preview text is inserted with textContent only; tool output/descriptors never become HTML.
(function () {
  "use strict";
  let box = null;
  let busy = false;
  const WIDTH = "min(640px, calc(100vw - 32px))";

  function closeBox() {
    if (box && box.parentNode) box.parentNode.removeChild(box);
    box = null;
  }

  function mk(tag, text, style) {
    const el = document.createElement(tag);
    if (text != null) el.textContent = text;
    if (style) el.style.cssText = style;
    return el;
  }

  async function decide(id, decision, statusEl) {
    statusEl.textContent = "Sending " + decision + "...";
    try {
      const res = await fetch("/api/approvals/" + encodeURIComponent(id) + "/decision", {
        method: "POST",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ decision, reason: "answer from the web approval dialog" }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || data.ok === false) {
        statusEl.textContent = data.error || ("Could not resolve approval (HTTP " + res.status + ")");
        return;
      }
      if (box && box.dataset.id === id) closeBox();
    } catch (e) {
      statusEl.textContent = "Network error while resolving approval.";
    }
  }

  function show(ap) {
    closeBox();
    box = mk("div", null, "position:fixed;inset:0;z-index:100000;display:flex;align-items:center;justify-content:center;background:rgba(0,0,0,.45);padding:16px;");
    box.dataset.id = ap.id;
    box.setAttribute("role", "dialog");
    box.setAttribute("aria-modal", "true");
    box.setAttribute("aria-label", "Tool approval request");
    const card = mk("div", null, "width:" + WIDTH + ";max-height:80vh;overflow:auto;background:var(--bg,#fff);color:var(--text,inherit);border:1px solid var(--line,#8884);border-radius:12px;padding:18px;box-shadow:0 18px 50px rgba(0,0,0,.35);font:14px/1.45 system-ui,sans-serif;");
    card.append(mk("h2", "Approval required", "margin:0 0 6px;font-size:17px;"));
    card.append(mk("div", "The agent wants to run " + ap.tool + " (agent " + (ap.agent || "default") + ", session " + (ap.session || "?") + ").", "margin:0 0 10px;opacity:.85;"));
    card.append(mk("pre", ap.preview || "{}", "white-space:pre-wrap;word-break:break-word;background:rgba(127,127,127,.12);padding:10px;border-radius:8px;max-height:220px;overflow:auto;font:12px/1.4 ui-monospace,monospace;"));
    const status = mk("div", "", "min-height:1.3em;margin:8px 0;color:#b45309;font-size:12px;");
    card.append(status);
    const row = mk("div", null, "display:flex;gap:8px;justify-content:flex-end;flex-wrap:wrap;");
    const deny = mk("button", "Deny", "padding:8px 14px;border-radius:8px;border:1px solid #8886;background:transparent;color:inherit;cursor:pointer;");
    deny.type = "button";
    deny.addEventListener("click", () => decide(ap.id, "deny", status));
    const approve = mk("button", "Approve once", "padding:8px 14px;border-radius:8px;border:0;background:#2563eb;color:#fff;cursor:pointer;font-weight:600;");
    approve.type = "button";
    approve.addEventListener("click", () => decide(ap.id, "approve", status));
    row.append(deny, approve);
    card.append(row);
    box.append(card);
    document.body.append(box);
  }

  async function poll() {
    if (busy || document.visibilityState === "hidden") return;
    busy = true;
    try {
      const sid = location.hash ? location.hash.slice(1) : "";
      const params = new URLSearchParams();
      if (sid) params.set("session", sid);
      params.set("status", "pending");
      const res = await fetch("/api/approvals?" + params.toString(), { credentials: "same-origin" });
      if (res.ok) {
        const data = await res.json();
        const list = Array.isArray(data.approvals) ? data.approvals : [];
        if (list.length === 0) closeBox();
        else if (!box || box.dataset.id !== list[0].id) show(list[0]);
      }
    } catch (_) {
      // The dialog is best-effort polling; the agent enforces expiry and denial on its side.
    }
    busy = false;
  }

  setInterval(poll, 1000);
  document.addEventListener("visibilitychange", poll);
  window.addEventListener("hashchange", poll);
  poll();
})();
