// SpaceGuard Interactive Prototype Controller (Zero ES Modules for file:// support)

(function () {
  const state = {
    lang: "zh",
    langMode: "zh",          // system | zh | en
    otaState: "idle",        // idle | preview | applied
    theme: "light",
    activeView: "overview",
    growthTab: "diff",       // diff | burst | recent
    growthWindow: "7d",      // 1h | 24h | 7d | 30d
    cleanCategory: "all",    // all | ai | dev | app
    rustMode: "sweep",       // sweep | full
    opsTab: "duplicates",    // duplicates | audit | settings
    leftoverTier: "all",     // all | high | possible | protected
    selectedAppId: "app_qoder",
    radarNodeStack: [],      // breadcrumb path of tree node IDs
    selectedRadarId: "home_dev",
    radarPaused: false,
    photoInstalled: true,
    aiConfig: {
      mode: "local", // off | local | remote
      localUrl: "http://localhost:11434/v1",
      localModel: "qwen2.5-coder:14b",
      remoteUrl: "https://api.openai.com/v1",
      remoteModel: "gpt-4o-mini",
      remoteKeyMasked: "sk-••••••9f2a"
    },
    savedCustomRules: [],
    whitelistedLeftovers: []
  };

  const D = window.SG_DATA;
  const I18N = window.SG_I18N;

  function t(key) {
    return (I18N[state.lang] && I18N[state.lang][key]) || key;
  }

  function tl(obj) {
    if (!obj) return "";
    if (typeof obj === "string") return obj;
    return obj[state.lang] || obj.zh || obj.en || "";
  }

  function showToast(msg) {
    const el = document.getElementById("toast");
    el.textContent = msg;
    el.classList.add("show");
    clearTimeout(showToast._timer);
    showToast._timer = setTimeout(() => el.classList.remove("show"), 2600);
  }

  function findNodeById(node, id) {
    if (node.id === id) return node;
    for (const ch of node.children || []) {
      const found = findNodeById(ch, id);
      if (found) return found;
    }
    return null;
  }

  function getCurrentRadarRoot() {
    if (state.radarNodeStack.length === 0) return D.diskTree;
    const lastId = state.radarNodeStack[state.radarNodeStack.length - 1];
    return findNodeById(D.diskTree, lastId) || D.diskTree;
  }

  function renderProgressTrack(targetId) {
    const track = document.getElementById(targetId);
    if (!track) return;
    track.innerHTML = D.volume.segments
      .map((s) => `<div class="${s.cls}" style="width:${(s.gb / D.volume.totalGB) * 100}%"></div>`)
      .join("");
  }

  function updateGlobalChrome() {
    document.documentElement.setAttribute("data-theme", state.theme);
    document.querySelectorAll("[data-i18n]").forEach((el) => {
      const k = el.getAttribute("data-i18n");
      if (I18N[state.lang][k]) el.textContent = I18N[state.lang][k];
    });

    document.getElementById("theme-label").textContent =
      state.theme === "light" ? t("demoThemeDark") : t("demoThemeLight");
    document.getElementById("photo-state-label").textContent =
      state.photoInstalled ? t("demoPhotoInstalled") : t("demoPhotoMissing");

    const freeText = `${D.volume.availableImportantGB.toFixed(1)} GB`;
    document.getElementById("mb-free-text").textContent = freeText;
    document.getElementById("sb-free-label").textContent = `${freeText} ${t("freeSpace")}`;
    document.getElementById("mb-avail-detail").textContent = `${freeText} ${t("freeSpace")}`;
    document.getElementById("mb-purgeable-text").textContent =
      state.lang === "zh" ? `可清除: ${D.volume.purgeableGB} GB` : `Purgeable: ${D.volume.purgeableGB} GB`;
    document.getElementById("mb-raw-text").textContent =
      state.lang === "zh" ? `原始可用: ${D.volume.rawAvailableGB} GB` : `Raw Free: ${D.volume.rawAvailableGB} GB`;

    document.getElementById("mb-radar-status").textContent =
      state.radarPaused ? t("mbRadarPaused") : t("mbRadarActive");
    document.getElementById("mb-btn-pause").textContent =
      state.radarPaused ? t("mbToggleResume") : t("mbTogglePause");
    const pulseDot = document.getElementById("mb-pulse-dot");
    pulseDot.className = "pulse-dot" + (state.radarPaused ? " paused" : "");

    document.getElementById("badge-burst-count").textContent = D.burstEvents.length;

    renderProgressTrack("mb-progress-track");
    renderProgressTrack("sb-progress-track");

    // MenuBarExtra Top 3 Growth
    const mbGrowth = document.getElementById("mb-growth-list");
    mbGrowth.innerHTML = D.snapshots["1h"]
      .slice(0, 3)
      .map(
        (g) => `
      <div class="popover-row" data-jump-growth="1">
        <span class="mono" style="font-size:11px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;max-width:215px;">${g.path}</span>
        <strong class="tabular" style="color:var(--r2-fg);">+${g.deltaGB.toFixed(2)} GB</strong>
      </div>`
      )
      .join("");

    mbGrowth.querySelectorAll("[data-jump-growth]").forEach((row) => {
      row.onclick = () => {
        document.getElementById("menubar-popover").classList.remove("open");
        switchView("growth");
      };
    });

    updateSelectionBar();
  }

  function getSelectedCleanItems() {
    const items = [];
    for (const r of D.cleanRules) {
      if (r.selectable && r.checked) {
        const sizeGB = r.isRustTarget
          ? state.rustMode === "sweep"
            ? r.sizeSweepGB
            : r.sizeFullGB
          : r.sizeGB;
        items.push({ id: r.id, title: tl(r.title), path: r.path, sizeGB, risk: r.risk, source: "clean" });
      }
    }
    return items;
  }

  function updateSelectionBar() {
    const bar = document.getElementById("selection-bar");
    const sel = getSelectedCleanItems();
    const totalGB = sel.reduce((a, b) => a + b.sizeGB, 0);
    document.getElementById("badge-clean-gb").textContent = `${Math.round(totalGB)}G`;

    if (state.activeView === "clean" && sel.length > 0) {
      bar.classList.add("visible");
      document.getElementById("sel-summary").textContent =
        `${t("selectedPrefix")} ${sel.length} ${t("itemsUnit")} · ${t("estReclaim")} ${totalGB.toFixed(2)} GB`;
    } else {
      bar.classList.remove("visible");
    }
  }

  function switchView(viewId) {
    state.activeView = viewId;
    document.querySelectorAll(".nav-item").forEach((b) => {
      b.classList.toggle("active", b.getAttribute("data-view") === viewId);
    });
    renderActiveView();
    updateSelectionBar();
  }

  function renderActiveView() {
    const container = document.getElementById("view-container");
    const titleEl = document.getElementById("toolbar-title");
    const subEl = document.getElementById("toolbar-subtitle");

    if (state.activeView === "overview") {
      titleEl.textContent = t("ovTitle");
      subEl.textContent = t("ovSub");
      renderOverview(container);
    } else if (state.activeView === "radar") {
      titleEl.textContent = t("radarTitle");
      subEl.textContent = t("radarSub");
      renderRadar(container);
    } else if (state.activeView === "growth") {
      titleEl.textContent = t("growthTitle");
      subEl.textContent = t("growthSub");
      renderGrowth(container);
    } else if (state.activeView === "clean") {
      titleEl.textContent = t("cleanTitle");
      subEl.textContent = t("cleanSub");
      renderClean(container);
    } else if (state.activeView === "uninstall") {
      titleEl.textContent = t("uninstTitle");
      subEl.textContent = t("uninstSub");
      renderUninstall(container);
    } else if (state.activeView === "leftovers") {
      titleEl.textContent = t("leftTitle");
      subEl.textContent = t("leftSub");
      renderLeftovers(container);
    } else if (state.activeView === "ops") {
      titleEl.textContent = t("opsTitle");
      subEl.textContent = t("opsSub");
      renderOps(container);
    }
  }

  // 1. Overview View (Zero reckless 1-click clean button)
  function renderOverview(el) {
    const segsHtml = D.volume.segments
      .map((s) => `<div class="${s.cls}" style="width:${(s.gb / D.volume.totalGB) * 100}%"></div>`)
      .join("");
    const legendHtml = D.volume.segments
      .map(
        (s) => `
      <div class="legend-item">
        <span class="swatch ${s.cls}"></span>
        <span>${tl(s.label)}</span>
        <strong class="tabular">${s.gb.toFixed(1)} GB</strong>
      </div>`
      )
      .join("");

    const topGrowthHtml = D.snapshots["7d"]
      .map(
        (g) => `
      <tr>
        <td class="mono" style="font-size:11.5px;">${g.path}</td>
        <td>${g.owner}</td>
        <td>${tl(g.desc)}</td>
        <td><span class="risk-badge risk-${g.risk}">${g.risk}</span></td>
        <td class="tabular" style="font-weight:700;color:var(--r2-fg);">+${g.deltaGB.toFixed(2)} GB</td>
      </tr>`
      )
      .join("");

    el.innerHTML = `
      <div class="card" style="margin-bottom:14px;">
        <div class="section-header">
          <div>
            <span class="section-title">${t("volumeLabel")}</span>
            <span class="tag" style="margin-left:8px;">APFS · 1,000 GB</span>
          </div>
          <span class="tabular" style="font-weight:700;font-size:15px;">${D.volume.availableImportantGB.toFixed(1)} GB ${t("freeSpace")}</span>
        </div>
        <div class="storage-bar-lg">${segsHtml}</div>
        <div class="legend-row">${legendHtml}</div>
        <div class="metric-strip">
          <div class="metric-box"><div class="label">${t("ovImportantAvail")}</div><div class="val tabular">${D.volume.availableImportantGB.toFixed(1)} GB</div></div>
          <div class="metric-box"><div class="label">${t("ovRawAvail")}</div><div class="val tabular">${D.volume.rawAvailableGB.toFixed(1)} GB</div></div>
          <div class="metric-box"><div class="label">${t("ovPurgeable")}</div><div class="val tabular">${D.volume.purgeableGB.toFixed(1)} GB</div></div>
          <div class="metric-box"><div class="label">${t("ovInaccessible")}</div><div class="val tabular">${D.volume.sipRestrictedDirs} dirs</div></div>
        </div>
      </div>

      <div class="grid-3" style="margin-bottom:14px;">
        <div class="card">
          <div class="section-title" style="color:var(--r2-fg);">⚡ ${t("ovInsight1Title")}</div>
          <p style="color:var(--text-secondary);font-size:12px;margin:6px 0 12px;">${t("ovInsight1Desc")}</p>
          <button class="btn btn-sm" id="ov-go-burst">${t("tabBurstRadar")}</button>
        </div>
        <div class="card">
          <div class="section-title" style="color:var(--r1-fg);">🛡️ ${t("ovInsight2Title")}</div>
          <p style="color:var(--text-secondary);font-size:12px;margin:6px 0 12px;">${t("ovInsight2Desc")}</p>
          <button class="btn btn-primary btn-sm" id="ov-go-clean">${t("navClean")}</button>
        </div>
        <div class="card">
          <div class="section-title" style="color:var(--accent);">📸 ${t("ovInsight3Title")}</div>
          <p style="color:var(--text-secondary);font-size:12px;margin:6px 0 12px;">${t("ovInsight3Desc")}</p>
          <button class="btn btn-sm" id="ov-go-photo">${t("openPhotoHarborBtn")}</button>
        </div>
      </div>

      <div class="card">
        <div class="section-header">
          <span class="section-title">${t("ovTopGrowthTitle")}</span>
          <button class="btn btn-sm" id="ov-all-growth">${t("ovViewAllGrowth")}</button>
        </div>
        <table class="data-table">
          <thead>
            <tr>
              <th>${t("colName")}</th>
              <th>Owner</th>
              <th>Details</th>
              <th>${t("colRisk")}</th>
              <th>Delta (7d)</th>
            </tr>
          </thead>
          <tbody>${topGrowthHtml}</tbody>
        </table>
      </div>
    `;

    document.getElementById("ov-go-burst").onclick = () => {
      state.growthTab = "burst";
      switchView("growth");
    };
    document.getElementById("ov-go-clean").onclick = () => switchView("clean");
    document.getElementById("ov-all-growth").onclick = () => switchView("growth");
    document.getElementById("ov-go-photo").onclick = () => openPhotoModal("~/Pictures");
  }

  // 2. Full Disk Radar (Treemap + 4-Timestamp Table + Inspector)
  function renderRadar(el) {
    const rootNode = getCurrentRadarRoot();
    const children = rootNode.children && rootNode.children.length > 0 ? rootNode.children : [rootNode];
    const selectedNode = findNodeById(D.diskTree, state.selectedRadarId) || children[0];

    const breadcrumbHtml = [
      `<button class="btn btn-sm" data-bc="-1">${t("radarBreadcrumbRoot")}</button>`,
      ...state.radarNodeStack.map((nid, idx) => {
        const n = findNodeById(D.diskTree, nid);
        return `<span style="color:var(--text-tertiary);">/</span><button class="btn btn-sm" data-bc="${idx}">${n ? n.name : nid}</button>`;
      })
    ].join("");

    const tilesHtml = children
      .map(
        (c) => `
      <div class="treemap-tile ${c.id === selectedNode.id ? "selected" : ""}"
           data-tile-id="${c.id}"
           style="background:${c.color || "#007aff"};grid-column:span ${c.spanCols || 4};grid-row:span ${c.spanRows || 1};">
        <div class="treemap-name">${c.name}</div>
        <div class="treemap-size tabular">${c.allocatedGB.toFixed(1)} GB · ${c.risk}</div>
      </div>`
      )
      .join("");

    const rowsHtml = children
      .map(
        (c) => `
      <tr class="${c.id === selectedNode.id ? "selected-row" : ""}" data-row-id="${c.id}">
        <td>
          <div style="font-weight:600;">${c.children && c.children.length ? "📁 " : "📄 "}${c.name}</div>
          <div class="mono" style="font-size:10.5px;color:var(--text-secondary);">${c.path}</div>
        </td>
        <td class="tabular">${c.logicalGB.toFixed(1)} GB</td>
        <td class="tabular" style="font-weight:600;">${c.allocatedGB.toFixed(1)} GB</td>
        <td class="tabular">${c.created}</td>
        <td class="tabular">${c.modified}</td>
        <td class="tabular">${c.accessed}</td>
        <td class="tabular">${c.firstSeen}</td>
        <td><span class="risk-badge risk-${c.risk}">${c.risk}</span></td>
      </tr>`
      )
      .join("");

    el.innerHTML = `
      <div class="radar-layout">
        <div style="display:flex;flex-direction:column;gap:14px;">
          <div class="card">
            <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap;">
              ${breadcrumbHtml}
            </div>
            <div class="treemap-grid">${tilesHtml}</div>
          </div>

          <div class="card" style="padding:0;overflow:hidden;">
            <table class="data-table">
              <thead>
                <tr>
                  <th>${t("colName")}</th>
                  <th>${t("colLogical")}</th>
                  <th>${t("colAllocated")}</th>
                  <th>${t("colCreated")}</th>
                  <th>${t("colModified")}</th>
                  <th>${t("colAccessed")}</th>
                  <th>${t("colFirstSeen")}</th>
                  <th>${t("colRisk")}</th>
                </tr>
              </thead>
              <tbody>${rowsHtml}</tbody>
            </table>
          </div>
        </div>

        <div class="card" style="position:sticky;top:0;">
          <div class="section-header">
            <span class="section-title">${t("inspectorTitle")}</span>
            <span class="risk-badge risk-${selectedNode.risk}">${selectedNode.risk}</span>
          </div>
          <div style="font-weight:700;margin-bottom:4px;">${selectedNode.name}</div>
          <div class="mono" style="font-size:11px;color:var(--text-secondary);margin-bottom:10px;word-break:break-all;">${selectedNode.path}</div>
          <div class="kv-row"><span class="kv-key">${t("colLogical")}</span><span class="kv-val tabular">${selectedNode.logicalGB.toFixed(2)} GB</span></div>
          <div class="kv-row"><span class="kv-key">${t("colAllocated")}</span><span class="kv-val tabular">${selectedNode.allocatedGB.toFixed(2)} GB</span></div>
          <div class="kv-row"><span class="kv-key">${t("colCreated")}</span><span class="kv-val tabular">${selectedNode.created}</span></div>
          <div class="kv-row"><span class="kv-key">${t("colModified")}</span><span class="kv-val tabular">${selectedNode.modified}</span></div>
          <div class="kv-row"><span class="kv-key">${t("colAccessed")}</span><span class="kv-val tabular">${selectedNode.accessed}</span></div>
          <div class="kv-row"><span class="kv-key">${t("colFirstSeen")}</span><span class="kv-val tabular">${selectedNode.firstSeen}</span></div>
          <div style="margin-top:10px;padding:8px;border-radius:6px;background:var(--bg-subtle);font-size:11.5px;">
            ${tl(selectedNode.evidence)}
          </div>
          <div style="display:flex;flex-direction:column;gap:8px;margin-top:12px;">
            ${
              selectedNode.children && selectedNode.children.length
                ? `<button class="btn btn-sm" id="insp-drill-btn">📂 ${state.lang === "zh" ? "下钻子目录" : "Drill Down"}</button>`
                : ""
            }
            <button class="btn btn-sm" id="insp-ql-btn">${t("quickLookBtn")}</button>
            <button class="btn btn-ai btn-sm" id="insp-ai-btn">${t("aiExplainBtn")}</button>
            ${
              selectedNode.isMediaDir
                ? `<button class="btn btn-primary btn-sm" id="insp-photo-btn">${t("openPhotoHarborBtn")}</button>`
                : ""
            }
          </div>
        </div>
      </div>
    `;

    el.querySelectorAll("[data-bc]").forEach((btn) => {
      btn.onclick = () => {
        const idx = parseInt(btn.getAttribute("data-bc"), 10);
        state.radarNodeStack = idx < 0 ? [] : state.radarNodeStack.slice(0, idx + 1);
        const newRoot = getCurrentRadarRoot();
        state.selectedRadarId = newRoot.children && newRoot.children[0] ? newRoot.children[0].id : newRoot.id;
        renderActiveView();
      };
    });

    el.querySelectorAll("[data-tile-id], [data-row-id]").forEach((nodeEl) => {
      nodeEl.onclick = () => {
        state.selectedRadarId = nodeEl.getAttribute("data-tile-id") || nodeEl.getAttribute("data-row-id");
        renderActiveView();
      };
      nodeEl.ondblclick = () => {
        const id = nodeEl.getAttribute("data-tile-id") || nodeEl.getAttribute("data-row-id");
        const n = findNodeById(D.diskTree, id);
        if (n && n.children && n.children.length) {
          state.radarNodeStack.push(id);
          state.selectedRadarId = n.children[0].id;
          renderActiveView();
        }
      };
    });

    const drillBtn = document.getElementById("insp-drill-btn");
    if (drillBtn) {
      drillBtn.onclick = () => {
        state.radarNodeStack.push(selectedNode.id);
        state.selectedRadarId = selectedNode.children[0].id;
        renderActiveView();
      };
    }
    document.getElementById("insp-ql-btn").onclick = () => openQuickLook(selectedNode);
    document.getElementById("insp-ai-btn").onclick = () => openAiDrawer(selectedNode.path, selectedNode.allocatedGB);
    const photoBtn = document.getElementById("insp-photo-btn");
    if (photoBtn) photoBtn.onclick = () => openPhotoModal(selectedNode.path);
  }

  // 3. Growth & Silent Write Radar
  function renderGrowth(el) {
    const tabsHtml = `
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:14px;">
        <div class="segmented">
          <button class="seg-btn ${state.growthTab === "diff" ? "active" : ""}" data-gtab="diff">${t("tabSnapshotDiff")}</button>
          <button class="seg-btn ${state.growthTab === "burst" ? "active" : ""}" data-gtab="burst">${t("tabBurstRadar")}</button>
          <button class="seg-btn ${state.growthTab === "recent" ? "active" : ""}" data-gtab="recent">${t("tabRecentFiles")}</button>
        </div>
        ${
          state.growthTab === "diff"
            ? `<div class="segmented">
                ${["1h", "24h", "7d", "30d"]
                  .map((w) => `<button class="seg-btn ${state.growthWindow === w ? "active" : ""}" data-gwin="${w}">${w}</button>`)
                  .join("")}
              </div>`
            : ""
        }
      </div>`;

    let bodyHtml = "";
    if (state.growthTab === "diff") {
      const rows = D.snapshots[state.growthWindow] || [];
      bodyHtml = `
        <div class="card" style="padding:0;overflow:hidden;">
          <table class="data-table">
            <thead><tr><th>${t("colName")}</th><th>Owner</th><th>Details</th><th>${t("colRisk")}</th><th>Delta (${state.growthWindow})</th><th></th></tr></thead>
            <tbody>
              ${rows
                .map(
                  (r) => `
                <tr>
                  <td class="mono" style="font-size:11.5px;">${r.path}</td>
                  <td>${r.owner}</td>
                  <td>${tl(r.desc)}</td>
                  <td><span class="risk-badge risk-${r.risk}">${r.risk}</span></td>
                  <td class="tabular" style="font-weight:700;color:var(--r2-fg);">+${r.deltaGB.toFixed(2)} GB</td>
                  <td><button class="btn btn-ai btn-sm" data-ai-path="${r.path}" data-ai-gb="${r.deltaGB}">${t("aiExplainBtn")}</button></td>
                </tr>`
                )
                .join("")}
            </tbody>
          </table>
        </div>`;
    } else if (state.growthTab === "burst") {
      bodyHtml = `
        <div class="banner banner-info">
          <span>📡 ${state.radarPaused ? t("mbRadarPaused") : t("mbRadarActive")} · FSEvents + libproc</span>
          <button class="btn btn-sm" id="gr-sim-burst">⚡ ${t("demoBurst")}</button>
        </div>
        <div style="display:flex;flex-direction:column;gap:10px;">
          ${D.burstEvents
            .map(
              (ev) => `
            <div class="card">
              <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:6px;">
                <div>
                  <span class="tag tabular">${ev.time}</span>
                  <strong style="margin-left:6px;" class="mono">${ev.dir}</strong>
                </div>
                <div style="display:flex;align-items:center;gap:8px;">
                  <span class="risk-badge risk-${ev.risk}">${ev.risk}</span>
                  <strong class="tabular" style="color:var(--r3-fg);">+${ev.deltaGB.toFixed(2)} GB / ${ev.windowSec}s</strong>
                </div>
              </div>
              <div class="mono" style="font-size:11px;color:var(--accent);margin-bottom:4px;">libproc: ${ev.chain}</div>
              <div style="display:flex;justify-content:space-between;align-items:center;">
                <span style="font-size:12px;color:var(--text-secondary);">${tl(ev.note)}</span>
                <button class="btn btn-ai btn-sm" data-ai-path="${ev.dir}" data-ai-gb="${ev.deltaGB}">${t("aiExplainBtn")}</button>
              </div>
            </div>`
            )
            .join("")}
        </div>`;
    } else {
      bodyHtml = `
        <div class="card" style="padding:0;overflow:hidden;">
          <table class="data-table">
            <thead><tr><th>${t("colName")}</th><th>Size</th><th>Date Added</th><th>${t("colCreated")}</th><th>${t("colFirstSeen")}</th><th>${t("colRisk")}</th></tr></thead>
            <tbody>
              ${D.recentFiles
                .map(
                  (f) => `
                <tr>
                  <td><div style="font-weight:600;">${f.name}</div><div class="mono" style="font-size:10.5px;color:var(--text-secondary);">${f.path}</div></td>
                  <td class="tabular">${f.sizeGB.toFixed(2)} GB</td>
                  <td class="tabular">${f.added}</td>
                  <td class="tabular">${f.created}</td>
                  <td class="tabular">${f.firstSeen}</td>
                  <td><span class="risk-badge risk-${f.risk}">${f.risk}</span></td>
                </tr>`
                )
                .join("")}
            </tbody>
          </table>
        </div>`;
    }

    el.innerHTML = tabsHtml + bodyHtml;

    el.querySelectorAll("[data-gtab]").forEach((b) => {
      b.onclick = () => {
        state.growthTab = b.getAttribute("data-gtab");
        renderActiveView();
      };
    });
    el.querySelectorAll("[data-gwin]").forEach((b) => {
      b.onclick = () => {
        state.growthWindow = b.getAttribute("data-gwin");
        renderActiveView();
      };
    });
    el.querySelectorAll("[data-ai-path]").forEach((b) => {
      b.onclick = () => openAiDrawer(b.getAttribute("data-ai-path"), parseFloat(b.getAttribute("data-ai-gb")));
    });
    const simBtn = document.getElementById("gr-sim-burst");
    if (simBtn) simBtn.onclick = simulateBurstWrite;
  }

  // 4. Smart Clean & AI/Dev Hunter
  function renderClean(el) {
    const filtered = D.cleanRules.filter((r) => state.cleanCategory === "all" || r.category === state.cleanCategory);
    const activeVer = state.otaState === "applied" ? D.otaPack.availableVersion : D.otaPack.currentVersion;

    el.innerHTML = `
      <div class="banner banner-info" style="margin-bottom:12px;">
        <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
          <span>📦 ${t("otaPackLabel")}: <strong class="mono">${activeVer}</strong></span>
          <span class="tag">${t("otaSigOk")}</span>
        </div>
        <button class="btn btn-sm" id="clean-goto-ota">${state.otaState === "applied" ? t("otaManageBtn") : t("otaCheckBtn")}</button>
      </div>

      <div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:10px;margin-bottom:14px;">
        <div class="segmented">
          <button class="seg-btn ${state.cleanCategory === "all" ? "active" : ""}" data-cat="all">${t("catAll")}</button>
          <button class="seg-btn ${state.cleanCategory === "ai" ? "active" : ""}" data-cat="ai">${t("catAI")}</button>
          <button class="seg-btn ${state.cleanCategory === "dev" ? "active" : ""}" data-cat="dev">${t("catDev")}</button>
          <button class="seg-btn ${state.cleanCategory === "app" ? "active" : ""}" data-cat="app">${t("catApp")}</button>
        </div>
        <div style="display:flex;align-items:center;gap:8px;">
          <span style="font-size:11.5px;color:var(--text-secondary);">${t("rustModeLabel")}</span>
          <div class="segmented">
            <button class="seg-btn ${state.rustMode === "sweep" ? "active" : ""}" data-rmode="sweep">${t("rustModeSweep")}</button>
            <button class="seg-btn ${state.rustMode === "full" ? "active" : ""}" data-rmode="full">${t("rustModeFull")}</button>
          </div>
        </div>
      </div>

      <div style="display:flex;flex-direction:column;gap:10px;">
        ${filtered
          .map((r) => {
            const gb = r.isRustTarget ? (state.rustMode === "sweep" ? r.sizeSweepGB : r.sizeFullGB) : r.sizeGB;
            return `
          <div class="card" style="display:flex;justify-content:space-between;align-items:center;gap:14px;">
            <div style="display:flex;align-items:flex-start;gap:12px;min-width:0;">
              <input type="checkbox" ${r.checked ? "checked" : ""} ${r.selectable ? "" : "disabled"} data-rule-chk="${r.id}" style="margin-top:4px;transform:scale(1.15);" />
              <div style="min-width:0;">
                <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
                  <strong>${tl(r.title)}</strong>
                  <span class="risk-badge risk-${r.risk}">${r.risk}</span>
                  ${r.isOtaNew ? `<span class="tag" style="background:var(--accent-soft);color:var(--accent);font-weight:600;">${t("otaNewTag")} ${D.otaPack.availableVersion}</span>` : ""}
                  ${r.gitStatus ? `<span class="tag mono">git: ${r.gitStatus}</span>` : ""}
                </div>
                <div class="mono" style="font-size:11px;color:var(--text-secondary);margin-top:2px;">${r.path}</div>
                <div style="font-size:11.5px;color:var(--text-secondary);margin-top:4px;">${tl(r.note)}</div>
              </div>
            </div>
            <div style="text-align:right;flex-shrink:0;">
              <div class="tabular" style="font-size:15px;font-weight:700;">${gb.toFixed(1)} GB</div>
              ${!r.selectable ? `<span class="tag" style="margin-top:4px;">🔒 Locked</span>` : ""}
            </div>
          </div>`;
          })
          .join("")}
      </div>
    `;

    const gotoOta = document.getElementById("clean-goto-ota");
    if (gotoOta) {
      gotoOta.onclick = () => {
        state.opsTab = "settings";
        if (state.otaState === "idle") state.otaState = "preview";
        switchView("ops");
      };
    }

    el.querySelectorAll("[data-cat]").forEach((b) => {
      b.onclick = () => {
        state.cleanCategory = b.getAttribute("data-cat");
        renderActiveView();
      };
    });
    el.querySelectorAll("[data-rmode]").forEach((b) => {
      b.onclick = () => {
        state.rustMode = b.getAttribute("data-rmode");
        renderActiveView();
        updateSelectionBar();
      };
    });
    el.querySelectorAll("[data-rule-chk]").forEach((chk) => {
      chk.onchange = () => {
        const rule = D.cleanRules.find((x) => x.id === chk.getAttribute("data-rule-chk"));
        if (rule) {
          rule.checked = chk.checked;
          updateSelectionBar();
        }
      };
    });
    updateSelectionBar();
  }

  // 5. App Uninstaller
  function renderUninstall(el) {
    const app = D.apps.find((a) => a.id === state.selectedAppId) || D.apps[0];
    el.innerHTML = `
      <div class="grid-2" style="grid-template-columns:280px minmax(0,1fr);align-items:start;">
        <div class="card" style="padding:8px;display:flex;flex-direction:column;gap:4px;">
          ${D.apps
            .map(
              (a) => `
            <button class="nav-item ${a.id === app.id ? "active" : ""}" data-app-id="${a.id}">
              <span class="nav-item-left">
                <span>${a.sharedConflict ? "⚠️" : "📦"}</span>
                <span>${a.name}</span>
              </span>
              <span class="nav-badge tabular">${a.totalGB.toFixed(1)}G</span>
            </button>`
            )
            .join("")}
        </div>

        <div class="card">
          <div class="section-header">
            <div>
              <strong style="font-size:15px;">${app.name}</strong>
              <span class="tag mono" style="margin-left:8px;">v${app.version}</span>
              ${app.running ? `<span class="risk-badge risk-R2" style="margin-left:6px;">Running</span>` : ""}
            </div>
            <strong class="tabular" style="font-size:15px;">${app.totalGB.toFixed(2)} GB</strong>
          </div>

          ${
            app.sharedConflict
              ? `<div class="banner banner-warn"><span>⚠️ ${tl(app.conflictReason)}</span></div>`
              : ""
          }

          <div style="background:var(--bg-subtle);padding:10px;border-radius:8px;margin-bottom:12px;font-size:11.5px;">
            <div class="kv-row"><span class="kv-key">Bundle ID</span><span class="kv-val mono">${app.bundleId}</span></div>
            <div class="kv-row"><span class="kv-key">Team ID</span><span class="kv-val mono">${app.teamId}</span></div>
            <div class="kv-row"><span class="kv-key">Container</span><span class="kv-val mono">${app.containerId}</span></div>
            <div class="kv-row"><span class="kv-key">PKG Receipt</span><span class="kv-val mono">${app.pkgReceipt}</span></div>
          </div>

          <table class="data-table">
            <thead><tr><th></th><th>Item</th><th>Path</th><th>Evidence</th><th>${t("colRisk")}</th><th>Size</th></tr></thead>
            <tbody>
              ${app.items
                .map(
                  (it) => `
                <tr>
                  <td><input type="checkbox" ${it.checked ? "checked" : ""} ${it.blocked ? "disabled" : ""} /></td>
                  <td><strong>${tl(it.label)}</strong></td>
                  <td class="mono" style="font-size:10.5px;">${it.path}</td>
                  <td style="font-size:11px;color:var(--text-secondary);">${it.evidence}</td>
                  <td><span class="risk-badge risk-${it.risk}">${it.risk}</span></td>
                  <td class="tabular">${it.sizeGB.toFixed(2)} GB</td>
                </tr>`
                )
                .join("")}
            </tbody>
          </table>
          <div style="display:flex;justify-content:flex-end;margin-top:12px;">
            <button class="btn btn-danger btn-sm" ${app.sharedConflict ? "disabled" : ""} id="uninst-exec-btn">${t("manifestRunBtn")}</button>
          </div>
        </div>
      </div>
    `;

    el.querySelectorAll("[data-app-id]").forEach((b) => {
      b.onclick = () => {
        state.selectedAppId = b.getAttribute("data-app-id");
        renderActiveView();
      };
    });
    const execBtn = document.getElementById("uninst-exec-btn");
    if (execBtn && !app.sharedConflict) {
      execBtn.onclick = () => {
        const items = app.items.filter((i) => i.checked && !i.blocked).map((i) => ({
          id: `${app.id}_${i.group}`,
          title: `${app.name} — ${tl(i.label)}`,
          path: i.path,
          sizeGB: i.sizeGB,
          risk: i.risk
        }));
        openManifestWithItems(items);
      };
    }
  }

  // 6. Leftover Scanner
  function renderLeftovers(el) {
    const list = D.leftovers.filter(
      (l) => !state.whitelistedLeftovers.includes(l.id) && (state.leftoverTier === "all" || l.tier === state.leftoverTier)
    );

    el.innerHTML = `
      <div class="banner banner-purple">
        <span>🗑️ ${t("sentinelBanner")}</span>
        <div class="segmented">
          <button class="seg-btn ${state.leftoverTier === "all" ? "active" : ""}" data-lt="all">${t("catAll")}</button>
          <button class="seg-btn ${state.leftoverTier === "high" ? "active" : ""}" data-lt="high">High</button>
          <button class="seg-btn ${state.leftoverTier === "possible" ? "active" : ""}" data-lt="possible">Possible</button>
          <button class="seg-btn ${state.leftoverTier === "protected" ? "active" : ""}" data-lt="protected">CLI</button>
        </div>
      </div>
      <div style="display:flex;flex-direction:column;gap:10px;">
        ${list
          .map(
            (l) => `
          <div class="card" style="display:flex;justify-content:space-between;align-items:center;gap:12px;">
            <div>
              <div style="display:flex;align-items:center;gap:8px;">
                <strong>${l.name}</strong>
                <span class="tag">${tl(l.tierLabel)}</span>
                <span class="risk-badge risk-${l.risk}">${l.risk}</span>
              </div>
              <div class="mono" style="font-size:11px;color:var(--text-secondary);margin-top:2px;">${l.path}</div>
              <div style="font-size:11.5px;color:var(--text-secondary);margin-top:4px;">${tl(l.evidence)}</div>
            </div>
            <div style="display:flex;align-items:center;gap:8px;">
              <strong class="tabular">${l.sizeGB.toFixed(2)} GB</strong>
              ${
                l.selectable
                  ? `<button class="btn btn-sm" data-wl-id="${l.id}">${t("addWhitelistBtn")}</button>`
                  : ""
              }
            </div>
          </div>`
          )
          .join("")}
      </div>
    `;

    el.querySelectorAll("[data-lt]").forEach((b) => {
      b.onclick = () => {
        state.leftoverTier = b.getAttribute("data-lt");
        renderActiveView();
      };
    });
    el.querySelectorAll("[data-wl-id]").forEach((b) => {
      b.onclick = () => {
        state.whitelistedLeftovers.push(b.getAttribute("data-wl-id"));
        showToast("✓ Whitelisted");
        renderActiveView();
      };
    });
  }

  // 7. Exact Duplicates, Operations Audit & Settings
  function renderOps(el) {
    const tabs = `
      <div class="segmented" style="margin-bottom:14px;">
        <button class="seg-btn ${state.opsTab === "duplicates" ? "active" : ""}" data-otab="duplicates">${t("tabDuplicates")}</button>
        <button class="seg-btn ${state.opsTab === "audit" ? "active" : ""}" data-otab="audit">${t("tabAuditLog")}</button>
        <button class="seg-btn ${state.opsTab === "settings" ? "active" : ""}" data-otab="settings">${t("tabSettings")}</button>
      </div>`;

    let body = "";
    if (state.opsTab === "duplicates") {
      body = `
        <div class="banner banner-info">
          <span>🧬 SHA-256 Exact Match Only · Hardlinks deduplicated</span>
          <button class="btn btn-primary btn-sm" id="dup-photo-btn">${t("openPhotoHarborBtn")}</button>
        </div>
        <div style="display:flex;flex-direction:column;gap:10px;">
          ${D.duplicates
            .map(
              (d) => `
            <div class="card">
              <div class="section-header">
                <div>
                  <strong>${d.name}</strong>
                  <span class="tag mono" style="margin-left:8px;">SHA-256: ${d.sha256}</span>
                  ${d.hardlinkDedup ? `<span class="tag" style="margin-left:6px;">Hardlink Deduped</span>` : ""}
                </div>
                <strong class="tabular">${d.sizeGB.toFixed(2)} GB</strong>
              </div>
              ${d.files
                .map(
                  (f) => `
                <div class="kv-row">
                  <span class="mono" style="font-size:11.5px;">${f.path}</span>
                  <span class="risk-badge ${f.keep ? "risk-R1" : "risk-R2"}">${f.keep ? "KEEP" : "Trash Candidate"}</span>
                </div>`
                )
                .join("")}
            </div>`
            )
            .join("")}
        </div>`;
    } else if (state.opsTab === "audit") {
      body = `
        <div class="card" style="padding:0;overflow:hidden;">
          <table class="data-table">
            <thead><tr><th>Time</th><th>Operation</th><th>Est.</th><th>Actual Freed</th><th>Action</th></tr></thead>
            <tbody>
              ${D.operations
                .map(
                  (op) => `
                <tr>
                  <td class="tabular">${op.time}</td>
                  <td><strong>${tl(op.title)}</strong> <span class="tag">${op.count} items</span></td>
                  <td class="tabular">${op.estGB.toFixed(2)} GB</td>
                  <td class="tabular" style="font-weight:700;color:var(--r1-fg);">${op.undone ? "0.00 GB" : op.actualGB.toFixed(2) + " GB"}</td>
                  <td>
                    ${
                      op.undone
                        ? `<span class="tag">${t("undoneTag")}</span>`
                        : `<button class="btn btn-sm" data-undo-op="${op.id}">${t("undoBtn")}</button>`
                    }
                  </td>
                </tr>`
                )
                .join("")}
            </tbody>
          </table>
        </div>`;
    } else {
      const activeVer = state.otaState === "applied" ? D.otaPack.availableVersion : D.otaPack.currentVersion;
      let otaExtraHtml = "";
      if (state.otaState === "preview") {
        otaExtraHtml = `
          <div style="margin-top:10px;padding:10px;border-radius:8px;background:var(--bg-subtle);border:1px solid var(--accent);">
            <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:6px;">
              <strong>New: <span class="mono">${D.otaPack.availableVersion}</span></strong>
              <span class="risk-badge risk-R1">${t("otaSigOk")}</span>
            </div>
            <div style="font-size:11px;color:var(--r1-fg);margin-bottom:6px;">${t("otaDenyOk")}</div>
            <p style="font-size:11.5px;color:var(--text-secondary);margin:0 0 8px;">${tl(D.otaPack.changelog)}</p>
            <div style="display:flex;flex-direction:column;gap:4px;margin-bottom:10px;">
              ${D.otaPack.newRules.map((nr) => `<div class="mono" style="font-size:11px;">+ ${tl(nr.title)} (${nr.path} · ${nr.sizeGB} GB)</div>`).join("")}
            </div>
            <button class="btn btn-primary btn-sm" id="ota-apply-btn">${t("otaApplyAction")}</button>
          </div>`;
      } else if (state.otaState === "applied") {
        otaExtraHtml = `
          <div style="margin-top:10px;padding:10px;border-radius:8px;background:var(--r1-bg);display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:8px;">
            <span style="font-size:12px;font-weight:600;color:var(--r1-fg);">✓ ${D.otaPack.availableVersion} Active (No Restart)</span>
            <div style="display:flex;gap:6px;">
              <button class="btn btn-sm" id="ota-jump-clean">${t("otaJumpCleanBtn")}</button>
              <button class="btn btn-danger btn-sm" id="ota-rollback-btn">${t("otaRollbackAction")}</button>
            </div>
          </div>`;
      }

      body = `
        <div class="grid-2">
          <div class="card">
            <div class="section-title" style="margin-bottom:10px;">🌐 i18n (.xcstrings) & PhotoHarbor</div>
            <div class="kv-row">
              <span class="kv-key">Language</span>
              <span class="kv-val">
                <div class="segmented">
                  <button class="seg-btn ${state.langMode === "system" ? "active" : ""}" data-lmode="system">${t("langFollowSys")}</button>
                  <button class="seg-btn ${state.langMode === "zh" ? "active" : ""}" data-lmode="zh">${t("langZh")}</button>
                  <button class="seg-btn ${state.langMode === "en" ? "active" : ""}" data-lmode="en">${t("langEn")}</button>
                </div>
              </span>
            </div>
            <div style="margin-top:12px;padding-top:10px;border-top:1px solid var(--border-hairline);">
              <div class="section-title" style="margin-bottom:6px;">${t("aiConfigTitle")}</div>
              <div class="segmented" style="margin-bottom:8px;">
                <button class="seg-btn ${state.aiConfig.mode === "off" ? "active" : ""}" data-aimode="off">${t("aiModeOff")}</button>
                <button class="seg-btn ${state.aiConfig.mode === "local" ? "active" : ""}" data-aimode="local">${t("aiModeLocal")}</button>
                <button class="seg-btn ${state.aiConfig.mode === "remote" ? "active" : ""}" data-aimode="remote">${t("aiModeRemote")}</button>
              </div>
              ${
                state.aiConfig.mode === "off"
                  ? `<div style="font-size:11.5px;color:var(--text-secondary);">${t("aiUnconfiguredDesc")}</div>`
                  : state.aiConfig.mode === "local"
                  ? `
                  <div class="kv-row"><span class="kv-key">${t("aiEndpointLabel")}</span><span class="kv-val mono">${state.aiConfig.localUrl}</span></div>
                  <div class="kv-row"><span class="kv-key">${t("aiModelLabel")}</span><span class="kv-val mono">${state.aiConfig.localModel}</span></div>
                  <div style="display:flex;justify-content:space-between;align-items:center;margin-top:8px;">
                    <span class="tag">${t("aiProtocolBadge")}</span>
                    <button class="btn btn-sm" id="btn-test-ai">${t("aiTestBtn")}</button>
                  </div>`
                  : `
                  <div class="kv-row"><span class="kv-key">${t("aiEndpointLabel")}</span><span class="kv-val mono">${state.aiConfig.remoteUrl}</span></div>
                  <div class="kv-row"><span class="kv-key">${t("aiModelLabel")}</span><span class="kv-val mono">${state.aiConfig.remoteModel}</span></div>
                  <div class="kv-row"><span class="kv-key">${t("aiKeyLabel")}</span><span class="kv-val mono">${state.aiConfig.remoteKeyMasked}</span></div>
                  <div style="display:flex;justify-content:space-between;align-items:center;margin-top:8px;">
                    <span class="tag">${t("aiProtocolBadge")}</span>
                    <button class="btn btn-sm" id="btn-test-ai">${t("aiTestBtn")}</button>
                  </div>`
              }
            </div>
            <div style="margin-top:12px;padding-top:10px;border-top:1px solid var(--border-hairline);">
              <div class="section-title" style="margin-bottom:6px;">📸 PhotoHarbor Companion</div>
              <div class="kv-row"><span class="kv-key">Schemes</span><span class="kv-val mono">spaceguard:// ↔ photoharbor://</span></div>
              <div class="kv-row"><span class="kv-key">Install State</span><span class="kv-val">${state.photoInstalled ? "Installed" : "Not Installed"}</span></div>
            </div>
          </div>

          <div class="card">
            <div class="section-title" style="margin-bottom:8px;">${t("otaCardTitle")}</div>
            <div style="font-size:11.5px;color:var(--text-secondary);margin-bottom:10px;">${t("otaPriorityDesc")}</div>
            <div class="kv-row"><span class="kv-key">${t("otaPackLabel")}</span><span class="kv-val mono"><strong>${activeVer}</strong></span></div>
            <div class="kv-row"><span class="kv-key">Signature</span><span class="kv-val mono" style="color:var(--r1-fg);">${D.otaPack.signature}</span></div>
            ${
              state.otaState === "idle"
                ? `<div style="margin-top:10px;"><button class="btn btn-primary btn-sm" id="ota-check-btn">${t("otaCheckAction")}</button></div>`
                : otaExtraHtml
            }
          </div>
        </div>`;
    }

    el.innerHTML = tabs + body;
    el.querySelectorAll("[data-otab]").forEach((b) => {
      b.onclick = () => {
        state.opsTab = b.getAttribute("data-otab");
        renderActiveView();
      };
    });
    const dupPhoto = document.getElementById("dup-photo-btn");
    if (dupPhoto) dupPhoto.onclick = () => openPhotoModal("~/Pictures");

    el.querySelectorAll("[data-undo-op]").forEach((b) => {
      b.onclick = () => {
        const op = D.operations.find((x) => x.id === b.getAttribute("data-undo-op"));
        if (op && !op.undone) {
          op.undone = true;
          D.volume.availableImportantGB = Math.max(0, D.volume.availableImportantGB - op.actualGB);
          updateGlobalChrome();
          renderActiveView();
          showToast(`↩ ${t("undoBtn")} (${op.actualGB.toFixed(2)} GB)`);
        }
      };
    });

    el.querySelectorAll("[data-lmode]").forEach((b) => {
      b.onclick = () => {
        state.langMode = b.getAttribute("data-lmode");
        state.lang = state.langMode === "en" ? "en" : "zh";
        updateGlobalChrome();
        renderActiveView();
      };
    });
    const otaCheck = document.getElementById("ota-check-btn");
    if (otaCheck) {
      otaCheck.onclick = () => {
        state.otaState = "preview";
        renderActiveView();
      };
    }
    const otaApply = document.getElementById("ota-apply-btn");
    if (otaApply) {
      otaApply.onclick = () => {
        for (const nr of D.otaPack.newRules) {
          if (!D.cleanRules.some((r) => r.id === nr.id)) {
            D.cleanRules.unshift(Object.assign({}, nr, { checked: false }));
          }
        }
        state.otaState = "applied";
        renderActiveView();
        showToast(`✓ OTA ${D.otaPack.availableVersion} Applied`);
      };
    }
    const otaJump = document.getElementById("ota-jump-clean");
    if (otaJump) otaJump.onclick = () => switchView("clean");
    const otaRollback = document.getElementById("ota-rollback-btn");
    if (otaRollback) {
      otaRollback.onclick = () => {
        const otaIds = new Set(D.otaPack.newRules.map((x) => x.id));
        D.cleanRules = D.cleanRules.filter((r) => !otaIds.has(r.id));
        state.otaState = "idle";
        updateSelectionBar();
        renderActiveView();
        showToast(`↩ Rolled back to ${D.otaPack.currentVersion}`);
      };
    }

    el.querySelectorAll("[data-aimode]").forEach((b) => {
      b.onclick = () => {
        state.aiConfig.mode = b.getAttribute("data-aimode");
        renderActiveView();
      };
    });
    const testAiBtn = document.getElementById("btn-test-ai");
    if (testAiBtn) {
      testAiBtn.onclick = () => {
        const ep = state.aiConfig.mode === "local" ? state.aiConfig.localUrl : state.aiConfig.remoteUrl;
        showToast(`✓ Protocol v1 JSON Mode OK (${ep})`);
      };
    }
  }

  // Drawers & Modals
  function openAiDrawer(path, sizeGB) {
    const drawer = document.getElementById("ai-drawer");
    const body = document.getElementById("ai-drawer-body");
    const saveBtn = document.getElementById("ai-save-rule-btn");

    if (state.aiConfig.mode === "off") {
      saveBtn.style.display = "none";
      body.innerHTML = `
        <div class="card">
          <div class="section-title" style="margin-bottom:6px;">${t("aiUnconfiguredTitle")}</div>
          <p style="font-size:12px;color:var(--text-secondary);margin:0 0 12px;">${t("aiUnconfiguredDesc")}</p>
          <button class="btn btn-primary btn-sm" id="ai-goto-setup">${t("aiGoSetupBtn")}</button>
        </div>
      `;
      drawer.classList.add("open");
      document.getElementById("ai-goto-setup").onclick = () => {
        drawer.classList.remove("open");
        state.opsTab = "settings";
        switchView("ops");
      };
      return;
    }

    saveBtn.style.display = "inline-flex";
    const maskedPayload = JSON.stringify(
      {
        protocolVersion: "1.0",
        locale: state.lang === "zh" ? "zh-Hans" : "en",
        maskedPath: path.replace(/^\/Users\/[^/]+/, "~"),
        nodeType: "directory",
        allocatedBytes: Math.round((sizeGB || 4.15) * 1073741824),
        fileCount: 1248,
        extensionHistogram: { ".log": 420, ".tmp": 310, ".rlib": 18, ".sqlite-wal": 2 },
        sampleEntries: ["sandbox-worker.log", "build-cache-v2", "temp-index"],
        fileContentsRead: false
      },
      null,
      2
    );

    const responseObj =
      state.lang === "zh"
        ? {
            schemaVersion: "1.0",
            ownerApp: "Qoder AI 桌面端运行沙盒",
            category: "agent_sandbox",
            purpose: "后台执行代码索引与临时沙盒运行产生的缓存与日志目录。",
            deleteConsequence: "移入废纸篓后，下次启动 Qoder 时会重新建立沙盒索引（约 20 秒），不丢失账号或源码。",
            suggestedRisk: "R1",
            confidence: "high",
            evidenceBasis: ["maskedPath prefix", "extensionHistogram (.log/.tmp)"],
            recommendedAction: "trash_candidate"
          }
        : {
            schemaVersion: "1.0",
            ownerApp: "Qoder AI Desktop Runtime Sandbox",
            category: "agent_sandbox",
            purpose: "Background indexing and ephemeral sandbox execution cache/logs.",
            deleteConsequence: "Safe to Trash; Qoder rebuilds index (~20s) on next launch with zero source loss.",
            suggestedRisk: "R1",
            confidence: "high",
            evidenceBasis: ["maskedPath prefix", "extensionHistogram (.log/.tmp)"],
            recommendedAction: "trash_candidate"
          };

    const epLabel =
      state.aiConfig.mode === "local"
        ? `Local · ${state.aiConfig.localModel} (${state.aiConfig.localUrl})`
        : `Remote · ${state.aiConfig.remoteModel} (${state.aiConfig.remoteUrl})`;

    body.innerHTML = `
      <div class="banner banner-purple" style="margin-bottom:0;">
        <span style="font-size:11.5px;">${t("aiPrivacyBadge")}</span>
      </div>
      <div class="kv-row"><span class="kv-key">Endpoint</span><span class="kv-val mono">${epLabel}</span></div>
      <div class="kv-row"><span class="kv-key">Standard</span><span class="kv-val"><span class="tag">${t("aiProtocolBadge")}</span></span></div>
      <div class="kv-row"><span class="kv-key">Target</span><span class="kv-val mono">${path}</span></div>
      <details>
        <summary style="cursor:pointer;font-size:12px;font-weight:600;color:var(--accent);">${t("aiPayloadToggle")}</summary>
        <pre class="code-box" style="margin-top:8px;">${maskedPayload}</pre>
      </details>
      <div class="card">
        <div class="kv-row"><span class="kv-key">Owner</span><span class="kv-val"><strong>${responseObj.ownerApp}</strong></span></div>
        <div class="kv-row"><span class="kv-key">Category</span><span class="kv-val mono">${responseObj.category} (${responseObj.confidence})</span></div>
        <div class="kv-row"><span class="kv-key">Purpose</span><span class="kv-val">${responseObj.purpose}</span></div>
        <div class="kv-row"><span class="kv-key">Impact</span><span class="kv-val">${responseObj.deleteConsequence}</span></div>
        <div class="kv-row"><span class="kv-key">Risk & Action</span><span class="kv-val"><span class="risk-badge risk-${responseObj.suggestedRisk}">${responseObj.suggestedRisk} · ${responseObj.recommendedAction}</span></span></div>
      </div>
      <details>
        <summary style="cursor:pointer;font-size:12px;font-weight:600;color:var(--accent);">${t("aiResponseJsonToggle")}</summary>
        <pre class="code-box" style="margin-top:8px;">${JSON.stringify(responseObj, null, 2)}</pre>
      </details>
    `;

    drawer.classList.add("open");
    saveBtn.onclick = () => {
      state.savedCustomRules.push(path);
      drawer.classList.remove("open");
      showToast(`✓ ${t("aiSaveRuleBtn")}: ${path}`);
    };
  }

  let pendingManifestItems = [];
  function openManifestWithItems(items) {
    pendingManifestItems = items;
    const drawer = document.getElementById("manifest-drawer");
    const body = document.getElementById("manifest-drawer-body");
    const footer = document.getElementById("manifest-drawer-footer");
    footer.style.display = "flex";

    const totalGB = items.reduce((a, b) => a + b.sizeGB, 0);
    body.innerHTML = `
      <div class="banner banner-info" style="margin-bottom:0;">
        <span style="font-size:11.5px;">${t("manifestDenyBadge")}</span>
      </div>
      <div style="font-weight:700;font-size:14px;" class="tabular">${items.length} ${t("itemsUnit")} · ${t("estReclaim")} ${totalGB.toFixed(2)} GB</div>
      ${items
        .map(
          (i) => `
        <div class="card" style="padding:10px 12px;">
          <div style="display:flex;justify-content:space-between;align-items:center;">
            <strong>${i.title}</strong>
            <span class="risk-badge risk-${i.risk}">${i.risk}</span>
          </div>
          <div style="display:flex;justify-content:space-between;margin-top:4px;font-size:11px;color:var(--text-secondary);">
            <span class="mono">${i.path}</span>
            <strong class="tabular">${i.sizeGB.toFixed(2)} GB</strong>
          </div>
        </div>`
        )
        .join("")}
    `;
    drawer.classList.add("open");
  }

  function executeManifest() {
    const body = document.getElementById("manifest-drawer-body");
    const footer = document.getElementById("manifest-drawer-footer");
    const totalGB = pendingManifestItems.reduce((a, b) => a + b.sizeGB, 0);
    const actualGB = Number((totalGB * 0.985).toFixed(2));

    // Update dataset state & record audit operation
    for (const item of pendingManifestItems) {
      const rule = D.cleanRules.find((r) => r.id === item.id);
      if (rule) rule.checked = false;
    }
    D.volume.availableImportantGB = Number((D.volume.availableImportantGB + actualGB).toFixed(1));
    D.operations.unshift({
      id: "op_" + Date.now(),
      time: new Date().toTimeString().slice(0, 8),
      title: {
        zh: `安全移入废纸篓 (${pendingManifestItems.length} 项)`,
        en: `Moved ${pendingManifestItems.length} items to Trash`
      },
      count: pendingManifestItems.length,
      estGB: totalGB,
      actualGB,
      status: "completed",
      undone: false
    });

    footer.style.display = "none";
    body.innerHTML = `
      <div class="card" style="border-color:var(--r1-fg);">
        <div style="font-size:15px;font-weight:700;color:var(--r1-fg);margin-bottom:8px;">✓ ${t("manifestDoneTitle")}</div>
        <div class="kv-row"><span class="kv-key">lstat TOCTOU</span><span class="kv-val">${pendingManifestItems.length}/${pendingManifestItems.length} Verified</span></div>
        <div class="kv-row"><span class="kv-key">${t("estReclaim")}</span><span class="kv-val tabular">${totalGB.toFixed(2)} GB</span></div>
        <div class="kv-row"><span class="kv-key">Actual Volume Delta</span><span class="kv-val tabular" style="font-weight:700;color:var(--r1-fg);">+${actualGB.toFixed(2)} GB</span></div>
      </div>
    `;
    updateGlobalChrome();
    renderActiveView();
    showToast(`✓ +${actualGB.toFixed(2)} GB`);
  }

  function openPhotoModal(path) {
    const modal = document.getElementById("photo-modal");
    const body = document.getElementById("photo-modal-body");
    const url = `photoharbor://scan?path=${encodeURIComponent(path)}&mode=similar&source=spaceguard`;

    if (state.photoInstalled) {
      body.innerHTML = `
        <div class="banner banner-info" style="margin-bottom:0;">
          <span>✓ ${t("demoPhotoInstalled")}</span>
        </div>
        <div style="font-size:12.5px;">${state.lang === "zh" ? "检测到本地已安装 PhotoHarbor，将携带当前目录直接唤起视觉相似照片/视频去重扫描：" : "PhotoHarbor is installed locally. Ready to launch perceptual media scan for:"}</div>
        <pre class="code-box">${url}</pre>
        <div style="display:flex;justify-content:flex-end;">
          <button class="btn btn-primary btn-sm" id="photo-launch-sim">${state.lang === "zh" ? "立即唤起 PhotoHarbor" : "Launch PhotoHarbor"}</button>
        </div>
      `;
    } else {
      body.innerHTML = `
        <div class="banner banner-warn" style="margin-bottom:0;">
          <span>ℹ️ ${t("demoPhotoMissing")}</span>
        </div>
        <div class="card">
          <strong>PhotoHarbor — ${state.lang === "zh" ? "相似照片与视频清理伴侣" : "Similar Photo & Video Cleaner"}</strong>
          <p style="font-size:12px;color:var(--text-secondary);margin:6px 0 0;">
            ${state.lang === "zh"
              ? "SpaceGuard 专注全盘空间与精确重复文件，不重复造轮子；安装 PhotoHarbor 后可一键无缝清理连拍、相似照片与转码重复视频。"
              : "SpaceGuard handles full-disk insight & exact duplicates. Install PhotoHarbor for perceptual burst-photo & video deduplication."}
          </p>
        </div>
        <div style="display:flex;justify-content:flex-end;">
          <button class="btn btn-primary btn-sm" id="photo-launch-sim">${state.lang === "zh" ? "前往 PhotoHarbor 官网" : "Open PhotoHarbor Page"}</button>
        </div>
      `;
    }
    modal.classList.add("open");
    document.getElementById("photo-launch-sim").onclick = () => {
      modal.classList.remove("open");
      showToast(state.photoInstalled ? `🚀 ${url}` : "🌐 Opening PhotoHarbor Landing Page");
    };
  }

  function openQuickLook(node) {
    const modal = document.getElementById("ql-modal");
    document.getElementById("ql-modal-body").innerHTML = `
      <div class="kv-row"><span class="kv-key">Name</span><span class="kv-val"><strong>${node.name}</strong></span></div>
      <div class="kv-row"><span class="kv-key">Path</span><span class="kv-val mono">${node.path}</span></div>
      <div class="kv-row"><span class="kv-key">Allocated</span><span class="kv-val tabular">${node.allocatedGB.toFixed(2)} GB</span></div>
      <div class="kv-row"><span class="kv-key">TN3150 Dataless Guard</span><span class="kv-val">IOPOL_MATERIALIZE_DATALESS_FILES_OFF ✓</span></div>
      <div style="padding:10px;background:var(--bg-subtle);border-radius:8px;font-size:11.5px;color:var(--text-secondary);">
        ${tl(node.evidence)}
      </div>
    `;
    modal.classList.add("open");
  }

  function simulateBurstWrite() {
    const newEvt = {
      id: "be_" + Date.now(),
      time: new Date().toTimeString().slice(0, 8),
      dir: "~/.codex/worktrees/live-sim/target",
      deltaGB: 2.65,
      windowSec: 68,
      process: "rustc",
      pid: 51920,
      chain: "rustc ← cargo (51901) ← codex (51800)",
      risk: "R1",
      note: {
        zh: "⚡ 实时模拟：FSEvents 捕获 Codex 后台静默编译增量。",
        en: "⚡ Simulated: FSEvents traced silent background Codex Rust build."
      }
    };
    D.burstEvents.unshift(newEvt);
    document.getElementById("mb-pulse-dot").classList.add("alert");
    updateGlobalChrome();
    if (state.activeView === "growth") renderActiveView();
    showToast(`⚡ ${newEvt.chain} (+${newEvt.deltaGB} GB)`);
  }

  function toggleLanguage() {
    state.lang = state.lang === "zh" ? "en" : "zh";
    updateGlobalChrome();
    renderActiveView();
  }

  // Bind Global Events
  document.getElementById("btn-lang-toggle").onclick = toggleLanguage;
  document.getElementById("btn-theme-toggle").onclick = () => {
    state.theme = state.theme === "light" ? "dark" : "light";
    updateGlobalChrome();
  };
  document.getElementById("btn-sim-burst").onclick = simulateBurstWrite;
  document.getElementById("btn-photoharbor-state").onclick = (e) => {
    state.photoInstalled = !state.photoInstalled;
    e.currentTarget.classList.toggle("active", state.photoInstalled);
    updateGlobalChrome();
    if (state.activeView === "ops") renderActiveView();
  };

  document.getElementById("menubar-extra-btn").onclick = (e) => {
    const pop = document.getElementById("menubar-popover");
    pop.classList.toggle("open");
    e.currentTarget.classList.toggle("open", pop.classList.contains("open"));
  };
  document.getElementById("mb-btn-pause").onclick = () => {
    state.radarPaused = !state.radarPaused;
    updateGlobalChrome();
    if (state.activeView === "growth") renderActiveView();
  };
  document.getElementById("mb-btn-snapshot").onclick = () => showToast("📸 Snapshot saved (SQLite WAL)");
  document.getElementById("mb-btn-open-main").onclick = () => {
    document.getElementById("menubar-popover").classList.remove("open");
    switchView("overview");
  };

  document.getElementById("btn-snapshot-now").onclick = () => showToast("📸 Snapshot saved (SQLite WAL)");
  document.getElementById("btn-rescan-now").onclick = () => showToast("🔄 Rescan completed (APFS physical blocks)");

  document.querySelectorAll(".nav-item[data-view]").forEach((btn) => {
    btn.onclick = () => switchView(btn.getAttribute("data-view"));
  });

  document.getElementById("btn-clear-sel").onclick = () => {
    D.cleanRules.forEach((r) => {
      if (r.selectable) r.checked = false;
    });
    renderActiveView();
  };
  document.getElementById("btn-open-manifest").onclick = () => openManifestWithItems(getSelectedCleanItems());

  document.getElementById("ai-close-btn").onclick = () => document.getElementById("ai-drawer").classList.remove("open");
  document.getElementById("ai-close-btn-2").onclick = () => document.getElementById("ai-drawer").classList.remove("open");
  document.getElementById("manifest-close-btn").onclick = () => document.getElementById("manifest-drawer").classList.remove("open");
  document.getElementById("manifest-cancel-btn").onclick = () => document.getElementById("manifest-drawer").classList.remove("open");
  document.getElementById("manifest-exec-btn").onclick = executeManifest;
  document.getElementById("photo-close-btn").onclick = () => document.getElementById("photo-modal").classList.remove("open");
  document.getElementById("ql-close-btn").onclick = () => document.getElementById("ql-modal").classList.remove("open");

  // Initial Boot
  updateGlobalChrome();
  renderActiveView();
})();
