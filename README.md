# vibe-app-manager

A small Windows desktop window for keeping track of the local web apps that run on this PC. It shows each app's server status and lets you start, stop and restart them. It is not a web app itself: there is no server, only a PowerShell script that uses Windows Forms.

## What it does

- Lists your apps with their status (Running / Partial / Starting / Stopped / Exited / Port used by another program), ports, PIDs, URL and folder, refreshed every 3 seconds.
- Start, Stop, Restart, Open in browser (or double-click a row), View log, Open folder.
- Start all / Stop all.
- Add, Edit and Remove apps in the window, or edit `apps.json` by hand. The window picks up file changes by itself.

## Run it

Double-click `App Manager.cmd`, or run:

```bash
powershell.exe -NoProfile -ExecutionPolicy Bypass -File AppManager.ps1
```

On the first run, `apps.example.json` is copied to `apps.json`. Replace the sample entries with your own.

## apps.json

| Field  | Meaning |
|--------|---------|
| name   | Display name (unique) |
| folder | Working directory the start command runs in |
| start  | Command, run by Windows PowerShell in that folder, e.g. `.\run.ps1` or `npm run dev` |
| ports  | TCP ports the app listens on. All of them listening = Running |
| url    | Opened by "Open in browser" |
| match  | Optional. Text in the listening process's command line (usually a folder name). Tells apps apart when they share a port, and stops the manager from killing a process that isn't the app |

## How it works

- **Status:** `netstat -ano` maps listening ports to PIDs. If `match` is set, it is checked against the owning process's command line.
- **Start:** the command runs hidden (`cmd /c powershell -EncodedCommand ... > logs\<name>.log 2>&1`). The launcher PID goes into `state.json`, so status and Stop still work after you reopen the window.
- **Stop:** `taskkill /T /F` on the launcher's process tree, plus on any matching process that holds the app's ports. That also stops servers started from a terminal.
- Closing the window does **not** stop the apps.

`apps.json`, `state.json` and `logs/` are git-ignored.
