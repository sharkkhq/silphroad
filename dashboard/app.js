(() => {
  "use strict";

  const MAX_SLOT = 253;

  const state = {
    road: null,
    loading: false,
    lastRefreshed: null,
    busyKeys: new Set(),
    issuedInvite: null,
    verifiedKeys: new Map(), // slot -> public_key string checked by operator
    slotEditedByUser: false,
    filterText: "",
    savingAccess: false,
    expanded: new Set(),
    request: 0
  };

  const els = {
    lastRefreshed: document.getElementById("last-refreshed"),
    refreshBtn: document.getElementById("refresh-btn"),
    alertBanner: document.getElementById("alert-banner"),
    alertTitle: document.getElementById("alert-title"),
    alertMessage: document.getElementById("alert-message"),
    alertDismiss: document.getElementById("alert-dismiss"),
    roadId: document.getElementById("road-id"),
    roadVersion: document.getElementById("road-version"),
    roadCounts: document.getElementById("road-counts"),
    hubEndpoint: document.getElementById("hub-endpoint"),
    copyHubBtn: document.getElementById("copy-hub-btn"),
    hubKey: document.getElementById("hub-key"),
    copyHubKeyBtn: document.getElementById("copy-hub-key-btn"),
    inviteForm: document.getElementById("invite-form"),
    inviteSlot: document.getElementById("invite-slot"),
    inviteSlotPreview: document.getElementById("invite-slot-preview"),
    inviteSlotHint: document.getElementById("invite-slot-hint"),
    inviteSubmit: document.getElementById("invite-submit"),
    issuedCard: document.getElementById("issued-card"),
    issuedCardTitle: document.getElementById("issued-card-title"),
    issuedDismiss: document.getElementById("issued-dismiss"),
    issuedCommand: document.getElementById("issued-command"),
    issuedInvitation: document.getElementById("issued-invitation"),
    copyCommandBtn: document.getElementById("copy-command-btn"),
    copyInvitationBtn: document.getElementById("copy-invitation-btn"),
    invitedSlotsList: document.getElementById("invited-slots-list"),
    addDevice: document.getElementById("add-device"),
    setup: document.getElementById("setup"),
    unused: document.getElementById("unused"),
    pending: document.getElementById("pending"),
    pendingList: document.getElementById("pending-list"),
    rosterSearch: document.getElementById("roster-search"),
    matrixDetails: document.getElementById("matrix-details"),
    matrixContainer: document.getElementById("matrix-container"),
    rosterList: document.getElementById("roster-list")
  };

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) {
      node.className = className;
    }
    if (text !== undefined && text !== null) {
      node.textContent = String(text);
    }
    return node;
  }

  function clearNode(node) {
    while (node.firstChild) {
      node.removeChild(node.firstChild);
    }
  }

  function isValidSlot(n) {
    return Number.isInteger(n) && n >= 0 && n <= MAX_SLOT;
  }

  function tunnelIp(slot) {
    if (!isValidSlot(slot)) {
      return "—";
    }
    return "10.10.0." + String(slot + 1);
  }

  function formatTime(date) {
    if (!date) {
      return "Not yet loaded";
    }
    return date.toLocaleTimeString([], {
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit"
    });
  }

  function showNotice(kind, title, message) {
    els.alertTitle.textContent = title;
    els.alertMessage.textContent = message;
    els.alertBanner.classList.toggle("is-success", kind === "success");
    els.alertBanner.hidden = false;
  }

  function clearNotice() {
    els.alertBanner.hidden = true;
    els.alertBanner.classList.remove("is-success");
    els.alertTitle.textContent = "";
    els.alertMessage.textContent = "";
  }

  function flashButtonLabel(button, tempLabel) {
    if (!button) {
      return;
    }
    if (!button.dataset.origLabel) {
      button.dataset.origLabel = button.textContent;
    }
    if (button._flashTimer) {
      window.clearTimeout(button._flashTimer);
    }
    button.classList.add("ph-copied");
    button.textContent = tempLabel;
    button._flashTimer = window.setTimeout(() => {
      button.classList.remove("ph-copied");
      button.textContent = button.dataset.origLabel;
      button._flashTimer = null;
    }, 1800);
  }

  async function copyText(text, button) {
    if (!text) {
      return;
    }
    let copied = false;
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      try {
        await navigator.clipboard.writeText(text);
        copied = true;
      } catch (_err) {
        copied = false;
      }
    }
    if (!copied) {
      const area = document.createElement("textarea");
      area.value = text;
      area.setAttribute("readonly", "");
      area.className = "sr-only";
      document.body.appendChild(area);
      area.select();
      try {
        copied = document.execCommand("copy");
      } catch (_err) {
        copied = false;
      }
      document.body.removeChild(area);
    }
    if (copied) {
      flashButtonLabel(button, "Copied");
    } else {
      showNotice("error", "Clipboard unavailable", "Select the text manually and copy it from the field.");
    }
  }

  async function apiRequest(path, method, payload) {
    const options = {
      method: method || "GET",
      credentials: "same-origin",
      headers: {
        Accept: "application/json"
      }
    };
    if (payload !== undefined) {
      options.headers["Content-Type"] = "application/json";
      options.body = JSON.stringify(payload);
    }

    let response;
    try {
      response = await fetch(path, options);
    } catch (_err) {
      throw new Error("Check your network connection and try refreshing the page.");
    }

    const rawText = await response.text();
    let data = null;
    if (rawText) {
      try {
        data = JSON.parse(rawText);
      } catch (_err) {
        data = null;
      }
    }

    if (!response.ok) {
      if (response.status === 401) throw new Error("Reload this page and sign in again.");
      if (response.status === 409) throw new Error("The device or its permissions may have changed. Refresh and check before trying again.");
      if (data && typeof data.error === "string" && data.error.trim()) {
        throw new Error(data.error.trim());
      }
      throw new Error("Request failed (HTTP " + response.status + (response.statusText ? " " + response.statusText : "") + ").");
    }

    return data === null ? {} : data;
  }

  function normalizeRoad(raw) {
    const membersRaw = Array.isArray(raw && raw.members) ? raw.members : [];
    const members = membersRaw
      .filter((m) => m && isValidSlot(Number(m.slot)))
      .map((m) => {
        const grantsRaw = Array.isArray(m.grants) ? m.grants : [];
        const grants = Array.from(
          new Set(
            grantsRaw
              .map((g) => Number(g))
              .filter((g) => isValidSlot(g))
          )
        ).sort((a, b) => a - b);
        return {
          slot: Number(m.slot),
          name: typeof m.name === "string" ? m.name : "",
          public_key: typeof m.public_key === "string" ? m.public_key : "",
          approved: Boolean(m.approved),
          grants,
          endpoint: typeof m.endpoint === "string" ? m.endpoint : ""
        };
      })
      .sort((a, b) => a.slot - b.slot);

    const invitedRaw = Array.isArray(raw && raw.invited) ? raw.invited : [];
    const invited = Array.from(
      new Set(
        invitedRaw
          .map((s) => Number(s))
          .filter((s) => isValidSlot(s))
      )
    ).sort((a, b) => a - b);

    return {
      id: raw && raw.id !== undefined && raw.id !== null ? String(raw.id) : "—",
      version: raw && raw.version !== undefined && raw.version !== null ? String(raw.version) : "—",
      hub: raw && typeof raw.hub === "string" ? raw.hub : "",
      connectAll: raw?.policy === "all",
      hub_key: raw && typeof raw.hub_key === "string" ? raw.hub_key : "",
      members,
      invited
    };
  }

  function getMemberMap(road) {
    const map = new Map();
    if (!road) {
      return map;
    }
    for (const m of road.members) {
      map.set(m.slot, m);
    }
    return map;
  }

  function hasGrant(member, peerSlot) {
    return Boolean(member && member.grants.includes(peerSlot));
  }

  function device(slot) {
    return state.road?.members.find(m => m.slot === slot)?.name || "Device " + (slot + 1);
  }

  function nextAvailableSlot(road) {
    if (!road) {
      return 0;
    }
    const used = new Set(road.members.map((m) => m.slot));
    const invited = new Set(road.invited);
    for (let s = 0; s <= MAX_SLOT; s += 1) {
      if (!used.has(s) && !invited.has(s)) {
        return s;
      }
    }
    return null;
  }

  function pruneVerifiedKeys(road) {
    if (!road) {
      state.verifiedKeys.clear();
      return;
    }
    const pendingBySlot = new Map();
    for (const m of road.members) {
      if (!m.approved) {
        pendingBySlot.set(m.slot, m.public_key);
      }
    }
    for (const [slot, key] of Array.from(state.verifiedKeys.entries())) {
      if (!pendingBySlot.has(slot) || pendingBySlot.get(slot) !== key) {
        state.verifiedKeys.delete(slot);
      }
    }
  }

  function resetAddress() {
    state.slotEditedByUser = false;
    document.getElementById("address-options").open = false;
    els.unused.open = false;
  }

  function updateInviteSlotHint() {
    const raw = els.inviteSlot.value.trim();
    const slot = raw === "" ? NaN : Number(raw);
    els.inviteSlotHint.classList.remove("is-warn", "is-error");

    const road = state.road;
    const taken = road?.members.some(m => m.slot === slot);
    const replacing = road?.invited.includes(slot);
    els.inviteSlotPreview.textContent = tunnelIp(slot);
    els.inviteSubmit.disabled = !road || !isValidSlot(slot) || taken || state.busyKeys.has("invite");
    els.inviteSubmit.textContent = replacing ? "Replace invitation" : "Create invitation";
    if (!isValidSlot(slot) || taken) {
      els.inviteSlotHint.textContent = taken ? "That address is already in use. Choose another." : "Choose an address number from 0 to 253.";
      els.inviteSlotHint.classList.add("is-error");
    } else if (replacing) {
      els.inviteSlotHint.textContent = "The previous code for " + device(slot) + " will stop working.";
      els.inviteSlotHint.classList.add("is-warn");
    } else {
      els.inviteSlotHint.textContent = "This computer will appear as " + device(slot) + " (" + tunnelIp(slot) + ").";
    }
  }

  function renderHeader() {
    els.lastRefreshed.textContent = state.loading
      ? "Refreshing…"
      : formatTime(state.lastRefreshed);
    els.refreshBtn.disabled = state.loading;
    els.refreshBtn.textContent = state.loading ? "Refreshing…" : "Refresh";
  }

  function renderOverview() {
    const road = state.road;
    if (!road) {
      els.roadId.textContent = "—";
      els.roadVersion.textContent = "—";
      els.roadCounts.textContent = "—";
      els.hubEndpoint.textContent = "—";
      els.copyHubBtn.hidden = true;
      els.hubKey.textContent = "—";
      els.copyHubKeyBtn.hidden = true;
      return;
    }

    els.roadId.textContent = road.id;
    els.roadVersion.textContent = road.version;

    const approvedCount = road.members.filter((m) => m.approved).length;
    const pendingCount = road.members.length - approvedCount;
    const invitations = road.invited.length;
    els.roadCounts.textContent = `${approvedCount} approved · ${pendingCount} waiting for approval · ${invitations} unused invitation${invitations === 1 ? "" : "s"}`;

    document.getElementById("up-command").textContent = "sudo ./silphroad up " + road.hub.replace(/:51800$/, "");
    document.getElementById("setup-key").textContent = road.hub_key;
    if (road.hub) {
      els.hubEndpoint.textContent = road.hub;
      els.copyHubBtn.hidden = false;
    } else {
      els.hubEndpoint.textContent = "Not configured";
      els.copyHubBtn.hidden = true;
    }

    if (road.hub_key) {
      els.hubKey.textContent = road.hub_key;
      els.copyHubKeyBtn.hidden = false;
    } else {
      els.hubKey.textContent = "Not configured";
      els.copyHubKeyBtn.hidden = true;
    }
  }

  function renderInvitePanel() {
    const road = state.road;

    if (!road) return;
    const next = nextAvailableSlot(road);
    const full = road.members.length > MAX_SLOT;
    els.addDevice.disabled = full;
    els.addDevice.textContent = full ? "Network full" : els.setup.hidden ? "Add device" : "Close setup";
    els.addDevice.classList.toggle("btn-primary", els.setup.hidden);
    els.addDevice.classList.toggle("btn-outline", !els.setup.hidden);
    els.addDevice.setAttribute("aria-expanded", String(!els.setup.hidden));
    els.inviteForm.hidden = !!state.issuedInvite || (next === null && !state.slotEditedByUser);
    if (next === null && !full) els.unused.open = true;
    els.unused.hidden = !!state.issuedInvite || !road.invited.length;
    if (!state.slotEditedByUser) els.inviteSlot.value = next ?? "";
    updateInviteSlotHint();
    els.issuedCard.hidden = !state.issuedInvite;
    els.issuedCommand.textContent = state.issuedInvite?.command ?? "";
    els.issuedInvitation.textContent = state.issuedInvite?.invitation ?? "";
    if (state.issuedInvite) {
      els.issuedCardTitle.textContent = "Set up " + device(state.issuedInvite.slot);
    } else {
      for (const details of els.issuedCard.querySelectorAll("details")) details.open = false;
    }
    clearNode(els.invitedSlotsList);
    for (const slot of road.invited) {
      const chip = el("span", "slot-chip");
      chip.appendChild(el("span", "mono", device(slot) + " · " + tunnelIp(slot)));
      const reissueBtn = el("button", "slot-chip-btn ph ph-select", "Select");
      reissueBtn.type = "button";
      reissueBtn.addEventListener("click", () => {
        state.slotEditedByUser = true;
        els.inviteForm.hidden = false;
        document.getElementById("address-options").open = true;
        els.inviteSlot.value = String(slot);
        updateInviteSlotHint();
        els.inviteSlot.focus();
      });
      chip.appendChild(reissueBtn);
      els.invitedSlotsList.appendChild(chip);
    }
  }

  function renderPendingPanel() {
    const road = state.road;
    clearNode(els.pendingList);

    const pending = road ? road.members.filter(m => !m.approved) : [];
    els.pending.hidden = !pending.length;

    for (const member of pending) {
      const card = el("article", "pending-card");

      const top = el("div", "pending-card-top");
      const title = el("div", "slot-title");
      title.appendChild(el("span", "slot-tag", device(member.slot)));
      title.appendChild(el("span", "mono", tunnelIp(member.slot)));
      top.appendChild(title);
      card.appendChild(top);

      const keyBox = el("div", "key-box");
      const keyLabelRow = el("div", "key-box-label");
      keyLabelRow.appendChild(el("span", null, "Public key"));
      const copyBtn = el("button", "btn btn-ghost ph ph-copy", "Copy key");
      copyBtn.type = "button";
      copyBtn.addEventListener("click", () => copyText(member.public_key, copyBtn));
      keyLabelRow.appendChild(copyBtn);
      keyBox.appendChild(keyLabelRow);
      keyBox.appendChild(el("code", "mono-value key-value", member.public_key || "—"));
      card.appendChild(keyBox);

      if (road.connectAll) card.appendChild(el("p", null, "Approval allows connections to every approved device."));
      const verifyRow = el("div", "verify-row");
      const checkLabel = el("label", "verify-check");
      const checkbox = document.createElement("input");
      checkbox.type = "checkbox";
      checkbox.checked = state.verifiedKeys.get(member.slot) === member.public_key;

      const approveKey = "approve:" + member.slot;
      const isBusy = state.busyKeys.has(approveKey);

      const approveBtn = el("button", "btn btn-primary ph ph-approve", isBusy ? "Approving…" : "Approve device");
      approveBtn.type = "button";
      approveBtn.disabled = isBusy || !checkbox.checked || !member.public_key;

      checkbox.addEventListener("change", () => {
        if (checkbox.checked) {
          state.verifiedKeys.set(member.slot, member.public_key);
        } else {
          state.verifiedKeys.delete(member.slot);
        }
        approveBtn.disabled = state.busyKeys.has(approveKey) || !checkbox.checked || !member.public_key;
      });

      approveBtn.addEventListener("click", () => handleApprove(member.slot, member.public_key));

      checkLabel.appendChild(checkbox);
      checkLabel.appendChild(el("span", null, "I checked the entire key and it matches."));
      verifyRow.appendChild(checkLabel);
      verifyRow.appendChild(approveBtn);
      card.appendChild(verifyRow);

      els.pendingList.appendChild(card);
    }
  }

  function renderMatrix() {
    const road = state.road;
    clearNode(els.matrixContainer);

    if (!road || road.members.length < 2) {
      els.matrixDetails.hidden = true;
      return;
    }

    els.matrixDetails.hidden = false;
    if (!els.matrixDetails.open) return;
    const table = el("table", "matrix-table");
    const thead = document.createElement("thead");
    const headRow = document.createElement("tr");
    headRow.appendChild(el("th", null, "Viewer \\ Peer"));

    for (const peer of road.members) {
      const th = el("th", null, "S" + peer.slot);
      th.title = "Peer Slot " + peer.slot + " (" + tunnelIp(peer.slot) + ")";
      headRow.appendChild(th);
    }
    thead.appendChild(headRow);
    table.appendChild(thead);

    const tbody = document.createElement("tbody");
    for (const viewer of road.members) {
      const tr = document.createElement("tr");
      const rowHead = el("th", null, "S" + viewer.slot + (viewer.approved ? "" : " *"));
      rowHead.title = "Viewer Slot " + viewer.slot + " (" + tunnelIp(viewer.slot) + ")" + (viewer.approved ? "" : " — pending approval");
      tr.appendChild(rowHead);

      for (const peer of road.members) {
        const td = document.createElement("td");
        if (viewer.slot === peer.slot) {
          td.className = "matrix-self";
          td.textContent = "—";
        } else {
          const forward = hasGrant(viewer, peer.slot);
          const reverse = hasGrant(peer, viewer.slot);
          const isBusy = state.savingAccess;

          const btn = document.createElement("button");
          btn.type = "button";
          btn.disabled = isBusy;
          if (forward && reverse) {
            btn.className = "matrix-cell-btn is-mutual ph ph-mutual";
            btn.title = "Mutual grant between Slot " + viewer.slot + " and Slot " + peer.slot + ". Click to revoke " + viewer.slot + " → " + peer.slot + ".";
          } else if (forward) {
            btn.className = "matrix-cell-btn is-oneway ph ph-directed";
            btn.title = "One-way grant: Slot " + viewer.slot + " → Slot " + peer.slot + " only. Click to revoke.";
          } else {
            btn.className = "matrix-cell-btn is-none ph ph-none";
            btn.title = "No grant from Slot " + viewer.slot + " to Slot " + peer.slot + ". Click to grant.";
          }
          btn.setAttribute("aria-label", btn.title);
          btn.addEventListener("click", () => changeAccess([[viewer, peer]], !forward));
          td.appendChild(btn);
        }
        tr.appendChild(td);
      }
      tbody.appendChild(tr);
    }

    table.appendChild(tbody);
    els.matrixContainer.appendChild(table);
  }

  function matchesFilter(member) {
    const q = state.filterText.trim().toLowerCase();
    if (!q) {
      return true;
    }
    const haystack = [
      device(member.slot),
      "slot " + member.slot,
      tunnelIp(member.slot),
      member.public_key,
      member.endpoint
    ]
      .join(" ")
      .toLowerCase();
    return haystack.includes(q);
  }

  function renderRoster() {
    const road = state.road;
    clearNode(els.rosterList);

    if (!road) {
      els.rosterList.appendChild(el("p", "empty-state", "Loading devices…"));
      return;
    }

    const approved = road.members.filter(m => m.approved);
    els.rosterSearch.hidden = !approved.length;
    if (!approved.length) {
      els.rosterList.appendChild(el("p", "empty-state", road.members.length
        ? "Approve a device above to get started."
        : "Choose Add device to invite your first Linux computer."));
      return;
    }
    const filtered = approved.filter(matchesFilter);
    if (!filtered.length) {
      els.rosterList.appendChild(el("p", "empty-state", "No devices match your search."));
      return;
    }

    const bySlot = getMemberMap(road);

    for (const member of filtered) {
      const card = el("article", "member-card");

      const header = el("div", "member-card-header");
      const ident = el("div", "member-ident");
      ident.appendChild(el("span", "slot-tag", device(member.slot)));
      ident.appendChild(el("span", "mono", tunnelIp(member.slot)));
      const count = member.grants.filter(slot => {
        const peer = bySlot.get(slot);
        return peer?.approved && hasGrant(peer, member.slot);
      }).length;
      ident.appendChild(el("span", "badge badge-neutral", count + (count === 1 ? " allowed connection" : " allowed connections")));
      const expanded = state.expanded.has(member.slot);
      const toggle = el("button", "btn btn-outline ph ph-manage", expanded ? "Close" : "Manage");
      toggle.setAttribute("aria-expanded", String(expanded));
      toggle.setAttribute("aria-label", toggle.textContent + " " + device(member.slot));
      toggle.addEventListener("click", () => {
        if (expanded) state.expanded.delete(member.slot);
        else state.expanded.add(member.slot);
        renderRoster();
        els.rosterList.children[filtered.indexOf(member)].querySelector("button").focus();
      });
      header.append(ident, toggle);
      card.appendChild(header);
      els.rosterList.appendChild(card);
      if (!expanded) continue;

      const body = el("div", "member-body");
      card.appendChild(body);
      body.appendChild(el("h3", null, "Which devices can connect to " + device(member.slot) + "?"));
      if (approved.length === 1) {
        body.appendChild(el("p", "empty-inline", "Add and approve another device to allow a connection."));
      }
      for (const peer of approved) {
        if (peer === member) continue;
        const forward = hasGrant(member, peer.slot);
        const reverse = hasGrant(peer, member.slot);
        const row = el("div", "connection");
        row.appendChild(el("span", null, device(peer.slot) + " · " + tunnelIp(peer.slot)));
        const actions = el("div", "peer-actions");
        if (forward !== reverse) actions.appendChild(el("span", "badge badge-pending", "Incomplete permission"));
        const action = enable => {
          const button = el("button", enable ? "btn btn-outline ph ph-link" : "btn btn-danger-outline ph ph-unlink",
            enable ? "Allow connection" : "Remove access");
          button.disabled = state.savingAccess;
          button.addEventListener("click", () => changeAccess([[member, peer], [peer, member]], enable));
          actions.appendChild(button);
        };
        if (!forward || !reverse) action(true);
        if (forward || reverse) action(false);
        row.appendChild(actions);
        body.appendChild(row);
      }
      const details = el("details");
      details.appendChild(el("summary", null, "Device details"));
      body.appendChild(details);
      const metaGrid = el("div", "member-meta-grid");

      const epBox = el("div", "meta-box");
      const epLabel = el("div", "meta-box-label");
      epLabel.appendChild(el("span", null, "Registered address · slot " + member.slot));
      epBox.appendChild(epLabel);
      epBox.appendChild(el("code", "mono-value", member.endpoint || "None recorded"));
      metaGrid.appendChild(epBox);

      const keyBox = el("div", "meta-box");
      const keyLabel = el("div", "meta-box-label");
      keyLabel.appendChild(el("span", null, "Public Key"));
      if (member.public_key) {
        const copyKeyBtn = el("button", "btn btn-ghost ph ph-copy", "Copy");
        copyKeyBtn.type = "button";
        copyKeyBtn.addEventListener("click", () => copyText(member.public_key, copyKeyBtn));
        keyLabel.appendChild(copyKeyBtn);
      }
      keyBox.appendChild(keyLabel);
      keyBox.appendChild(el("code", "mono-value key-value", member.public_key || "—"));
      metaGrid.appendChild(keyBox);

      details.appendChild(metaGrid);
    }
  }

  function renderAll() {
    renderHeader();
    renderOverview();
    renderInvitePanel();
    renderPendingPanel();
    renderMatrix();
    renderRoster();
  }

  async function loadRoad(options) {
    const request = ++state.request;
    const silentNotice = Boolean(options && options.keepNotice);
    state.loading = true;
    renderHeader();

    try {
      const raw = await apiRequest("/api/road", "GET");
      if (request !== state.request) return;
      state.road = normalizeRoad(raw);
      if (state.issuedInvite && !state.road.invited.includes(state.issuedInvite.slot)) {
        state.issuedInvite = null;
        els.setup.hidden = true;
      }
      if (state.road.members.length > MAX_SLOT) els.setup.hidden = true;
      state.lastRefreshed = new Date();
      pruneVerifiedKeys(state.road);
      if (!silentNotice) {
        clearNotice();
      }
    } catch (err) {
      if (request === state.request) showNotice("error", "Could not refresh devices", err.message);
    } finally {
      if (request === state.request) {
        state.loading = false;
        renderAll();
      }
    }
  }

  async function handleInviteSubmit(event) {
    event.preventDefault();
    const raw = els.inviteSlot.value.trim();
    const slot = raw === "" ? NaN : Number(raw);
    if (!isValidSlot(slot)) {
      updateInviteSlotHint();
      return;
    }

    const busyKey = "invite";
    if (state.busyKeys.has(busyKey)) {
      return;
    }

    state.busyKeys.add(busyKey);
    updateInviteSlotHint();

    try {
      const data = await apiRequest("/api/invite", "POST", { slot });
      state.issuedInvite = {
        slot,
        command: typeof data.command === "string" ? data.command : "",
        invitation: typeof data.invitation === "string" ? data.invitation : ""
      };
      resetAddress();
      clearNotice();
      await loadRoad({ keepNotice: true });
    } catch (err) {
      showNotice("error", "Invite failed", err.message);
    } finally {
      state.busyKeys.delete(busyKey);
      renderAll();
    }
  }

  async function handleApprove(slot, publicKey) {
    const busyKey = "approve:" + slot;
    if (state.busyKeys.has(busyKey)) {
      return;
    }

    state.busyKeys.add(busyKey);
    renderPendingPanel();

    try {
      await apiRequest("/api/approve", "POST", {
        slot,
        public_key: publicKey
      });
      state.verifiedKeys.delete(slot);
      showNotice(
        "success",
        device(slot) + " approved",
        state.road.connectAll ? "Connections to all approved devices allowed." : "Choose Manage to allow connections to other approved devices."
      );
      await loadRoad({ keepNotice: true });
    } catch (err) {
      showNotice("error", "Approval failed", err.message);
    } finally {
      state.busyKeys.delete(busyKey);
      renderAll();
    }
  }

  async function changeAccess(directions, enable) {
    if (state.savingAccess) return;
    state.savingAccess = true;
    renderMatrix();
    renderRoster();
    let completed = 0;
    try {
      for (const [from, to] of directions) {
        if (hasGrant(from, to.slot) === enable) continue;
        await apiRequest(enable ? "/api/grant" : "/api/revoke", "POST", { slot: from.slot, peer: to.slot });
        completed++;
      }
      const [from, to] = directions[0];
      showNotice("success", directions.length === 1 ? "Permission updated" : enable ? "Connection allowed" : "Access removed",
        device(from.slot) + " and " + device(to.slot));
    } catch (err) {
      showNotice("error", completed ? "Only one permission was updated" : "Couldn't confirm the change", err.message);
    } finally {
      await loadRoad({ keepNotice: true });
      state.savingAccess = false;
      renderMatrix();
      renderRoster();
    }
  }

  function bindEvents() {
    els.addDevice.addEventListener("click", () => {
      els.setup.hidden = !els.setup.hidden;
      if (els.setup.hidden) resetAddress();
      renderInvitePanel();
    });
    document.getElementById("check-device").addEventListener("click", async () => {
      await loadRoad();
      if (state.issuedInvite && els.alertBanner.hidden) {
        showNotice("success", "Still waiting for the device", "Finish setup in Terminal, then refresh again.");
      }
    });
    els.refreshBtn.addEventListener("click", () => loadRoad());
    els.alertDismiss.addEventListener("click", clearNotice);

    els.copyHubBtn.addEventListener("click", () => {
      if (state.road && state.road.hub) {
        copyText(state.road.hub, els.copyHubBtn);
      }
    });

    els.copyHubKeyBtn.addEventListener("click", () => {
      if (state.road && state.road.hub_key) {
        copyText(state.road.hub_key, els.copyHubKeyBtn);
      }
    });

    els.inviteSlot.addEventListener("input", () => {
      state.slotEditedByUser = true;
      updateInviteSlotHint();
    });

    els.inviteForm.addEventListener("submit", handleInviteSubmit);

    els.issuedDismiss.addEventListener("click", () => {
      state.issuedInvite = null;
      renderInvitePanel();
    });

    els.copyCommandBtn.addEventListener("click", () => {
      if (state.issuedInvite) {
        copyText(state.issuedInvite.command, els.copyCommandBtn);
      }
    });

    els.copyInvitationBtn.addEventListener("click", () => {
      if (state.issuedInvite) {
        copyText(state.issuedInvite.invitation, els.copyInvitationBtn);
      }
    });

    els.rosterSearch.addEventListener("input", () => {
      state.filterText = els.rosterSearch.value;
      renderRoster();
    });

    els.matrixDetails.addEventListener("toggle", renderMatrix);
  }

  bindEvents();
  loadRoad();
})();
