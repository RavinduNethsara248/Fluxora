// Fluxora browser extension (Phase 24, v1.16.2). Sends
// URLs to the Fluxora app via the fluxora:// scheme. The
// app always shows a confirmation sheet; nothing
// downloads silently. No remote code, no analytics, no
// host permissions. Identical file in Chrome/ and
// Firefox/; only the manifests differ.
const api = globalThis.browser ?? chrome;

// Mirror of the app-side FluxoraURL parser limits
// (Sources/FluxoraBridge). The app re-validates
// everything; checking here too just avoids opening a
// helper tab for a link the app would reject.
const MAX_SCHEME_LENGTH = 8192;
const FORBIDDEN = /[\u0000-\u001F\u007F-\u009F\u00AD\u061C\u200B-\u200F\u2028\u2029\u202A-\u202E\u2060\u2066-\u2069\uFEFF\s\\]/;

function isSendable(target) {
  if (!target || typeof target !== "string") return false;
  if (FORBIDDEN.test(target)) return false;
  if (/^magnet:\?/i.test(target)) {
    // Valid v1 btih only: 40 hex or 32 base32.
    const xt = target.slice("magnet:?".length)
      .split("&")
      .map((item) => item.split("="))
      .filter(([name]) => name.toLowerCase() === "xt")
      .map(([, value]) => {
        try { return decodeURIComponent(value || ""); }
        catch { return ""; }
      });
    // Phase 32: exactly one xt= (mirrors the app-side
    // bridge parser; duplicates are ambiguous).
    return xt.length === 1 && xt.every((topic) => {
      const match = /^urn:btih:([0-9a-f]{40}|[a-z2-7]{32})$/i
        .exec(topic);
      return !!match;
    });
  }
  let parsed;
  try { parsed = new URL(target); } catch { return false; }
  if (parsed.protocol !== "http:"
      && parsed.protocol !== "https:") return false;
  if (!parsed.hostname) return false;
  // No credentials-in-URL (app rejects them too).
  if (parsed.username || parsed.password) return false;
  return true;
}

function schemeURL(target, media) {
  return "fluxora://add?url=" + encodeURIComponent(target)
    + (media ? "&media=1" : "");
}

async function sendToFluxora(target, media) {
  if (!isSendable(target)) return false;
  const url = schemeURL(target, media && !/^magnet:/i.test(target));
  if (url.length > MAX_SCHEME_LENGTH) return false;
  // Phase 32: the helper tab MUST be foreground
  // (active: true) or Chrome blocks/kills the external-
  // protocol dialog, and it must stay open 60 s for the
  // user to answer that dialog (verified on the Mac;
  // the 4 s snapshot value lost sends). Do not regress
  // either number.
  // Residual: the fluxora:// URL (containing the target
  // URL, possibly signed) can land in browser history.
  // Deleting it would need the broad "history"
  // permission, which is worse than the exposure for a
  // personal extension; documented, not fixed.
  let tab;
  try {
    tab = await api.tabs.create({ url, active: true });
  } catch (e) {
    return false;
  }
  setTimeout(() => {
    if (tab && tab.id !== undefined) {
      api.tabs.remove(tab.id).catch(() => {});
    }
  }, 60000);
  return true;
}

// Selection context menu: send the selected text only if
// it contains a sendable URL/magnet (first one wins).
function selectionTarget(text) {
  if (!text) return null;
  for (const word of text.trim().split(/\s+/)) {
    const token = word
      .replace(/^[<("']+/, "").replace(/[>)\"'.,;]+$/, "");
    if (isSendable(token)) return token;
  }
  return null;
}

api.runtime.onInstalled.addListener(() => {
  api.contextMenus.create({
    id: "fluxora-link",
    title: "Download link with Fluxora",
    contexts: ["link"],
  });
  api.contextMenus.create({
    id: "fluxora-media",
    title: "Download media with Fluxora",
    contexts: ["image", "video", "audio"],
  });
  api.contextMenus.create({
    id: "fluxora-page-media",
    title: "Download page media with Fluxora",
    contexts: ["page"],
  });
  api.contextMenus.create({
    id: "fluxora-page",
    title: "Send page to Fluxora",
    contexts: ["page"],
  });
  api.contextMenus.create({
    id: "fluxora-selection",
    title: "Send selection to Fluxora",
    contexts: ["selection"],
  });
});

api.contextMenus.onClicked.addListener((info, tab) => {
  switch (info.menuItemId) {
    case "fluxora-link":
      // linkUrl may be http(s) or magnet:; isSendable
      // filters everything else.
      sendToFluxora(info.linkUrl, false);
      break;
    case "fluxora-media":
      sendToFluxora(info.srcUrl || info.pageUrl, true);
      break;
    case "fluxora-page-media":
      sendToFluxora(info.pageUrl || (tab && tab.url), true);
      break;
    case "fluxora-page":
      sendToFluxora(info.pageUrl || (tab && tab.url), false);
      break;
    case "fluxora-selection":
      sendToFluxora(selectionTarget(info.selectionText), false);
      break;
  }
});

// Optional interception (default OFF, popup toggle stored
// in storage.local so it survives service-worker restarts
// and is re-read for every download). When on, http(s)
// browser downloads are cancelled and handed to Fluxora
// instead. blob:/data: and extension-initiated downloads
// are left alone, as are credentialed URLs the app would
// reject (cancelling those would lose the download).
//
// Loop guard: a URL handed to Fluxora is remembered for
// 30 s; if the same URL starts downloading again in that
// window (e.g. the user re-clicks, or a redirect chain
// re-fires), it is left to the browser instead of being
// cancelled and re-sent forever.
const recentlySent = new Map(); // url -> timestamp ms
const LOOP_GUARD_MS = 30000;

function seenRecently(url) {
  const now = Date.now();
  for (const [key, at] of recentlySent) {
    if (now - at > LOOP_GUARD_MS) recentlySent.delete(key);
  }
  return recentlySent.has(url);
}

api.downloads.onDeterminingFilename.addListener((item, suggest) => {
  (async () => {
    try {
      const { intercept } = await api.storage.local.get({
        intercept: false,
      });
      const target = item.finalUrl || item.url;
      if (intercept
          && !item.byExtensionId
          && /^https?:\/\//i.test(target)
          && isSendable(target)
          && !seenRecently(target)) {
        recentlySent.set(target, Date.now());
        // Phase 32: send FIRST, cancel only after the
        // helper tab was created. Previously the
        // browser download was cancelled before
        // sending, so a tab-creation failure lost the
        // download entirely; now that failure lets the
        // browser download proceed. RESIDUAL (MM1
        // partial): tab creation does NOT prove the
        // user accepted Chrome's external-protocol
        // dialog or Fluxora's confirm sheet — there is
        // no signal for either without broader
        // permissions, and the tab must stay 60 s
        // regardless. Dismissing either dialog after
        // this cancel still loses the download; the
        // recovery is to download again (the 30 s
        // loop guard above lets a prompt re-click
        // proceed in the browser instead of
        // re-intercepting). suggest() is withheld
        // until this settles, so the browser download
        // has not written its file yet.
        const sent = await sendToFluxora(target, false);
        if (sent) {
          try {
            await api.downloads.cancel(item.id);
          } catch (e) {
            // Already handed to Fluxora; a failed cancel
            // means the browser copy may also proceed.
            // Nothing safer to do here.
          }
        } else {
          recentlySent.delete(target);
        }
      }
    } catch (e) { /* never block the browser download */ }
    suggest();
  })();
  return true; // async suggest
});
