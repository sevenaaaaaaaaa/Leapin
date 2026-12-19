(() => {
  const params = new URLSearchParams(location.search);
  const urlToken = params.get("token");
  if (urlToken) {
    sessionStorage.setItem("leapin_token", urlToken);
    history.replaceState(null, "", location.pathname);
  }
  const TOKEN = sessionStorage.getItem("leapin_token") || "";

  const state = {
    view: "starfield",
    status: {},
    profile: null,
    policies: [],
    nodes: [],
    conns: [],
    captures: [],
    pairing: null,
    particles: [],
    yaw: 0,
    pitch: 0.22,
    dragging: false,
    lastX: 0,
    lastY: 0,
    planetHitboxes: [],
  };

  // Theme init
  const savedTheme = localStorage.getItem("leapin_theme") ||
    (window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light");
  document.documentElement.dataset.theme = savedTheme;

  function toast(msg) {
    const el = document.getElementById("toast");
    el.textContent = msg;
    el.classList.remove("hidden");
    clearTimeout(toast._t);
    toast._t = setTimeout(() => el.classList.add("hidden"), 2600);
  }

  async function api(path, opts = {}) {
    const headers = Object.assign({ "Authorization": "Bearer " + TOKEN }, opts.headers || {});
    if (opts.body && typeof opts.body !== "string") {
      headers["Content-Type"] = "application/json";
      opts.body = JSON.stringify(opts.body);
    }
    const res = await fetch(path, Object.assign({}, opts, { headers }));
    const ct = res.headers.get("content-type") || "";
    const data = ct.includes("application/json") ? await res.json() : await res.text();
    if (!res.ok) {
      throw new Error((data && data.error && data.error.message) || ("HTTP " + res.status));
    }
    return data;
  }

  function fmtBytes(n) {
    n = Number(n || 0);
    if (n < 1024) return n + " B";
    if (n < 1048576) return (n / 1024).toFixed(1) + " KB";
    if (n < 1073741824) return (n / 1048576).toFixed(2) + " MB";
    return (n / 1073741824).toFixed(2) + " GB";
  }

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, c => ({
      "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"
    }[c]));
  }

  const TITLES = {
    starfield: ["星域", "One leap. No detour."],
    leapin: ["Leapin · 体验", "线路、策略与分流规则"],
    purify: ["净化 · 护盾", "广告拦截与隐私加密 DNS"],
    fuse: ["融合 · 内网", "回家、公司内网与本机工具"],
    activity: ["网络活动 & 抓包", "实时连接流与脱敏 HAR"],
    diagnose: ["为什么 · 排障", "路由决策、DNS 追踪与代理探针"],
    settings: ["设置 & 配对", "端口、自启与移动端控制面"],
  };

  function switchView(v) {
    state.view = v;
    document.querySelectorAll(".nav-item").forEach(b => b.classList.toggle("active", b.dataset.view === v));
    document.querySelectorAll(".view").forEach(s => s.classList.toggle("active", s.id === "view-" + v));
    const [t, q] = TITLES[v] || ["Leapin", ""];
    document.getElementById("page-title").textContent = t;
    document.getElementById("page-quote").textContent = q;
    if (v === "activity") refreshActivity();
    if (v === "fuse") refreshTools();
    if (v === "settings") { refreshPairing(); refreshLogs(); }
    if (v === "starfield") resizeCanvas();
  }

  document.querySelectorAll(".nav-item").forEach(b => b.addEventListener("click", () => switchView(b.dataset.view)));
  document.getElementById("btn-home").addEventListener("click", () => switchView("starfield"));
  document.getElementById("btn-theme").addEventListener("click", () => {
    const next = document.documentElement.dataset.theme === "dark" ? "light" : "dark";
    document.documentElement.dataset.theme = next;
    localStorage.setItem("leapin_theme", next);
  });

  // Topbar actions
  document.getElementById("btn-sysproxy").addEventListener("click", async () => {
    try {
      const target = !state.status.systemProxyActive;
      await api("/api/sysproxy", { method: "POST", body: { enabled: target } });
      await refreshAll();
      toast(target ? "Windows 系统代理已开启" : "Windows 系统代理已关闭");
    } catch (e) { toast("系统代理切换失败：" + e.message); }
  });

  document.getElementById("btn-reload").addEventListener("click", async () => {
    try {
      const r = await api("/v1/reload", { method: "POST" });
      await refreshAll();
      toast(`已热重载（${r.ruleCount} 条规则，${r.elapsedMs.toFixed(1)} ms）`);
    } catch (e) { toast("重载失败：" + e.message); }
  });

  document.getElementById("quick-ask-form").addEventListener("submit", (ev) => {
    ev.preventDefault();
    const q = document.getElementById("quick-ask-input").value.trim();
    if (!q) return;
    document.getElementById("diag-host").value = q;
    switchView("diagnose");
    runDiagnostics();
  });

  // --- Data Sync ---
  async function refreshStatus() {
    const st = await api("/v1/status");
    state.status = st;
    document.getElementById("ver-badge").textContent = "v" + (st.version || "1.0");
    const engEl = document.getElementById("rail-engine");
    engEl.textContent = st.engineState === "running" ? "运行中" : "已停止";
    engEl.className = "mono " + (st.engineState === "running" ? "badge-on" : "badge-off");
    document.getElementById("rail-port").textContent = `127.0.0.1:${st.mixedPort || 7890}`;
    document.getElementById("rail-conns").textContent = String(st.activeConnections || 0);

    const spBtn = document.getElementById("btn-sysproxy");
    const spLbl = document.getElementById("sysproxy-label");
    spBtn.classList.toggle("active-mint", !!st.systemProxyActive);
    spLbl.textContent = st.systemProxyActive ? "系统代理已接管" : "开启系统代理";

    document.getElementById("sf-proxied").textContent = String(st.proxiedTotal || 0);
    document.getElementById("sf-blocked").textContent = String(st.blockedTotal || 0);
    document.getElementById("sf-direct").textContent = String(st.directTotal || 0);
    document.getElementById("sf-traffic").textContent = fmtBytes((st.bytesIn || 0) + (st.bytesOut || 0));
    document.getElementById("sf-counts").textContent = `${st.ruleCount || 0} / ${st.adblockRuleCount || 0}`;

    const shield = document.getElementById("shield-switch");
    shield.classList.toggle("active", !!st.adblockEnabled);
    document.getElementById("shield-state").textContent = st.adblockEnabled ? "护盾已开启" : "护盾已暂停";
    document.getElementById("shield-count").textContent = `${st.adblockRuleCount || 0} 条过滤规则`;
  }

  async function refreshProfile() {
    const [pr, pol, nod] = await Promise.all([
      api("/api/profile"),
      api("/v1/policies"),
      api("/v1/nodes"),
    ]);
    state.profile = pr.profile;
    state.policies = pol.policies || [];
    state.nodes = nod.nodes || [];
    renderPolicies();
    renderNodes();
    renderRules();
    renderPurifyForms();
    renderFuseForms();
    renderSettingsForms();
  }

  async function refreshAll() {
    await Promise.all([refreshStatus(), refreshProfile()]);
  }

  // --- Leapin Planet ---
  function renderPolicies() {
    const box = document.getElementById("policies-container");
    if (!state.policies.length) {
      box.innerHTML = `<div class="muted">当前没有策略组</div>`;
      return;
    }
    box.innerHTML = state.policies.map(g => `
      <div class="policy-card">
        <div class="policy-top">
          <span class="policy-name">${esc(g.name)}</span>
          <span class="muted mono">${esc(g.type)} → ${esc(g.effective)}</span>
        </div>
        <div class="chips">
          ${(g.members || []).map(m => `
            <button class="chip ${m === g.selected ? "selected" : ""}" data-group="${esc(g.name)}" data-member="${esc(m)}">${esc(m)}</button>
          `).join("")}
        </div>
      </div>
    `).join("");
    box.querySelectorAll(".chip").forEach(btn => {
      btn.addEventListener("click", async () => {
        try {
          await api("/v1/policies/select", { method: "POST", body: { group: btn.dataset.group, outbound: btn.dataset.member } });
          await refreshProfile();
          toast(`${btn.dataset.group} 已切换至 ${btn.dataset.member}`);
        } catch (e) { toast("切换失败：" + e.message); }
      });
    });
  }

  function renderNodes() {
    const tbody = document.getElementById("nodes-tbody");
    document.getElementById("nodes-summary").textContent = `${state.nodes.length} 个节点`;
    tbody.innerHTML = state.nodes.map(n => {
      let lat = "—";
      if (n.latencyMs != null) lat = `<span class="pill pill-mint mono">${n.latencyMs} ms</span>`;
      else if (n.lastError) lat = `<span class="pill pill-danger">超时/失败</span>`;
      return `<tr>
        <td>${esc(n.name)}</td>
        <td class="mono">${esc(n.type)}</td>
        <td class="mono">${n.server ? esc(n.server + ":" + n.port) : "内置"}</td>
        <td>${esc((n.groups || []).join(", ") || "—")}</td>
        <td>${lat}</td>
      </tr>`;
    }).join("");
  }

  function renderRules() {
    const rules = (state.profile && state.profile.rules) || [];
    const tbody = document.getElementById("rules-tbody");
    tbody.innerHTML = rules.map((r, i) => `
      <tr>
        <td class="mono">${esc(r.kind)}</td>
        <td class="mono">${esc(r.value || "*")}</td>
        <td><span class="pill ${r.policy === "REJECT" ? "pill-danger" : r.policy === "DIRECT" ? "pill-mint" : "pill-accent"}">${esc(r.policy)}</span></td>
        <td><button class="btn-ghost" data-del-rule="${i}">删除</button></td>
      </tr>
    `).join("");
    tbody.querySelectorAll("[data-del-rule]").forEach(btn => {
      btn.addEventListener("click", async () => {
        const idx = Number(btn.dataset.delRule);
        const p = structuredClone(state.profile);
        p.rules.splice(idx, 1);
        await api("/api/profile", { method: "PUT", body: p });
        await refreshAll();
        toast("规则已删除");
      });
    });
  }

  document.getElementById("btn-test-nodes").addEventListener("click", async () => {
    toast("正在并发测试节点延迟…");
    try {
      const r = await api("/v1/nodes/test", { method: "POST", body: { names: [] } });
      await refreshProfile();
      toast(`节点测试完成（共 ${r.count} 个）`);
    } catch (e) { toast("测试失败：" + e.message); }
  });

  async function doImport(apply) {
    const content = document.getElementById("import-text").value.trim();
    if (!content) return toast("请先粘贴订阅或配置文本");
    try {
      const r = await api("/api/import", { method: "POST", body: { name: "Imported", content, apply } });
      const rep = r.report;
      const el = document.getElementById("import-report");
      el.classList.remove("hidden");
      el.innerHTML = `<b>格式：</b>${esc(rep.format)} · <b>节点：</b>${rep.outbounds}（原生可直拨 ${rep.dialableCount}，需 Mihomo ${rep.unsupportedCount}）· <b>策略组：</b>${rep.groups} · <b>规则：</b>${rep.rules}` +
        (apply ? `<div style="color:var(--mint);margin-top:4px;">✓ 已启用并热重载</div>` : "");
      if (apply) await refreshAll();
    } catch (e) { toast("解析失败：" + e.message); }
  }
  document.getElementById("btn-import-check").addEventListener("click", () => doImport(false));
  document.getElementById("btn-import-apply").addEventListener("click", () => doImport(true));

  function downloadExport(fmt, filename) {
    fetch("/api/export?format=" + fmt, { headers: { Authorization: "Bearer " + TOKEN } })
      .then(r => r.text())
      .then(txt => {
        const a = document.createElement("a");
        a.href = URL.createObjectURL(new Blob([txt], { type: "text/plain" }));
        a.download = filename;
        a.click();
      });
  }
  document.getElementById("btn-export-clash").addEventListener("click", () => downloadExport("clash", "leapin-clash.yaml"));
  document.getElementById("btn-export-surge").addEventListener("click", () => downloadExport("surge", "leapin-surge.conf"));

  document.getElementById("btn-add-rule").addEventListener("click", async () => {
    const raw = document.getElementById("new-rule-input").value.trim();
    if (!raw) return;
    const parts = raw.split(",").map(s => s.trim());
    if (parts.length < 2) return toast("格式示例：DOMAIN-SUFFIX,github.com,PROXY");
    const kind = parts[0].toLowerCase().replace(/_/g, "-");
    const rule = kind === "match" || kind === "final"
      ? { kind: "match", value: "", policy: parts[1], raw }
      : { kind, value: parts[1], policy: parts[2] || "DIRECT", modifiers: parts.slice(3), raw };
    const p = structuredClone(state.profile);
    p.rules.unshift(rule);
    await api("/api/profile", { method: "PUT", body: p });
    document.getElementById("new-rule-input").value = "";
    await refreshAll();
    toast("规则已置顶并生效");
  });

  // --- Purify Planet ---
  function renderPurifyForms() {
    if (!state.profile) return;
    const d = state.profile.dns;
    document.getElementById("dns-mode").value = d.mode || "doh";
    document.getElementById("dns-port").value = d.listenPort || 5354;
    document.getElementById("dns-upstreams").value = (d.upstreams || []).join("\n");
    document.getElementById("dns-fakeip").checked = !!d.fakeIP;
    document.getElementById("adblock-custom").value = (state.profile.adBlock.customRules || []).join("\n");
    document.getElementById("adblock-allow").value = (state.profile.adBlock.allowList || []).join("\n");
  }

  document.getElementById("shield-switch").addEventListener("click", async () => {
    if (!state.profile) return;
    const p = structuredClone(state.profile);
    p.adBlock.enabled = !p.adBlock.enabled;
    await api("/api/profile", { method: "PUT", body: p });
    await refreshAll();
    toast(p.adBlock.enabled ? "净化护盾已开启" : "净化护盾已暂停");
  });

  document.getElementById("btn-adblock-test").addEventListener("click", async () => {
    const dom = document.getElementById("adblock-test-input").value.trim();
    if (!dom) return;
    const r = await api("/api/adblock/check", { method: "POST", body: { domain: dom } });
    const out = document.getElementById("adblock-test-out");
    out.classList.remove("hidden");
    out.innerHTML = r.verdict.blocked
      ? `<span style="color:var(--mint);font-weight:600;">✓ 命中拦截</span> · 规则：<span class="mono">${esc(r.verdict.rule)}</span>`
      : `<span>放行（未命中拦截名单或在白名单中）</span>`;
  });

  document.getElementById("btn-save-dns").addEventListener("click", async () => {
    const p = structuredClone(state.profile);
    p.dns.mode = document.getElementById("dns-mode").value;
    p.dns.listenPort = Number(document.getElementById("dns-port").value) || 5354;
    p.dns.upstreams = document.getElementById("dns-upstreams").value.split("\n").map(s => s.trim()).filter(Boolean);
    p.dns.fakeIP = document.getElementById("dns-fakeip").checked;
    await api("/api/profile", { method: "PUT", body: p });
    await refreshAll();
    toast("DNS 配置已生效");
  });

  document.getElementById("btn-save-adblock").addEventListener("click", async () => {
    const p = structuredClone(state.profile);
    p.adBlock.customRules = document.getElementById("adblock-custom").value.split("\n").map(s => s.trim()).filter(Boolean);
    p.adBlock.allowList = document.getElementById("adblock-allow").value.split("\n").map(s => s.trim()).filter(Boolean);
    await api("/api/profile", { method: "PUT", body: p });
    await refreshAll();
    toast("净化规则与白名单已保存");
  });

  // --- Fuse Planet ---
  function renderFuseForms() {
    if (!state.profile) return;
    const hList = document.getElementById("home-list");
    const homes = state.profile.home || [];
    hList.innerHTML = homes.length ? homes.map((h, i) => `
      <div class="kv-row">
        <div><b>${esc(h.name)}</b> <span class="mono muted">${esc(h.protocol)}://${esc(h.host)}:${h.port}</span></div>
        <button class="btn-ghost" data-del-home="${i}">移除</button>
      </div>
    `).join("") : `<div class="muted">暂未绑定家庭资源</div>`;
    hList.querySelectorAll("[data-del-home]").forEach(btn => btn.addEventListener("click", async () => {
      const p = structuredClone(state.profile);
      p.home.splice(Number(btn.dataset.delHome), 1);
      await api("/api/profile", { method: "PUT", body: p });
      await refreshAll();
    }));

    const cList = document.getElementById("company-list");
    const cos = state.profile.companies || [];
    cList.innerHTML = cos.length ? cos.map((c, i) => `
      <div class="kv-row">
        <div>
          <b>${esc(c.name)}</b>
          <span class="pill ${c.enabled ? "pill-mint" : ""}">${c.enabled ? "已启用" : "已暂停"}</span>
          <div class="mono muted">${esc((c.resources || []).map(r => r.host).join(", "))}</div>
        </div>
        <div class="btn-group">
          <button class="btn-subtle" data-toggle-co="${i}">${c.enabled ? "暂停" : "启用"}</button>
          <button class="btn-ghost" data-del-co="${i}">移除</button>
        </div>
      </div>
    `).join("") : `<div class="muted">暂未配置公司内网</div>`;
    cList.querySelectorAll("[data-toggle-co]").forEach(btn => btn.addEventListener("click", async () => {
      const p = structuredClone(state.profile);
      const idx = Number(btn.dataset.toggleCo);
      p.companies[idx].enabled = !p.companies[idx].enabled;
      await api("/api/profile", { method: "PUT", body: p });
      await refreshAll();
    }));
    cList.querySelectorAll("[data-del-co]").forEach(btn => btn.addEventListener("click", async () => {
      const p = structuredClone(state.profile);
      p.companies.splice(Number(btn.dataset.delCo), 1);
      await api("/api/profile", { method: "PUT", body: p });
      await refreshAll();
    }));
  }

  document.getElementById("btn-add-home").addEventListener("click", async () => {
    const name = document.getElementById("home-name").value.trim();
    const host = document.getElementById("home-host").value.trim();
    const port = Number(document.getElementById("home-port").value) || 443;
    const protocol = document.getElementById("home-proto").value;
    if (!name || !host) return toast("请填写名称与主机地址");
    const p = structuredClone(state.profile);
    p.home = p.home || [];
    p.home.push({ id: "h-" + Date.now(), name, host, port, protocol, direct: true });
    await api("/api/profile", { method: "PUT", body: p });
    document.getElementById("home-name").value = "";
    document.getElementById("home-host").value = "";
    await refreshAll();
    toast("已绑定回家资源（精确主机直连生效）");
  });

  document.getElementById("btn-add-company").addEventListener("click", async () => {
    const name = document.getElementById("co-name").value.trim();
    const hosts = document.getElementById("co-hosts").value.split(",").map(s => s.trim()).filter(Boolean);
    if (!name || !hosts.length) return toast("请填写公司名与至少一个内网主机");
    const p = structuredClone(state.profile);
    p.companies = p.companies || [];
    p.companies.push({
      id: "c-" + Date.now(), name, mode: "client", enabled: true,
      resources: hosts.map((h, idx) => ({ id: "r-" + idx, name: h, host: h, port: 443, protocol: "https", direct: true })),
    });
    await api("/api/profile", { method: "PUT", body: p });
    document.getElementById("co-name").value = "";
    document.getElementById("co-hosts").value = "";
    await refreshAll();
    toast("公司内网精确直连已添加");
  });

  async function refreshTools() {
    const r = await api("/api/tools");
    const el = document.getElementById("tools-list");
    el.innerHTML = (r.tools || []).map(t => `
      <div class="tool-card">
        <div style="display:flex;justify-content:space-between;align-items:center;">
          <b>${esc(t.name)}</b>
          <span class="pill ${t.found ? "pill-mint" : ""}">${t.found ? "已发现" : "未安装"}</span>
        </div>
        <div class="muted mono" style="margin-top:6px;">${esc(t.found ? (t.version || t.path) : "可在官方发布页下载后加入 PATH")}</div>
        <div class="muted" style="margin-top:4px;">许可证：${esc(t.license)} · <a href="${esc(t.site)}" target="_blank" style="color:var(--accent);">官方项目</a></div>
      </div>
    `).join("");
  }
  document.getElementById("btn-refresh-tools").addEventListener("click", refreshTools);

  // --- Activity & Capture ---
  async function refreshActivity() {
    const [c, cap] = await Promise.all([api("/v1/connections?limit=100"), api("/api/captures?limit=100")]);
    state.conns = c.connections || [];
    state.captures = cap.items || [];
    document.getElementById("conn-count-label").textContent = `${state.conns.length} 条`;
    document.getElementById("conns-tbody").innerHTML = state.conns.map(x => `
      <tr>
        <td><span class="pill ${x.phase === "blocked" ? "pill-danger" : x.phase === "open" ? "pill-mint" : ""}">${esc(x.phase)}</span></td>
        <td class="mono">${esc(x.host)}:${x.port}</td>
        <td>${esc(x.policy)}</td>
        <td class="mono">${esc(x.outbound)}</td>
        <td class="mono muted">${esc(x.matchedRule)}</td>
        <td class="mono">${fmtBytes((x.bytesIn || 0) + (x.bytesOut || 0))}</td>
        <td class="mono">${x.durationMs ? x.durationMs.toFixed(0) + " ms" : "—"}</td>
      </tr>
    `).join("");

    document.getElementById("captures-tbody").innerHTML = state.captures.map(x => `
      <tr>
        <td class="mono">${esc(x.method)}</td>
        <td class="mono">${x.statusCode || "—"}</td>
        <td class="mono">${esc(x.url)}</td>
        <td>${esc(x.policy)} / ${esc(x.outbound)}</td>
        <td class="mono">${x.durationMs ? x.durationMs.toFixed(0) + " ms" : "—"}</td>
      </tr>
    `).join("");
  }

  document.getElementById("btn-clear-captures").addEventListener("click", async () => {
    await api("/api/captures", { method: "DELETE" });
    await refreshActivity();
    toast("抓包记录已清空");
  });

  document.getElementById("btn-export-har").addEventListener("click", () => {
    fetch("/api/captures/har", { headers: { Authorization: "Bearer " + TOKEN } })
      .then(r => r.blob())
      .then(blob => {
        const a = document.createElement("a");
        a.href = URL.createObjectURL(blob);
        a.download = "leapin-capture.har";
        a.click();
      });
  });

  // --- Diagnostics ---
  async function runDiagnostics() {
    const raw = document.getElementById("diag-host").value.trim();
    const port = Number(document.getElementById("diag-port").value) || 443;
    if (!raw) return toast("请输入要诊断的域名或 URL");
    let host = raw;
    let probeURL = raw;
    try {
      if (raw.includes("://")) {
        const u = new URL(raw);
        host = u.hostname;
      } else {
        probeURL = (port === 443 ? "https://" : "http://") + raw;
      }
    } catch (_) {}

    document.getElementById("diag-explain").textContent = "查询中…";
    document.getElementById("diag-dns").textContent = "解析中…";
    document.getElementById("diag-probe").textContent = "探测中…";

    const [ex, dn, pr] = await Promise.allSettled([
      api("/v1/explain", { method: "POST", body: { host, port } }),
      api("/v1/dns/trace", { method: "POST", body: { host } }),
      api("/v1/http/probe", { method: "POST", body: { url: probeURL, timeoutMs: 8000 } }),
    ]);
    document.getElementById("diag-explain").textContent = ex.status === "fulfilled"
      ? JSON.stringify(ex.value, null, 2) : ("失败: " + ex.reason.message);
    document.getElementById("diag-dns").textContent = dn.status === "fulfilled"
      ? JSON.stringify(dn.value.trace, null, 2) : ("失败: " + dn.reason.message);
    document.getElementById("diag-probe").textContent = pr.status === "fulfilled"
      ? JSON.stringify(pr.value.probe, null, 2) : ("失败: " + pr.reason.message);
  }
  document.getElementById("btn-run-diag").addEventListener("click", runDiagnostics);

  // --- Settings & Pairing ---
  function renderSettingsForms() {
    if (!state.profile) return;
    const g = state.profile.general;
    document.getElementById("set-mixed").value = g.mixedPort || 7890;
    document.getElementById("set-http").value = g.httpPort || 7891;
    document.getElementById("set-socks").value = g.socksPort || 7892;
    document.getElementById("set-control").value = g.controlPort || 7900;
    document.getElementById("set-bypass").value = g.bypassDomains || "";
    document.getElementById("set-lan").checked = !!g.allowLAN;
    document.getElementById("set-capture").checked = !!g.enableCapture;
    document.getElementById("set-autostart").checked = !!g.autoLaunchAtLogin;
  }

  document.getElementById("btn-save-settings").addEventListener("click", async () => {
    const p = structuredClone(state.profile);
    p.general.mixedPort = Number(document.getElementById("set-mixed").value) || 7890;
    p.general.httpPort = Number(document.getElementById("set-http").value) || 7891;
    p.general.socksPort = Number(document.getElementById("set-socks").value) || 7892;
    p.general.controlPort = Number(document.getElementById("set-control").value) || 7900;
    p.general.bypassDomains = document.getElementById("set-bypass").value;
    p.general.allowLAN = document.getElementById("set-lan").checked;
    p.general.enableCapture = document.getElementById("set-capture").checked;
    const auto = document.getElementById("set-autostart").checked;
    try {
      await api("/api/profile", { method: "PUT", body: p });
      await api("/api/autostart", { method: "POST", body: { enabled: auto } });
      await refreshAll();
      toast("设置已保存并立即应用");
    } catch (e) { toast("保存失败：" + e.message); }
  });

  async function refreshPairing() {
    const p = await api("/api/pairing");
    state.pairing = p;
    const ips = (p.lanIPs || []).join(", ") || "127.0.0.1";
    document.getElementById("pairing-box").innerHTML = `
      <div class="kv-row"><span class="muted">设备 ID</span><span class="mono">${esc(p.device.deviceID)}</span></div>
      <div class="kv-row"><span class="muted">Ed25519 指纹</span><span class="mono">${esc(p.device.fingerprint)}</span></div>
      <div class="kv-row"><span class="muted">局域网地址</span><span class="mono">${esc(ips)}:${p.controlPort}</span></div>
      <div class="kv-row"><span class="muted">Control Token</span><span class="mono">${esc(p.token.slice(0, 12))}••••••••••••</span></div>
    `;
  }

  document.getElementById("btn-copy-token").addEventListener("click", async () => {
    if (!state.pairing) await refreshPairing();
    await navigator.clipboard.writeText(state.pairing.token);
    toast("Control Token 已复制到剪贴板");
  });

  async function refreshLogs() {
    const r = await api("/api/logs?limit=120");
    const lines = (r.entries || []).map(e => {
      const t = new Date(e.timestampMs).toTimeString().slice(0, 8);
      return `[${t}] [${e.level.toUpperCase()}] [${e.subsystem}] ${e.message}`;
    });
    document.getElementById("logs-pre").textContent = lines.join("\n") || "暂无日志";
  }
  document.getElementById("btn-refresh-logs").addEventListener("click", refreshLogs);

  // --- SSE Real-time Stream ---
  function connectSSE() {
    if (!TOKEN) return;
    const es = new EventSource(`/v1/events?since=0&token=${encodeURIComponent(TOKEN)}`);
    es.addEventListener("flow", (e) => {
      try {
        const ev = JSON.parse(e.data);
        let dest = "direct";
        if (ev.phase === "blocked" || ev.outbound === "REJECT") dest = "purify";
        else if (ev.matchedRule && ev.matchedRule.startsWith("FUSE-HOST")) dest = "fuse";
        else if (ev.outbound && ev.outbound !== "DIRECT") dest = "leapin";
        spawnParticle(dest, ev.host);
      } catch (_) {}
    });
    es.onerror = () => {
      es.close();
      setTimeout(connectSSE, 3000);
    };
  }

  // --- 3D Planet Starfield Canvas ---
  const canvas = document.getElementById("star-canvas");
  const ctx = canvas.getContext("2d");

  function resizeCanvas() {
    const rect = canvas.parentElement.getBoundingClientRect();
    const dpr = window.devicePixelRatio || 1;
    canvas.width = Math.max(1, Math.floor(rect.width * dpr));
    canvas.height = Math.max(1, Math.floor(rect.height * dpr));
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  }
  window.addEventListener("resize", resizeCanvas);

  function spawnParticle(dest, label) {
    state.particles.push({ dest, label, t: 0, speed: 0.012 + Math.random() * 0.008 });
    if (state.particles.length > 60) state.particles.shift();
  }

  function project3D(x, y, z, w, h) {
    const cy = Math.cos(state.yaw), sy = Math.sin(state.yaw);
    const cp = Math.cos(state.pitch), sp = Math.sin(state.pitch);
    const rx = x * cy - z * sy;
    const rz = x * sy + z * cy;
    const ry = y * cp - rz * sp;
    const rz2 = y * sp + rz * cp;
    const fov = 720;
    const scale = fov / (fov + rz2 + 240);
    return { x: w * 0.5 + rx * scale, y: h * 0.56 + ry * scale, scale, z: rz2 };
  }

  function drawStarfield(now) {
    if (state.view === "starfield") {
      const rect = canvas.parentElement.getBoundingClientRect();
      const w = rect.width, h = rect.height;
      if (w > 10 && h > 10) {
        const cs = getComputedStyle(document.documentElement);
        const textCol = cs.getPropertyValue("--text").trim();
        const secCol = cs.getPropertyValue("--text-sec").trim();
        const lineCol = cs.getPropertyValue("--line-strong").trim();
        const accent = cs.getPropertyValue("--accent").trim();
        const mint = cs.getPropertyValue("--mint").trim();
        const amber = cs.getPropertyValue("--amber").trim();

        ctx.clearRect(0, 0, w, h);

        // Subtle orbital rings
        ctx.save();
        ctx.strokeStyle = lineCol;
        ctx.lineWidth = 1;
        for (const r of [140, 235, 330]) {
          ctx.beginPath();
          for (let a = 0; a <= 72; a++) {
            const ang = (a / 72) * Math.PI * 2;
            const p = project3D(Math.cos(ang) * r, 35, Math.sin(ang) * r * 0.55, w, h);
            if (a === 0) ctx.moveTo(p.x, p.y); else ctx.lineTo(p.x, p.y);
          }
          ctx.stroke();
        }
        ctx.restore();

        // Origin: This Windows machine at bottom
        const origin = project3D(0, 195, -60, w, h);
        const planets = [
          { id: "leapin", title: "Leapin", role: "网络体验 · 代理分流", color: accent, x: -215, y: -35, z: -20, r: 44 },
          { id: "purify", title: "净化", role: "护盾层 · 去广告 & DoH", color: mint, x: 0, y: -92, z: 35, r: 40 },
          { id: "fuse", title: "融合", role: "融合网络 · 回家与内网", color: amber, x: 215, y: -35, z: -20, r: 38 },
        ];

        const projected = planets.map(pl => ({
          ...pl,
          p: project3D(pl.x, pl.y + Math.sin(now * 0.0014 + pl.x) * 4, pl.z, w, h),
        }));
        state.planetHitboxes = projected.map(pl => ({
          id: pl.id, x: pl.p.x, y: pl.p.y, r: pl.r * pl.p.scale + 16,
        }));

        // Routes from Windows -> Planets
        for (const pl of projected) {
          ctx.save();
          ctx.beginPath();
          ctx.moveTo(origin.x, origin.y);
          const cx = (origin.x + pl.p.x) * 0.5;
          const cy = Math.min(origin.y, pl.p.y) + 45;
          ctx.quadraticCurveTo(cx, cy, pl.p.x, pl.p.y);
          ctx.strokeStyle = pl.color;
          ctx.globalAlpha = 0.25;
          ctx.setLineDash([4, 5]);
          ctx.lineWidth = 1.4;
          ctx.stroke();
          ctx.restore();
        }

        // Ambient heartbeat packets when running
        if (state.status.engineState === "running" && Math.random() < 0.03) {
          const choices = ["leapin", "purify", "fuse"];
          spawnParticle(choices[Math.floor(Math.random() * choices.length)], "");
        }

        // Particles
        for (let i = state.particles.length - 1; i >= 0; i--) {
          const pt = state.particles[i];
          pt.t += pt.speed;
          if (pt.t >= 1) { state.particles.splice(i, 1); continue; }
          const target = projected.find(pl => pl.id === pt.dest);
          const tx = target ? target.p.x : origin.x + 120;
          const ty = target ? target.p.y : origin.y - 30;
          const cx = (origin.x + tx) * 0.5;
          const cy = Math.min(origin.y, ty) + 45;
          const u = 1 - pt.t;
          const px = u * u * origin.x + 2 * u * pt.t * cx + pt.t * pt.t * tx;
          const py = u * u * origin.y + 2 * u * pt.t * cy + pt.t * pt.t * ty;
          ctx.save();
          ctx.fillStyle = target ? target.color : secCol;
          ctx.beginPath();
          ctx.arc(px, py, 3.2, 0, Math.PI * 2);
          ctx.fill();
          ctx.restore();
        }

        // Draw Planets (sorted back to front)
        projected.sort((a, b) => b.p.z - a.p.z);
        for (const pl of projected) {
          const rad = pl.r * pl.p.scale;
          // Atmosphere ring
          ctx.save();
          ctx.beginPath();
          ctx.arc(pl.p.x, pl.p.y, rad + 10, 0, Math.PI * 2);
          ctx.strokeStyle = pl.color;
          ctx.globalAlpha = 0.28;
          ctx.lineWidth = 1.5;
          ctx.stroke();

          // Planet sphere
          const grad = ctx.createRadialGradient(pl.p.x - rad * 0.35, pl.p.y - rad * 0.35, rad * 0.1, pl.p.x, pl.p.y, rad);
          grad.addColorStop(0, pl.color);
          grad.addColorStop(1, "rgba(25,25,27,0.88)");
          ctx.globalAlpha = 0.94;
          ctx.fillStyle = grad;
          ctx.beginPath();
          ctx.arc(pl.p.x, pl.p.y, rad, 0, Math.PI * 2);
          ctx.fill();

          // Labels
          ctx.globalAlpha = 1;
          ctx.fillStyle = textCol;
          ctx.font = "600 14px 'Segoe UI', system-ui";
          ctx.textAlign = "center";
          ctx.fillText(pl.title, pl.p.x, pl.p.y + rad + 26);
          ctx.fillStyle = secCol;
          ctx.font = "11px 'Segoe UI', system-ui";
          ctx.fillText(pl.role, pl.p.x, pl.p.y + rad + 42);
          ctx.restore();
        }

        // Origin node: Windows PC
        ctx.save();
        ctx.fillStyle = textCol;
        ctx.beginPath();
        ctx.arc(origin.x, origin.y, 7, 0, Math.PI * 2);
        ctx.fill();
        ctx.strokeStyle = accent;
        ctx.lineWidth = 2;
        ctx.beginPath();
        ctx.arc(origin.x, origin.y, 13, 0, Math.PI * 2);
        ctx.stroke();
        ctx.font = "600 12px 'Segoe UI', system-ui";
        ctx.textAlign = "center";
        ctx.fillText("这台 Windows", origin.x, origin.y + 28);
        ctx.restore();
      }
    }
    requestAnimationFrame(drawStarfield);
  }

  canvas.addEventListener("pointerdown", e => {
    state.dragging = true;
    state.dragMoved = false;
    state.lastX = e.clientX;
    state.lastY = e.clientY;
  });
  window.addEventListener("pointermove", e => {
    if (!state.dragging) return;
    const dx = e.clientX - state.lastX;
    const dy = e.clientY - state.lastY;
    if (Math.abs(dx) + Math.abs(dy) > 3) state.dragMoved = true;
    state.lastX = e.clientX;
    state.lastY = e.clientY;
    state.yaw = Math.max(-0.65, Math.min(0.65, state.yaw + dx * 0.0045));
    state.pitch = Math.max(-0.2, Math.min(0.42, state.pitch + dy * 0.0035));
  });
  window.addEventListener("pointerup", () => { state.dragging = false; });
  canvas.addEventListener("dblclick", () => { state.yaw = 0; state.pitch = 0.22; });
  canvas.addEventListener("click", e => {
    if (state.dragMoved) return;
    const rect = canvas.getBoundingClientRect();
    const x = e.clientX - rect.left;
    const y = e.clientY - rect.top;
    for (const hb of state.planetHitboxes) {
      if (Math.hypot(x - hb.x, y - hb.y) <= hb.r) {
        switchView(hb.id);
        return;
      }
    }
  });

  // Boot
  resizeCanvas();
  requestAnimationFrame(drawStarfield);
  refreshAll().catch(e => toast("初始化失败：" + e.message));
  connectSSE();
  setInterval(() => {
    refreshStatus().catch(() => {});
    if (state.view === "activity") refreshActivity().catch(() => {});
  }, 2500);
})();
