# Fluxora browser extension

The Fluxora browser extension sends a link from Chrome or Firefox to the Fluxora app on the same Mac. There are two builds in this folder, one per browser:

- `Chrome/` is a Manifest V3 extension with a service worker background script. It needs Chrome 116 or later.
- `Firefox/` is also a Manifest V3 extension. It needs Firefox 128 or later.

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

## Using it

- Click the Fluxora toolbar icon to open the popup. The popup shows the current page title, the page URL, a **Download current page** button, and the intercept toggle described below. If the current page is not an `http` or `https` page, it says so and disables the button.
- Right-click a link and choose **Download link with Fluxora** to send that link.
- Right-click a page and choose **Download this page with Fluxora** to send the page URL.
- Right-click an image, video or audio element and choose **Download media with Fluxora** to send the media URL.

In each case Fluxora opens with a confirmation sheet, so you can check the link before the download starts.

## Intercepting browser downloads

The popup has an **Intercept browser downloads** toggle, off by default. When it is on, a download the browser starts is cancelled and its URL is sent to Fluxora instead.

## Permissions

Both manifests request the same four permissions. There is no notifications permission and no host permission.

| Permission | Why it is needed |
| --- | --- |
| `activeTab` | Reads the URL and title of the tab you are on when you open the popup, so the popup can show and send the current page. |
| `contextMenus` | Adds the **Download link with Fluxora**, **Download this page with Fluxora** and **Download media with Fluxora** menu items. |
| `downloads` | Watches for downloads the browser starts, and cancels them when intercept is on, so they can be sent to Fluxora. |
| `storage` | Saves the intercept toggle setting in local extension storage, so it is remembered between sessions. |

## Troubleshooting

- **Nothing happens when you send a link.** Check that Fluxora is installed on this Mac, and that the browser is allowed to open `fluxora://` links. On an internal browser page such as `chrome://` or `about:`, the popup disables its button, so try a normal web page.
- **The icon is missing.** In Chrome, pin Fluxora from the puzzle piece menu. In Firefox, a temporary add-on disappears when Firefox closes, so load it again.
- **A download still happens in the browser.** Check that the intercept toggle is on in the popup. Intercept only applies while the toggle is on.
