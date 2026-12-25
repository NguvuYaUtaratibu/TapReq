# TapReq

**TapReq was born from a small but constant annoyance:** when you trigger a feature, kick off a job, or debug an endpoint by hitting a URL, you end up bouncing between browser tabs and bookmarks all day. Open a new tab, hunt for the right bookmark, edit a query parameter in the address bar, hit reload, close the tab, then do it all over again for the next request. It is a lot of clicking for something that should take one keystroke.

TapReq puts those URLs one click (or one hotkey) away in the Windows system tray. Click a row to fire the request, see the status code and latency immediately, and skip the browser entirely.

Built with **PowerShell 5.1 + WinForms** — no installers, no NuGet packages, no runtime. Copy the folder anywhere and it just works.

## Features

- **Tray-resident** — left-click the icon to pop up the panel; clicking anywhere outside dismisses it. You can also use the global hotkey `Ctrl+Alt+G`.
- **Adaptive socket tabs (flat → slanted)** — requests are grouped by socket (`httpbin.org`, `localhost:3000`, ...). As long as the tab labels fit on a single horizontal row, conventional flat tabs are used. Once they would overflow onto a second row, the strip automatically switches to slanted 75° tabs on a single line. In both modes the active tab blends into its page background.
- **One-click send** — requests run in a background runspace pool, so the UI never blocks. Each row shows a green/red result plus elapsed time.
- **Abort in-flight requests** — a red `Abort` button appears in the header while requests are pending; clicking it aborts the underlying HTTP connections immediately instead of waiting for the timeout. Clicking a busy row aborts just that request (status shows `Aborted`).
- **Add URL from the panel** — click `+ Add` (or tray menu → *Add URL...*), paste a URL and it is validated live, written to `config.json` as a `GET` item and selected immediately. Query parameters are split into editable params; the item joins its existing socket tab or creates a new tab (up to 7 sockets). Oversized URLs (over 2048 characters, e.g. base64 payloads) and endpoints already present with only different parameters are rejected with a red hint.
- **Hot parameter chips** — parameters marked `hot: true` show up as chips on the row. Click a chip for a value picker (with `options` presets or free input), and send from the same dialog. `Shift+click` (or the pencil button) opens the full item editor.
- **Edit name, URL and parameters safely** — the editor also edits the item's `name`, checked live against other items in the same socket (duplicates, blank names or names over 60 characters show a red hint and block saving). Clicking **Save** (or pressing **Enter**) writes the changes back to `config.json` and updates the row without firing any request; click **Send** (or `Ctrl+Enter`) to commit and fire immediately.
- **Smart scheme inference** — multi-label domains default to `https`, `localhost`/IP/`host:port` default to `http`, an explicit scheme is respected, and bare paths (`/health`) attach to their socket.
- **Quick actions** — open any URL in the default browser, copy the URL from the right-click menu, send all requests, or toggle "Start with Windows".
- **CLI mode** — send a single request by name or index and get a JSON result for scripting.
- **Self-test** — `-SelfTest` exercises the layout, geometry, hit testing and parameter model without showing a window.

## Quick start

1. Clone or download this folder.
2. Copy `config.example.json` to `config.json` (or just run the tool — it creates a default config on first launch).
3. Double-click **`start-hidden.vbs`** to launch with no console window. The icon appears in the notification area.
4. Left-click the tray icon (or press `Ctrl+Alt+G`) to open the panel.

> If Windows blocks the script, right-click `tapreq.ps1` → *Properties* → *Unblock*, or launch with `-ExecutionPolicy Bypass` (the VBS launcher already does this).

## Files

| File | Purpose |
| --- | --- |
| `tapreq.ps1` | The entire application: config loading, HTTP core, WinForms UI, slanted tabs, dialogs, tray menu and self-test. |
| `config.example.json` | Example configuration with public API endpoints. Copy to `config.json` to customize. |
| `start-hidden.vbs` | Silent launcher — starts `tapreq.ps1` without a black PowerShell window and adapts to the folder path. |
| `config.json` | Your personal config (created on first run, ignored by Git). |
| `history.json` | Recently used values per parameter key (created automatically, ignored by Git). |
| `LICENSE` | MIT License. |

## Usage

