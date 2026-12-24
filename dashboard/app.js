(() => {
  "use strict";

  const MAX_SLOT = 253;
  const POLL_MS = 2500;
  const TICK_MS = 1000;
  const NOTICE_MS = 6000;
  const FLASH_MS = 1600;
  const TAB_NAMES = ["devices", "permissions", "network"];
  const LIVE_LABELS = {
    sync: "Syncing",
    live: "Live",
    offline: "Offline",
    paused: "Paused"
  };

  class ApiError extends Error {
    constructor(message, status) {
      super(message);
      this.name = "ApiError";
      this.status = status || 0;
    }
  }

  const state = {
    // Session
    authenticated: false,
    csrf: "",
    sessionGen: 0,
    // Road snapshot
    road: null,
    etag: "",
    lastUpdated: null,
    clockOffset: 0,
    hasLoadedOnce: false,
    pendingKeys: new Map(),
    // Live polling
    paused: false,
    healthy: null,
    inFlight: false,
    lastPollAt: 0,
    pollTimer: 0,
    tickTimer: 0,
    noticeTimer: 0,
    request: 0,
    // Operations
    busyKeys: new Set(),
    savingAccess: false,
    savingPolicy: false,
    issuedInvite: null,
    // UI
    verifiedKeys: new Map(),
    expanded: new Set(),
    confirmRemove: new Set(),
    addOpen: false,
    addMode: "quick",
    slotEditedByUser: false,
    activeTab: "devices",
    matrixMode: "mutual",
    filterText: "",
    statusFilter: "all"
  };

  const els = {
    viewLoading: document.getElementById("view-loading"),
    viewSignin: document.getElementById("view-signin"),
    viewApp: document.getElementById("view-app"),

    signinForm: document.getElementById("signin-form"),
    signinUsername: document.getElementById("signin-username"),
    signinPassword: document.getElementById("signin-password"),
    pwToggle: document.getElementById("pw-toggle"),
    signinError: document.getElementById("signin-error"),
    signinSubmit: document.getElementById("signin-submit"),

    livePill: document.getElementById("live-pill"),
    liveLabel: document.getElementById("live-label"),
    liveTime: document.getElementById("live-time"),
    refreshBtn: document.getElementById("refresh-btn"),
    addDeviceBtn: document.getElementById("add-device-btn"),
    signoutBtn: document.getElementById("signout-btn"),

    notice: document.getElementById("notice"),
    noticeText: document.getElementById("notice-text"),
    noticeDismiss: document.getElementById("notice-dismiss"),

    summaryStrip: document.getElementById("summary-strip"),
    pendingSection: document.getElementById("pending-section"),
    pendingList: document.getElementById("pending-list"),

    addPanel: document.getElementById("add-panel"),
    modeQuick: document.getElementById("mode-quick"),
    modeInvite: document.getElementById("mode-invite"),
    addClose: document.getElementById("add-close"),
    quickPanel: document.getElementById("quick-panel"),
    invitePanel: document.getElementById("invite-panel"),

    copySetupBtn: document.getElementById("copy-setup-btn"),
    setupCommand: document.getElementById("setup-command"),
    copySetupKeyBtn: document.getElementById("copy-setup-key-btn"),
    setupKey: document.getElementById("setup-key"),

    inviteForm: document.getElementById("invite-form"),
    inviteSlotHint: document.getElementById("invite-slot-hint"),
    addressOptions: document.getElementById("address-options"),
    inviteSlot: document.getElementById("invite-slot"),
    inviteSlotPreview: document.getElementById("invite-slot-preview"),
    unused: document.getElementById("unused"),
    invitedSlotsList: document.getElementById("invited-slots-list"),
    inviteSubmit: document.getElementById("invite-submit"),

    issuedCard: document.getElementById("issued-card"),
    issuedTitle: document.getElementById("issued-title"),
    issuedDismiss: document.getElementById("issued-dismiss"),
    copyCommandBtn: document.getElementById("copy-command-btn"),
    issuedCommand: document.getElementById("issued-command"),
    copyInvitationBtn: document.getElementById("copy-invitation-btn"),
    issuedInvitation: document.getElementById("issued-invitation"),

    tabDevices: document.getElementById("tab-devices"),
    tabPermissions: document.getElementById("tab-permissions"),
    tabNetwork: document.getElementById("tab-network"),
    panelDevices: document.getElementById("panel-devices"),
    panelPermissions: document.getElementById("panel-permissions"),
    panelNetwork: document.getElementById("panel-network"),

    devicesToolbar: document.getElementById("devices-toolbar"),
    rosterSearch: document.getElementById("roster-search"),
    rosterList: document.getElementById("roster-list"),

    policySwitch: document.getElementById("policy-switch"),
    policyLabel: document.getElementById("policy-label"),
    policyNote: document.getElementById("policy-note"),
    matrixMutual: document.getElementById("matrix-mutual"),
    matrixDirected: document.getElementById("matrix-directed"),
    matrixHint: document.getElementById("matrix-hint"),
    matrixContainer: document.getElementById("matrix-container"),

    roadId: document.getElementById("road-id"),
    roadVersion: document.getElementById("road-version"),
    hubStatus: document.getElementById("hub-status"),
    hubEndpoint: document.getElementById("hub-endpoint"),
    copyHubBtn: document.getElementById("copy-hub-btn"),
    hubKey: document.getElementById("hub-key"),
    copyHubKeyBtn: document.getElementById("copy-hub-key-btn"),
    softwareVersion: document.getElementById("software-version"),
    hubVersion: document.getElementById("hub-version"),
    clientSha256: document.getElementById("client-sha256"),
    copyClientShaBtn: document.getElementById("copy-client-sha-btn"),
    netPolicy: document.getElementById("net-policy"),
    netInvited: document.getElementById("net-invited"),
    netInviteBtn: document.getElementById("net-invite-btn")
  };

  const filterButtons = Array.from(document.querySelectorAll(".pill-btn[data-filter]"));
  const tabButtons = [els.tabDevices, els.tabPermissions, els.tabNetwork];
  const tabPanels = [els.panelDevices, els.panelPermissions, els.panelNetwork];
  const sigs = new Map();

  /* ------------------------------------------------------------------ */
  /* Small helpers                                                       */
  /* ------------------------------------------------------------------ */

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

  function setText(node, value) {
    if (node && node.textContent !== value) {
      node.textContent = value;
    }
  }

  function setAttr(node, name, value) {
    if (node && node.getAttribute(name) !== value) {
      node.setAttribute(name, value);
    }
  }

  function changed(name, value) {
    if (sigs.get(name) === value) {
      return false;
    }
    sigs.set(name, value);
    return true;
  }

  function isValidSlot(n) {
    return Number.isInteger(n) && n >= 0 && n <= MAX_SLOT;
  }

  function tunnelIp(slot) {
    return isValidSlot(slot) ? "10.10.0." + String(slot + 1) : "—";
  }

  function formatClock(date) {
    if (!date) {
      return "—";
    }
    return date.toLocaleTimeString([], {
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit"
    });
  }

  function serverNow() {
    return Math.floor(Date.now() / 1000) - state.clockOffset;
  }

  function formatDuration(seconds) {
    const total = Math.max(0, Math.floor(seconds));
    const hours = Math.floor(total / 3600);
    const minutes = Math.floor((total % 3600) / 60);
    const secs = total % 60;
    if (hours > 0) {
      return hours + "h " + String(minutes).padStart(2, "0") + "m";
    }
    if (minutes > 0) {
      return minutes + "m " + String(secs).padStart(2, "0") + "s";
    }
    return secs + "s";
  }

  function expiryText(expiresAt) {
    const left = expiresAt - serverNow();
    return left <= 0 ? "Invitation expired" : "Expires in " + formatDuration(left);
  }

  function displayName(member) {
    if (member && member.name) {
      return member.name;
    }
    const slot = member && isValidSlot(member.slot) ? member.slot : 0;
    return "Device " + String(slot + 1);
  }

  function memberBySlot(slot) {
    if (!state.road) {
      return null;
    }
    for (const member of state.road.members) {
      if (member.slot === slot) {
        return member;
      }
    }
    return null;
  }

  function nameForSlot(slot) {
    const member = memberBySlot(slot);
    return member && member.name ? member.name : "Device " + String(slot + 1);
  }

  function hasGrant(member, peerSlot) {
    return Boolean(member) && member.grants.indexOf(peerSlot) !== -1;
  }

  function focusedKey() {
    const node = document.activeElement;
    return node && node.dataset && node.dataset.key ? node.dataset.key : "";
  }

  function restoreFocus(root, key) {
    if (!key || !root) {
      return;
    }
    const nodes = root.querySelectorAll("[data-key]");
    for (const node of nodes) {
      if (node.dataset.key === key && !node.disabled) {
        node.focus();
        return;
      }
    }
  }

  /* ------------------------------------------------------------------ */
  /* Notices and clipboard                                               */
  /* ------------------------------------------------------------------ */

  function showNotice(kind, message) {
    if (!message) {
      clearNotice();
      return;
    }
    if (state.noticeTimer) {
      window.clearTimeout(state.noticeTimer);
      state.noticeTimer = 0;
    }
    els.notice.dataset.kind = kind === "success" ? "success" : "error";
    els.noticeText.textContent = message;
    els.notice.hidden = false;
    if (kind === "success") {
      state.noticeTimer = window.setTimeout(() => {
        state.noticeTimer = 0;
        clearNotice();
      }, NOTICE_MS);
    }
  }

  function clearNotice() {
    if (state.noticeTimer) {
      window.clearTimeout(state.noticeTimer);
      state.noticeTimer = 0;
    }
    els.notice.hidden = true;
    els.notice.removeAttribute("data-kind");
    els.noticeText.textContent = "";
  }

  function flashButton(button) {
    if (!button) {
      return;
    }
    if (button._flashTimer) {
      window.clearTimeout(button._flashTimer);
    }
    const hasLabel = button.textContent.trim() !== "";
    if (!hasLabel) {
      button.classList.add("ph-copied");
      button._flashTimer = window.setTimeout(() => {
        button.classList.remove("ph-copied");
        button._flashTimer = 0;
      }, FLASH_MS);
      return;
    }
    if (!button.dataset.origLabel) {
      button.dataset.origLabel = button.textContent;
    }
    button.classList.add("ph-copied");
    button.textContent = "Copied";
    button._flashTimer = window.setTimeout(() => {
      button.classList.remove("ph-copied");
      button.textContent = button.dataset.origLabel;
      button._flashTimer = 0;
    }, FLASH_MS);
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
      flashButton(button);
    } else {
      showNotice("error", "Clipboard unavailable. Select the text and copy it manually.");
    }
  }

  /* ------------------------------------------------------------------ */
  /* HTTP                                                                */
  /* ------------------------------------------------------------------ */

  function errorMessage(res) {
    const data = res && res.data;
    if (data && typeof data.error === "string" && data.error.trim()) {
      return data.error.trim();
    }
    return "Request failed (HTTP " + res.status + ").";
  }

  async function apiFetch(path, options) {
    const opts = options || {};
    const method = opts.method || "GET";
    const headers = Object.assign({ Accept: "application/json" }, opts.headers || {});
    const init = {
      method,
      credentials: "same-origin",
      cache: "no-store",
      headers
    };
    if (method !== "GET" && method !== "HEAD") {
      headers["Content-Type"] = "application/json";
      if (opts.csrf !== false) {
        headers["X-CSRF-Token"] = state.csrf;
      }
      init.body = JSON.stringify(opts.body === undefined ? {} : opts.body);
    }

    let response;
    try {
      response = await fetch(path, init);
    } catch (_err) {
      throw new ApiError("Cannot reach the server. Check your connection and try again.", 0);
    }

    const text = response.status === 304 ? "" : await response.text();
    let data = null;
    if (text) {
      try {
        data = JSON.parse(text);
      } catch (_err) {
        data = null;
      }
    }
    return {
      ok: response.ok,
      status: response.status,
      data,
      etag: response.headers.get("ETag") || "",
      retryAfter: response.headers.get("Retry-After") || ""
    };
  }

  async function postJson(path, body) {
    const res = await apiFetch(path, { method: "POST", body });
    if (res.status === 401) {
      throw new ApiError("Your session expired. Sign in again.", 401);
    }
    if (!res.ok) {
      throw new ApiError(errorMessage(res), res.status);
    }
    if (!res.data || typeof res.data !== "object" || Array.isArray(res.data)) {
      throw new ApiError("Unexpected response from server.", res.status);
    }
    return res.data;
  }

  /* ------------------------------------------------------------------ */
  /* Road normalization                                                  */
  /* ------------------------------------------------------------------ */

  function normalizeRoad(raw) {
    const src = raw && typeof raw === "object" ? raw : {};

    const members = [];
    const seenSlots = new Set();
    const membersRaw = Array.isArray(src.members) ? src.members : [];
    for (const item of membersRaw) {
      if (!item || typeof item !== "object") {
        continue;
      }
      const slot = Number(item.slot);
      if (!isValidSlot(slot) || seenSlots.has(slot)) {
        continue;
      }
      seenSlots.add(slot);

      const grants = [];
      const grantSet = new Set();
      if (Array.isArray(item.grants)) {
        for (const value of item.grants) {
          const peer = Number(value);
          if (isValidSlot(peer) && !grantSet.has(peer)) {
            grantSet.add(peer);
            grants.push(peer);
          }
        }
      }
      grants.sort((a, b) => a - b);

      const expires = Number(item.expires);
      members.push({
        slot,
        approved: item.approved === true,
        connected: item.connected === true,
        version: typeof item.version === "string" ? item.version : "",
        name: typeof item.name === "string" ? item.name : "",
        expires: Number.isFinite(expires) && expires > 0 ? Math.floor(expires) : 0,
        public_key: typeof item.public_key === "string" ? item.public_key : "",
        endpoint: typeof item.endpoint === "string" ? item.endpoint : "",
        grants
      });
    }
    members.sort((a, b) => a.slot - b.slot);

    const invited = [];
    const invitedSet = new Set();
    if (Array.isArray(src.invited)) {
      for (const value of src.invited) {
        const slot = Number(value);
        if (isValidSlot(slot) && !invitedSet.has(slot)) {
          invitedSet.add(slot);
          invited.push(slot);
        }
      }
    }
    invited.sort((a, b) => a - b);

    const now = Number(src.now);
    const protocol = Number(src.protocol);

    return {
      id: src.id === undefined || src.id === null ? "—" : String(src.id),
      version: src.version === undefined || src.version === null ? "—" : String(src.version),
      now: Number.isFinite(now) && now > 0 ? Math.floor(now) : Math.floor(Date.now() / 1000),
      hub: typeof src.hub === "string" ? src.hub : "",
      hub_key: typeof src.hub_key === "string" ? src.hub_key : "",
      software_version: typeof src.software_version === "string" ? src.software_version : "",
      protocol: Number.isFinite(protocol) && protocol > 0 ? Math.floor(protocol) : 0,
      client_sha256: typeof src.client_sha256 === "string" ? src.client_sha256 : "",
      hub_version: typeof src.hub_version === "string" ? src.hub_version : "",
      hub_online: src.hub_online === true,
      presence_fresh: src.presence_fresh === true,
      policy: src.policy === "all" ? "all" : "manual",
      members,
      invited
    };
  }

  function nextAvailableSlot(road) {
    if (!road) {
      return 0;
    }
    const used = new Set();
    for (const member of road.members) {
      used.add(member.slot);
    }
    for (const slot of road.invited) {
      used.add(slot);
    }
    for (let slot = 0; slot <= MAX_SLOT; slot += 1) {
      if (!used.has(slot)) {
        return slot;
      }
    }
    return null;
  }

  function pruneVerifiedKeys(road) {
    if (!road) {
      state.verifiedKeys.clear();
      return;
    }
    for (const [slot, key] of Array.from(state.verifiedKeys.entries())) {
      const member = memberBySlot(slot);
      if (!member || member.approved || member.public_key !== key) {
        state.verifiedKeys.delete(slot);
      }
    }
  }

  function pruneConfirm() {
    const road = state.road;
    if (!road) {
      state.confirmRemove.clear();
      return;
    }
    for (const key of Array.from(state.confirmRemove)) {
      const parts = key.split(":");
      const kind = parts[0];
      const slot = Number(parts[1]);
      const member = memberBySlot(slot);
      if (!member) {
        state.confirmRemove.delete(key);
        continue;
      }
      if (kind === "reject" && member.approved) {
        state.confirmRemove.delete(key);
      }
      if (kind === "remove" && !member.approved) {
        state.confirmRemove.delete(key);
      }
    }
  }

  function confirmKey(kind, member) {
    return kind + ":" + String(member.slot) + ":" + member.public_key;
  }

  function isConfirming(kind, member) {
    return state.confirmRemove.has(confirmKey(kind, member));
  }

  /* ------------------------------------------------------------------ */
  /* Live status pill                                                    */
  /* ------------------------------------------------------------------ */

  function deriveLiveState() {
    if (state.paused) {
      return "paused";
    }
    if (state.healthy === true) {
      return "live";
    }
    if (state.healthy === false) {
      return "offline";
    }
    return "sync";
  }

  function renderLiveTime() {
    setText(els.liveTime, formatClock(state.lastUpdated));
  }

  function renderLive() {
    const live = deriveLiveState();
    setAttr(els.livePill, "data-state", live);
    setText(els.liveLabel, LIVE_LABELS[live]);
    setAttr(els.livePill, "aria-label", live === "paused" ? "Resume live updates" : "Pause live updates");
    renderLiveTime();
  }

  /* ------------------------------------------------------------------ */
  /* Summary strip                                                       */
  /* ------------------------------------------------------------------ */

  function addMetric(container, value, label, withDot) {
    const metric = el("span", "metric");
    metric.appendChild(el("span", "metric-value", value));
    metric.appendChild(el("span", "metric-label", label));
    container.appendChild(metric);
    if (withDot) {
      const dot = el("span", "metric-dot", "·");
      dot.setAttribute("aria-hidden", "true");
      container.appendChild(dot);
    }
  }

  function isOutdated(member, road) {
    return Boolean(
      member &&
      member.approved &&
      member.connected &&
      member.version &&
      road &&
      road.software_version &&
      member.version !== road.software_version
    );
  }

  function renderSummary() {
    const road = state.road;
    if (!road) {
      if (changed("summary", "empty")) {
        clearNode(els.summaryStrip);
      }
      return;
    }
    const approved = road.members.filter((m) => m.approved);
    const online = approved.filter((m) => m.connected).length;
    const outdated = approved.filter((m) => isOutdated(m, road)).length;
    const pending = road.members.length - approved.length;
    const signature = JSON.stringify([online, approved.length, pending, outdated, road.policy]);
    if (!changed("summary", signature)) {
      return;
    }

    clearNode(els.summaryStrip);
    addMetric(els.summaryStrip, String(online), online === 1 ? "device online" : "devices online", true);
    addMetric(els.summaryStrip, String(approved.length), "approved", true);
    if (pending > 0) {
      addMetric(els.summaryStrip, String(pending), "waiting for approval", true);
    }
    if (outdated > 0) {
      addMetric(els.summaryStrip, String(outdated), "outdated", true);
    }
    addMetric(
      els.summaryStrip,
      road.policy === "all" ? "Auto-connect" : "Manual approval",
      "default policy",
      false
    );
  }

  /* ------------------------------------------------------------------ */
  /* Pending requests                                                    */
  /* ------------------------------------------------------------------ */

  function canApprove(member) {
    return (
      Boolean(member.public_key) &&
      state.verifiedKeys.get(member.slot) === member.public_key &&
      !state.busyKeys.has("approve:" + String(member.slot)) &&
      !state.busyKeys.has("reject:" + String(member.slot))
    );
  }

  function renderPending() {
    const road = state.road;
    const pending = road ? road.members.filter((m) => !m.approved) : [];
    els.pendingSection.hidden = pending.length === 0;

    const signature = JSON.stringify([
      road ? road.policy : "",
      pending.map((m) => [
        m.slot,
        m.name,
        m.public_key,
        m.expires,
        state.verifiedKeys.get(m.slot) === m.public_key,
        isConfirming("reject", m),
        state.busyKeys.has("approve:" + String(m.slot)),
        state.busyKeys.has("reject:" + String(m.slot))
      ])
    ]);
    if (!changed("pending", signature)) {
      return;
    }

    const focusKey = focusedKey();
    clearNode(els.pendingList);

    for (const member of pending) {
      const card = el("div", "request");

      const head = el("div", "request-head");
      const ident = el("div", "request-ident");
      ident.appendChild(el("span", "request-name", displayName(member)));
      ident.appendChild(el("span", "request-ip mono", tunnelIp(member.slot)));
      head.appendChild(ident);
      if (member.expires > 0) {
        const expiry = el("span", "request-expiry");
        expiry.dataset.expires = String(member.expires);
        const expired = member.expires - serverNow() <= 0;
        expiry.classList.toggle("is-expired", expired);
        expiry.textContent = expiryText(member.expires);
        head.appendChild(expiry);
      }
      card.appendChild(head);

      const keyRow = el("div", "key-row");
      const keyText = el("code", "key-text mono pubkey", member.public_key || "No public key recorded");
      keyRow.appendChild(keyText);
      const copyKeyBtn = el("button", "btn btn-textured ph ph-copy", "Copy key");
      copyKeyBtn.type = "button";
      copyKeyBtn.dataset.key = "copy-pending:" + String(member.slot);
      copyKeyBtn.addEventListener("click", () => copyText(member.public_key, copyKeyBtn));
      keyRow.appendChild(copyKeyBtn);
      card.appendChild(keyRow);

      const actions = el("div", "request-actions");
      const check = el("label", "check");
      const checkbox = document.createElement("input");
      checkbox.type = "checkbox";
      checkbox.checked = state.verifiedKeys.get(member.slot) === member.public_key;
      checkbox.dataset.key = "verify:" + String(member.slot);
      const checkText = el("span", null, "I checked the entire key matches the device.");
      check.appendChild(checkbox);
      check.appendChild(checkText);
      actions.appendChild(check);

      const buttons = el("div", "request-buttons");

      const busyApprove = state.busyKeys.has("approve:" + String(member.slot));
      const busyReject = state.busyKeys.has("reject:" + String(member.slot));

      const approveBtn = el("button", "btn btn-gold ph ph-approve", busyApprove ? "Approving…" : "Approve");
      approveBtn.type = "button";
      approveBtn.dataset.key = "approve:" + String(member.slot);
      approveBtn.disabled = !canApprove(member);
      approveBtn.addEventListener("click", () => approveDevice(member));

      checkbox.addEventListener("change", () => {
        if (checkbox.checked) {
          state.verifiedKeys.set(member.slot, member.public_key);
        } else {
          state.verifiedKeys.delete(member.slot);
        }
        approveBtn.disabled = !canApprove(member);
      });

      buttons.appendChild(approveBtn);

      if (isConfirming("reject", member)) {
        const confirmBtn = el("button", "btn btn-danger", busyReject ? "Rejecting…" : "Confirm reject");
        confirmBtn.type = "button";
        confirmBtn.dataset.key = "reject-yes:" + String(member.slot);
        confirmBtn.disabled = busyReject;
        confirmBtn.addEventListener("click", () => rejectDevice(member));
        buttons.appendChild(confirmBtn);

        const cancelBtn = el("button", "btn btn-quiet", "Cancel");
        cancelBtn.type = "button";
        cancelBtn.dataset.key = "reject-no:" + String(member.slot);
        cancelBtn.addEventListener("click", () => {
          state.confirmRemove.delete(confirmKey("reject", member));
          renderPending();
          restoreFocus(els.pendingList, "reject:" + String(member.slot));
        });
        buttons.appendChild(cancelBtn);
      } else {
        const rejectBtn = el("button", "btn btn-danger", "Reject");
        rejectBtn.type = "button";
        rejectBtn.dataset.key = "reject:" + String(member.slot);
        rejectBtn.disabled = busyReject || busyApprove;
        rejectBtn.addEventListener("click", () => {
          state.confirmRemove.add(confirmKey("reject", member));
          renderPending();
          restoreFocus(els.pendingList, "reject-yes:" + String(member.slot));
        });
        buttons.appendChild(rejectBtn);
      }

      actions.appendChild(buttons);
      card.appendChild(actions);
      els.pendingList.appendChild(card);
    }

    restoreFocus(els.pendingList, focusKey);
  }

  /* ------------------------------------------------------------------ */
  /* Add device panel                                                    */
  /* ------------------------------------------------------------------ */

  function resetAddressState() {
    state.slotEditedByUser = false;
    els.addressOptions.open = false;
  }

  function setAddOpen(open, mode) {
    state.addOpen = open;
    if (mode) {
      state.addMode = mode === "invite" ? "invite" : "quick";
    }
    if (!open) {
      resetAddressState();
    }
    renderAddPanel();
  }

  function setAddMode(mode) {
    state.addMode = mode === "invite" ? "invite" : "quick";
    renderAddPanel();
  }

  function updateInviteHint() {
    const raw = els.inviteSlot.value.trim();
    const slot = raw === "" ? NaN : Number(raw);
    const road = state.road;
    const valid = isValidSlot(slot);
    const member = valid ? memberBySlot(slot) : null;
    const taken = Boolean(member);
    const replacing = Boolean(valid && road && road.invited.indexOf(slot) !== -1);
    const busy = state.busyKeys.has("invite");

    setText(els.inviteSlotPreview, valid ? tunnelIp(slot) : "—");
    els.inviteSlotHint.classList.toggle("is-error", !valid || taken);
    els.inviteSlotHint.classList.toggle("is-warn", valid && !taken && replacing);

    if (!valid) {
      setText(els.inviteSlotHint, "Choose an address number from 0 to 253.");
    } else if (taken) {
      setText(els.inviteSlotHint, "That address already belongs to " + displayName(member) + ". Choose another.");
    } else if (replacing) {
      setText(
        els.inviteSlotHint,
        "This replaces the invitation for " + nameForSlot(slot) + ". The previous code stops working."
      );
    } else {
      setText(els.inviteSlotHint, "This computer will appear as " + nameForSlot(slot) + " (" + tunnelIp(slot) + ").");
    }

    els.inviteSubmit.disabled = !road || !valid || taken || busy;
    setText(els.inviteSubmit, busy ? "Generating…" : replacing ? "Replace invitation" : "Generate invitation");
  }

  function renderAddPanel() {
    const road = state.road;
    const full = Boolean(road && road.members.length > MAX_SLOT);
    els.addDeviceBtn.disabled = full;
    els.netInviteBtn.disabled = full;
    setText(els.addDeviceBtn, full ? "Network full" : state.addOpen ? "Close" : "Add device");
    setAttr(els.addDeviceBtn, "aria-expanded", String(state.addOpen));

    els.addPanel.hidden = !state.addOpen;
    if (!state.addOpen) {
      changed("add", "closed");
      return;
    }

    const issued = state.issuedInvite;
    const next = nextAvailableSlot(road);
    const signature = JSON.stringify([
      state.addMode,
      state.slotEditedByUser,
      state.busyKeys.has("invite"),
      road ? road.hub : "",
      road ? road.hub_key : "",
      next,
      road ? road.invited : [],
      road ? road.members.map((m) => m.slot) : [],
      issued ? [issued.slot, issued.command, issued.invitation] : null
    ]);
    if (!changed("add", signature)) {
      return;
    }

    const inviteMode = state.addMode === "invite";
    els.modeQuick.setAttribute("aria-selected", String(!inviteMode));
    els.modeQuick.tabIndex = inviteMode ? -1 : 0;
    els.modeInvite.setAttribute("aria-selected", String(inviteMode));
    els.modeInvite.tabIndex = inviteMode ? 0 : -1;
    els.quickPanel.hidden = inviteMode;
    els.invitePanel.hidden = !inviteMode;

    // Quick setup
    const hubHost = road && road.hub ? road.hub.replace(/:51800$/, "") : "";
    setText(
      els.setupCommand,
      "chmod +x silphroad\nsudo ./silphroad install\nsilphroad up " + (hubHost || "<hub-address>")
    );
    setText(els.setupKey, road && road.hub_key ? road.hub_key : "Not configured");

    // One-time invitation
    els.inviteForm.hidden = Boolean(issued);
    els.issuedCard.hidden = !issued;

    if (!state.slotEditedByUser) {
      els.inviteSlot.value = next === null ? "" : String(next);
    }
    updateInviteHint();

    const invited = road ? road.invited : [];
    els.unused.hidden = Boolean(issued) || invited.length === 0;
    clearNode(els.invitedSlotsList);
    for (const slot of invited) {
      const chip = el("span", "slot-chip");
      chip.appendChild(el("span", "mono", nameForSlot(slot) + " · " + tunnelIp(slot)));
      const replaceBtn = el("button", "chip-btn ph ph-select", "Replace");
      replaceBtn.type = "button";
      replaceBtn.dataset.key = "chip:" + String(slot);
      replaceBtn.title = "Replace the invitation for " + nameForSlot(slot);
      replaceBtn.addEventListener("click", () => {
        state.slotEditedByUser = true;
        els.addressOptions.open = true;
        els.inviteSlot.value = String(slot);
        updateInviteHint();
        els.inviteSlot.focus();
        els.inviteSlot.select();
      });
      chip.appendChild(replaceBtn);
      els.invitedSlotsList.appendChild(chip);
    }

    if (issued) {
      setText(els.issuedTitle, "Set up " + nameForSlot(issued.slot));
      setText(els.issuedCommand, issued.command);
      setText(els.issuedInvitation, issued.invitation);
    } else {
      setText(els.issuedTitle, "");
      setText(els.issuedCommand, "");
      setText(els.issuedInvitation, "");
    }
  }

  /* ------------------------------------------------------------------ */
  /* Devices roster                                                      */
  /* ------------------------------------------------------------------ */

  function matchesFilters(member) {
    if (state.statusFilter === "online" && !member.connected) {
      return false;
    }
    if (state.statusFilter === "offline" && member.connected) {
      return false;
    }
    const query = state.filterText.trim().toLowerCase();
    if (!query) {
      return true;
    }
    const haystack = [
      displayName(member),
      "slot " + String(member.slot),
      tunnelIp(member.slot),
      member.endpoint,
      member.public_key,
      member.version
    ]
      .join(" ")
      .toLowerCase();
    return haystack.indexOf(query) !== -1;
  }

  function peerSummary(member, approved) {
    const mutual = [];
    const outgoing = [];
    const incoming = [];
    for (const peer of approved) {
      if (peer.slot === member.slot) {
        continue;
      }
      const forward = hasGrant(member, peer.slot);
      const reverse = hasGrant(peer, member.slot);
      const name = displayName(peer);
      if (forward && reverse) {
        mutual.push(name);
      } else if (forward) {
        outgoing.push(name);
      } else if (reverse) {
        incoming.push(name);
      }
    }
    const parts = [];
    if (mutual.length) {
      parts.push(mutual.join(", ") + " mutual");
    }
    if (outgoing.length) {
      parts.push("out to " + outgoing.join(", "));
    }
    if (incoming.length) {
      parts.push("in from " + incoming.join(", "));
    }
    return parts.length ? parts.join(" · ") : "No connections configured";
  }

  function renderRoster() {
    const road = state.road;
    const approved = road ? road.members.filter((m) => m.approved) : [];

    els.devicesToolbar.hidden = approved.length === 0;

    const signature = JSON.stringify([
      Boolean(road),
      road ? road.members.length : -1,
      road ? road.software_version : "",
      state.filterText,
      state.statusFilter,
      state.savingAccess,
      Array.from(state.expanded).sort(),
      Array.from(state.confirmRemove).sort(),
      approved.map((m) => [
        m.slot,
        m.name,
        m.connected,
        m.version,
        m.endpoint,
        m.public_key,
        m.grants,
        m.approved,
        state.busyKeys.has("remove:" + String(m.slot))
      ])
    ]);
    if (!changed("roster", signature)) {
      return;
    }

    const focusKey = focusedKey();
    clearNode(els.rosterList);

    if (!road) {
      els.rosterList.appendChild(el("p", "empty-state", "Loading devices…"));
      return;
    }
    if (!approved.length) {
      els.rosterList.appendChild(
        el(
          "p",
          "empty-state",
          road.members.length
            ? "Approve a waiting device above to add it to your network."
            : "Choose Add device to bring your first Linux computer online."
        )
      );
      return;
    }

    const visible = approved.filter(matchesFilters);
    if (!visible.length) {
      els.rosterList.appendChild(el("p", "empty-state", "No devices match your search or filter."));
      return;
    }

    for (const member of visible) {
      const row = el("div", "device");

      const header = el("div", "device-row");
      const dot = el("span", "status-dot" + (member.connected ? " is-online" : ""));
      dot.setAttribute("aria-hidden", "true");
      header.appendChild(dot);

      const ident = el("div", "device-ident");
      ident.appendChild(el("span", "device-name", displayName(member)));
      ident.appendChild(el("span", "device-ip mono", tunnelIp(member.slot)));
      if (isOutdated(member, road)) {
        ident.appendChild(el("span", "update-pill", "Update available"));
      }
      header.appendChild(ident);

      header.appendChild(
        el("span", "device-state" + (member.connected ? " is-online" : ""), member.connected ? "Online" : "Offline")
      );
      header.appendChild(el("div", "device-peers", peerSummary(member, approved)));

      const expanded = state.expanded.has(member.slot);
      const manageBtn = el("button", "btn btn-textured ph ph-manage", expanded ? "Close" : "Manage");
      manageBtn.type = "button";
      manageBtn.dataset.key = "manage:" + String(member.slot);
      manageBtn.setAttribute("aria-expanded", String(expanded));
      manageBtn.setAttribute("aria-controls", "device-drawer-" + String(member.slot));
      manageBtn.setAttribute("aria-label", (expanded ? "Close" : "Manage") + " " + displayName(member));
      manageBtn.addEventListener("click", () => {
        if (expanded) {
          state.expanded.delete(member.slot);
        } else {
          state.expanded.add(member.slot);
        }
        renderRoster();
      });
      header.appendChild(manageBtn);
      row.appendChild(header);

      if (expanded) {
        row.appendChild(buildDrawer(member, approved));
      }

      els.rosterList.appendChild(row);
    }

    restoreFocus(els.rosterList, focusKey);
  }

  function buildDrawer(member, approved) {
    const drawer = el("div", "device-drawer");
    drawer.id = "device-drawer-" + String(member.slot);

    const peers = approved.filter((peer) => peer.slot !== member.slot);
    if (!peers.length) {
      drawer.appendChild(el("p", "drawer-empty", "Approve another device to set up a connection."));
    } else {
      const list = el("div", "peer-list");
      for (const peer of peers) {
        const forward = hasGrant(member, peer.slot);
        const reverse = hasGrant(peer, member.slot);
        const row = el("div", "peer-row");

        const ident = el("div", "peer-ident");
        ident.appendChild(el("span", "peer-name", displayName(peer)));
        ident.appendChild(el("span", "peer-ip mono", tunnelIp(peer.slot)));
        row.appendChild(ident);

        let stateClass = "";
        let label = "Blocked";
        let description = "No connection between " + displayName(member) + " and " + displayName(peer) + ".";
        if (forward && reverse) {
          stateClass = " is-mutual";
          label = "Allowed";
          description = displayName(member) + " and " + displayName(peer) + " can reach each other.";
        } else if (forward) {
          stateClass = " is-oneway";
          label = "One-way";
          description = displayName(member) + " can reach " + displayName(peer) + " only.";
        } else if (reverse) {
          stateClass = " is-oneway";
          label = "One-way";
          description = displayName(peer) + " can reach " + displayName(member) + " only.";
        }

        const toggle = el("button", "toggle" + stateClass, label);
        toggle.type = "button";
        toggle.dataset.key = "peer:" + String(member.slot) + ":" + String(peer.slot);
        toggle.title = description;
        toggle.setAttribute("aria-label", description + " Click to " + (forward && reverse ? "block." : "allow both directions."));
        toggle.disabled = state.savingAccess;
        toggle.addEventListener("click", () => {
          const enable = !(forward && reverse);
          setAccess([[member, peer], [peer, member]], enable);
        });
        row.appendChild(toggle);

        list.appendChild(row);
      }
      drawer.appendChild(list);
    }

    const meta = el("div", "device-meta");

    const keyItem = el("div", "meta-item is-grow");
    keyItem.appendChild(el("span", "meta-label", "Public key"));
    keyItem.appendChild(el("code", "meta-value mono pubkey", member.public_key || "—"));
    if (member.public_key) {
      const copyBtn = el("button", "btn btn-quiet ph ph-copy", "Copy");
      copyBtn.type = "button";
      copyBtn.dataset.key = "copy-device:" + String(member.slot);
      copyBtn.addEventListener("click", () => copyText(member.public_key, copyBtn));
      keyItem.appendChild(copyBtn);
    }
    meta.appendChild(keyItem);

    const endpointItem = el("div", "meta-item");
    endpointItem.appendChild(el("span", "meta-label", "Endpoint"));
    endpointItem.appendChild(el("code", "meta-value mono", member.endpoint || "None recorded"));
    meta.appendChild(endpointItem);

    const road = state.road;
    const outdated = isOutdated(member, road);
    const versionItem = el("div", "meta-item" + (outdated ? " is-grow" : ""));
    versionItem.appendChild(el("span", "meta-label", "Version"));
    if (member.version) {
      versionItem.appendChild(el("code", "meta-value mono", member.version));
      if (outdated) {
        versionItem.appendChild(
          el("span", "meta-note is-warn", "Update available — server has " + road.software_version)
        );
      } else if (road && road.software_version) {
        versionItem.appendChild(el("span", "meta-note is-ok", "Up to date"));
      }
    } else {
      versionItem.appendChild(el("span", "meta-value", member.connected ? "Unknown" : "Offline"));
    }
    meta.appendChild(versionItem);

    if (outdated) {
      const updateCmd = "sudo silphroad update " + window.location.origin;
      const updateItem = el("div", "device-update");
      updateItem.appendChild(el("code", "meta-value mono", updateCmd));
      const copyUpdateBtn = el("button", "btn btn-quiet ph ph-copy", "Copy");
      copyUpdateBtn.type = "button";
      copyUpdateBtn.setAttribute("aria-label", "Copy update command");
      copyUpdateBtn.dataset.key = "copy-update:" + String(member.slot);
      copyUpdateBtn.addEventListener("click", () => copyText(updateCmd, copyUpdateBtn));
      updateItem.appendChild(copyUpdateBtn);
      meta.appendChild(updateItem);
    }

    const actions = el("div", "meta-actions");
    const busyRemove = state.busyKeys.has("remove:" + String(member.slot));
    if (isConfirming("remove", member)) {
      const confirmBtn = el("button", "btn btn-danger", busyRemove ? "Removing…" : "Confirm remove");
      confirmBtn.type = "button";
      confirmBtn.dataset.key = "remove-yes:" + String(member.slot);
      confirmBtn.disabled = busyRemove;
      confirmBtn.addEventListener("click", () => removeDevice(member));
      actions.appendChild(confirmBtn);

      const cancelBtn = el("button", "btn btn-quiet", "Cancel");
      cancelBtn.type = "button";
      cancelBtn.dataset.key = "remove-no:" + String(member.slot);
      cancelBtn.addEventListener("click", () => {
        state.confirmRemove.delete(confirmKey("remove", member));
        renderRoster();
        restoreFocus(els.rosterList, "remove:" + String(member.slot));
      });
      actions.appendChild(cancelBtn);
    } else {
      const removeBtn = el("button", "btn btn-danger", "Remove device");
      removeBtn.type = "button";
      removeBtn.dataset.key = "remove:" + String(member.slot);
      removeBtn.disabled = busyRemove;
      removeBtn.addEventListener("click", () => {
        state.confirmRemove.add(confirmKey("remove", member));
        renderRoster();
        restoreFocus(els.rosterList, "remove-yes:" + String(member.slot));
      });
      actions.appendChild(removeBtn);
    }
    meta.appendChild(actions);

    drawer.appendChild(meta);
    return drawer;
  }

  /* ------------------------------------------------------------------ */
  /* Permissions                                                         */
  /* ------------------------------------------------------------------ */

  function renderPermissions() {
    const road = state.road;
    const policy = road ? road.policy : "manual";
    setAttr(els.policySwitch, "aria-checked", String(policy === "all"));
    setAttr(els.policySwitch, "aria-disabled", String(state.savingPolicy));
    els.policySwitch.disabled = state.savingPolicy;
    setText(els.policyLabel, policy === "all" ? "Auto-connect" : "Manual approval");
    setText(
      els.policyNote,
      policy === "all"
        ? "Newly approved devices automatically connect to existing approved devices. Changing this never modifies existing permissions."
        : "Newly approved devices start isolated until you allow connections. Changing this never modifies existing permissions."
    );

    const mutual = state.matrixMode === "mutual";
    setAttr(els.matrixMutual, "aria-pressed", String(mutual));
    setAttr(els.matrixDirected, "aria-pressed", String(!mutual));
    setText(
      els.matrixHint,
      mutual
        ? "Mutual mode toggles both directions at once. Switch to Directed to edit one direction at a time."
        : "Directed mode edits one direction at a time, from the row device to the column device."
    );

    renderMatrix();
  }

  function matrixCellMeta(viewer, peer, forward, reverse) {
    const from = displayName(viewer);
    const to = displayName(peer);
    if (state.matrixMode === "directed") {
      if (forward) {
        return {
          className: "matrix-cell-btn is-mutual ph ph-directed",
          title: from + " can reach " + to + ". Select to revoke."
        };
      }
      return {
        className: "matrix-cell-btn is-none ph ph-none",
        title: from + " cannot reach " + to + ". Select to allow."
      };
    }
    if (forward && reverse) {
      return {
        className: "matrix-cell-btn is-mutual ph ph-mutual",
        title: from + " and " + to + " can reach each other. Select to block both directions."
      };
    }
    if (forward) {
      return {
        className: "matrix-cell-btn is-oneway ph ph-directed",
        title: from + " can reach " + to + " only. Select to allow both directions."
      };
    }
    if (reverse) {
      return {
        className: "matrix-cell-btn is-oneway ph ph-directed",
        title: to + " can reach " + from + " only. Select to allow both directions."
      };
    }
    return {
      className: "matrix-cell-btn is-none ph ph-none",
      title: "No connection between " + from + " and " + to + ". Select to allow both directions."
    };
  }

  function renderMatrix() {
    if (state.activeTab !== "permissions") {
      changed("matrix", "inactive");
      return;
    }
    const road = state.road;
    const devices = road ? road.members.filter((m) => m.approved) : [];

    const structureSig = JSON.stringify([
      state.matrixMode,
      devices.map((m) => [m.slot, m.name, m.grants])
    ]);
    if (!changed("matrix", structureSig)) {
      const buttons = els.matrixContainer.querySelectorAll(".matrix-cell-btn");
      for (const btn of buttons) {
        btn.disabled = state.savingAccess;
      }
      return;
    }

    const focusKey = focusedKey();
    const prevScrollLeft = els.matrixContainer.scrollLeft;
    const prevScrollTop = els.matrixContainer.scrollTop;
    clearNode(els.matrixContainer);

    if (devices.length < 2) {
      els.matrixContainer.appendChild(
        el("p", "empty-state", "Approve at least two devices to edit connections between them.")
      );
      return;
    }

    const table = el("table", "matrix-table");
    const thead = document.createElement("thead");
    const headRow = document.createElement("tr");

    const corner = document.createElement("th");
    corner.scope = "col";
    corner.appendChild(el("span", "matrix-label", "Device"));
    headRow.appendChild(corner);

    for (const peer of devices) {
      const th = document.createElement("th");
      th.scope = "col";
      th.appendChild(el("span", "matrix-label", displayName(peer)));
      th.title = displayName(peer) + " · " + tunnelIp(peer.slot);
      headRow.appendChild(th);
    }
    thead.appendChild(headRow);
    table.appendChild(thead);

    const tbody = document.createElement("tbody");
    const fragment = document.createDocumentFragment();

    for (const viewer of devices) {
      const tr = document.createElement("tr");
      const rowHead = document.createElement("th");
      rowHead.scope = "row";
      rowHead.appendChild(el("span", "matrix-label", displayName(viewer)));
      rowHead.title = displayName(viewer) + " · " + tunnelIp(viewer.slot);
      tr.appendChild(rowHead);

      for (const peer of devices) {
        const td = document.createElement("td");
        if (viewer.slot === peer.slot) {
          td.className = "matrix-self";
          td.textContent = "—";
        } else {
          const forward = hasGrant(viewer, peer.slot);
          const reverse = hasGrant(peer, viewer.slot);
          const meta = matrixCellMeta(viewer, peer, forward, reverse);
          const btn = document.createElement("button");
          btn.type = "button";
          btn.className = meta.className;
          btn.title = meta.title;
          btn.setAttribute("aria-label", meta.title);
          btn.disabled = state.savingAccess;
          btn.dataset.row = String(viewer.slot);
          btn.dataset.col = String(peer.slot);
          btn.dataset.key = "m:" + String(viewer.slot) + ":" + String(peer.slot);
          td.appendChild(btn);
        }
        tr.appendChild(td);
      }
      fragment.appendChild(tr);
    }

    tbody.appendChild(fragment);
    table.appendChild(tbody);
    els.matrixContainer.appendChild(table);
    els.matrixContainer.scrollLeft = prevScrollLeft;
    els.matrixContainer.scrollTop = prevScrollTop;
    restoreFocus(els.matrixContainer, focusKey);
  }

  /* ------------------------------------------------------------------ */
  /* Network                                                             */
  /* ------------------------------------------------------------------ */

  function renderNetwork() {
    const road = state.road;
    if (!road) {
      setText(els.roadId, "—");
      setText(els.roadVersion, "—");
      setText(els.hubStatus, "—");
      els.hubStatus.removeAttribute("data-state");
      setText(els.hubEndpoint, "—");
      els.copyHubBtn.hidden = true;
      setText(els.hubKey, "—");
      els.copyHubKeyBtn.hidden = true;
      setText(els.softwareVersion, "—");
      setText(els.hubVersion, "—");
      els.hubVersion.removeAttribute("data-state");
      setText(els.clientSha256, "—");
      els.copyClientShaBtn.hidden = true;
      setText(els.netPolicy, "—");
      setText(els.netInvited, "—");
      return;
    }

    setText(els.roadId, road.id);
    setText(els.roadVersion, road.version);

    const hubState = road.hub_online ? "online" : "offline";
    setAttr(els.hubStatus, "data-state", hubState);
    setText(
      els.hubStatus,
      road.hub_online ? (road.presence_fresh ? "Online" : "Online · refreshing") : "Offline"
    );

    setText(els.hubEndpoint, road.hub || "Not configured");
    els.copyHubBtn.hidden = !road.hub;

    setText(els.hubKey, road.hub_key || "Not configured");
    els.copyHubKeyBtn.hidden = !road.hub_key;

    setText(els.softwareVersion, road.software_version || "—");

    if (!road.hub_online) {
      setAttr(els.hubVersion, "data-state", "offline");
      setText(els.hubVersion, "Offline");
    } else if (!road.hub_version) {
      els.hubVersion.removeAttribute("data-state");
      setText(els.hubVersion, "Unknown");
    } else if (road.software_version && road.hub_version === road.software_version) {
      setAttr(els.hubVersion, "data-state", "online");
      setText(els.hubVersion, road.hub_version + " · Up to date");
    } else if (road.software_version) {
      setAttr(els.hubVersion, "data-state", "offline");
      setText(els.hubVersion, road.hub_version + " · Differs from dashboard");
    } else {
      setAttr(els.hubVersion, "data-state", "online");
      setText(els.hubVersion, road.hub_version);
    }

    setText(els.clientSha256, road.client_sha256 || "—");
    els.copyClientShaBtn.hidden = !road.client_sha256;

    setText(
      els.netPolicy,
      road.policy === "all"
        ? "Auto-connect — newly approved devices reach every approved device"
        : "Manual approval — connections are granted one at a time"
    );

    if (!road.invited.length) {
      setText(els.netInvited, "None");
    } else {
      const slots = road.invited.map((slot) => String(slot));
      setText(
        els.netInvited,
        String(road.invited.length) + (road.invited.length === 1 ? " unused · slot " : " unused · slots ") + slots.join(", ")
      );
    }
  }

  /* ------------------------------------------------------------------ */
  /* Expiry countdown ticker                                             */
  /* ------------------------------------------------------------------ */

  function tickExpiries() {
    if (!state.road) {
      return;
    }
    const now = serverNow();
    const nodes = document.querySelectorAll(".request-expiry[data-expires]");
    for (const node of nodes) {
      const expiresAt = Number(node.dataset.expires);
      if (!Number.isFinite(expiresAt) || expiresAt <= 0) {
        continue;
      }
      const expired = expiresAt - now <= 0;
      if (node.classList.contains("is-expired") !== expired) {
        node.classList.toggle("is-expired", expired);
      }
      setText(node, expiryText(expiresAt));
    }
  }

  function syncTicker() {
    const road = state.road;
    const needed = Boolean(
      road && road.members.some((member) => !member.approved && member.expires > 0)
    );
    if (needed && !state.tickTimer) {
      state.tickTimer = window.setInterval(tickExpiries, TICK_MS);
      tickExpiries();
    } else if (!needed && state.tickTimer) {
      window.clearInterval(state.tickTimer);
      state.tickTimer = 0;
    }
  }

  /* ------------------------------------------------------------------ */
  /* Master render                                                       */
  /* ------------------------------------------------------------------ */

  function renderAll() {
    renderSummary();
    renderPending();
    renderAddPanel();
    renderRoster();
    renderPermissions();
    renderNetwork();
    renderLive();
  }

  /* ------------------------------------------------------------------ */
  /* Polling                                                             */
  /* ------------------------------------------------------------------ */

  function applyRoad(raw, options) {
    const opts = options || {};
    const road = normalizeRoad(raw);
    state.road = road;
    state.clockOffset = Math.floor(Date.now() / 1000) - road.now;
    state.lastUpdated = new Date();
    state.healthy = true;

    pruneVerifiedKeys(road);
    pruneConfirm();

    const pending = road.members.filter((m) => !m.approved);
    let arrived = null;
    if (state.hasLoadedOnce) {
      for (const member of pending) {
        if (state.pendingKeys.get(member.slot) !== member.public_key) {
          arrived = member;
        }
      }
    }
    state.pendingKeys = new Map(pending.map((m) => [m.slot, m.public_key]));
    state.hasLoadedOnce = true;

    if (state.issuedInvite && road.invited.indexOf(state.issuedInvite.slot) === -1) {
      state.issuedInvite = null;
    }

    renderAll();
    syncTicker();

    if (arrived && !opts.silent) {
      showNotice("success", displayName(arrived) + " is waiting for approval.");
    }
  }

  async function refreshRoad(options) {
    const opts = options || {};
    if (!state.authenticated) {
      return false;
    }
    const gen = state.sessionGen;
    const request = ++state.request;
    state.inFlight = true;

    const headers = {};
    if (state.etag) {
      headers["If-None-Match"] = state.etag;
    }

    try {
      const res = await apiFetch("/api/road", { headers });
      if (gen !== state.sessionGen || request !== state.request) {
        return false;
      }
      if (res.status === 401) {
        expireSession();
        return false;
      }
      if (res.status === 304) {
        state.lastUpdated = new Date();
        state.healthy = true;
        renderLive();
        return true;
      }
      if (!res.ok) {
        throw new ApiError(errorMessage(res), res.status);
      }
      if (!res.data || typeof res.data !== "object" || Array.isArray(res.data)) {
        throw new ApiError("Unexpected response from server.", res.status);
      }
      if (res.etag) {
        state.etag = res.etag;
      }
      applyRoad(res.data, opts);
      return true;
    } catch (err) {
      if (gen !== state.sessionGen || request !== state.request) {
        return false;
      }
      if (err && err.status === 401) {
        expireSession();
        return false;
      }
      state.healthy = false;
      renderLive();
      if (!opts.silent) {
        showNotice("error", err && err.message ? err.message : "Could not refresh the network.");
      }
      return false;
    } finally {
      if (gen === state.sessionGen && request === state.request) {
        state.inFlight = false;
        state.lastPollAt = Date.now();
      }
    }
  }

  function startLive() {
    stopTimers();
    state.pollTimer = window.setInterval(() => {
      if (!state.authenticated || state.paused || document.hidden || state.inFlight) {
        return;
      }
      refreshRoad({ silent: true });
    }, POLL_MS);
    refreshRoad();
  }

  function stopTimers() {
    if (state.pollTimer) {
      window.clearInterval(state.pollTimer);
      state.pollTimer = 0;
    }
    if (state.tickTimer) {
      window.clearInterval(state.tickTimer);
      state.tickTimer = 0;
    }
  }

  /* ------------------------------------------------------------------ */
  /* Session                                                             */
  /* ------------------------------------------------------------------ */

  function showView(name) {
    els.viewLoading.hidden = name !== "loading";
    els.viewSignin.hidden = name !== "signin";
    els.viewApp.hidden = name !== "app";
  }

  function setSigninError(message) {
    els.signinError.textContent = message || "";
    els.signinError.hidden = !message;
  }

  function focusSignin() {
    if (els.signinUsername.value.trim() === "") {
      els.signinUsername.focus();
    } else {
      els.signinPassword.focus();
    }
  }

  function showSignIn() {
    showView("signin");
    focusSignin();
  }

  function enterApp(csrf) {
    state.csrf = csrf;
    state.sessionGen += 1;
    state.authenticated = true;
    state.paused = false;
    state.inFlight = false;
    state.healthy = null;
    state.hasLoadedOnce = false;
    showView("app");
    renderAll();
    startLive();
  }

  function wipeSensitiveDom() {
    clearNode(els.summaryStrip);
    clearNode(els.pendingList);
    els.pendingSection.hidden = true;
    clearNode(els.rosterList);
    clearNode(els.matrixContainer);
    clearNode(els.invitedSlotsList);
    els.unused.hidden = true;
    els.devicesToolbar.hidden = true;

    setText(els.setupKey, "");
    setText(els.setupCommand, "");
    setText(els.issuedTitle, "");
    setText(els.issuedCommand, "");
    setText(els.issuedInvitation, "");
    els.issuedCard.hidden = true;

    setText(els.roadId, "—");
    setText(els.roadVersion, "—");
    setText(els.hubStatus, "—");
    els.hubStatus.removeAttribute("data-state");
    setText(els.hubEndpoint, "—");
    els.copyHubBtn.hidden = true;
    setText(els.hubKey, "—");
    els.copyHubKeyBtn.hidden = true;
    setText(els.softwareVersion, "—");
    setText(els.hubVersion, "—");
    els.hubVersion.removeAttribute("data-state");
    setText(els.clientSha256, "—");
    els.copyClientShaBtn.hidden = true;
    setText(els.netPolicy, "—");
    setText(els.netInvited, "—");

    els.livePill.dataset.state = "sync";
    setText(els.liveLabel, LIVE_LABELS.sync);
    setText(els.liveTime, "—");
  }

  function resetToSignIn(message) {
    stopTimers();
    state.sessionGen += 1;
    state.authenticated = false;
    state.csrf = "";
    state.road = null;
    state.etag = "";
    state.lastUpdated = null;
    state.clockOffset = 0;
    state.hasLoadedOnce = false;
    state.pendingKeys.clear();
    state.issuedInvite = null;
    state.verifiedKeys.clear();
    state.expanded.clear();
    state.confirmRemove.clear();
    state.busyKeys.clear();
    state.savingAccess = false;
    state.savingPolicy = false;
    state.paused = false;
    state.healthy = null;
    state.inFlight = false;
    state.lastPollAt = 0;
    state.addOpen = false;
    state.addMode = "quick";
    state.slotEditedByUser = false;
    state.activeTab = "devices";
    state.matrixMode = "mutual";
    state.filterText = "";
    state.statusFilter = "all";
    state.request += 1;

    sigs.clear();
    clearNotice();
    wipeSensitiveDom();

    els.rosterSearch.value = "";
    els.signinPassword.value = "";
    els.signinPassword.type = "password";
    els.pwToggle.setAttribute("aria-pressed", "false");
    els.pwToggle.setAttribute("aria-label", "Show password");
    els.pwToggle.textContent = "Show";

    for (const button of filterButtons) {
      button.setAttribute("aria-pressed", String(button.dataset.filter === "all"));
    }
    selectTab("devices", false);

    setSigninError(message || "");
    showView("signin");
    focusSignin();
  }

  function expireSession() {
    resetToSignIn("Your session expired. Sign in again.");
  }

  /* ------------------------------------------------------------------ */
  /* Actions                                                             */
  /* ------------------------------------------------------------------ */

  function failAction(err, gen) {
    if (!state.authenticated || (gen !== undefined && gen !== state.sessionGen)) {
      return;
    }
    if (err && err.status === 401) {
      expireSession();
      return;
    }
    showNotice("error", err && err.message ? err.message : "Something went wrong.");
  }

  async function approveDevice(member) {
    const busyKey = "approve:" + String(member.slot);
    if (state.busyKeys.has(busyKey)) {
      return;
    }
    const gen = state.sessionGen;
    state.busyKeys.add(busyKey);
    state.confirmRemove.delete(confirmKey("reject", member));
    renderPending();

    try {
      await postJson("/api/approve", { slot: member.slot, public_key: member.public_key });
      if (gen !== state.sessionGen) {
        return;
      }
      state.verifiedKeys.delete(member.slot);
      const refreshed = await refreshRoad({ silent: true });
      if (gen !== state.sessionGen) {
        return;
      }
      const road = state.road;
      showNotice(
        "success",
        displayName(member) +
          " approved." +
          (!refreshed
            ? " Refresh to view updated status."
            : road && road.policy === "all"
              ? " It can now reach every approved device."
              : " Open Manage to allow connections.")
      );
    } catch (err) {
      failAction(err, gen);
    } finally {
      if (gen === state.sessionGen) {
        state.busyKeys.delete(busyKey);
        renderAll();
      }
    }
  }

  async function rejectDevice(member) {
    const busyKey = "reject:" + String(member.slot);
    if (state.busyKeys.has(busyKey)) {
      return;
    }
    const gen = state.sessionGen;
    state.busyKeys.add(busyKey);
    renderPending();

    try {
      await postJson("/api/remove", { slot: member.slot, public_key: member.public_key });
      if (gen !== state.sessionGen) {
        return;
      }
      state.verifiedKeys.delete(member.slot);
      state.confirmRemove.delete(confirmKey("reject", member));
      const refreshed = await refreshRoad({ silent: true });
      if (gen !== state.sessionGen) {
        return;
      }
      showNotice(
        "success",
        displayName(member) + " was rejected and removed." + (refreshed ? "" : " Refresh to update the list.")
      );
    } catch (err) {
      failAction(err, gen);
    } finally {
      if (gen === state.sessionGen) {
        state.busyKeys.delete(busyKey);
        renderAll();
      }
    }
  }

  async function removeDevice(member) {
    const busyKey = "remove:" + String(member.slot);
    if (state.busyKeys.has(busyKey)) {
      return;
    }
    const gen = state.sessionGen;
    state.busyKeys.add(busyKey);
    renderRoster();

    try {
      await postJson("/api/remove", { slot: member.slot, public_key: member.public_key });
      if (gen !== state.sessionGen) {
        return;
      }
      state.confirmRemove.delete(confirmKey("remove", member));
      state.expanded.delete(member.slot);
      const refreshed = await refreshRoad({ silent: true });
      if (gen !== state.sessionGen) {
        return;
      }
      showNotice(
        "success",
        displayName(member) + " was removed from the network." + (refreshed ? "" : " Refresh to update the list.")
      );
    } catch (err) {
      failAction(err, gen);
    } finally {
      if (gen === state.sessionGen) {
        state.busyKeys.delete(busyKey);
        renderAll();
      }
    }
  }

  async function setAccess(directions, enable) {
    if (state.savingAccess) {
      return;
    }
    const gen = state.sessionGen;
    const from = directions[0][0];
    const to = directions[0][1];
    const mutual = directions.length > 1;

    const targets = [];
    const seen = new Set();
    for (const [viewer, peer] of directions) {
      const pairKey = String(viewer.slot) + ">" + String(peer.slot);
      if (seen.has(pairKey)) {
        continue;
      }
      seen.add(pairKey);
      if (hasGrant(viewer, peer.slot) === enable) {
        continue;
      }
      targets.push([viewer.slot, peer.slot]);
    }

    const focusKey = focusedKey();
    state.savingAccess = true;
    renderPermissions();
    renderRoster();

    let completed = 0;
    let failure = null;
    for (const [slot, peer] of targets) {
      if (gen !== state.sessionGen) {
        return;
      }
      try {
        await postJson(enable ? "/api/grant" : "/api/revoke", { slot, peer });
        if (gen !== state.sessionGen) {
          return;
        }
        completed += 1;
      } catch (err) {
        failure = err;
        break;
      }
    }

    if (gen !== state.sessionGen) {
      return;
    }

    if (failure && failure.status === 401) {
      expireSession();
      return;
    }

    const refreshed = await refreshRoad({ silent: true });
    if (gen !== state.sessionGen) {
      return;
    }
    state.savingAccess = false;
    renderAll();
    if (focusKey) {
      restoreFocus(focusKey.startsWith("m:") ? els.matrixContainer : els.rosterList, focusKey);
    }

    if (failure) {
      const partial = completed > 0 && targets.length > 1;
      showNotice(
        "error",
        (partial ? "Only part of the change was applied. " : "") +
          (failure.message || "The change could not be saved.")
      );
      return;
    }
    if (!targets.length) {
      return;
    }
    const suffix = refreshed ? "" : " Refresh to confirm the updated view.";
    if (enable) {
      showNotice(
        "success",
        (mutual
          ? displayName(from) + " and " + displayName(to) + " can now reach each other."
          : displayName(from) + " can now reach " + displayName(to) + ".") + suffix
      );
    } else {
      showNotice(
        "success",
        (mutual
          ? "Connection removed between " + displayName(from) + " and " + displayName(to) + "."
          : "Removed " + displayName(from) + " → " + displayName(to) + ".") + suffix
      );
    }
  }

  async function togglePolicy() {
    if (state.savingPolicy || !state.road) {
      return;
    }
    const gen = state.sessionGen;
    const next = state.road.policy === "all" ? "manual" : "all";
    state.savingPolicy = true;
    renderPermissions();

    try {
      await postJson("/api/policy", { policy: next });
      if (gen !== state.sessionGen) {
        return;
      }
      const refreshed = await refreshRoad({ silent: true });
      if (gen !== state.sessionGen) {
        return;
      }
      showNotice(
        "success",
        (next === "all"
          ? "Newly approved devices now reach every approved device."
          : "New devices now wait for you to allow each connection.") +
          (refreshed ? "" : " Refresh to confirm the updated view.")
      );
    } catch (err) {
      failAction(err, gen);
    } finally {
      if (gen === state.sessionGen) {
        state.savingPolicy = false;
        renderAll();
      }
    }
  }

  async function submitInvite(event) {
    event.preventDefault();
    const raw = els.inviteSlot.value.trim();
    const slot = raw === "" ? NaN : Number(raw);
    if (!isValidSlot(slot)) {
      updateInviteHint();
      els.inviteSlot.focus();
      return;
    }
    if (memberBySlot(slot)) {
      updateInviteHint();
      return;
    }
    const busyKey = "invite";
    if (state.busyKeys.has(busyKey)) {
      return;
    }

    const gen = state.sessionGen;
    state.busyKeys.add(busyKey);
    updateInviteHint();

    try {
      const data = await postJson("/api/invite", { slot });
      if (gen !== state.sessionGen) {
        return;
      }
      if (typeof data.command !== "string" || !data.command || typeof data.invitation !== "string" || !data.invitation) {
        throw new ApiError("Server returned an incomplete invitation.", 500);
      }
      state.issuedInvite = {
        slot,
        command: data.command,
        invitation: data.invitation
      };
      resetAddressState();
      await refreshRoad({ silent: true });
      if (gen !== state.sessionGen) {
        return;
      }
      showNotice("success", "Invitation ready for " + nameForSlot(slot) + ". It works once.");
    } catch (err) {
      failAction(err, gen);
    } finally {
      if (gen === state.sessionGen) {
        state.busyKeys.delete(busyKey);
        renderAll();
      }
    }
  }

  /* ------------------------------------------------------------------ */
  /* Tabs                                                                */
  /* ------------------------------------------------------------------ */

  function selectTab(name, moveFocus) {
    const index = TAB_NAMES.indexOf(name);
    const active = index === -1 ? 0 : index;
    state.activeTab = TAB_NAMES[active];

    for (let i = 0; i < tabButtons.length; i += 1) {
      const selected = i === active;
      const button = tabButtons[i];
      button.setAttribute("aria-selected", String(selected));
      button.tabIndex = selected ? 0 : -1;
      tabPanels[i].hidden = !selected;
    }

    if (moveFocus) {
      tabButtons[active].focus();
    }

    if (state.activeTab === "permissions") {
      renderPermissions();
    }
  }

  /* ------------------------------------------------------------------ */
  /* Event wiring                                                        */
  /* ------------------------------------------------------------------ */

  function bindTabs() {
    const tabList = els.tabDevices.parentElement;
    for (let i = 0; i < tabButtons.length; i += 1) {
      const index = i;
      tabButtons[i].addEventListener("click", () => selectTab(TAB_NAMES[index], false));
    }
    tabList.addEventListener("keydown", (event) => {
      const current = TAB_NAMES.indexOf(state.activeTab);
      let next = -1;
      if (event.key === "ArrowRight") {
        next = (current + 1) % TAB_NAMES.length;
      } else if (event.key === "ArrowLeft") {
        next = (current - 1 + TAB_NAMES.length) % TAB_NAMES.length;
      } else if (event.key === "Home") {
        next = 0;
      } else if (event.key === "End") {
        next = TAB_NAMES.length - 1;
      }
      if (next < 0 || next === current) {
        return;
      }
      event.preventDefault();
      selectTab(TAB_NAMES[next], true);
    });
  }

  function bindAddModes() {
    const modeList = els.modeQuick.parentElement;
    els.modeQuick.addEventListener("click", () => setAddMode("quick"));
    els.modeInvite.addEventListener("click", () => setAddMode("invite"));
    modeList.addEventListener("keydown", (event) => {
      if (event.key !== "ArrowLeft" && event.key !== "ArrowRight" && event.key !== "Home" && event.key !== "End") {
        return;
      }
      event.preventDefault();
      let next = state.addMode;
      if (event.key === "Home") {
        next = "quick";
      } else if (event.key === "End") {
        next = "invite";
      } else {
        next = state.addMode === "quick" ? "invite" : "quick";
      }
      setAddMode(next);
      (next === "quick" ? els.modeQuick : els.modeInvite).focus();
    });
  }

  function bindEvents() {
    // Sign in
    els.signinForm.addEventListener("submit", async (event) => {
      event.preventDefault();
      if (els.signinSubmit.disabled) {
        return;
      }
      const username = els.signinUsername.value.trim();
      const password = els.signinPassword.value;
      if (!username || !password) {
        setSigninError("Enter both your username and password.");
        (username ? els.signinPassword : els.signinUsername).focus();
        return;
      }
      els.signinSubmit.disabled = true;
      setSigninError("");
      try {
        const res = await apiFetch("/api/login", {
          method: "POST",
          body: { username, password },
          csrf: false
        });
        if (
          res.status === 200 &&
          res.data &&
          res.data.authenticated === true &&
          typeof res.data.csrf === "string" &&
          res.data.csrf
        ) {
          els.signinPassword.value = "";
          setSigninError("");
          enterApp(res.data.csrf);
          return;
        }
        if (res.status === 401) {
          setSigninError("That username and password didn't work.");
        } else if (res.status === 429) {
          const secs = Number(res.retryAfter);
          setSigninError(
            Number.isFinite(secs) && secs > 0
              ? "Too many attempts. Wait " + String(secs) + " seconds and try again."
              : errorMessage(res) || "Too many attempts. Wait a moment and try again."
          );
        } else {
          setSigninError(errorMessage(res));
        }
        els.signinPassword.focus();
        els.signinPassword.select();
      } catch (err) {
        setSigninError(err && err.message ? err.message : "Could not sign in.");
        els.signinPassword.focus();
        els.signinPassword.select();
      } finally {
        els.signinSubmit.disabled = false;
      }
    });

    els.pwToggle.addEventListener("click", () => {
      const hidden = els.signinPassword.type === "password";
      els.signinPassword.type = hidden ? "text" : "password";
      els.pwToggle.setAttribute("aria-pressed", String(hidden));
      els.pwToggle.setAttribute("aria-label", hidden ? "Hide password" : "Show password");
      els.pwToggle.textContent = hidden ? "Hide" : "Show";
      els.signinPassword.focus();
    });

    // Sign out
    els.signoutBtn.addEventListener("click", async () => {
      if (els.signoutBtn.disabled) {
        return;
      }
      const gen = state.sessionGen;
      els.signoutBtn.disabled = true;
      try {
        const res = await apiFetch("/api/logout", { method: "POST", body: {} });
        if (gen !== state.sessionGen) {
          return;
        }
        if (res.status === 200 || res.status === 401) {
          resetToSignIn("");
          return;
        }
        showNotice("error", "Could not sign out: " + errorMessage(res));
      } catch (err) {
        if (gen === state.sessionGen) {
          showNotice("error", err && err.message ? "Could not sign out. " + err.message : "Could not sign out. Try again.");
        }
      } finally {
        els.signoutBtn.disabled = false;
      }
    });

    // Live pill + refresh
    els.livePill.addEventListener("click", () => {
      if (!state.authenticated) {
        return;
      }
      state.paused = !state.paused;
      renderLive();
      if (!state.paused) {
        refreshRoad({ silent: true });
      }
    });

    els.refreshBtn.addEventListener("click", () => {
      if (!state.authenticated) {
        return;
      }
      refreshRoad();
    });

    els.noticeDismiss.addEventListener("click", clearNotice);

    // Add device
    els.addDeviceBtn.addEventListener("click", () => setAddOpen(!state.addOpen));
    els.addClose.addEventListener("click", () => {
      setAddOpen(false);
      els.addDeviceBtn.focus();
    });
    els.netInviteBtn.addEventListener("click", () => {
      setAddOpen(true, "invite");
      els.modeInvite.focus();
    });
    bindAddModes();

    els.copySetupBtn.addEventListener("click", () => copyText(els.setupCommand.textContent, els.copySetupBtn));
    els.copySetupKeyBtn.addEventListener("click", () => {
      if (state.road && state.road.hub_key) {
        copyText(state.road.hub_key, els.copySetupKeyBtn);
      }
    });

    els.inviteSlot.addEventListener("input", () => {
      state.slotEditedByUser = true;
      updateInviteHint();
    });
    els.inviteForm.addEventListener("submit", submitInvite);

    els.issuedDismiss.addEventListener("click", () => {
      state.issuedInvite = null;
      resetAddressState();
      renderAll();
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

    // Devices
    els.rosterSearch.addEventListener("input", () => {
      state.filterText = els.rosterSearch.value;
      renderRoster();
    });
    for (const button of filterButtons) {
      button.addEventListener("click", () => {
        state.statusFilter = button.dataset.filter || "all";
        for (const other of filterButtons) {
          other.setAttribute("aria-pressed", String(other === button));
        }
        renderRoster();
      });
    }

    // Permissions
    els.policySwitch.addEventListener("click", togglePolicy);
    els.matrixMutual.addEventListener("click", () => {
      state.matrixMode = "mutual";
      renderPermissions();
    });
    els.matrixDirected.addEventListener("click", () => {
      state.matrixMode = "directed";
      renderPermissions();
    });

    els.matrixContainer.addEventListener("click", (event) => {
      const target = event.target instanceof Element ? event.target.closest("button[data-row]") : null;
      if (!target || target.disabled) {
        return;
      }
      const rowSlot = Number(target.dataset.row);
      const colSlot = Number(target.dataset.col);
      const viewer = memberBySlot(rowSlot);
      const peer = memberBySlot(colSlot);
      if (!viewer || !peer || viewer.slot === peer.slot) {
        return;
      }
      const forward = hasGrant(viewer, peer.slot);
      const reverse = hasGrant(peer, viewer.slot);
      if (state.matrixMode === "mutual") {
        const enable = !(forward && reverse);
        setAccess([[viewer, peer], [peer, viewer]], enable);
      } else {
        setAccess([[viewer, peer]], !forward);
      }
    });

    // Network copy buttons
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
    els.copyClientShaBtn.addEventListener("click", () => {
      if (state.road && state.road.client_sha256) {
        copyText(state.road.client_sha256, els.copyClientShaBtn);
      }
    });

    // Tab keyboard + clicks
    bindTabs();

    // Visibility and focus
    document.addEventListener("visibilitychange", () => {
      if (document.hidden || !state.authenticated || state.paused) {
        return;
      }
      refreshRoad({ silent: true });
    });
    window.addEventListener("focus", () => {
      if (document.hidden || !state.authenticated || state.paused) {
        return;
      }
      if (Date.now() - state.lastPollAt < 1000) {
        return;
      }
      refreshRoad({ silent: true });
    });
  }

  /* ------------------------------------------------------------------ */
  /* Boot                                                                */
  /* ------------------------------------------------------------------ */

  async function boot() {
    showView("loading");
    setSigninError("");
    try {
      const res = await apiFetch("/api/session");
      if (
        res.status === 200 &&
        res.data &&
        res.data.authenticated === true &&
        typeof res.data.csrf === "string" &&
        res.data.csrf
      ) {
        enterApp(res.data.csrf);
        return;
      }
      showSignIn();
      if (!res.ok) {
        setSigninError(errorMessage(res));
      }
    } catch (err) {
      showSignIn();
      setSigninError(err && err.message ? err.message : "");
    }
  }

  bindEvents();
  selectTab("devices", false);
  boot();
})();
