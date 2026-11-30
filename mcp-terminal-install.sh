#!/bin/bash
# ======================================================
# MCP Terminal Auto Installer
# Gives AI assistants (Claude, ChatGPT, Cursor, ...) live terminal
# access to this server through MCP - no SSH needed.
# Author: hodacloud.com
# ======================================================

set -e

INSTALL_DIR=/opt/mcp-terminal
ENV_FILE=$INSTALL_DIR/.env
SERVICE_NAME=mcp-terminal
INTERNAL_PORT=8765

ok()   { echo -e "\033[1;32m✔ $1\033[0m"; }
err()  { echo -e "\033[1;31m✘ $1\033[0m"; }
step() { echo -e "\n\033[1;36m[Step $1] $2\033[0m"; }

# -------------------------------
# Step 1: Check root privileges
# -------------------------------
step 1 "Checking root privileges..."
if [ "$EUID" -ne 0 ]; then
  err "Please run this script as root (sudo)."
  exit 1
fi
ok "Root privileges confirmed"

# -------------------------------
# Step 2: Install requirements
# -------------------------------
step 2 "Installing requirements (python3, tmux, curl, openssl)..."
if command -v apt-get &> /dev/null; then
  PKG="apt"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y python3 tmux curl openssl lsof
elif command -v dnf &> /dev/null; then
  PKG="dnf"
  dnf install -y python3 tmux curl openssl lsof
elif command -v yum &> /dev/null; then
  PKG="yum"
  yum install -y python3 tmux curl openssl lsof
else
  err "Unsupported OS (apt, dnf or yum is required)."
  exit 1
fi

if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 7) else 1)'; then
  err "Python 3.7 or newer is required."
  exit 1
fi
python3 --version
tmux -V
ok "Requirements installed"

# -------------------------------
# Step 3: Get domain from user
# -------------------------------
step 3 "Getting domain name..."
OLD_DOMAIN=""
if [ -f "$ENV_FILE" ]; then
  OLD_DOMAIN=$(grep '^MCP_DOMAIN=' "$ENV_FILE" | cut -d= -f2- || true)
fi
echo "A domain/subdomain with SSL is recommended (required for Claude.ai / ChatGPT connectors)."
echo "Leave it empty to run on the server IP without SSL (works for Claude Code, Cursor, ...)."
read -p "Enter your domain (example: mcp.example.com)${OLD_DOMAIN:+ [$OLD_DOMAIN]}: " DOMAIN
DOMAIN=${DOMAIN:-$OLD_DOMAIN}
DOMAIN=$(echo "$DOMAIN" | sed -e 's#^https\?://##' -e 's#/.*$##' | tr -d ' ')

if [ -n "$DOMAIN" ]; then
  MCP_HOST=127.0.0.1
  MCP_PORT=$INTERNAL_PORT
  PUBLIC_BASE="https://$DOMAIN"
  ok "Domain: $DOMAIN (HTTPS + Nginx)"
