# mcp-terminal
This script installs an MCP (Model Context Protocol) server on your Linux server so AI assistants (Claude, ChatGPT, Cursor, Gemini, ...) can run commands, use a live terminal and transfer files on it — no SSH needed. It comes with an interactive menu to install services, change keys, enable/disable or remove services, show keys and renew the SSL certificate. It generates secret keys, runs everything as systemd services, and (optionally) issues an SSL certificate via Certbot and sets up Nginx as a reverse proxy.

# MCP Terminal v2 — Auto Installer & Manager (AI live terminal + File Transfer + SSL + Nginx)

Most AI assistants cannot SSH into your server. Run one command on the server, pick what you want from the menu, get a **URL with a key**, add it to your AI tool, and you're done.

### Services

**1. MCP Terminal**: lets the AI work on the server:
- run shell commands and see stdout / stderr / exit code (`run_command`)
- use a **live, persistent terminal** (tmux) for interactive or long tasks: installers, `top`, `tail -f`, editors, answering prompts (`terminal_open`, `terminal_send`, `terminal_read`, `terminal_list`, `terminal_close`)
- monitor the server: CPU, RAM, disk, load, top processes, open ports, failed services (`system_status`)
- read / write text files and logs (`read_file`, `write_file`)
- move files between the server and the AI (`download_file`, `upload_file`, `share_file`, `upload_link`)

**2. File Transfer**: upload and download over HTTP with a token, no username or password:
- a web file manager in the browser (browse, upload with drag & drop, download, delete, new folder)
- `curl` uploads and downloads with resume support (Range)
- temporary **signed links** (download or upload) that the AI creates with `share_file` / `upload_link`, for big files

> **Why not FTP / SFTP?** AI assistants (Claude.ai, ChatGPT, Cursor, ...) can only talk to servers through MCP and HTTP(S). They cannot open FTP or SFTP connections, and both need a username/password or SSH keys. File Transfer gives you the same thing over HTTPS with a token, and it works for AIs, browsers and `curl` alike.

You can **watch what the AI types live** on the server with `mcp-terminal watch`, and every command and file transfer is logged to `/var/log/mcp-terminal.log`.

---

## Requirements

- Ubuntu / Debian (or RHEL-based: Rocky, Alma, CentOS) with root access.
- **Recommended:** a domain or subdomain pointed to your server (needed for Claude.ai / ChatGPT connectors, which require HTTPS). If you use Cloudflare, set the record to **DNS only**. Ports 80 and 443 must be open.
- Without a domain, the services run on `http://SERVER_IP:8765` (MCP) and `http://SERVER_IP:8766` (Files). This works for Claude Code, Cursor and curl, but traffic is not encrypted.

Python 3, tmux, Nginx and Certbot are installed automatically. Docker is **not** needed (the server must run on the host to control its terminal).

## Installation

Run the following command as root:
   ```bash
   bash <(curl -Ls https://raw.githubusercontent.com/hodacloud/mcp-terminal/refs/heads/main/mcp-terminal-install.sh)
   ```

The menu opens:

```
====================================================
   MCP Terminal v2.0.0  |  hodacloud.com
====================================================
  MCP Terminal  : running
  File Transfer : not installed
  Domain        : mcp.example.com

  1) Install services (MCP Terminal / File Transfer)
  2) Change keys
  3) Enable / Disable a service
  4) Remove a service
  5) Show keys & connection info
  6) Renew SSL certificate
  0) Exit
```

| Option | What it does |
|---|---|
| **1** | Install (or update) **MCP Terminal**, **File Transfer**, or both. Asks for the domain, then sets up SSL + Nginx |
| **2** | Generate a new key for a service (the old key stops working immediately) |
| **3** | Enable / disable each service (for example, turn off AI access when you don't need it) |
| **4** | Remove a service (and clean up everything when nothing is left) |
| **5** | Show keys, URLs and ready-to-paste configs for every AI client |
| **6** | Renew the SSL certificate (it also renews automatically) |

After installation, run `mcp-terminal` at any time to open the menu again.

## Connect your AI (MCP Terminal)

| Client | How |
|---|---|
| **Claude Code** | `claude mcp add --transport http my-server https://mcp.example.com/<MCP_KEY>/mcp` |
| **Claude.ai / Claude Desktop** | Settings → Connectors → *Add custom connector* → paste the MCP URL |
| **ChatGPT** | Settings → Connectors (developer mode) → *Create* → paste the MCP URL |
| **Cursor / Windsurf / VS Code** | `{ "mcpServers": { "my-server": { "url": "https://mcp.example.com/<MCP_KEY>/mcp" } } }` |
| **Gemini CLI** | `{ "mcpServers": { "my-server": { "httpUrl": "https://mcp.example.com/<MCP_KEY>/mcp" } } }` |

Clients that support custom headers can use `https://mcp.example.com/mcp` with `Authorization: Bearer <MCP_KEY>` instead.

Then just ask: *"check my server's disk usage"*, *"install docker and start nginx"*, *"send me /var/log/nginx/error.log"*, *"give me a download link for /root/backup.tar.gz"*.

## File Transfer

Paths are relative to the folder you chose during install (default `/`).

```bash
# web file manager (open in a browser)
https://mcp.example.com/files/<FILES_KEY>/

# download (add -C - to resume)
curl -O https://mcp.example.com/files/<FILES_KEY>/root/backup.tar.gz

# upload
curl -T ./site.zip https://mcp.example.com/files/<FILES_KEY>/var/www/site.zip

# list a folder (JSON)
curl https://mcp.example.com/files/<FILES_KEY>/var/log/

# delete / create folder
curl -X DELETE https://mcp.example.com/files/<FILES_KEY>/root/old.zip
curl -X POST "https://mcp.example.com/files/<FILES_KEY>/root/new-folder?mkdir=1"
```

The AI can create **temporary links** (1 minute to 7 days) for a single file without revealing the key:
- `share_file`: download link, for example `https://mcp.example.com/files/s/<expiry>/<signature>/root/backup.tar.gz`
- `upload_link`: upload URL (`curl -T file URL`)

## Management commands

```bash
mcp-terminal               # open the menu
mcp-terminal info          # show keys, URLs and client configs
mcp-terminal watch         # watch the AI's live terminal (detach: Ctrl+b then d)
mcp-terminal logs          # follow the audit log of every command / transfer
mcp-terminal sessions      # list live terminal sessions
mcp-terminal status        # service status
mcp-terminal restart
```

Upgrading from v1: run the install command again and choose option 1. Your existing key and settings are kept.

## Security

- Both keys give **full root access** to the server (commands, or every file under the File Transfer folder). Keep them secret, and change them from menu option 2 if one leaks.
- Use a domain + SSL whenever possible. Nginx access logs are disabled for these sites so keys are never written to logs.
- Disable a service from menu option 3 when you don't need it.
- Signed links are limited to one file, one action (download or upload) and an expiry time. Changing the Files key invalidates all of them.

---

Author: [hodacloud.com](https://hodacloud.com)
