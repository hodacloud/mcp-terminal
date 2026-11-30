# mcp-terminal
This script installs an MCP (Model Context Protocol) server on your Linux server so AI assistants (Claude, ChatGPT, Cursor, Gemini, ...) can run commands and use a live terminal on it — no SSH needed. It generates a secret API key, runs the server as a systemd service, and (optionally) issues an SSL certificate via Certbot and sets up Nginx as a reverse proxy.

# MCP Terminal Auto Installer (AI live terminal + SSL + Nginx)

Most AI assistants cannot SSH into your server. Run one command on the server, get an **MCP URL with an API key**, add it to your AI tool, and the AI can:

- run shell commands and see stdout / stderr / exit code (`run_command`)
- use a **live, persistent terminal** (tmux) for interactive or long tasks: installers, `top`, `tail -f`, editors, answering prompts (`terminal_open`, `terminal_send`, `terminal_read`, `terminal_list`, `terminal_close`)
- monitor the server: CPU, RAM, disk, load, top processes, open ports, failed services (`system_status`)
- read and write files / logs (`read_file`, `write_file`)

You can **watch what the AI types live** on the server with `mcp-terminal watch`, and every command is logged to `/var/log/mcp-terminal.log`.

---

## Requirements

- Ubuntu / Debian (or RHEL-based: Rocky, Alma, CentOS) with root access.
- **Recommended:** a domain or subdomain pointed to your server (needed for Claude.ai / ChatGPT connectors, which require HTTPS). Ports 80 and 443 must be open.
- Without a domain the server runs on `http://SERVER_IP:PORT` (works for Claude Code, Cursor, etc., but traffic is not encrypted).

Python 3, tmux, Nginx and Certbot are installed automatically. Docker is **not** needed (the server must run on the host to control its terminal).

## Installation

Run the following command as root:
   ```bash
   bash <(curl -Ls https://raw.githubusercontent.com/hodacloud/mcp-terminal/refs/heads/main/mcp-terminal-install.sh)
   ```

At the end you get something like:

```
MCP URL (key included):
  https://mcp.example.com/3f9a...c21/mcp
API Key:
  3f9a...c21
```

Show it again at any time with `mcp-terminal info`.

## Connect your AI

| Client | How |
|---|---|
| **Claude Code** | `claude mcp add --transport http my-server https://mcp.example.com/<KEY>/mcp` |
| **Claude.ai / Claude Desktop** | Settings → Connectors → *Add custom connector* → paste the MCP URL |
| **ChatGPT** | Settings → Connectors (developer mode) → *Create* → paste the MCP URL |
| **Cursor / Windsurf / VS Code** | `{ "mcpServers": { "my-server": { "url": "https://mcp.example.com/<KEY>/mcp" } } }` |
| **Gemini CLI** | `{ "mcpServers": { "my-server": { "httpUrl": "https://mcp.example.com/<KEY>/mcp" } } }` |

Clients that support custom headers can use `https://mcp.example.com/mcp` with `Authorization: Bearer <KEY>` instead.

Then just ask: *"check my server's disk usage"*, *"install docker and start nginx"*, *"why is the CPU at 100%?"*.

## Management

```bash
mcp-terminal info          # show URL, key and client configs
mcp-terminal watch         # watch the AI's live terminal (detach: Ctrl+b then d)
mcp-terminal logs          # follow the audit log of every command
mcp-terminal sessions      # list live terminal sessions
mcp-terminal rotate-key    # generate a new key (old one stops working)
mcp-terminal stop|start|restart|status
mcp-terminal uninstall
```

Re-running the installer updates the server and keeps your existing key.

## Security

- The API key gives **full root access** to the server. Keep it secret; rotate it with `mcp-terminal rotate-key` if it leaks.
- Use a domain + SSL whenever possible. Nginx access logs are disabled for this site so the key is never written to logs.
- Run `mcp-terminal stop` to disable AI access whenever you don't need it.

---

Author: [hodacloud.com](https://hodacloud.com)