else
  read -p "Port to listen on [8765]: " MCP_PORT
  MCP_PORT=${MCP_PORT:-8765}
  if ! [[ "$MCP_PORT" =~ ^[0-9]+$ ]]; then
    err "Invalid port"
    exit 1
  fi
  MCP_HOST=0.0.0.0
  PUBLIC_IP=$(curl -s4 --max-time 8 https://api.ipify.org || true)
  [ -z "$PUBLIC_IP" ] && PUBLIC_IP=$(hostname -I | awk '{print $1}')
  PUBLIC_BASE="http://$PUBLIC_IP:$MCP_PORT"
  echo -e "\033[1;33m⚠ No domain: traffic will NOT be encrypted. Use a domain for production.\033[0m"
  ok "Using $PUBLIC_BASE"
fi

# -------------------------------
# Step 4: Create installation directory & files
# -------------------------------
step 4 "Creating installation directory $INSTALL_DIR..."
mkdir -p "$INSTALL_DIR"
chmod 700 "$INSTALL_DIR"

cat > "$INSTALL_DIR/mcp_terminal.py" <<'MCP_PY_EOF'
#!/usr/bin/env python3
# ======================================================
# HodaCloud MCP Terminal
# A dependency-free MCP server (Streamable HTTP) that lets AI assistants
# run commands and drive live terminal sessions (tmux) on this server.
# Author: hodacloud.com
# ======================================================
import datetime
import hmac
import json
import os
import signal
import subprocess
import sys
import threading
import time
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "1.0.0"
TOKEN = os.environ.get("MCP_TOKEN", "").strip()
HOST = os.environ.get("MCP_HOST", "127.0.0.1")
PORT = int(os.environ.get("MCP_PORT", "8765"))
LOG_FILE = os.environ.get("MCP_LOG_FILE", "/var/log/mcp-terminal.log")
DEFAULT_CWD = os.environ.get("MCP_DEFAULT_CWD", "/root")
MAX_OUTPUT = int(os.environ.get("MCP_MAX_OUTPUT", "60000"))
TMUX_CONF = os.environ.get("MCP_TMUX_CONF", "/opt/mcp-terminal/tmux.conf")
SUPPORTED_VERSIONS = ["2025-06-18", "2025-03-26", "2024-11-05"]
SESSION_RE = re.compile(r"^[A-Za-z0-9_-]{1,40}$")

INSTRUCTIONS = (
    "You are connected to a live Linux server as root. "
    "Use run_command for short, non-interactive commands (it returns stdout, stderr and exit code). "
    "Use the terminal_* tools for interactive or long-running work (installers, editors, top, tail -f, "
    "servers): terminal_send types into a persistent tmux session and returns the screen, terminal_read "
    "shows the current output. A human may be watching the same tmux session live. "
    "Be careful: commands run with full root privileges."
)

_log_lock = threading.Lock()


def now():
    return datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")


def audit(ip, tool, detail):
    line = "[%s] %s %s %s\n" % (now(), ip, tool, json.dumps(detail, ensure_ascii=False)[:2000])
    try:
        with _log_lock:
            with open(LOG_FILE, "a", encoding="utf-8") as f:
                f.write(line)
    except Exception:
        pass


def clip(text):
    if len(text) <= MAX_OUTPUT:
        return text
    head = MAX_OUTPUT // 5
    tail = MAX_OUTPUT - head
    return text[:head] + "\n\n... [%d characters truncated] ...\n\n" % (len(text) - MAX_OUTPUT) + text[-tail:]


def clamp(value, lo, hi, default):
    try:
        value = float(value)
    except (TypeError, ValueError):
        return default
    return max(lo, min(hi, value))


class ToolError(Exception):
    pass


def child_env():
    env = os.environ.copy()
    for k in list(env):
        if k.startswith("MCP_"):
            env.pop(k)
    env.setdefault("HOME", "/root")
    env.setdefault("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin")
    return env


# ------------------------------------------------------
# Tool: run_command
# ------------------------------------------------------
def tool_run_command(a):
    cmd = a.get("command")
    if not cmd or not isinstance(cmd, str):
        raise ToolError("'command' is required")
    timeout = clamp(a.get("timeout", 120), 1, 3600, 120)
    cwd = a.get("cwd") or DEFAULT_CWD
    if not os.path.isdir(cwd):
        raise ToolError("cwd does not exist: %s" % cwd)
    env = child_env()
    env.update({"TERM": "dumb", "DEBIAN_FRONTEND": "noninteractive", "PAGER": "cat",
                "GIT_PAGER": "cat", "SYSTEMD_PAGER": "", "SYSTEMD_COLORS": "0"})
    start = time.time()
    p = subprocess.Popen(["/bin/bash", "-lc", cmd], cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    timed_out = False
    try:
        out, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except Exception:
            p.kill()
        out, err = p.communicate()
    elapsed = time.time() - start
    out = out.decode("utf-8", "replace")
    err = err.decode("utf-8", "replace")
    parts = ["exit_code: %s%s" % (p.returncode, " (killed: timeout %ss)" % int(timeout) if timed_out else ""),
             "duration: %.2fs" % elapsed]
    if out:
        parts.append("--- stdout ---\n" + out.rstrip("\n"))
    if err:
        parts.append("--- stderr ---\n" + err.rstrip("\n"))
    if not out and not err:
        parts.append("(no output)")
    return clip("\n".join(parts)), (p.returncode != 0)


# ------------------------------------------------------
# tmux helpers (live terminal sessions)
# ------------------------------------------------------
def tmux(*args):
    base = ["tmux"]
    if os.path.isfile(TMUX_CONF):
        base += ["-f", TMUX_CONF]
    try:
        r = subprocess.run(base + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           env=child_env(), timeout=30)
    except FileNotFoundError:
        raise ToolError("tmux is not installed on this server (apt install tmux)")
    return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")


def session_name(a):
    name = a.get("session") or "main"
    if not SESSION_RE.match(name):
        raise ToolError("invalid session name (allowed: letters, digits, _ and -)")
    return name


def session_exists(name):
    return tmux("has-session", "-t", "=" + name)[0] == 0


def ensure_session(name, cwd=None):
    if session_exists(name):
        return False
    cwd = cwd or DEFAULT_CWD
    if not os.path.isdir(cwd):
        cwd = "/"
    code, _, err = tmux("new-session", "-d", "-s", name, "-x", "200", "-y", "50", "-c", cwd)
    if code != 0:
        raise ToolError("could not create session: %s" % err.strip())
    time.sleep(0.3)
    return True


def capture(name, lines=80):
    lines = int(clamp(lines, 1, 5000, 80))
    code, out, err = tmux("capture-pane", "-p", "-J", "-t", "=" + name + ":", "-S", "-%d" % lines)
    if code != 0:
        raise ToolError("could not read session: %s" % err.strip())
    out = out.rstrip()
    out_lines = out.split("\n")
    return "\n".join(out_lines[-lines:])


def tool_terminal_open(a):
    name = session_name(a)
    created = ensure_session(name, a.get("cwd"))
    status = "created new session" if created else "session already exists"
    return "%s '%s' (watch live on the server: tmux attach -t %s)\n--- screen ---\n%s" % (
        status, name, name, capture(name, 40)), False


def tool_terminal_send(a):
    name = session_name(a)
    ensure_session(name)
    text = a.get("input", "")
    keys = a.get("keys") or []
    if isinstance(keys, str):
        keys = keys.split()
    enter = a.get("enter", True)
    wait = clamp(a.get("wait", 3), 0, 120, 3)
    lines = a.get("lines", 80)
    if not text and not keys and not enter:
        raise ToolError("nothing to send: provide 'input' and/or 'keys'")
    target = "=" + name + ":"
    if text:
        code, _, err = tmux("send-keys", "-t", target, "-l", "--", text)
        if code != 0:
            raise ToolError(err.strip())
    for k in keys:
        if not re.match(r"^[A-Za-z0-9_\-]{1,20}$", k):
            raise ToolError("invalid key: %s" % k)
        tmux("send-keys", "-t", target, k)
    if text and enter:
        tmux("send-keys", "-t", target, "Enter")
    # wait until the screen settles (or max wait)
    deadline = time.time() + wait
    last, stable_since = None, time.time()
    time.sleep(min(0.4, wait))
    while time.time() < deadline:
        screen = capture(name, lines)
        if screen != last:
            last, stable_since = screen, time.time()
        elif time.time() - stable_since >= 1.5:
            break
        time.sleep(0.3)
    return clip(capture(name, lines)), False


def tool_terminal_read(a):
    name = session_name(a)
    if not session_exists(name):
        raise ToolError("session '%s' does not exist (use terminal_open)" % name)
    return clip(capture(name, a.get("lines", 100))), False


def tool_terminal_list(a):
    code, out, err = tmux("list-sessions", "-F",
                          "#{session_name}\tattached=#{session_attached}\tcmd=#{pane_current_command}\tcwd=#{pane_current_path}")
    if code != 0:
        return "no sessions", False
    return out.strip() or "no sessions", False


def tool_terminal_close(a):
    name = session_name(a)
    code, _, err = tmux("kill-session", "-t", "=" + name)
    if code != 0:
        raise ToolError(err.strip() or "session not found")
    return "session '%s' closed" % name, False


# ------------------------------------------------------
# Monitoring & files
# ------------------------------------------------------
STATUS_SCRIPT = r"""
echo "== host ==";   hostname; uname -sr; (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")
echo; echo "== uptime / load =="; uptime
echo; echo "== cpu =="; nproc; top -bn1 | grep -i '^%\?cpu' | head -1
echo; echo "== memory =="; free -h
echo; echo "== disk =="; df -hT -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null || df -h
echo; echo "== top processes (cpu) =="; ps -eo pid,user,%cpu,%mem,etime,comm --sort=-%cpu | head -11
echo; echo "== listening ports =="; (ss -tulpn 2>/dev/null || netstat -tulpn 2>/dev/null) | head -40
echo; echo "== failed services =="; systemctl --failed --no-legend --no-pager 2>/dev/null | head -20 || true
"""


def tool_system_status(a):
    text, _ = tool_run_command({"command": STATUS_SCRIPT, "timeout": 30})
    return text, False


def tool_read_file(a):
    path = a.get("path")
    if not path:
        raise ToolError("'path' is required")
    if not os.path.isfile(path):
        raise ToolError("file not found: %s" % path)
    max_lines = int(clamp(a.get("max_lines", 500), 1, 20000, 500))
    with open(path, "rb") as f:
        data = f.read(50 * 1024 * 1024)
    lines = data.decode("utf-8", "replace").split("\n")
    total = len(lines)
    if a.get("tail"):
        sel = lines[-max_lines:]
        info = "lines %d-%d of %d" % (max(1, total - len(sel) + 1), total, total)
    else:
        offset = int(clamp(a.get("offset", 1), 1, 10 ** 9, 1))
        sel = lines[offset - 1:offset - 1 + max_lines]
        info = "lines %d-%d of %d" % (offset, offset - 1 + len(sel), total)
    return clip("[%s] %s\n%s" % (path, info, "\n".join(sel))), False


def tool_write_file(a):
    path = a.get("path")
    content = a.get("content")
    if not path or content is None:
        raise ToolError("'path' and 'content' are required")
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    with open(path, "a" if a.get("append") else "w", encoding="utf-8", newline="") as f:
        f.write(content)
    return "%s %d bytes to %s" % ("appended" if a.get("append") else "wrote", len(content.encode("utf-8")), path), False


def S(props, required=None):
    s = {"type": "object", "properties": props}
    if required:
        s["required"] = required
    return s


SESSION_PROP = {"type": "string", "description": "tmux session name (default: main)", "default": "main"}

TOOLS = [
    {"name": "run_command",
     "description": "Run a non-interactive shell command (bash -lc) as root and return stdout, stderr and exit code. "
                    "Do not use for interactive or never-ending commands (use terminal_send instead).",
     "inputSchema": S({"command": {"type": "string", "description": "Shell command to execute"},
                       "cwd": {"type": "string", "description": "Working directory (default /root)"},
                       "timeout": {"type": "number", "description": "Timeout in seconds (default 120, max 3600)"}},
                      ["command"]),
     "fn": tool_run_command},
    {"name": "terminal_open",
     "description": "Open (or reuse) a persistent live terminal session (tmux). A human can watch it with 'tmux attach -t <session>'.",
     "inputSchema": S({"session": SESSION_PROP, "cwd": {"type": "string", "description": "Start directory"}}),
     "fn": tool_terminal_open},
    {"name": "terminal_send",
     "description": "Type input into a live terminal session (created automatically) and return the screen after output settles. "
                    "Use for interactive programs, long-running tasks, answering prompts. "
                    "Special keys via 'keys', e.g. ['C-c'] to interrupt, ['Up'], ['Tab'], ['Escape'], ['q'].",
     "inputSchema": S({"session": SESSION_PROP,
                       "input": {"type": "string", "description": "Text to type"},
                       "enter": {"type": "boolean", "description": "Press Enter after input (default true)", "default": True},
                       "keys": {"type": "array", "items": {"type": "string"},
                                "description": "tmux key names sent after input, e.g. C-c, C-d, Enter, Up, Down, Tab, Escape"},
                       "wait": {"type": "number", "description": "Max seconds to wait for output to settle (default 3, max 120)"},
                       "lines": {"type": "number", "description": "How many last lines of screen to return (default 80)"}}),
     "fn": tool_terminal_send},
    {"name": "terminal_read",
     "description": "Read the current screen / scrollback of a live terminal session (monitor progress of running tasks).",
     "inputSchema": S({"session": SESSION_PROP,
                       "lines": {"type": "number", "description": "Number of last lines to return (default 100, max 5000)"}}),
     "fn": tool_terminal_read},
    {"name": "terminal_list",
     "description": "List live terminal sessions.",
     "inputSchema": S({}),
     "fn": tool_terminal_list},
    {"name": "terminal_close",
     "description": "Close (kill) a live terminal session.",
     "inputSchema": S({"session": SESSION_PROP}, ["session"]),
     "fn": tool_terminal_close},
    {"name": "system_status",
     "description": "Server monitoring snapshot: OS, uptime/load, CPU, memory, disk, top processes, listening ports, failed services.",
     "inputSchema": S({}),
     "fn": tool_system_status},
    {"name": "read_file",
     "description": "Read a text file (first lines, from an offset, or the tail - useful for logs).",
     "inputSchema": S({"path": {"type": "string"},
                       "offset": {"type": "number", "description": "1-based start line (default 1)"},
                       "max_lines": {"type": "number", "description": "Max lines to return (default 500)"},
                       "tail": {"type": "boolean", "description": "Return the last max_lines lines instead"}},
                      ["path"]),
     "fn": tool_read_file},
    {"name": "write_file",
     "description": "Write (or append) text content to a file, creating parent directories.",
     "inputSchema": S({"path": {"type": "string"}, "content": {"type": "string"},
                       "append": {"type": "boolean", "description": "Append instead of overwrite"}},
                      ["path", "content"]),
     "fn": tool_write_file},
]
TOOL_MAP = {t["name"]: t for t in TOOLS}
TOOL_LIST = [{k: v for k, v in t.items() if k != "fn"} for t in TOOLS]


# ------------------------------------------------------
# JSON-RPC / MCP
# ------------------------------------------------------
def rpc_result(mid, result):
    return {"jsonrpc": "2.0", "id": mid, "result": result}


def rpc_error(mid, code, message):
    return {"jsonrpc": "2.0", "id": mid, "error": {"code": code, "message": message}}


def handle_message(msg, ip):
    if not isinstance(msg, dict) or "method" not in msg:
        return None  # response or garbage from client -> nothing to answer
    method = msg.get("method")
    mid = msg.get("id")
    is_notification = "id" not in msg
    params = msg.get("params") or {}
    if is_notification:
        return None
    try:
        if method == "initialize":
            requested = params.get("protocolVersion")
            version = requested if requested in SUPPORTED_VERSIONS else SUPPORTED_VERSIONS[0]
            audit(ip, "initialize", {"client": params.get("clientInfo")})
            return rpc_result(mid, {
                "protocolVersion": version,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "hodacloud-mcp-terminal", "version": VERSION},
                "instructions": INSTRUCTIONS,
            })
        if method == "ping":
            return rpc_result(mid, {})
        if method == "tools/list":
            return rpc_result(mid, {"tools": TOOL_LIST})
        if method == "resources/list":
            return rpc_result(mid, {"resources": []})
        if method == "prompts/list":
            return rpc_result(mid, {"prompts": []})
        if method == "tools/call":
            name = params.get("name")
            args = params.get("arguments") or {}
            tool = TOOL_MAP.get(name)
            if not tool:
                return rpc_error(mid, -32602, "Unknown tool: %s" % name)
            audit(ip, name, args if name != "write_file" else {"path": args.get("path"), "append": args.get("append")})
            try:
                text, is_error = tool["fn"](args)
            except ToolError as e:
                text, is_error = "Error: %s" % e, True
            except Exception as e:
                text, is_error = "Error: %s: %s" % (type(e).__name__, e), True
            return rpc_result(mid, {"content": [{"type": "text", "text": text}], "isError": bool(is_error)})
        return rpc_error(mid, -32601, "Method not found: %s" % method)
    except Exception as e:
        return rpc_error(mid, -32603, "Internal error: %s" % e)


def token_ok(candidate):
    return bool(TOKEN) and hmac.compare_digest(candidate.encode(), TOKEN.encode())


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "hodacloud-mcp-terminal/" + VERSION
    sys_version = ""

    def log_message(self, fmt, *args):
        pass

    def client_ip(self):
        return (self.headers.get("X-Real-IP") or self.headers.get("X-Forwarded-For", "").split(",")[0].strip()
                or self.client_address[0])

    def route(self):
        """Returns 'health', 'mcp' (authorized), 'unauthorized' or 'notfound'."""
        parts = [p for p in self.path.split("?", 1)[0].split("/") if p]
        if parts == ["health"]:
            return "health"
        auth = self.headers.get("Authorization", "")
        if parts == ["mcp"]:
            if auth[:7].lower() == "bearer " and token_ok(auth[7:].strip()):
                return "mcp"
            return "unauthorized"
        # key in URL:  /<KEY>/mcp  or  /<KEY>
        if 1 <= len(parts) <= 2 and (len(parts) == 1 or parts[1] == "mcp") and token_ok(parts[0]):
            return "mcp"
        return "notfound"

    def cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS")
        self.send_header("Access-Control-Allow-Headers",
                         "Authorization, Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version, Last-Event-ID")
        self.send_header("Access-Control-Expose-Headers", "Mcp-Session-Id")

    def reply(self, code, body=b"", ctype="application/json", extra=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body, ensure_ascii=False).encode("utf-8")
        elif isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.cors()
        if body:
            self.send_header("Content-Type", ctype)
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def deny(self, r):
        if r == "unauthorized":
            self.reply(401, {"error": "unauthorized"})
        else:
            self.reply(404, {"error": "not found"})

    def do_OPTIONS(self):
        self.reply(204)

    def do_GET(self):
        r = self.route()
        if r == "health":
            return self.reply(200, "ok", "text/plain")
        if r != "mcp":
            return self.deny(r)
        # No server-initiated SSE stream in this stateless server.
        self.reply(405, {"error": "use POST"}, extra={"Allow": "POST"})

    def do_DELETE(self):
        r = self.route()
        if r != "mcp":
            return self.deny(r)
        self.reply(405, {"error": "stateless server"}, extra={"Allow": "POST"})

    def do_POST(self):
        r = self.route()
        if r != "mcp":
            # drain body
            n = int(self.headers.get("Content-Length") or 0)
            if 0 < n < 10 * 1024 * 1024:
                self.rfile.read(n)
            return self.deny(r)
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0 or n > 20 * 1024 * 1024:
            return self.reply(400, rpc_error(None, -32700, "invalid body size"))
        try:
            payload = json.loads(self.rfile.read(n).decode("utf-8"))
        except Exception:
            return self.reply(400, rpc_error(None, -32700, "Parse error"))
        ip = self.client_ip()
        if isinstance(payload, list):
            out = [x for x in (handle_message(m, ip) for m in payload) if x is not None]
            return self.reply(200, out) if out else self.reply(202)
        res = handle_message(payload, ip)
        if res is None:
            return self.reply(202)
        self.reply(200, res)


def main():
    if not TOKEN or len(TOKEN) < 16:
        sys.stderr.write("MCP_TOKEN is missing or too short (min 16 chars)\n")
        sys.exit(1)
    srv = ThreadingHTTPServer((HOST, PORT), Handler)
    srv.daemon_threads = True
    print("hodacloud mcp-terminal %s listening on %s:%d" % (VERSION, HOST, PORT), flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
MCP_PY_EOF

cat > "$INSTALL_DIR/tmux.conf" <<'EOF'
set -g default-shell /bin/bash
set -g default-terminal "screen-256color"
set -g history-limit 50000
set -g mouse on
set -g status-style "bg=colour24,fg=white"
set -g status-right " AI live terminal | hodacloud.com "
set -g status-right-length 60
EOF
ok "Server files created"

# -------------------------------
# Step 5: Create API key & .env file
# -------------------------------
step 5 "Creating API key..."
MCP_TOKEN=""
if [ -f "$ENV_FILE" ]; then
  MCP_TOKEN=$(grep '^MCP_TOKEN=' "$ENV_FILE" | cut -d= -f2- || true)
fi
if [ -n "$MCP_TOKEN" ]; then
  ok "Existing API key kept (rotate with: mcp-terminal rotate-key)"
else
  MCP_TOKEN=$(openssl rand -hex 32)
  ok "New API key generated"
fi

cat > "$ENV_FILE" <<EOF
MCP_TOKEN=$MCP_TOKEN
MCP_HOST=$MCP_HOST
MCP_PORT=$MCP_PORT
MCP_DOMAIN=$DOMAIN
MCP_PUBLIC_BASE=$PUBLIC_BASE
MCP_DEFAULT_CWD=/root
MCP_LOG_FILE=/var/log/mcp-terminal.log
MCP_TMUX_CONF=$INSTALL_DIR/tmux.conf
EOF
chmod 600 "$ENV_FILE"
touch /var/log/mcp-terminal.log
chmod 600 /var/log/mcp-terminal.log
ok ".env file created"

# -------------------------------
# Step 6: Create management command
# -------------------------------
step 6 "Creating 'mcp-terminal' management command..."
cat > /usr/local/bin/mcp-terminal <<'CLI_EOF'
#!/bin/bash
# MCP Terminal management command - hodacloud.com
ENV_FILE=/opt/mcp-terminal/.env
if [ ! -f "$ENV_FILE" ]; then echo "mcp-terminal is not installed"; exit 1; fi
set -a; . "$ENV_FILE"; set +a
NAME="server-$(hostname -s | tr -c 'A-Za-z0-9_\n-' '-')"
URL="$MCP_PUBLIC_BASE/$MCP_TOKEN/mcp"

show_info() {
  echo -e "\n\033[1;35m=========== MCP Terminal ===========\033[0m"
  echo -e "\033[1;33mMCP URL (key included):\033[0m\n  $URL"
  echo -e "\033[1;33mAPI Key:\033[0m\n  $MCP_TOKEN"
  echo -e "\033[1;33mOr header auth:\033[0m\n  URL: $MCP_PUBLIC_BASE/mcp\n  Header: Authorization: Bearer $MCP_TOKEN"
  echo -e "\n\033[1;36m▶ Claude Code:\033[0m"
  echo "  claude mcp add --transport http $NAME $URL"
  echo -e "\n\033[1;36m▶ Claude.ai / Claude Desktop / ChatGPT:\033[0m"
  echo "  Settings → Connectors → Add custom connector → paste the MCP URL"
  echo -e "\n\033[1;36m▶ Cursor / Windsurf / VS Code (mcp.json):\033[0m"
  echo "  { \"mcpServers\": { \"$NAME\": { \"url\": \"$URL\" } } }"
  echo -e "\n\033[1;36m▶ Gemini CLI (~/.gemini/settings.json):\033[0m"
  echo "  { \"mcpServers\": { \"$NAME\": { \"httpUrl\": \"$URL\" } } }"
  echo -e "\n\033[1;36m▶ Watch the AI live on this server:\033[0m"
  echo "  mcp-terminal watch        (detach: Ctrl+b then d)"
  echo "  mcp-terminal logs         (every command the AI runs)"
  echo -e "\n\033[1;31mKeep this key secret: anyone with it has root access to this server.\033[0m\n"
}

case "$1" in
  ""|info) show_info ;;
  key) echo "$MCP_TOKEN" ;;
  url) echo "$URL" ;;
  watch)
    S=${2:-main}
    if tmux has-session -t "=$S" 2>/dev/null; then exec tmux attach -t "=$S"
    else exec tmux -f "$MCP_TMUX_CONF" new-session -s "$S"; fi ;;
  sessions) tmux list-sessions 2>/dev/null || echo "no sessions" ;;
  logs) tail -n "${2:-50}" -f "$MCP_LOG_FILE" ;;
  status) systemctl status mcp-terminal --no-pager ;;
  restart) systemctl restart mcp-terminal && echo "restarted" ;;
  stop) systemctl stop mcp-terminal && echo "stopped (AI access disabled)" ;;
  start) systemctl start mcp-terminal && echo "started" ;;
  rotate-key)
    NEW=$(openssl rand -hex 32)
    sed -i "s/^MCP_TOKEN=.*/MCP_TOKEN=$NEW/" "$ENV_FILE"
    systemctl restart mcp-terminal
    echo "API key rotated. Old key no longer works."
    exec "$0" info ;;
  uninstall)
    read -p "Remove MCP Terminal completely? (y/n): " C
    [ "$C" = "y" ] || exit 0
    systemctl disable --now mcp-terminal 2>/dev/null || true
    rm -f /etc/systemd/system/mcp-terminal.service
    systemctl daemon-reload
    rm -f /etc/nginx/sites-enabled/mcp-terminal /etc/nginx/sites-available/mcp-terminal /etc/nginx/conf.d/mcp-terminal.conf
    if command -v nginx >/dev/null; then nginx -t 2>/dev/null && systemctl reload nginx || true; fi
    rm -rf /opt/mcp-terminal
    rm -f /usr/local/bin/mcp-terminal
    echo "MCP Terminal removed (log kept at /var/log/mcp-terminal.log)" ;;
  *)
    echo "Usage: mcp-terminal [info|key|url|watch [session]|sessions|logs [n]|status|start|stop|restart|rotate-key|uninstall]" ;;