| Action | Result |
| --- | --- |
| Left-click tray icon / `Ctrl+Alt+G` | Show or hide the panel |
| Click a row | Send that request (or abort it if that row is currently sending) |
| Click `Abort` in the header | Abort all in-flight requests immediately |
| `Shift+click` a row or click the pencil | Open the item editor (name, base URL, parameters) |
| Press `Enter` / click `Save` in the editor | Save changes to `config.json` without sending a request |
| Click `Send` / press `Ctrl+Enter` in the editor | Commit changes and send the request immediately |
| Click a hot chip | Pick or type a parameter value, then send |
| Click the globe | Open the resolved URL in the default browser |
| Click the bin | Delete the item (confirms first) |
| Click `+ Add` / tray → *Add URL...* | Paste a URL and store it in `config.json` as a new `GET` row |
| Right-click a row | Copy URL / Open in browser |
| Tray right-click | Open panel, Add URL, Send all, Reload config, Edit config file, Start with Windows, Exit |
| Filter box | Narrow rows by name or URL (a filter with no matches keeps the window size) |

### Example URLs in the default config

All sample URLs use public demo services — no internal hosts or credentials:

- `https://httpbin.org/get` — GET with a `source` hot chip
- `https://httpbin.org/status` — GET with a `code` hot chip (`200` / `204` / `404` / `500`)
- `https://httpbin.org/post` — POST with a JSON body and `Content-Type` header
- `https://jsonplaceholder.typicode.com/posts` — GET with a `userId` hot chip
- `https://jsonplaceholder.typicode.com/posts/1` — GET a single resource
- `/health` on the `localhost:3000` socket — relative path demo
- `https://postman-echo.com/get` — GET with a `foo` hot chip
- `https://postman-echo.com/post` — POST with a JSON body
- `https://dummyjson.com/products` — GET with a `limit` hot chip
- `https://dummyjson.com/products/add` — POST with a JSON body
- `https://api.github.com/zen` — plain GET, no parameters
- `https://api.github.com/repos/octocat/Hello-World` — fetch a public repo

## Configuration

`config.json` is UTF-8 JSON:

```json
{
  "version": 2,
  "hotkey": "Ctrl+Alt+G",
  "timeoutSec": 10,
  "tabs": [
    {
      "name": "httpbin.org",
      "color": "#E8F1FF",
      "items": [
        {
          "name": "GET /get",
          "method": "GET",
          "url": "https://httpbin.org/get",
          "body": "",
          "headers": {},
          "params": [
            {
              "key": "source",
              "value": "tapreq",
              "enabled": true,
              "hot": true,
              "options": ["tapreq", "cli", "test"]
            }
          ]
        }
      ]
    }
  ]
}
```

- `tabs[].name` — the socket name and tab label. `tabs[].color` — background colour (`#RRGGBB`).
- `items[].url` — full URL, `host[:port]/path`, or a bare path attached to its socket.
- `params[]` — `key` / `value` / `enabled` (default `true`) / `hot` (show as a chip) / `options` (preset values for the chip picker).
- `method` — `GET`, `POST`, `PUT`, `DELETE`, etc. `body` and `headers` are sent for non-GET requests.
- Legacy v1 flat configs (a top-level `items` array) are migrated automatically on load.

## CLI mode

```powershell
# Send one request by name (fuzzy match) or 1-based index; prints JSON and exits
powershell -NoProfile -ExecutionPolicy Bypass -File .\tapreq.ps1 -SendOnce 'GET /get'
powershell -NoProfile -ExecutionPolicy Bypass -File .\tapreq.ps1 -SendOnce 1

# Use a different config file
powershell -NoProfile -ExecutionPolicy Bypass -File .\tapreq.ps1 -ConfigPath .\other.json

# Verify the build (no window, no tray icon)
powershell -NoProfile -ExecutionPolicy Bypass -File .\tapreq.ps1 -SelfTest
```

`-SendOnce` outputs JSON like `{"ok":true,"status":200,"statusText":"OK","elapsedMs":184,"url":"https://httpbin.org/get?source=tapreq","method":"GET"}`.

## Notes

- Windows PowerShell 5.1 is required (ships with Windows 10/11). `tapreq.ps1` is saved as UTF-8 **with BOM** so PowerShell 5.1 reads it correctly — please keep the BOM if you edit it with a plain text editor.
- Self-signed certificates are accepted because this is a local debugging tool. Do not use it to handle sensitive credentials.
- Response bodies are intentionally discarded; the tool focuses on status codes and latency. Requests use `HttpWebRequest` so the client can `Abort()` a hung connection on demand.
- Only one instance runs at a time (a lock file prevents duplicates).
- Limits for *Add URL*: URL length ≤ 2048 characters, at most 7 sockets, `http`/`https` only. Duplicate detection compares the base URL only (scheme filled in, host lower-cased, default port dropped), so the same endpoint with different parameters is reported instead of being added twice.
- Filtering with zero matches keeps the window at its current height (the slanted tab strip is never clipped off the bottom).

## License

MIT — see [LICENSE](LICENSE).
