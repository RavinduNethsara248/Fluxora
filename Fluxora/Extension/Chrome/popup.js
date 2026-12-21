// Fluxora popup (Phase 24, v1.11.0). Identical file in
// Chrome/ and Firefox/. Validation mirrors background.js
// and the app-side FluxoraURL parser; the app re-checks
// everything and always shows a confirmation sheet.
const api = globalThis.browser ?? chrome;

const MAX_SCHEME_LENGTH = 8192;
const FORBIDDEN = /[\u0000-\u001F\u007F-\u009F\u00AD\u061C\u200B-\u200F\u2028\u2029\u202A-\u202E\u2060\u2066-\u2069\uFEFF\s\\]/;

function isSendable(target) {
  if (!target || typeof target !== "string") return false;
  if (FORBIDDEN.test(target)) return false;
  if (/^magnet:\?/i.test(target)) {
    const xt = target.slice("magnet:?".length)
      .split("&")
      .map((item) => item.split("="))
      .filter(([name]) => name.toLowerCase() === "xt")
      .map(([, value]) => {
        try { return decodeURIComponent(value || ""); }
        catch { return ""; }
      });
    return xt.length === 1 && xt.every((topic) =>
      /^urn:btih:([0-9a-f]{40}|[a-z2-7]{32})$/i.test(topic));
  }
  let parsed;
  try { parsed = new URL(target); } catch { return false; }
  if (parsed.protocol !== "http:"
      && parsed.protocol !== "https:") return false;
  if (!parsed.hostname) return false;
  if (parsed.username || parsed.password) return false;
  return true;
}

function schemeURL(target, media) {
  return "fluxora://add?url=" + encodeURIComponent(target)
    + (media ? "&media=1" : "");
}

const errorBox = document.getElementById("error");

async function send(target, media) {
  const clean = (target || "").trim();
  if (!isSendable(clean)) {
    errorBox.textContent =
      "Enter an http(s) link or a valid magnet link "
      + "(no embedded passwords).";
    return;
  }
  const url = schemeURL(
    clean, media && !/^magnet:/i.test(clean));
  if (url.length > MAX_SCHEME_LENGTH) {
    errorBox.textContent = "That link is too long to send.";
    return;
  }
  errorBox.textContent = "";
  // Foreground + 60 s close: required for Chrome's
  // external-protocol dialog (see background.js).
  // Never regress to a short close delay.
  let helper;
  try {
    helper = await api.tabs.create({ url, active: true });
  } catch (e) {
    errorBox.textContent =
      "Could not open the Fluxora link.";
    return;
  }
  setTimeout(() => {
    if (helper && helper.id !== undefined) {
      api.tabs.remove(helper.id).catch(() => {});
    }
  }, 60000);
  window.close();
}

async function sendCurrent(media) {
  const [tab] = await api.tabs.query({
    active: true, currentWindow: true,
  });
  await send(tab && tab.url, media);
}

document.getElementById("send-page")
  .addEventListener("click", () => sendCurrent(false));
document.getElementById("send-media")
  .addEventListener("click", () => sendCurrent(true));

const paste = document.getElementById("paste");
document.getElementById("send-paste")
  .addEventListener("click", () => send(paste.value, false));
document.getElementById("send-paste-media")
  .addEventListener("click", () => send(paste.value, true));
paste.addEventListener("keydown", (event) => {
  if (event.key === "Enter") send(paste.value, false);
});

// Intercept toggle: default OFF, persisted in
// storage.local, read by the background script for every
// download.
const toggle = document.getElementById("intercept");

// Phase 34: warn BEFORE the user enables intercept.
// Intercept cancels the browser download and hands the
// URL to Fluxora, which re-fetches it without the
// browser's cookies/session: signed or cookie-bound
// links may fail there. And because the browser copy
// is already cancelled, declining Chrome's
// external-protocol prompt or Fluxora's confirmation
// sheet loses the download (re-download to recover;
// a prompt re-click proceeds in the browser via the
// background loop guard). Injected from JS so the
// warning ships with popup.js alone; textContent
// only, no HTML parsing.
const interceptWarning = document.createElement("div");
interceptWarning.className = "note";
interceptWarning.id = "intercept-warning";
interceptWarning.textContent =
  "Warning: intercepted downloads are re-fetched by "
  + "Fluxora without your browser cookies, so signed "
  + "or login-bound links may fail. If you decline "
  + "the browser prompt or Fluxora's confirmation, "
  + "the download is lost and must be started again.";
(toggle.closest("label") ?? toggle)
  .after(interceptWarning);
api.storage.local.get({ intercept: false }).then(({ intercept }) => {
  toggle.checked = !!intercept;
});
toggle.addEventListener("change", () => {
  api.storage.local.set({ intercept: toggle.checked });
});
