# Fluxora browser extension

The Fluxora browser extension sends a download link from Chrome or Firefox to the Fluxora app running on your Mac. It does not download files itself. The background script posts the link to the local Fluxora API at `http://localhost:8765/api/download`, and Fluxora takes it from there.

There are two builds in this folder, one per browser:

- `Chrome/` is a Manifest V3 extension with a service worker background script.
- `Firefox/` is a Manifest V2 extension with a background page.

## Before you start

- Fluxora must be running on the same Mac, with its local API listening on port 8765. If Fluxora is not running, sending a link fails and the popup says so.
- Keep the Fluxora app and the browser on the same machine. The extension always talks to `localhost`, so it cannot send links to Fluxora on another computer.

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

A temporary add-on is removed when Firefox closes, so repeat these steps after restarting Firefox. After editing any file in `Firefox/`, click **Reload** next to Fluxora on the same debugging page.

## Using it

- Click the Fluxora toolbar icon to open the popup. It shows whether the local API is reachable, the current page URL, and a **Download with Fluxora** button.
- Right-click a link and choose **Download with Fluxora** to send that link.
- Right-click a page and choose **Download this page with Fluxora** to send the page URL.
- On YouTube, the popup also offers **Download Video** and **Download Audio** buttons when the current page is a YouTube video. The audio option asks Fluxora for the audio only format.

## Permissions

Both manifests request the same permissions, apart from `storage`, which is Chrome only. Each one is used as follows:

| Permission | Why it is needed |
| --- | --- |
| `activeTab` | Reads the URL and title of the tab you are on when you open the popup or use a context menu item. |
| `contextMenus` | Adds the **Download with Fluxora** and **Download this page with Fluxora** items to the right-click menu. |
| `notifications` | Shows a notification when a download is sent to Fluxora or when sending fails. |
| `storage` | Chrome only. Saves the last 20 downloads sent from the popup in local extension storage. |
| `http://localhost:8765/*` | Lets the extension call the Fluxora local API to check its status and send download links. No other host is contacted. |

The Chrome build declares `http://localhost:8765/*` under `host_permissions`, which is the Manifest V3 way of asking for that access. The Firefox build lists it in `permissions`, as Manifest V2 expects.

## Troubleshooting

- **Popup says Fluxora is not running.** Start Fluxora and check that its local API is enabled. The extension checks `http://localhost:8765/api/status` when the popup opens.
- **Context menu items are missing.** Reload the extension. Chrome creates the menu items when the extension is installed, and Firefox creates them when the background script starts.
- **Changes do not take effect.** Browsers cache the loaded copy. Reload the extension as described above after every edit.
- **Firefox removed the extension.** Temporary add-ons do not survive a restart. Load it again from `about:debugging`.
