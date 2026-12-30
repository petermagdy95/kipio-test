# IWS Log Tracker

A **100% local, zero-install** dashboard built for real **Genesys Interaction Workspace (IWS 8.5)** log files (`log.*.log`, rolled `.log.1`/`.log.2` segments, overnight shifts, `Action Code:Off-Board`, and Logout → Login breaks).

No external CDNs, no internet uploads, no admin rights — all parsing happens strictly inside your browser tab.

---

## Option 1 (Recommended) — Live GitHub Pages + Local `.bat` Bridge

Always loads the latest dashboard from **GitHub Pages (`https://petermagdy95.github.io/kipio-test/`)** while streaming your local IWS logs directly from **`http://localhost:48721`** on your own laptop — **no log data is ever uploaded to GitHub or the internet**.

1. Copy **`start-live-tracker.bat`** and **`live-server.ps1`** to your work laptop (you don't even need to re-download `iws-tracker.html` when the site updates).
2. Double-click **`start-live-tracker.bat`**.
   - It starts the local watcher on `http://localhost:48721/` (reads active logs with `FileShare.ReadWrite`, skips `IWSIPEndpoint_*`, never locks IWS).
   - It opens `https://petermagdy95.github.io/kipio-test/` automatically.
   - If Chrome/Edge shows a one-time prompt asking to allow the site to access your local network, click **Allow**.
3. **Security:** `live-server.ps1` enforces a strict origin allowlist (`https://petermagdy95.github.io`, `http://localhost:48721`, `http://127.0.0.1:48721`). Requests from any other website or `Origin: null` are rejected with `403 Forbidden`.
   - You can pass `-LocalUI` to `live-server.ps1` to open the offline local copy at `http://localhost:48721/` instead.

---

## Option 2 — Zero-Script GitHub Pages (`https://`)

If corporate policy blocks `.bat` or PowerShell scripts:

1. Open `https://petermagdy95.github.io/kipio-test/` in Edge or Chrome on your work laptop.
2. Click **Watch Folder (Auto)** and select `D:\GCTI\Interaction Workspace`.
   - **If Edge/Chrome says *"Can't open this folder"* (contains system files):** click **Watch Files (Auto)** instead, go into `D:\GCTI\Interaction Workspace`, select your `log.*.log` / `.log.1` files directly (`Ctrl+A` is safe—`IWSIPEndpoint_*` SIP logs are skipped automatically), and click **Open**.
3. The tracker polls every 3 seconds, caches unchanged rolled `.log.1` files, and tracks your active shift live.

---

## Option 3 — Standalone Offline HTML (`file://`)

1. Double-click **`iws-tracker.html`**.
2. Click **Load Folder** (or drag and drop multiple `log.*.log*` files onto the page).
   - `IWSIPEndpoint_*` files are automatically skipped.
   - Use **Demo Shift** to preview live timers and warnings without loading a log file.

---

## How Real IWS 8.5 Logs Are Parsed

The parser runs in **`Auto (IWS 8.5 + Custom)`** mode (configurable in **Log Inspector & Rules**):

- **Skips noise automatically:** ignores `IWSIPEndpoint_*` SIP logs, passive DR switch (`HQ_SIPSwitch`), and ESDK debug lines (~230k+ lines parsed in milliseconds).
- **Exact canonical agent events (`ice.Voice.MediaVoice - [AgentEvent`):**
  - `Event EventAgentLogin Published` → **Login**
  - `Event EventAgentReady Published` → **Ready**
  - `Event EventAgentLogout Published` → **Logout**
  - `State NotReady (Action Code:<CODE>)` → **Offboard** if `<CODE>` matches Off-Board rules, otherwise **Not Ready**
- **2-digit year timestamps (`YY-MM-DD HH:MM:SS.mmm`)** and file header **`Local start time:`** are supported to recover shift start time even when the earliest 10 MB segment rolls away.
- **Overnight shifts** are grouped by time gap (default `4` hours) rather than splitting at midnight.
- **Logout → Login breaks** (default `3` to `90` min gap within a shift) automatically consume your **two 15 min + one 30 min** break slots and trigger overage/warning alerts.
