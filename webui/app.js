// litarr webui — multi-node dashboard over Tailscale HTTP
// Each node runs extensions/node_api.py on NODE_API_PORT (default 8080).

(function () {
  const STATE = {
    nodes: [],        // [{host, port, name, online}]
    active: null,     // currently selected node index
  };

  const $ = (sel) => document.querySelector(sel);
  const $$ = (sel) => Array.from(document.querySelectorAll(sel));

  // ---------- persistence ----------
  function loadNodes() {
    const raw = localStorage.getItem("litarr_nodes");
    if (!raw) return ["100.64.0.2:8080", "100.64.0.3:8080"];
    try { return JSON.parse(raw); } catch { return raw.split(",").map(s => s.trim()).filter(Boolean); }
  }
  function saveNodes(nodes) { localStorage.setItem("litarr_nodes", JSON.stringify(nodes)); }

  // ---------- UI helpers ----------
  function setBadge(online) {
    const b = $("#syncBadge");
    b.textContent = online ? "synced" : "offline";
    b.className = "badge " + (online ? "online" : "offline");
  }

  function showSection(id) {
    $$("section.card").forEach(s => s.classList.add("hidden"));
    $(id).classList.remove("hidden");
  }

  function parseNode(str) {
    str = str.trim();
    if (!str) return null;
    const [host, port = "8080"] = str.split(":");
    return { host, port, name: host, online: false };
  }

  function baseUrl(node) {
    return `http://${node.host}:${node.port}`;
  }

  // ---------- fetch with timeout ----------
  async function api(node, path, method = "GET", body = null) {
    const opts = { method, headers: { "Content-Type": "application/json" } };
    if (body) opts.body = JSON.stringify(body);
    const controller = new AbortController();
    const id = setTimeout(() => controller.abort(), 4000);
    try {
      const res = await fetch(`${baseUrl(node)}${path}`, { ...opts, signal: controller.signal });
      clearTimeout(id);
      const text = await res.text();
      try { return { ok: res.ok, data: JSON.parse(text) }; }
      catch { return { ok: res.ok, data: { raw: text } }; }
    } catch (e) {
      clearTimeout(id);
      return { ok: false, data: { error: e.message } };
    }
  }

  // ---------- node discovery ----------
  async function probeNode(node) {
    const r = await api(node, "/health");
    node.online = r.ok && r.data.ok;
    node.name = r.data && r.data.node ? r.data.node : node.host;
    return node;
  }

  async function refreshAllNodes() {
    STATE.nodes = (STATE.nodes.length ? STATE.nodes : loadNodes()).map(parseNode).filter(Boolean);
    await Promise.all(STATE.nodes.map(probeNode));
    saveNodes(STATE.nodes.map(n => `${n.host}:${n.port}`));
    renderNodeList();
    setBadge(STATE.nodes.some(n => n.online));
    if (!STATE.active && STATE.nodes.length) STATE.active = 0;
    renderActive();
  }

  function renderNodeList() {
    const list = $("#nodeList");
    list.innerHTML = "";
    STATE.nodes.forEach((node, i) => {
      const div = document.createElement("div");
      div.className = "node-item" + (i === STATE.active ? " active" : "") + (node.online ? " online" : " offline");
      div.innerHTML = `
        <strong>${node.name}</strong> <span class="addr">${node.host}:${node.port}</span>
        <span class="dot ${node.online ? 'up' : 'down'}"></span>
      `;
      div.onclick = () => { STATE.active = i; renderActive(); };
      list.appendChild(div);
    });
  }

  function renderActive() {
    renderNodeList();
    const node = STATE.nodes[STATE.active];
    if (!node) {
      $$("section.card").forEach(s => s.classList.add("hidden"));
      $("#nodePicker").classList.remove("hidden");
      return;
    }
    const url = baseUrl(node);
    $("#ovNode").textContent = `${node.name} (${url})`;
    $("#tgNode").textContent = `${node.name} (${url})`;
    $("#dlNode").textContent = `${node.name} (${url})`;
    refreshOverview();
    refreshTg();
    refreshDownloads();
  }

  // ---------- overview ----------
  async function refreshOverview() {
    if (!STATE.active) return;
    const node = STATE.nodes[STATE.active];
    const [man, que] = await Promise.all([
      api(node, "/state/manifest"),
      api(node, "/state/queue"),
    ]);

    const manifestText = man.ok ? (man.data.raw || "") : "";
    const queueText = que.ok ? (que.data.raw || "") : "";

    const manifestLines = manifestText.split("\n").filter(Boolean);
    const queueLines = queueText.split("\n").filter(Boolean);

    $("#manifestView").textContent = manifestText || "(empty)";
    $("#queueView").textContent = queueText || "(empty)";

    $("#statManifest").textContent = manifestLines.length;
    $("#statQueued").textContent = queueLines.length;

    let uploaded = 0, failed = 0;
    for (const line of manifestLines) {
      try {
        const o = JSON.parse(line);
        if (o.state === "uploaded") uploaded++;
        if (o.state === "failed") failed++;
      } catch {}
    }
    $("#statUploaded").textContent = uploaded;
    $("#statFailed").textContent = failed;
  }

  // ---------- telegram ----------
  async function refreshTg() {
    if (!STATE.active) return;
    const node = STATE.nodes[STATE.active];
    const [fail] = await Promise.all([api(node, "/state/fail")]);
    const failText = fail.ok ? (fail.data.raw || "") : "";
    $("#failView").textContent = failText || "(empty)";

    const cfg = await api(node, "/state/config");
    if (cfg.ok && cfg.data) {
      const hasToken = Boolean(cfg.data.telegram_bot_token || localStorage.getItem("tg_bot_token"));
      $("#tgToken").textContent = hasToken ? "set" : "not set";
      $("#tgChat").textContent = cfg.data.telegram_chat_id || "-";
    }
  }

  async function sendTgMessage() {
    const input = $("#tgMessage");
    const text = input.value.trim();
    if (!text) return;
    if (!STATE.active) return;
    const node = STATE.nodes[STATE.active];
    // notify endpoint not yet on node_api; tell user to wire it
    input.value = "";
    alert("Telegram send not yet exposed on node_api. Add /command/notify to extensions/node_api.py if you want remote send.");
  }

  // ---------- downloads (per-item) ----------
  async function refreshDownloads() {
    if (!STATE.active) return;
    const node = STATE.nodes[STATE.active];
    const [man, que] = await Promise.all([
      api(node, "/state/manifest"),
      api(node, "/state/queue"),
    ]);

    const manifestText = man.ok ? (man.data.raw || "") : "";
    const queueText = que.ok ? (que.data.raw || "") : "";

    const container = $("#downloadList");
    container.innerHTML = "";

    const manifestLines = manifestText.split("\n").filter(Boolean);
    const queueLines = queueText.split("\n").filter(Boolean);

    const stateByUrl = {};
    for (const line of manifestLines) {
      try {
        const o = JSON.parse(line);
        if (o.url) stateByUrl[o.url] = o.state;
      } catch {}
    }

    if (queueLines.length === 0 && manifestLines.length === 0) {
      container.innerHTML = '<div class="download-item"><div class="meta">No items.</div></div>';
      return;
    }

    for (const url of queueLines) {
      const item = document.createElement("div");
      item.className = "download-item";
      const state = stateByUrl[url] || "queued";
      item.innerHTML = `
        <div class="meta">
          <div style="font-weight:600">${escapeHtml(url)}</div>
          <div class="part">state: ${state}</div>
        </div>
        <div style="display:flex;gap:0.5rem;">
          ${state !== "uploading" ? `<button onclick="itemAction('claim_task','${escapeHtmlAttr(url)}')">Claim</button>` : ""}
          ${(state === "downloaded" || state === "uploading") ? `<button onclick="itemAction('upload','${escapeHtmlAttr(url)}')">Upload</button>` : ""}
          <button onclick="itemAction('cleanup','${escapeHtmlAttr(url)}')">Cleanup</button>
        </div>
      `;
      container.appendChild(item);
    }

    for (const line of manifestLines) {
      try {
        const o = JSON.parse(line);
        if (!o.url || queueLines.includes(o.url)) continue;
        const item = document.createElement("div");
        item.className = "download-item";
        item.innerHTML = `
          <div class="meta">
            <div style="font-weight:600">${escapeHtml(o.url)}</div>
            <div class="part">${o.state} · part ${o.part || "-"} · msg ${o.message_id || "-"}</div>
          </div>
          <button onclick="itemAction('sync_state','${escapeHtmlAttr(o.url)}')">Sync</button>
        `;
        container.appendChild(item);
      } catch {}
    }
  }

  async function itemAction(cmd, url) {
    if (!STATE.active) return;
    const node = STATE.nodes[STATE.active];
    const r = await api(node, `/command/${cmd}`, "POST", { url });
    alert(`${cmd} for ${url}:\n${JSON.stringify(r.data, null, 2)}`);
    if (r.ok) {
      refreshOverview();
      refreshDownloads();
    }
  }

  function escapeHtml(t) { return String(t).replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]); }
  function escapeHtmlAttr(t) { return String(t).replace(/"/g, "&quot;"); }

  // ---------- commands ----------
  async function runCmd(cmd) {
    if (!STATE.active) return;
    const node = STATE.nodes[STATE.active];
    const btn = $$("button").find(b => b.textContent.toLowerCase().includes(cmd.replace(/_/g, " ")));
    const original = btn ? btn.textContent : "";
    if (btn) btn.textContent = "running…";
    const r = await api(node, `/command/${cmd}`, "POST");
    if (btn) btn.textContent = original;
    alert(`${cmd}:\n${JSON.stringify(r.data, null, 2)}`);
    if (r.ok) {
      refreshOverview();
      refreshDownloads();
    }
  }

  // ---------- setup ----------
  function init() {
    const input = $("#nodeInputs");
    input.value = loadNodes().join(", ");
    $("#applyNodes").onclick = () => {
      STATE.nodes = input.value.split(",").map(parseNode).filter(Boolean);
      saveNodes(STATE.nodes.map(n => `${n.host}:${n.port}`));
      refreshAllNodes();
    };

    const params = new URLSearchParams(location.search);
    if (params.get("node")) {
      STATE.nodes = [parseNode(params.get("node"))];
      input.value = STATE.nodes[0].host + ":" + STATE.nodes[0].port;
    }

    refreshAllNodes();
    setInterval(refreshAllNodes, 30000);
  }

  document.addEventListener("DOMContentLoaded", init);
})();
