# Fluxora browser extension

The Fluxora browser extension sends links from Chrome or Firefox to the Fluxora app on the same Mac. Links are handed over through the `fluxora://add` URL, and Fluxora opens a confirmation sheet so you can check the link before the download starts.

There are two builds in this folder, one per browser, and both are Manifest V3:

- `Chrome/` needs Chrome 116 or later and uses a service worker background script.
- `Firefox/` needs Firefox 121.0 or later.

## Before you start

- Install Fluxora on the same Mac as the browser, so the `fluxora://` URL scheme is registered.
- The browser may ask for permission to open Fluxora the first time you send a link. Allow it, or the link will not reach the app.

## Load it in Chrome

1. Open `chrome://extensions` in Chrome.
2. Turn on **Developer mode** in the top right.
3. Click **Load unpacked**.
4. Select the `Fluxora/Extension/Chrome` folder in your checkout. Select the folder itself, not a file inside it.
5. Fluxora appears in the extensions list. Pin it from the puzzle piece menu if you want the icon in the toolbar.

After editing any file in `Chrome/`, return to `chrome://extensions` and click the reload icon on the Fluxora card.

## Load it in Firefox

1. Open `about:debugging#/runtime/this-firefox` in Firefox.
2. Click **Load Temporary Add-on**.
3. Select the `manifest.json` file inside `Fluxora/Extension/Firefox`.
4. Fluxora appears in the temporary extensions list and its icon is added to the toolbar.

A temporary add-on is removed when Firefox closes, so repeat these steps after restarting Firefox.

## The popup

Click the Fluxora toolbar icon to open the popup. It has:

- **Send current page to Fluxora**, which sends the current page URL.
- **Send current page as media**, which sends the current page for media handling.
- A box to paste a link or magnet, with **Send pasted link** and **As media** buttons.
- The **Intercept browser downloads** toggle, described below.

If the current page is not an `http` or `https` page, the buttons are not disabled. Clicking one shows an error in the popup instead.

## Context menus

Right-clicking in the browser offers five Fluxora items:

- **Download link with Fluxora** on a link.
- **Download media with Fluxora** on an image, video or audio element.
- **Download page media with Fluxora** on a page.
- **Send page to Fluxora** on a page.
- **Send selection to Fluxora** on selected text.

## Intercepting browser downloads

The popup toggle **Intercept browser downloads** is off by default. When it is on, a download the browser starts is cancelled and its URL is sent to Fluxora instead.

Fluxora then fetches the file itself, without your browser cookies. That means signed or login-bound links, which depend on your browser session, may fail when intercepted. Turn intercept off for those downloads and let the browser handle them.

Some downloads are always left alone, even with intercept on: `blob:` and `data:` URLs, downloads started by other extensions, and URLs with credentials embedded in them.

## Permissions

Both manifests request the same four permissions. There is no notifications permission and no host permission.

| Permission | Why it is needed |
| --- | --- |
| `activeTab` | Reads the URL of the tab you are on when you open the popup, so the popup can send the current page. |
| `contextMenus` | Adds the five right-click menu items listed above. |
| `downloads` | Watches for downloads the browser starts, and cancels them when intercept is on, so they can be sent to Fluxora. |
| `storage` | Saves the intercept toggle setting in local extension storage, so it is remembered between sessions. |

## Troubleshooting

- **Nothing happens when you send a link.** Check that Fluxora is installed on this Mac, and that the browser is allowed to open `fluxora://` links. On an internal browser page such as `chrome://` or `about:`, the popup shows an error, so try a normal web page.
- **The icon is missing.** In Chrome, pin Fluxora from the puzzle piece menu. In Firefox, a temporary add-on disappears when Firefox closes, so load it again.
- **An intercepted download fails.** It was probably a signed or login-bound link. Turn intercept off in the popup and download it in the browser instead.
- **A download still happens in the browser.** Check that the intercept toggle is on in the popup, and remember that `blob:` and `data:` downloads, downloads from other extensions, and URLs with embedded credentials are never intercepted.