esac
CLI_EOF
chmod +x /usr/local/bin/mcp-terminal
ok "Command 'mcp-terminal' installed"

# -------------------------------
# Step 7: Create and start systemd service
# -------------------------------
step 7 "Creating systemd service..."
cat > /etc/systemd/system/$SERVICE_NAME.service <<EOF
[Unit]
Description=MCP Terminal - AI live terminal access (hodacloud.com)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=$ENV_FILE
Environment=HOME=/root SHELL=/bin/bash LANG=C.UTF-8 PYTHONUNBUFFERED=1
WorkingDirectory=/root
ExecStart=/usr/bin/env python3 $INSTALL_DIR/mcp_terminal.py
Restart=always
RestartSec=3
KillMode=process

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable $SERVICE_NAME > /dev/null 2>&1
systemctl restart $SERVICE_NAME
sleep 2
if curl -fs "http://127.0.0.1:$MCP_PORT/health" > /dev/null; then
  ok "MCP Terminal service is running on port $MCP_PORT"
else
  err "Service did not start. Check: journalctl -u $SERVICE_NAME -n 50"
  exit 1
fi

# -------------------------------
# Step 8: Nginx + SSL (only with domain)
# -------------------------------
if [ -n "$DOMAIN" ]; then
  step 8 "Installing Nginx and Certbot..."
  if [ "$PKG" = "apt" ]; then
    apt-get install -y nginx certbot
  else
    $PKG install -y epel-release 2>/dev/null || true
    $PKG install -y nginx certbot
  fi
  systemctl enable nginx > /dev/null 2>&1 || true

  # Port 80 must be served by nginx for the SSL challenge
  if lsof -i:80 -sTCP:LISTEN &>/dev/null && ! lsof -i:80 -sTCP:LISTEN | grep -q nginx; then
    PID=$(lsof -ti:80 -sTCP:LISTEN | head -1)
    PNAME=$(ps -p "$PID" -o comm= 2>/dev/null || true)
    err "Port 80 is in use by $PNAME (PID: $PID)"
    read -p "Do you want to stop this process? (y/n): " CHOICE
    if [[ "$CHOICE" == "y" ]]; then
      kill "$PID" || true
      sleep 2
      ok "Process stopped"
    else
      err "Port 80 must be free (or served by nginx) to continue."
      exit 1
    fi
  fi

  if [ -d /etc/nginx/sites-available ]; then
    NGINX_CONF=/etc/nginx/sites-available/mcp-terminal
    NGINX_LINK=/etc/nginx/sites-enabled/mcp-terminal
  else
    NGINX_CONF=/etc/nginx/conf.d/mcp-terminal.conf
    NGINX_LINK=""
  fi
  mkdir -p /var/www/certbot

  # Temporary HTTP-only config for the certificate challenge
  cat > "$NGINX_CONF" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 404; }
}
EOF
  [ -n "$NGINX_LINK" ] && ln -sf "$NGINX_CONF" "$NGINX_LINK"
  nginx -t && (systemctl restart nginx)
  ok "Nginx installed"

  step 9 "Obtaining SSL certificate with Certbot..."
  if [ -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ]; then
    ok "Certificate for $DOMAIN already exists"
  else
    read -p "Enter your email for Certbot (can be empty): " EMAIL
    if [ -z "$EMAIL" ]; then
      certbot certonly --webroot -w /var/www/certbot -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email
    else
      certbot certonly --webroot -w /var/www/certbot -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL"
    fi
    ok "SSL certificate issued"
  fi

  step 10 "Configuring Nginx reverse proxy..."
  cat > "$NGINX_CONF" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen 443 ssl;
    server_name $DOMAIN;

    ssl_certificate     /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    # the API key is part of the URL -> never write it to access logs
    access_log off;
    client_max_body_size 25M;

    location / {
        proxy_pass http://127.0.0.1:$MCP_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_read_timeout 3700s;
        proxy_send_timeout 3700s;
    }
}
EOF
  nginx -t && systemctl reload nginx
  # reload nginx after automatic certificate renewals
  mkdir -p /etc/letsencrypt/renewal-hooks/deploy
  printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
  chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
  ok "Nginx configured with SSL"
