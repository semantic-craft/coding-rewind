// SPDX-License-Identifier: MIT

(() => {
  if (globalThis.CodingRewindClipperPolicy) return;

  const DEFAULT_EXCLUDED_DOMAINS = Object.freeze([
    "docs.google.com",
    "sheets.google.com",
    "slides.google.com",
    "figma.com",
    "canva.com"
  ]);

  function resolvePillScope(items = {}) {
    if (!items || typeof items !== "object") return "all";
    const scope = items.selectionPillScope;
    if (scope === "all" || scope === "chat" || scope === "off") {
      return scope;
    }
    if (items.showSelectionPill === false) return "off";
    return "all";
  }

  function normalizeDomainEntry(raw) {
    let s = String(raw || "").replace(/[\u0000-\u001f\u007f]+/g, "").trim().toLowerCase();
    if (!s || /\s/.test(s)) return "";
    s = s.replace(/^([a-z][a-z0-9+.-]*:\/\/)\*\./, "$1").replace(/^\*\./, "").replace(/^\.+/, "");
    if (!s) return "";
    try {
      let candidate = s;
      if (!/^[a-z][a-z0-9+.-]*:\/\//.test(candidate)) {
        const authority = candidate.split("/")[0].split("?")[0].split("#")[0];
        if (!authority) return "";
        const colonCount = (authority.match(/:/g) || []).length;
        candidate = colonCount >= 2 && !authority.startsWith("[")
          ? `https://[${authority}]`
          : `https://${authority}`;
      }
      const host = new URL(candidate).hostname.toLowerCase().replace(/\.+$/, "");
      return host || "";
    } catch {
      return "";
    }
  }

  function parseExcludedDomains(rawInput) {
    const tokens = Array.isArray(rawInput)
      ? rawInput
      : typeof rawInput === "string"
        ? rawInput.split(/[\r\n,;]+/)
        : [];

    const seen = new Set();
    const result = [];
    for (const token of tokens) {
      const entry = normalizeDomainEntry(token);
      if (!entry || seen.has(entry)) continue;
      seen.add(entry);
      result.push(entry);
    }
    return result;
  }

  function isHostExcluded(hostname, excludedList) {
    const host = normalizeDomainEntry(hostname);
    if (!host) return false;
    const domains = Array.isArray(excludedList) ? excludedList : DEFAULT_EXCLUDED_DOMAINS;
    for (const entry of domains) {
      const domain = normalizeDomainEntry(entry);
      if (domain && (host === domain || host.endsWith(`.${domain}`))) {
        return true;
      }
    }
    return false;
  }

  function platformForHost(hostname) {
    const host = String(hostname || "").toLowerCase();
    if (host === "chatgpt.com" || host.endsWith(".chatgpt.com") || host === "chat.openai.com") {
      return "chatgpt";
    }
    if (host === "claude.ai" || host.endsWith(".claude.ai")) return "claude";
    if (host === "gemini.google.com") return "gemini";
    return "web";
  }

  function isChatHost(hostname) {
    return platformForHost(hostname) !== "web";
  }

  function hasEditorClass(className, selectionHost) {
    if (/(?:^|\s)(?:monaco-editor|ace_editor|CodeMirror|xterm)(?:\s|$)/.test(className)) return true;
    if (!/(?:^|\s)cm-editor(?:\s|$)/.test(className)) return false;
    // Page reading skips all CodeMirror views. The pill allows read-only CodeMirror 6.
    return !selectionHost || Boolean(selectionHost.querySelector?.(
      "[contenteditable='true'], [contenteditable=''], [contenteditable='plaintext-only']"
    ));
  }

  globalThis.CodingRewindClipperPolicy = Object.freeze({
    DEFAULT_EXCLUDED_DOMAINS, resolvePillScope, normalizeDomainEntry, parseExcludedDomains,
    isHostExcluded, platformForHost, isChatHost, hasEditorClass
  });
})();
