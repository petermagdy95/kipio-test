# IWS Log Tracker

A **100% local, zero-install** dashboard built for real **Genesys Interaction Workspace (IWS 8.5)** log files (`log.*.log`, rolled `.log.1`/`.log.2` segments, overnight shifts, `Action Code:Off-Board`, and Logout → Login breaks).

No external CDNs, no internet uploads, no admin rights — all parsing happens strictly inside your browser tab.

---

## Option 1 (Recommended for Work Laptops) — GitHub Pages (`https://`)

Hosting this repo on **GitHub Pages** gives Edge/Chrome a secure `https://` origin so **`Watch IWS Folder (Auto)`** works with **zero scripts and zero installs** — nothing is ever uploaded from your laptop.

1. Push this folder to a GitHub repository (`Log files/` and `*.log` are already in `.gitignore` so your private work logs are never uploaded).
2. In GitHub → **Settings → Pages** → deploy from `main` branch (`/ (root)`).
3. Open `https://<your-username>.github.io/<repo-name>/` in Edge or Chrome on your work laptop.
4. Click **Watch Folder (Auto)** and select `D:\GCTI\Interaction Workspace`.
   - **If Edge/Chrome says *"Can't open this folder"* (contains system files):** click **Watch Files (Auto)** instead, go into `D:\GCTI\Interaction Workspace`, select your `log.*.log` / `.log.1` files directly (`Ctrl+A` is safe—`IWSIPEndpoint_*` SIP logs are skipped automatically), and click **Open**.
5. The tracker polls every 3 seconds, caches unchanged rolled `.log.1` files, and tracks your active shift live.

---

## Option 2 — Standalone Offline HTML (`file://`)

1. Double-click **`iws-tracker.html`**.
2. Click **Load Folder** (or drag and drop multiple `log.*.log*` files onto the page).
   - `IWSIPEndpoint_*` files are automatically skipped.
   - Use **Demo Shift** to preview live timers and warnings without loading a log file.

---

## Option 3 — Optional Local PowerShell Watcher

If your work laptop allows local PowerShell scripts and you prefer running completely offline:

1. Double-click **`start-live-tracker.bat`**.
2. Open `http://localhost:48721/` (opens automatically).
3. Go to **Limits & Watcher Settings** → select **Folder** mode and pick `D:\GCTI\Interaction Workspace`.
   - Reads active logs with `FileShare.ReadWrite` so IWS is never locked.
   - Pre-filters 20–30 MB logs in memory and caches rolled files.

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