fi

# -------------------------------
# Firewall
# -------------------------------
if command -v ufw &> /dev/null && ufw status | grep -q "Status: active"; then
  if [ -n "$DOMAIN" ]; then ufw allow 80/tcp > /dev/null; ufw allow 443/tcp > /dev/null
  else ufw allow "$MCP_PORT/tcp" > /dev/null; fi
  ok "UFW firewall rules added"
elif command -v firewall-cmd &> /dev/null && firewall-cmd --state &> /dev/null; then
  if [ -n "$DOMAIN" ]; then firewall-cmd --permanent --add-service=http --add-service=https > /dev/null
  else firewall-cmd --permanent --add-port="$MCP_PORT/tcp" > /dev/null; fi
  firewall-cmd --reload > /dev/null
  ok "firewalld rules added"
fi

# -------------------------------
# Finish
# -------------------------------
if curl -fs --max-time 10 "$PUBLIC_BASE/health" > /dev/null 2>&1; then
  ok "Public endpoint reachable: $PUBLIC_BASE"
else
  echo -e "\033[1;33m⚠ Could not reach $PUBLIC_BASE/health from this server (check DNS / firewall / cloud security group).\033[0m"
fi

echo -e "\n\033[1;35m✅ MCP Terminal installation completed successfully!\033[0m"
/usr/local/bin/mcp-terminal info
echo -e "\033[1;35mAuthor: hodacloud.com!\033[0m"
