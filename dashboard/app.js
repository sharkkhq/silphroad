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
    filterStatus: "all",
    matrixTouched: false,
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
    pendingBadge: document.getElementById("pending-badge"),
    pendingList: document.getElementById("pending-list"),
    rosterSearch: document.getElementById("roster-search"),
    rosterFilter: document.getElementById("roster-filter"),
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
    button.textContent = tempLabel;
    button._flashTimer = window.setTimeout(() => {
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
      throw new Error("Network request failed. Check that the coordinator dashboard server is reachable.");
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
      if (data && typeof data.error === "string" && data.error.trim()) {
        throw new Error(data.error.trim());
      }
      if (response.status === 401) {
        throw new Error("Authentication required (HTTP 401). Reload or enter HTTP Basic credentials.");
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

  function countMutualPairs(members) {
    const bySlot = new Map(members.map((m) => [m.slot, m]));
    let count = 0;
    for (const a of members) {
      for (const peerSlot of a.grants) {
        if (peerSlot > a.slot) {
          const b = bySlot.get(peerSlot);
          if (b && hasGrant(b, a.slot)) {
            count += 1;
          }
        }
      }
    }
    return count;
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
    for (let s = 0; s <= MAX_SLOT; s += 1) {
      if (!used.has(s)) {
        return s;
      }
    }
    return 0;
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

  function updateInviteSlotHint() {
    const raw = els.inviteSlot.value.trim();
    const slot = raw === "" ? NaN : Number(raw);
    els.inviteSlotHint.classList.remove("is-warn", "is-error");

    if (!isValidSlot(slot)) {
      els.inviteSlotPreview.textContent = "Invalid slot";
      els.inviteSlotHint.textContent = "Enter an integer slot between 0 and 253.";
      els.inviteSlotHint.classList.add("is-error");
      els.inviteSubmit.disabled = true;
      return;
    }

    els.inviteSlotPreview.textContent = tunnelIp(slot);

    const road = state.road;
    const busy = state.busyKeys.has("invite");
    if (road) {
      const enrolled = road.members.some((m) => m.slot === slot);
      const alreadyInvited = road.invited.includes(slot);
      if (enrolled) {
        els.inviteSlotHint.textContent = "Slot " + slot + " is already enrolled and cannot be re-invited.";
        els.inviteSlotHint.classList.add("is-error");
        els.inviteSubmit.disabled = true;
        return;
      }
      if (alreadyInvited) {
        els.inviteSlotHint.textContent = "Slot " + slot + " already has an unused invitation. Issuing again replaces and invalidates the previous one.";
        els.inviteSlotHint.classList.add("is-warn");
        els.inviteSubmit.disabled = busy;
        return;
      }
    }

    els.inviteSlotHint.textContent = "Available slot. Single-use invitation will be bound to slot " + slot + " (" + tunnelIp(slot) + ").";
    els.inviteSubmit.disabled = busy;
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
    const mutualPairs = countMutualPairs(road.members);

    clearNode(els.roadCounts);
    const items = [
      approvedCount + " approved",
      pendingCount + " pending",
      road.invited.length + " invited",
      mutualPairs + " mutual " + (mutualPairs === 1 ? "pair" : "pairs")
    ];
    for (const text of items) {
      els.roadCounts.appendChild(el("span", null, text));
    }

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

    if (!state.slotEditedByUser && road) {
      els.inviteSlot.value = String(nextAvailableSlot(road));
    }
    updateInviteSlotHint();

    if (state.issuedInvite) {
      els.issuedCard.hidden = false;
      els.issuedCardTitle.textContent =
        "Slot " + state.issuedInvite.slot + " (" + tunnelIp(state.issuedInvite.slot) + ") Invitation Ready";
      els.issuedCommand.textContent = state.issuedInvite.command || "";
      els.issuedInvitation.textContent = state.issuedInvite.invitation || "";
    } else {
      els.issuedCard.hidden = true;
      els.issuedCommand.textContent = "";
      els.issuedInvitation.textContent = "";
    }

    clearNode(els.invitedSlotsList);
    if (!road || road.invited.length === 0) {
      els.invitedSlotsList.appendChild(el("span", "empty-inline", "No unused invitations."));
      return;
    }

    for (const slot of road.invited) {
      const chip = el("span", "slot-chip");
      chip.appendChild(el("span", "mono", "Slot " + slot + " · " + tunnelIp(slot)));
      const reissueBtn = el("button", "slot-chip-btn", "Select");
      reissueBtn.type = "button";
      reissueBtn.addEventListener("click", () => {
        state.slotEditedByUser = true;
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

    if (!road) {
      els.pendingBadge.textContent = "—";
      els.pendingBadge.className = "badge badge-neutral";
      els.pendingList.appendChild(el("p", "empty-state", "Loading pending enrollments…"));
      return;
    }

    const pending = road.members.filter((m) => !m.approved);
    els.pendingBadge.textContent = pending.length + " pending";
    els.pendingBadge.className = pending.length > 0 ? "badge badge-pending" : "badge badge-approved";

    if (pending.length === 0) {
      els.pendingList.appendChild(el("p", "empty-state", "No enrolled members awaiting approval."));
      return;
    }

    for (const member of pending) {
      const card = el("article", "pending-card");

      const top = el("div", "pending-card-top");
      const title = el("div", "slot-title");
      title.appendChild(el("span", "slot-tag", "Slot " + member.slot));
      title.appendChild(el("span", "mono", tunnelIp(member.slot)));
      top.appendChild(title);
      top.appendChild(el("span", "mono-value", member.endpoint || "No endpoint recorded"));
      card.appendChild(top);

      const keyBox = el("div", "key-box");
      const keyLabelRow = el("div", "key-box-label");
      keyLabelRow.appendChild(el("span", null, "Enrolled Public Key (verify out of band)"));
      const copyBtn = el("button", "btn btn-ghost btn-xs", "Copy key");
      copyBtn.type = "button";
      copyBtn.addEventListener("click", () => copyText(member.public_key, copyBtn));
      keyLabelRow.appendChild(copyBtn);
      keyBox.appendChild(keyLabelRow);
      keyBox.appendChild(el("code", "mono-value key-value", member.public_key || "—"));
      card.appendChild(keyBox);

      const verifyRow = el("div", "verify-row");
      const checkLabel = el("label", "verify-check");
      const checkbox = document.createElement("input");
      checkbox.type = "checkbox";
      checkbox.checked = state.verifiedKeys.get(member.slot) === member.public_key;

      const approveKey = "approve:" + member.slot;
      const isBusy = state.busyKeys.has(approveKey);

      const approveBtn = el("button", "btn btn-primary btn-sm", isBusy ? "Approving…" : "Approve Slot " + member.slot);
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
      checkLabel.appendChild(el("span", null, "I verified this public key out of band"));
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
    if (!state.matrixTouched) {
      els.matrixDetails.open = road.members.length <= 16;
    }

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
          const actionKey = "grant:" + viewer.slot + ":" + peer.slot;
          const isBusy = state.busyKeys.has(actionKey);

          const btn = document.createElement("button");
          btn.type = "button";
          btn.disabled = isBusy;
          if (forward && reverse) {
            btn.className = "matrix-cell-btn is-mutual";
            btn.textContent = isBusy ? "…" : "↔";
            btn.title = "Mutual grant between Slot " + viewer.slot + " and Slot " + peer.slot + ". Click to revoke " + viewer.slot + " → " + peer.slot + ".";
          } else if (forward) {
            btn.className = "matrix-cell-btn is-oneway";
            btn.textContent = isBusy ? "…" : "→";
            btn.title = "One-way grant: Slot " + viewer.slot + " → Slot " + peer.slot + " only. Click to revoke.";
          } else {
            btn.className = "matrix-cell-btn is-none";
            btn.textContent = isBusy ? "…" : "·";
            btn.title = "No grant from Slot " + viewer.slot + " to Slot " + peer.slot + ". Click to grant.";
          }
          btn.addEventListener("click", () => handleGrantToggle(viewer.slot, peer.slot, !forward));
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
    if (state.filterStatus === "approved" && !member.approved) {
      return false;
    }
    if (state.filterStatus === "pending" && member.approved) {
      return false;
    }
    const q = state.filterText.trim().toLowerCase();
    if (!q) {
      return true;
    }
    const haystack = [
      String(member.slot),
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
      els.rosterList.appendChild(el("p", "empty-state", "Loading coordinator ledger…"));
      return;
    }

    if (road.members.length === 0) {
      els.rosterList.appendChild(
        el("p", "empty-state", "No members enrolled yet. Issue an invitation above to enroll the first host.")
      );
      return;
    }

    const filtered = road.members.filter(matchesFilter);
    if (filtered.length === 0) {
      els.rosterList.appendChild(el("p", "empty-state", "No enrolled members match the current filter."));
      return;
    }

    const bySlot = getMemberMap(road);

    for (const member of filtered) {
      const card = el("article", "member-card");

      const header = el("div", "member-card-header");
      const ident = el("div", "member-ident");
      ident.appendChild(el("span", "slot-tag", "Slot " + member.slot));
      ident.appendChild(el("span", "mono", tunnelIp(member.slot)));
      ident.appendChild(
        el(
          "span",
          member.approved ? "badge badge-approved" : "badge badge-pending",
          member.approved ? "Approved" : "Pending Approval"
        )
      );
      header.appendChild(ident);

      const mutualCount = member.grants.filter((peerSlot) => {
        const peer = bySlot.get(peerSlot);
        return peer && hasGrant(peer, member.slot);
      }).length;
      header.appendChild(
        el(
          "span",
          "badge badge-neutral",
          member.grants.length + " outgoing · " + mutualCount + " mutual"
        )
      );
      card.appendChild(header);

      const body = el("div", "member-body");

      const metaGrid = el("div", "member-meta-grid");

      const epBox = el("div", "meta-box");
      const epLabel = el("div", "meta-box-label");
      epLabel.appendChild(el("span", null, "Recorded Endpoint"));
      epBox.appendChild(epLabel);
      epBox.appendChild(el("code", "mono-value", member.endpoint || "None recorded"));
      metaGrid.appendChild(epBox);

      const keyBox = el("div", "meta-box");
      const keyLabel = el("div", "meta-box-label");
      keyLabel.appendChild(el("span", null, "Public Key"));
      if (member.public_key) {
        const copyKeyBtn = el("button", "btn btn-ghost btn-xs", "Copy");
        copyKeyBtn.type = "button";
        copyKeyBtn.addEventListener("click", () => copyText(member.public_key, copyKeyBtn));
        keyLabel.appendChild(copyKeyBtn);
      }
      keyBox.appendChild(keyLabel);
      keyBox.appendChild(el("code", "mono-value key-value", member.public_key || "—"));
      metaGrid.appendChild(keyBox);

      body.appendChild(metaGrid);

      if (road.members.length > 2) {
        const expanded = state.expanded.has(member.slot);
        const toggle = el("button", "btn btn-outline btn-sm", expanded ? "Hide grants" : "Manage grants");
        toggle.type = "button";
        toggle.setAttribute("aria-expanded", String(expanded));
        toggle.addEventListener("click", () => {
          if (expanded) state.expanded.delete(member.slot);
          else state.expanded.add(member.slot);
          renderRoster();
        });
        body.appendChild(toggle);
        if (!expanded) {
          card.appendChild(body);
          els.rosterList.appendChild(card);
          continue;
        }
      }
      const otherMembers = road.members.filter((other) => other.slot !== member.slot);
      const grantsTitle = el("h3", "grants-section-title", "Directed Visibility from Slot " + member.slot);
      body.appendChild(grantsTitle);

      if (otherMembers.length === 0) {
        body.appendChild(el("p", "empty-inline", "Enroll another member to configure mutual peer grants."));
      } else {
        const table = el("table", "peer-table");
        const thead = document.createElement("thead");
        const htr = document.createElement("tr");
        htr.appendChild(el("th", null, "Peer"));
        htr.appendChild(el("th", null, "Visibility State"));
        htr.appendChild(el("th", null, "Directed Action"));
        thead.appendChild(htr);
        table.appendChild(thead);

        const tbody = document.createElement("tbody");
        for (const peer of otherMembers) {
          const forward = hasGrant(member, peer.slot);
          const reverse = hasGrant(peer, member.slot);
          const tr = document.createElement("tr");

          const peerTd = document.createElement("td");
          peerTd.appendChild(el("strong", "mono", "Slot " + peer.slot));
          peerTd.appendChild(el("span", "relation-note mono", tunnelIp(peer.slot) + (peer.approved ? "" : " · pending approval")));
          tr.appendChild(peerTd);

          const statusTd = document.createElement("td");
          if (forward && reverse) {
            const bothApproved = member.approved && peer.approved;
            statusTd.appendChild(el("span", "badge badge-approved", "Mutual (↔)"));
            statusTd.appendChild(
              el(
                "span",
                "relation-note",
                bothApproved
                  ? "Both directions granted and both slots approved."
                  : "Both directions granted; waits until both slots are approved."
              )
            );
          } else if (forward && !reverse) {
            statusTd.appendChild(el("span", "badge badge-pending", "One-way (" + member.slot + " → " + peer.slot + ")"));
            statusTd.appendChild(
              el(
                "span",
                "relation-note",
                "Slot " + peer.slot + " does not grant Slot " + member.slot + " yet."
              )
            );
          } else if (!forward && reverse) {
            statusTd.appendChild(el("span", "badge badge-pending", "One-way (" + peer.slot + " → " + member.slot + ")"));
            statusTd.appendChild(
              el(
                "span",
                "relation-note",
                "Peer grants this slot; grant " + member.slot + " → " + peer.slot + " to complete mutual link."
              )
            );
          } else {
            statusTd.appendChild(el("span", "badge badge-neutral", "No grant"));
          }
          tr.appendChild(statusTd);

          const actionsTd = document.createElement("td");
          const actionsWrap = el("div", "peer-actions");

          const fwdBusyKey = "grant:" + member.slot + ":" + peer.slot;
          const fwdBusy = state.busyKeys.has(fwdBusyKey);

          if (forward) {
            const revokeBtn = el(
              "button",
              "btn btn-danger-outline btn-xs",
              fwdBusy ? "Revoking…" : "Revoke " + member.slot + " → " + peer.slot
            );
            revokeBtn.type = "button";
            revokeBtn.disabled = fwdBusy;
            revokeBtn.addEventListener("click", () => handleGrantToggle(member.slot, peer.slot, false));
            actionsWrap.appendChild(revokeBtn);

            if (!reverse) {
              const revBusyKey = "grant:" + peer.slot + ":" + member.slot;
              const revBusy = state.busyKeys.has(revBusyKey);
              const revBtn = el(
                "button",
                "btn btn-outline btn-xs",
                revBusy ? "Granting…" : "Grant reverse (" + peer.slot + " → " + member.slot + ")"
              );
              revBtn.type = "button";
              revBtn.disabled = revBusy;
              revBtn.addEventListener("click", () => handleGrantToggle(peer.slot, member.slot, true));
              actionsWrap.appendChild(revBtn);
            }
          } else {
            const grantBtn = el(
              "button",
              reverse ? "btn btn-primary btn-xs" : "btn btn-outline btn-xs",
              fwdBusy
                ? "Granting…"
                : reverse
                  ? "Grant " + member.slot + " → " + peer.slot + " (complete mutual)"
                  : "Grant " + member.slot + " → " + peer.slot
            );
            grantBtn.type = "button";
            grantBtn.disabled = fwdBusy;
            grantBtn.addEventListener("click", () => handleGrantToggle(member.slot, peer.slot, true));
            actionsWrap.appendChild(grantBtn);
          }

          actionsTd.appendChild(actionsWrap);
          tr.appendChild(actionsTd);
          tbody.appendChild(tr);
        }
        table.appendChild(tbody);
        body.appendChild(table);
      }

      card.appendChild(body);
      els.rosterList.appendChild(card);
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
      if (state.issuedInvite && !state.road.invited.includes(state.issuedInvite.slot)) state.issuedInvite = null;
      state.lastRefreshed = new Date();
      pruneVerifiedKeys(state.road);
      if (!silentNotice) {
        clearNotice();
      }
    } catch (err) {
      if (request === state.request) showNotice("error", "Unable to load coordinator state", err.message);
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
      state.slotEditedByUser = false;
      showNotice(
        "success",
        "Invitation issued for Slot " + slot,
        "Copy the join command and single-use invitation separately; paste the invitation only when the TTY prompts for it."
      );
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
        "Slot " + slot + " approved",
        "Key verified and slot approved. Remember to configure mutual grants before expecting peer tunnels."
      );
      await loadRoad({ keepNotice: true });
    } catch (err) {
      showNotice("error", "Approval failed", err.message);
    } finally {
      state.busyKeys.delete(busyKey);
      renderAll();
    }
  }

  async function handleGrantToggle(slot, peer, enable) {
    const busyKey = "grant:" + slot + ":" + peer;
    if (state.busyKeys.has(busyKey)) {
      return;
    }

    state.busyKeys.add(busyKey);
    renderMatrix();
    renderRoster();

    try {
      const endpoint = enable ? "/api/grant" : "/api/revoke";
      await apiRequest(endpoint, "POST", { slot, peer });
      showNotice(
        "success",
        enable ? "Grant added" : "Grant revoked",
        (enable ? "Granted " : "Revoked ") + "directed visibility Slot " + slot + " → Slot " + peer + "."
      );
      await loadRoad({ keepNotice: true });
    } catch (err) {
      showNotice("error", enable ? "Grant failed" : "Revoke failed", err.message);
    } finally {
      state.busyKeys.delete(busyKey);
      renderAll();
    }
  }

  function bindEvents() {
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

    els.rosterFilter.addEventListener("change", () => {
      state.filterStatus = els.rosterFilter.value;
      renderRoster();
    });

    els.matrixDetails.addEventListener("toggle", () => {
      state.matrixTouched = true;
      renderMatrix();
    });
  }

  bindEvents();
  loadRoad();
})();
