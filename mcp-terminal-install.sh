#!/bin/bash
# ======================================================
# MCP Terminal v2 - Installer & Manager
# Gives AI assistants (Claude, ChatGPT, Cursor, Gemini, ...) live terminal
# access and token-based file transfer on this server - no SSH needed.
# Author: hodacloud.com
# ======================================================

VERSION="2.0.0"
SELF_URL="https://raw.githubusercontent.com/hodacloud/mcp-terminal/refs/heads/main/mcp-terminal-install.sh"
INSTALL_DIR=/opt/mcp-terminal
ENV_FILE=$INSTALL_DIR/.env
LOG_FILE=/var/log/mcp-terminal.log
CLI=/usr/local/bin/mcp-terminal
ALL_SERVICES="mcp-terminal mcp-files"

ok()    { echo -e "\033[1;32m✔ $1\033[0m"; }
err()   { echo -e "\033[1;31m✘ $1\033[0m"; }
warn()  { echo -e "\033[1;33m⚠ $1\033[0m"; }
step()  { echo -e "\n\033[1;36m[Step] $1\033[0m"; }
title() { echo -e "\n\033[1;35m$1\033[0m"; }
pause() { echo; read -rp "Press Enter to return to the menu..." _; }

# -------------------------------
# config helpers (.env)
# -------------------------------
get_env() { [ -f "$ENV_FILE" ] && grep "^$1=" "$ENV_FILE" | tail -1 | cut -d= -f2-; }
set_env() {
  mkdir -p "$INSTALL_DIR"; touch "$ENV_FILE"; chmod 600 "$ENV_FILE"
  if grep -q "^$1=" "$ENV_FILE"; then sed -i "s|^$1=.*|$1=$2|" "$ENV_FILE"; else echo "$1=$2" >> "$ENV_FILE"; fi
}
del_env() { [ -f "$ENV_FILE" ] && sed -i "/^$1=/d" "$ENV_FILE"; }
new_key() { openssl rand -hex 32; }

svc_label() {
  case "$1" in
    mcp-terminal) echo "MCP Terminal  (AI live terminal + monitoring)" ;;
    mcp-files)    echo "File Transfer (token-based upload / download)" ;;
  esac
}
svc_port() { if [ "$1" = "mcp-files" ]; then get_env FILES_PORT; else get_env MCP_PORT; fi; }
is_installed() { [ -f "/etc/systemd/system/$1.service" ]; }
any_installed() { for s in $ALL_SERVICES; do is_installed "$s" && return 0; done; return 1; }
svc_state() {
  if ! is_installed "$1"; then echo -e "\033[0;90mnot installed\033[0m"
  elif systemctl is-active --quiet "$1"; then echo -e "\033[1;32mrunning\033[0m"
  elif systemctl is-enabled --quiet "$1" 2>/dev/null; then echo -e "\033[1;31menabled but not running\033[0m"
  else echo -e "\033[1;33mdisabled\033[0m"; fi
}

domain() { get_env MCP_DOMAIN; }
public_base() { # $1 = service
  local d; d=$(domain)
  if [ -n "$d" ]; then echo "https://$d"; else echo "http://$(get_env PUBLIC_HOST):$(svc_port "$1")"; fi
}

# migrate v1 config (no PUBLIC_HOST)
migrate_config() {
  [ -f "$ENV_FILE" ] || return
  if [ -z "$(get_env PUBLIC_HOST)" ] && [ -z "$(domain)" ]; then
    local b; b=$(get_env MCP_PUBLIC_BASE)
    if [ -n "$b" ]; then
      b=${b#*://}; b=${b%%/*}; b=${b%%:*}
      set_env PUBLIC_HOST "$b"
    fi
  fi
  [ -n "$(get_env MCP_DOMAIN)" ] || grep -q '^MCP_DOMAIN=' "$ENV_FILE" || set_env MCP_DOMAIN ""
}

# -------------------------------
# requirements & files
# -------------------------------
detect_pkg() {
  if command -v apt-get &> /dev/null; then PKG=apt
  elif command -v dnf &> /dev/null; then PKG=dnf
  elif command -v yum &> /dev/null; then PKG=yum
  else PKG=""; fi
}

pkg_install() {
  if [ "$PKG" = "apt" ]; then DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
  else $PKG install -y "$@"; fi
}

install_requirements() {
  step "Installing requirements (python3, tmux, curl, openssl)..."
  detect_pkg
  if [ -z "$PKG" ]; then err "Unsupported OS (apt, dnf or yum is required)."; return 1; fi
  [ "$PKG" = "apt" ] && apt-get update -y
  pkg_install python3 tmux curl openssl lsof || { err "Package installation failed"; return 1; }
  if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 7) else 1)'; then
    err "Python 3.7 or newer is required."; return 1
  fi
  ok "Requirements installed ($(python3 --version), $(tmux -V))"
}

write_server_files() {
  mkdir -p "$INSTALL_DIR"; chmod 700 "$INSTALL_DIR"
  cat > "$INSTALL_DIR/mcp_terminal.py" <<'MCP_PY_EOF'
#!/usr/bin/env python3
# ======================================================
# HodaCloud MCP Terminal v2
#   mode "mcp"   : MCP server (Streamable HTTP) - AI live terminal, monitoring, files
#   mode "files" : token-based HTTP file transfer (upload / download / browse)
# Dependency-free (Python 3.7+ standard library only).
# Author: hodacloud.com
# ======================================================
import base64
import datetime
import hashlib
import hmac
import html
import json
import mimetypes
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, unquote, parse_qs

VERSION = "2.0.0"

MCP_TOKEN = os.environ.get("MCP_TOKEN", "").strip()
MCP_HOST = os.environ.get("MCP_HOST", "127.0.0.1")
MCP_PORT = int(os.environ.get("MCP_PORT", "8765") or 8765)

FILES_TOKEN = os.environ.get("FILES_TOKEN", "").strip()
FILES_HOST = os.environ.get("FILES_HOST", "127.0.0.1")
FILES_PORT = int(os.environ.get("FILES_PORT", "8766") or 8766)
FILES_ROOT = os.environ.get("FILES_ROOT", "/") or "/"
FILES_PUBLIC_BASE = os.environ.get("FILES_PUBLIC_BASE", "").rstrip("/")

LOG_FILE = os.environ.get("MCP_LOG_FILE", "/var/log/mcp-terminal.log")
DEFAULT_CWD = os.environ.get("MCP_DEFAULT_CWD", "/root")
MAX_OUTPUT = int(os.environ.get("MCP_MAX_OUTPUT", "60000"))
TMUX_CONF = os.environ.get("MCP_TMUX_CONF", "/opt/mcp-terminal/tmux.conf")
SUPPORTED_VERSIONS = ["2025-06-18", "2025-03-26", "2024-11-05"]
SESSION_RE = re.compile(r"^[A-Za-z0-9_-]{1,40}$")
CHUNK = 1024 * 1024

INSTRUCTIONS = (
    "You are connected to a live Linux server as root. "
    "Use run_command for short, non-interactive commands (it returns stdout, stderr and exit code). "
    "Use the terminal_* tools for interactive or long-running work (installers, editors, top, tail -f, "
    "servers): terminal_send types into a persistent tmux session and returns the screen, terminal_read "
    "shows the current output. A human may be watching the same tmux session live. "
    "File transfer: download_file / upload_file move small files directly through MCP (base64); "
    "share_file creates a temporary download link and upload_link a temporary upload URL for big files "
    "(requires the File Transfer service). To fetch a file from the internet onto the server use "
    "run_command with curl/wget. Be careful: commands run with full root privileges."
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


def token_eq(candidate, token):
    return bool(token) and hmac.compare_digest(candidate.encode(), token.encode())


def human_size(n):
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return ("%d %s" % (n, unit)) if unit == "B" else ("%.1f %s" % (n, unit))
        n /= 1024.0


class ToolError(Exception):
    pass


def child_env():
    env = os.environ.copy()
    for k in list(env):
        if k.startswith("MCP_") or k.startswith("FILES_"):
            env.pop(k)
    env.setdefault("HOME", "/root")
    env.setdefault("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin")
    return env


# ======================================================
# Signed links (shared by MCP tools and the files server)
# ======================================================
def norm_rel(rel):
    rel = rel.replace("\\", "/")
    parts = [p for p in rel.split("/") if p not in ("", ".")]
    return "/".join(parts)


def sign(method, exp, rel):
    msg = ("%s\n%d\n%s" % (method, exp, norm_rel(rel))).encode("utf-8")
    return hmac.new(FILES_TOKEN.encode(), msg, hashlib.sha256).hexdigest()[:40]


def rel_from_abs(path):
    root = os.path.realpath(FILES_ROOT)
    full = os.path.realpath(path)
    if not (full == root or full.startswith(root.rstrip(os.sep) + os.sep)):
        raise ToolError("path is outside the File Transfer root (%s)" % FILES_ROOT)
    return norm_rel(os.path.relpath(full, root))


def signed_url(method, path, minutes):
    if not FILES_TOKEN or not FILES_PUBLIC_BASE:
        raise ToolError("File Transfer service is not installed/enabled. Install it from the mcp-terminal menu "
                        "(or use download_file / upload_file for small files).")
    rel = rel_from_abs(path)
    exp = int(time.time() + minutes * 60)
    return "%s/files/s/%d/%s/%s" % (FILES_PUBLIC_BASE, exp, sign(method, exp, rel), quote(rel)), exp


# ======================================================
# MCP tools
# ======================================================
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
    return "\n".join(out.rstrip().split("\n")[-lines:])


def tool_terminal_open(a):
    name = session_name(a)
    created = ensure_session(name, a.get("cwd"))
    status = "created new session" if created else "session already exists"
    return "%s '%s' (watch live on the server: mcp-terminal watch %s)\n--- screen ---\n%s" % (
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
    if enter and (text or not keys):
        tmux("send-keys", "-t", target, "Enter")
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


def tool_download_file(a):
    path = a.get("path")
    if not path or not os.path.isfile(path):
        raise ToolError("file not found: %s" % path)
    limit = int(clamp(a.get("max_mb", 8), 0.1, 20, 8) * 1024 * 1024)
    size = os.path.getsize(path)
    if size > limit:
        raise ToolError("file is %s (limit %s). Use share_file to get a download link instead."
                        % (human_size(size), human_size(limit)))
    with open(path, "rb") as f:
        data = f.read()
    mime = mimetypes.guess_type(path)[0] or "application/octet-stream"
    b64 = base64.b64encode(data).decode()
    info = "file: %s\nsize: %d bytes\nmime: %s\nsha256: %s" % (path, size, mime, hashlib.sha256(data).hexdigest())
    if mime.startswith("image/") and size <= 5 * 1024 * 1024:
        return [{"type": "text", "text": info}, {"type": "image", "data": b64, "mimeType": mime}], False
    return [{"type": "text", "text": info + "\nencoding: base64\n--- content ---\n" + b64}], False


def tool_upload_file(a):
    path = a.get("path")
    data = a.get("content_base64")
    if not path or data is None:
        raise ToolError("'path' and 'content_base64' are required")
    try:
        raw = base64.b64decode(data, validate=False)
    except Exception as e:
        raise ToolError("invalid base64: %s" % e)
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    with open(path, "ab" if a.get("append") else "wb") as f:
        f.write(raw)
    return "saved %d bytes to %s (sha256 %s)" % (len(raw), path, hashlib.sha256(raw).hexdigest()), False


def tool_share_file(a):
    path = a.get("path")
    if not path or not os.path.isfile(path):
        raise ToolError("file not found: %s" % path)
    minutes = clamp(a.get("minutes", 60), 1, 10080, 60)
    url, exp = signed_url("GET", path, minutes)
    return ("download link (valid until %s, %s):\n%s\n\nexample: curl -L -o '%s' '%s'"
            % (datetime.datetime.fromtimestamp(exp).strftime("%Y-%m-%d %H:%M"),
               human_size(os.path.getsize(path)), url, os.path.basename(path), url)), False


def tool_upload_link(a):
    path = a.get("path")
    if not path:
        raise ToolError("'path' (destination on the server) is required")
    minutes = clamp(a.get("minutes", 60), 1, 10080, 60)
    url, exp = signed_url("PUT", path, minutes)
    return ("upload URL for %s (valid until %s). Send the file body with HTTP PUT:\n%s\n\n"
            "example: curl -T ./local-file '%s'"
            % (path, datetime.datetime.fromtimestamp(exp).strftime("%Y-%m-%d %H:%M"), url, url)), False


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
     "description": "Open (or reuse) a persistent live terminal session (tmux). A human can watch it with 'mcp-terminal watch <session>'.",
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
    {"name": "download_file",
     "description": "Download a file (any type, up to 20 MB) from the server to you, returned as base64 "
                    "(images are also returned as images). For bigger files use share_file.",
     "inputSchema": S({"path": {"type": "string", "description": "Absolute path on the server"},
                       "max_mb": {"type": "number", "description": "Size limit in MB (default 8, max 20)"}},
                      ["path"]),
     "fn": tool_download_file},
    {"name": "upload_file",
     "description": "Upload a file (any type) to the server from base64 content. For big files use upload_link.",
     "inputSchema": S({"path": {"type": "string", "description": "Destination absolute path on the server"},
                       "content_base64": {"type": "string", "description": "File content, base64-encoded"},
                       "append": {"type": "boolean", "description": "Append instead of overwrite (for chunked uploads)"}},
                      ["path", "content_base64"]),
     "fn": tool_upload_file},
    {"name": "share_file",
     "description": "Create a temporary, token-signed HTTP download link for a file on the server (no password needed). "
                    "Requires the File Transfer service.",
     "inputSchema": S({"path": {"type": "string", "description": "Absolute path of the file"},
                       "minutes": {"type": "number", "description": "Link lifetime in minutes (default 60, max 10080)"}},
                      ["path"]),
     "fn": tool_share_file},
    {"name": "upload_link",
     "description": "Create a temporary, token-signed HTTP PUT URL to upload a (big) file to the given server path "
                    "(e.g. curl -T file URL). Requires the File Transfer service.",
     "inputSchema": S({"path": {"type": "string", "description": "Destination absolute path on the server"},
                       "minutes": {"type": "number", "description": "Link lifetime in minutes (default 60, max 10080)"}},
                      ["path"]),
     "fn": tool_upload_link},
]
TOOL_MAP = {t["name"]: t for t in TOOLS}
TOOL_LIST = [{k: v for k, v in t.items() if k != "fn"} for t in TOOLS]


# ======================================================
# JSON-RPC / MCP
# ======================================================
def rpc_result(mid, result):
    return {"jsonrpc": "2.0", "id": mid, "result": result}


def rpc_error(mid, code, message):
    return {"jsonrpc": "2.0", "id": mid, "error": {"code": code, "message": message}}


def handle_message(msg, ip):
    if not isinstance(msg, dict) or "method" not in msg:
        return None
    method = msg.get("method")
    mid = msg.get("id")
    params = msg.get("params") or {}
    if "id" not in msg:
        return None  # notification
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
            logged = dict(args)
            for big in ("content", "content_base64"):
                if big in logged:
                    logged[big] = "<%d chars>" % len(str(logged[big]))
            audit(ip, name, logged)
            try:
                out, is_error = tool["fn"](args)
            except ToolError as e:
                out, is_error = "Error: %s" % e, True
            except Exception as e:
                out, is_error = "Error: %s: %s" % (type(e).__name__, e), True
            content = out if isinstance(out, list) else [{"type": "text", "text": out}]
            return rpc_result(mid, {"content": content, "isError": bool(is_error)})
        return rpc_error(mid, -32601, "Method not found: %s" % method)
    except Exception as e:
        return rpc_error(mid, -32603, "Internal error: %s" % e)


class BaseHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "hodacloud-mcp-terminal/" + VERSION
    sys_version = ""

    def log_message(self, fmt, *args):
        pass

    def client_ip(self):
        return (self.headers.get("X-Real-IP") or self.headers.get("X-Forwarded-For", "").split(",")[0].strip()
                or self.client_address[0])

    def cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, HEAD, POST, PUT, DELETE, OPTIONS")
        self.send_header("Access-Control-Allow-Headers",
                         "Authorization, Content-Type, Accept, Range, Mcp-Session-Id, MCP-Protocol-Version, Last-Event-ID")
        self.send_header("Access-Control-Expose-Headers", "Mcp-Session-Id, Content-Range, Content-Disposition")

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
        if body and self.command != "HEAD":
            self.wfile.write(body)

    def drain(self):
        n = int(self.headers.get("Content-Length") or 0)
        if 0 < n < 10 * 1024 * 1024:
            self.rfile.read(n)
        elif n:
            self.close_connection = True

    def do_OPTIONS(self):
        self.reply(204)


class MCPHandler(BaseHandler):
    def route(self):
        parts = [p for p in self.path.split("?", 1)[0].split("/") if p]
        if parts == ["health"]:
            return "health"
        auth = self.headers.get("Authorization", "")
        if parts == ["mcp"]:
            if auth[:7].lower() == "bearer " and token_eq(auth[7:].strip(), MCP_TOKEN):
                return "mcp"
            return "unauthorized"
        if 1 <= len(parts) <= 2 and (len(parts) == 1 or parts[1] == "mcp") and token_eq(parts[0], MCP_TOKEN):
            return "mcp"
        return "notfound"

    def deny(self, r):
        if r == "unauthorized":
            self.reply(401, {"error": "unauthorized"})
        else:
            self.reply(404, {"error": "not found"})

    def do_GET(self):
        r = self.route()
        if r == "health":
            return self.reply(200, "ok", "text/plain")
        if r != "mcp":
            return self.deny(r)
        self.reply(405, {"error": "use POST"}, extra={"Allow": "POST"})

    def do_DELETE(self):
        r = self.route()
        if r != "mcp":
            return self.deny(r)
        self.reply(405, {"error": "stateless server"}, extra={"Allow": "POST"})

    def do_POST(self):
        r = self.route()
        if r != "mcp":
            self.drain()
            return self.deny(r)
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0 or n > 40 * 1024 * 1024:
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


# ======================================================
# File Transfer server (token-based, no password)
#   /files/<KEY>/<path>                 GET (download / list), PUT (upload), DELETE, POST ?mkdir=1
#   /files/s/<exp>/<sig>/<path>         signed temporary GET or PUT link
# ======================================================
PAGE_CSS = """
:root{--bg:#f6f7fb;--card:#fff;--fg:#1d2433;--muted:#6b7385;--line:#e4e7ef;--acc:#5B3DF5}
@media (prefers-color-scheme:dark){:root{--bg:#11131a;--card:#191c25;--fg:#e8eaf0;--muted:#9097a8;--line:#2a2e3a;--acc:#8b74ff}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.5 system-ui,Segoe UI,sans-serif}
.w{max-width:960px;margin:0 auto;padding:24px 16px}h1{font-size:20px;margin:0 0 4px}.p{color:var(--muted);word-break:break-all;margin-bottom:16px}
.c{background:var(--card);border:1px solid var(--line);border-radius:12px;overflow:hidden}
table{width:100%;border-collapse:collapse}td{padding:10px 12px;border-top:1px solid var(--line);white-space:nowrap}
tr:first-child td{border-top:0}td.n{white-space:normal;word-break:break-all;width:100%}a{color:var(--acc);text-decoration:none}
.m{color:var(--muted);font-size:13px}button,.b{background:var(--acc);color:#fff;border:0;border-radius:8px;padding:8px 14px;font:inherit;cursor:pointer}
.x{background:transparent;color:#d33;padding:2px 8px}.bar{display:flex;gap:8px;flex-wrap:wrap;margin-bottom:12px;align-items:center}
#drop{border:2px dashed var(--line);border-radius:12px;padding:18px;text-align:center;color:var(--muted);margin-bottom:12px}
#drop.on{border-color:var(--acc);color:var(--acc)}progress{width:100%}
"""

PAGE_JS = """
const base=location.pathname.endsWith('/')?location.pathname:location.pathname+'/';
function up(files){const list=[...files];let i=0;const st=document.getElementById('st'),pr=document.getElementById('pr');
 const next=()=>{if(i>=list.length){location.reload();return}const f=list[i++];const x=new XMLHttpRequest();
  x.open('PUT',base+encodeURIComponent(f.name));x.upload.onprogress=e=>{pr.max=e.total;pr.value=e.loaded;
  st.textContent=f.name+' '+Math.round(100*e.loaded/e.total)+'%'};x.onload=next;x.onerror=()=>alert('upload failed: '+f.name);x.send(f)};next()}
function del(n){if(confirm('Delete '+n+' ?'))fetch(base+encodeURIComponent(n)+'?recursive=1',{method:'DELETE'}).then(()=>location.reload())}
function mk(){const n=prompt('New folder name');if(n)fetch(base+encodeURIComponent(n)+'?mkdir=1',{method:'POST'}).then(()=>location.reload())}
const d=document.getElementById('drop');['dragover','dragenter'].forEach(e=>d.addEventListener(e,v=>{v.preventDefault();d.classList.add('on')}));
['dragleave','drop'].forEach(e=>d.addEventListener(e,v=>{v.preventDefault();d.classList.remove('on')}));d.addEventListener('drop',v=>up(v.dataTransfer.files));
"""


def body_chunks(h):
    te = (h.headers.get("Transfer-Encoding") or "").lower()
    if "chunked" in te:
        while True:
            line = h.rfile.readline()
            if not line:
                raise IOError("unexpected end of body")
            size = int(line.split(b";")[0].strip() or b"0", 16)
            if size == 0:
                while h.rfile.readline() not in (b"\r\n", b"\n", b""):
                    pass
                return
            remaining = size
            while remaining:
                chunk = h.rfile.read(min(remaining, CHUNK))
                if not chunk:
                    raise IOError("unexpected end of body")
                remaining -= len(chunk)
                yield chunk
            h.rfile.readline()
    else:
        n = int(h.headers.get("Content-Length") or 0)
        while n > 0:
            chunk = h.rfile.read(min(n, CHUNK))
            if not chunk:
                raise IOError("unexpected end of body")
            n -= len(chunk)
            yield chunk


class FilesHandler(BaseHandler):
    def parse(self):
        """-> (kind, rel, query) ; kind: health | key | signed-GET | signed-PUT | bad"""
        raw, _, qs = self.path.partition("?")
        query = {k: v[-1] for k, v in parse_qs(qs).items()}
        if raw == "/health":
            return "health", "", query
        if not raw.startswith("/files/"):
            return "bad", "", query
        rest = raw[len("/files/"):]
        m = re.match(r"^s/(\d+)/([0-9a-f]{40})/(.*)$", rest)
        if m:
            exp, sig, rel = int(m.group(1)), m.group(2), norm_rel(unquote(m.group(3)))
            if exp < time.time() or not FILES_TOKEN:
                return "expired", rel, query
            for method in ("GET", "PUT"):
                if hmac.compare_digest(sig, sign(method, exp, rel)):
                    return "signed-" + method, rel, query
            return "bad", rel, query
        key, _, rel = rest.partition("/")
        if token_eq(key, FILES_TOKEN):
            return "key", norm_rel(unquote(rel)), query
        return "bad", "", query

    def resolve(self, rel):
        root = os.path.realpath(FILES_ROOT)
        full = os.path.realpath(os.path.join(root, rel))
        if not (full == root or full.startswith(root.rstrip(os.sep) + os.sep)):
            return None
        return full

    def fail(self, code, msg):
        self.reply(code, {"error": msg})

    def gate(self, allowed):
        kind, rel, q = self.parse()
        if kind == "health":
            self.reply(200, "ok", "text/plain")
            return None
        if kind == "expired":
            self.drain()
            self.fail(410, "link expired")
            return None
        if kind not in allowed:
            self.drain()
            self.fail(404 if kind == "bad" else 403, "not found" if kind == "bad" else "forbidden")
            return None
        full = self.resolve(rel)
        if full is None:
            self.drain()
            self.fail(403, "outside root")
            return None
        return kind, rel, q, full

    # ---------- download / list ----------
    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        g = self.gate(("key", "signed-GET"))
        if not g:
            return
        kind, rel, q, full = g
        if os.path.isdir(full):
            if kind != "key":
                return self.fail(403, "directory listing needs the key")
            return self.listing(rel, full, q)
        if not os.path.isfile(full):
            return self.fail(404, "file not found")
        audit(self.client_ip(), "files:download", {"path": full, "via": kind})
        self.send_file(full, q)

    def send_file(self, full, q):
        size = os.path.getsize(full)
        start, end, code = 0, size - 1, 200
        m = re.match(r"^bytes=(\d*)-(\d*)$", self.headers.get("Range") or "")
        if m and (m.group(1) or m.group(2)):
            if m.group(1):
                start = int(m.group(1))
                end = int(m.group(2)) if m.group(2) else size - 1
            else:
                start = max(0, size - int(m.group(2)))
            end = min(end, size - 1)
            if start >= size or start > end:
                return self.reply(416, extra={"Content-Range": "bytes */%d" % size})
            code = 206
        name = os.path.basename(full)
        mime = mimetypes.guess_type(name)[0] or "application/octet-stream"
        disp = "inline" if q.get("inline") else "attachment"
        self.send_response(code)
        self.cors()
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Disposition", "%s; filename*=UTF-8''%s" % (disp, quote(name)))
        if code == 206:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        self.end_headers()
        if self.command == "HEAD":
            return
        with open(full, "rb") as f:
            f.seek(start)
            left = end - start + 1
            while left > 0:
                chunk = f.read(min(CHUNK, left))
                if not chunk:
                    break
                self.wfile.write(chunk)
                left -= len(chunk)

    def listing(self, rel, full, q):
        entries = []
        try:
            names = sorted(os.listdir(full), key=lambda n: (not os.path.isdir(os.path.join(full, n)), n.lower()))
        except OSError as e:
            return self.fail(403, str(e))
        for n in names:
            p = os.path.join(full, n)
            try:
                st = os.stat(p)
                entries.append({"name": n, "dir": os.path.isdir(p), "size": st.st_size, "mtime": int(st.st_mtime)})
            except OSError:
                pass
        if "text/html" not in (self.headers.get("Accept") or "") or q.get("json"):
            return self.reply(200, {"path": "/" + rel, "entries": entries})
        base = self.path.partition("?")[0]
        if not base.endswith("/"):
            return self.reply(301, extra={"Location": base + "/"})
        rows = []
        if rel:
            rows.append('<tr><td class="n" colspan="4"><a href="../">⬑ ..</a></td></tr>')
        for e in entries:
            href = quote(e["name"]) + ("/" if e["dir"] else "")
            label = html.escape(e["name"]) + ("/" if e["dir"] else "")
            size = "" if e["dir"] else human_size(e["size"])
            date = datetime.datetime.fromtimestamp(e["mtime"]).strftime("%Y-%m-%d %H:%M")
            icon = "📁" if e["dir"] else "📄"
            rows.append('<tr><td class="n">%s <a href="%s">%s</a></td><td class="m">%s</td><td class="m">%s</td>'
                        '<td><button class="x" onclick="del(%s)">✕</button></td></tr>'
                        % (icon, href, label, size, date, html.escape(json.dumps(e["name"]), quote=True)))
        page = ("<!doctype html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'>"
                "<title>Files</title><style>%s</style></head><body><div class='w'><h1>File Transfer</h1>"
                "<div class='p'>%s : /%s</div>"
                "<div class='bar'><label class='b'>Upload files<input type='file' multiple hidden onchange='up(this.files)'></label>"
                "<button onclick='mk()'>New folder</button><span id='st' class='m'></span></div>"
                "<div id='drop'>Drop files here to upload<br><progress id='pr' value='0' max='1'></progress></div>"
                "<div class='c'><table>%s</table></div><p class='m'>hodacloud.com</p></div><script>%s</script></body></html>"
                % (PAGE_CSS, html.escape(FILES_ROOT), html.escape(rel), "".join(rows) or "<tr><td class='m'>empty</td></tr>", PAGE_JS))
        self.reply(200, page, "text/html; charset=utf-8")

    # ---------- upload ----------
    def do_PUT(self):
        g = self.gate(("key", "signed-PUT"))
        if not g:
            return
        kind, rel, q, full = g
        if not rel or os.path.isdir(full):
            self.drain()
            return self.fail(400, "destination must be a file path")
        os.makedirs(os.path.dirname(full), exist_ok=True)
        tmp = "%s.part-%d" % (full, os.getpid() ^ threading.get_ident())
        size = 0
        try:
            with open(tmp, "wb") as f:
                for chunk in body_chunks(self):
                    f.write(chunk)
                    size += len(chunk)
            os.replace(tmp, full)
        except Exception as e:
            try:
                os.remove(tmp)
            except OSError:
                pass
            self.close_connection = True
            return self.fail(500, "upload failed: %s" % e)
        audit(self.client_ip(), "files:upload", {"path": full, "size": size, "via": kind})
        self.reply(201, {"ok": True, "path": full, "size": size})

    # ---------- delete / mkdir ----------
    def do_DELETE(self):
        g = self.gate(("key",))
        if not g:
            return
        kind, rel, q, full = g
        if not rel:
            return self.fail(400, "refusing to delete the root")
        try:
            if os.path.isdir(full) and not os.path.islink(full):
                if q.get("recursive"):
                    shutil.rmtree(full)
                else:
                    os.rmdir(full)
            elif os.path.lexists(full):
                os.remove(full)
            else:
                return self.fail(404, "not found")
        except OSError as e:
            return self.fail(400, str(e))
        audit(self.client_ip(), "files:delete", {"path": full})
        self.reply(200, {"ok": True, "deleted": full})

    def do_POST(self):
        g = self.gate(("key",))
        if not g:
            return
        kind, rel, q, full = g
        self.drain()
        if not q.get("mkdir"):
            return self.fail(400, "use PUT to upload, POST ?mkdir=1 to create a folder")
        os.makedirs(full, exist_ok=True)
        self.reply(201, {"ok": True, "created": full})


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "mcp"
    if mode == "files":
        token, host, port, handler = FILES_TOKEN, FILES_HOST, FILES_PORT, FilesHandler
    else:
        token, host, port, handler = MCP_TOKEN, MCP_HOST, MCP_PORT, MCPHandler
    if not token or len(token) < 16:
        sys.stderr.write("%s token is missing or too short (min 16 chars)\n" % mode)
        sys.exit(1)
    srv = ThreadingHTTPServer((host, port), handler)
    srv.daemon_threads = True
    print("hodacloud mcp-terminal %s [%s] listening on %s:%d" % (VERSION, mode, host, port), flush=True)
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
  touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
  set_env MCP_LOG_FILE "$LOG_FILE"
  set_env MCP_TMUX_CONF "$INSTALL_DIR/tmux.conf"
  [ -n "$(get_env MCP_DEFAULT_CWD)" ] || set_env MCP_DEFAULT_CWD /root
  ok "Server files written to $INSTALL_DIR"
}

install_cli() {
  local src tmp
  src=$(readlink -f "$0" 2>/dev/null)
  [ "$src" = "$CLI" ] && return 0   # running from the installed command itself
  tmp=$(mktemp)
  if [ -f "$0" ] && [[ "$0" != /dev/fd/* ]] && [[ "$0" != /proc/* ]]; then
    cp "$0" "$tmp"
  elif ! curl -fsSL "$SELF_URL" -o "$tmp"; then
    rm -f "$tmp"; warn "Could not install the 'mcp-terminal' command"; return 0
  fi
  chmod 755 "$tmp"; mv -f "$tmp" "$CLI"
  ok "Command 'mcp-terminal' installed (run it any time to open this menu)"
}

# -------------------------------
# domain / public address
# -------------------------------
ask_domain() {
  local cur; cur=$(domain)
  if [ -f "$ENV_FILE" ] && grep -q '^MCP_DOMAIN=' "$ENV_FILE" && any_installed; then
    if [ -n "$cur" ]; then echo "Current domain: $cur"; else echo "Current mode: server IP without SSL ($(get_env PUBLIC_HOST))"; fi
    read -rp "Keep it? (Y/n): " k
    [[ "$k" =~ ^[Nn]$ ]] || return 0
  fi
  step "Domain"
  echo "A domain/subdomain with SSL is recommended (required for Claude.ai / ChatGPT connectors)."
  echo "Leave it empty to use the server IP without SSL (works for Claude Code, Cursor, curl, ...)."
  read -rp "Enter your domain (example: mcp.example.com): " d
  d=$(echo "$d" | sed -e 's#^https\?://##' -e 's#/.*$##' | tr -d ' ')
  set_env MCP_DOMAIN "$d"
  if [ -z "$d" ]; then
    local ip; ip=$(curl -s4 --max-time 8 https://api.ipify.org || true)
    [ -z "$ip" ] && ip=$(hostname -I | awk '{print $1}')
    set_env PUBLIC_HOST "$ip"
    warn "No domain: traffic will NOT be encrypted. Use a domain for production."
  else
    ok "Domain: $d (HTTPS + Nginx)"
  fi
}

ask_port() { # $1 var name, $2 default
  local cur p; cur=$(get_env "$1"); [ -z "$cur" ] && cur=$2
  if [ -n "$(domain)" ]; then set_env "$1" "$cur"; return; fi
  read -rp "Port for $3 [$cur]: " p
  p=${p:-$cur}
  [[ "$p" =~ ^[0-9]+$ ]] || p=$cur
  set_env "$1" "$p"
}

# -------------------------------
# systemd
# -------------------------------
write_unit() { # $1 service, $2 mode, $3 description
  cat > "/etc/systemd/system/$1.service" <<EOF
[Unit]
Description=$3 (hodacloud.com)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=$ENV_FILE
Environment=HOME=/root SHELL=/bin/bash LANG=C.UTF-8 PYTHONUNBUFFERED=1
WorkingDirectory=/root
ExecStart=/usr/bin/env python3 $INSTALL_DIR/mcp_terminal.py $2
Restart=always
RestartSec=3
KillMode=process

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

start_and_check() { # $1 service
  systemctl enable "$1" > /dev/null 2>&1
  systemctl restart "$1"
  sleep 2
  if curl -fs --max-time 5 "http://127.0.0.1:$(svc_port "$1")/health" > /dev/null; then
    ok "$(svc_label "$1") is running on port $(svc_port "$1")"
  else
    err "$1 did not start. Check: journalctl -u $1 -n 50"
  fi
}

refresh_hosts() {
  local h=0.0.0.0
  [ -n "$(domain)" ] && h=127.0.0.1
  set_env MCP_HOST $h
  set_env FILES_HOST $h
  if is_installed mcp-files; then set_env FILES_PUBLIC_BASE "$(public_base mcp-files)"; else del_env FILES_PUBLIC_BASE; fi
  if is_installed mcp-terminal; then set_env MCP_PUBLIC_BASE "$(public_base mcp-terminal)"; fi
}

install_mcp() {
  title "── Installing MCP Terminal ──"
  ask_port MCP_PORT 8765 "MCP Terminal"
  if [ -z "$(get_env MCP_TOKEN)" ]; then set_env MCP_TOKEN "$(new_key)"; ok "New MCP key generated"
  else ok "Existing MCP key kept"; fi
  write_unit mcp-terminal mcp "MCP Terminal - AI live terminal access"
}

install_files() {
  title "── Installing File Transfer ──"
  ask_port FILES_PORT 8766 "File Transfer"
  local root; root=$(get_env FILES_ROOT); [ -z "$root" ] && root=/
  read -rp "Folder that File Transfer can access [$root]: " r
  r=${r:-$root}
  mkdir -p "$r"
  set_env FILES_ROOT "$r"
  if [ -z "$(get_env FILES_TOKEN)" ]; then set_env FILES_TOKEN "$(new_key)"; ok "New File Transfer key generated"
  else ok "Existing File Transfer key kept"; fi
  write_unit mcp-files files "MCP Terminal - File Transfer"
}

# -------------------------------
# nginx + ssl
# -------------------------------
nginx_conf_path() {
  if [ -d /etc/nginx/sites-available ]; then echo /etc/nginx/sites-available/mcp-terminal
  else echo /etc/nginx/conf.d/mcp-terminal.conf; fi
}

remove_nginx_conf() {
  rm -f /etc/nginx/sites-enabled/mcp-terminal /etc/nginx/sites-available/mcp-terminal /etc/nginx/conf.d/mcp-terminal.conf
  if command -v nginx > /dev/null && nginx -t > /dev/null 2>&1; then systemctl reload nginx; fi
}

link_nginx() {
  local c; c=$(nginx_conf_path)
  [ -d /etc/nginx/sites-enabled ] && ln -sf "$c" /etc/nginx/sites-enabled/mcp-terminal
}

obtain_cert() {
  local d; d=$(domain)
  [ -f "/etc/letsencrypt/live/$d/fullchain.pem" ] && { ok "Certificate for $d already exists"; return 0; }
  step "Obtaining SSL certificate with Certbot..."
  mkdir -p /var/www/certbot
  cat > "$(nginx_conf_path)" <<EOF
server {
    listen 80;
    server_name $d;
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 404; }
}
EOF
  link_nginx
  nginx -t && systemctl restart nginx
  read -rp "Enter your email for Certbot (can be empty): " EMAIL
  if [ -z "$EMAIL" ]; then
    certbot certonly --webroot -w /var/www/certbot -d "$d" --non-interactive --agree-tos --register-unsafely-without-email
  else
    certbot certonly --webroot -w /var/www/certbot -d "$d" --non-interactive --agree-tos -m "$EMAIL"
  fi
  if [ -f "/etc/letsencrypt/live/$d/fullchain.pem" ]; then ok "SSL certificate issued"
  else err "Certbot failed. Is the domain pointed to this server (DNS only) and port 80 open?"; return 1; fi
  mkdir -p /etc/letsencrypt/renewal-hooks/deploy
  printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
  chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
}

setup_nginx() {
  local d; d=$(domain)
  [ -z "$d" ] && return 0
  step "Configuring Nginx + SSL for $d..."
  if ! command -v nginx > /dev/null || ! command -v certbot > /dev/null; then
    [ "$PKG" != "apt" ] && $PKG install -y epel-release 2>/dev/null
    pkg_install nginx certbot || { err "Could not install nginx/certbot"; return 1; }
  fi
  systemctl enable nginx > /dev/null 2>&1
  if lsof -i:80 -sTCP:LISTEN &>/dev/null && ! lsof -i:80 -sTCP:LISTEN | grep -q nginx; then
    local PID; PID=$(lsof -ti:80 -sTCP:LISTEN | head -1)
    err "Port 80 is in use by $(ps -p "$PID" -o comm= 2>/dev/null) (PID: $PID)"
    read -rp "Do you want to stop this process? (y/n): " CHOICE
    if [[ "$CHOICE" == "y" ]]; then kill "$PID"; sleep 2; ok "Process stopped"
    else err "Port 80 must be free (or served by nginx)."; return 1; fi
  fi
  obtain_cert || return 1
  write_nginx_conf
}

write_nginx_conf() {
  local d; d=$(domain)
  [ -z "$d" ] && return 0
  [ -f "/etc/letsencrypt/live/$d/fullchain.pem" ] || return 0
  if ! any_installed; then remove_nginx_conf; return 0; fi
  local files_loc="" mcp_loc="    location / { return 404; }"
  if is_installed mcp-files; then
    files_loc="    location /files/ {
        proxy_pass http://127.0.0.1:$(get_env FILES_PORT);
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header Connection \"\";
        client_max_body_size 0;
        proxy_request_buffering off;
        proxy_buffering off;
        proxy_read_timeout 3700s;
        proxy_send_timeout 3700s;
    }"
  fi
  if is_installed mcp-terminal; then
    mcp_loc="    location / {
        proxy_pass http://127.0.0.1:$(get_env MCP_PORT);
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Connection \"\";
        client_max_body_size 50M;
        proxy_buffering off;
        proxy_read_timeout 3700s;
        proxy_send_timeout 3700s;
    }"
  fi
  cat > "$(nginx_conf_path)" <<EOF
server {
    listen 80;
    server_name $d;
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen 443 ssl;
    server_name $d;

    ssl_certificate     /etc/letsencrypt/live/$d/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$d/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    # keys are part of the URLs -> never write them to access logs
    access_log off;

$files_loc
$mcp_loc
}
EOF
  link_nginx
  if nginx -t > /dev/null 2>&1; then systemctl reload nginx; ok "Nginx configured"
  else nginx -t; err "Nginx config test failed"; fi
}

open_firewall() {
  local ports=""
  if [ -n "$(domain)" ]; then ports="80 443"
  else for s in $ALL_SERVICES; do is_installed "$s" && ports="$ports $(svc_port "$s")"; done; fi
  if command -v ufw &> /dev/null && ufw status | grep -q "Status: active"; then
    for p in $ports; do ufw allow "$p/tcp" > /dev/null; done; ok "UFW: opened$ports"
  elif command -v firewall-cmd &> /dev/null && firewall-cmd --state &> /dev/null; then
    for p in $ports; do firewall-cmd --permanent --add-port="$p/tcp" > /dev/null; done
    firewall-cmd --reload > /dev/null; ok "firewalld: opened$ports"
  fi
}

# -------------------------------
# info
# -------------------------------
show_info() {
  if ! any_installed; then warn "Nothing is installed yet."; return; fi
  local name; name="server-$(hostname -s | tr -c 'A-Za-z0-9_\n-' '-')"
  if is_installed mcp-terminal; then
    local key url; key=$(get_env MCP_TOKEN); url="$(public_base mcp-terminal)/$key/mcp"
    title "=========== MCP Terminal [$(svc_state mcp-terminal)\033[1;35m] ==========="
    echo -e "\033[1;33mMCP URL (key included):\033[0m\n  $url"
    echo -e "\033[1;33mMCP Key:\033[0m\n  $key"
    echo -e "\033[1;33mOr header auth:\033[0m  URL $(public_base mcp-terminal)/mcp  +  Authorization: Bearer $key"
    echo -e "\033[1;36m▶ Claude Code:\033[0m  claude mcp add --transport http $name $url"
    echo -e "\033[1;36m▶ Claude.ai / ChatGPT:\033[0m  Settings → Connectors → Add custom connector → paste the MCP URL"
    echo -e "\033[1;36m▶ Cursor / VS Code:\033[0m  { \"mcpServers\": { \"$name\": { \"url\": \"$url\" } } }"
    echo -e "\033[1;36m▶ Gemini CLI:\033[0m  { \"mcpServers\": { \"$name\": { \"httpUrl\": \"$url\" } } }"
    echo -e "\033[1;36m▶ Watch the AI live:\033[0m  mcp-terminal watch    |   command log: mcp-terminal logs"
  fi
  if is_installed mcp-files; then
    local fkey fb root; fkey=$(get_env FILES_TOKEN); fb="$(public_base mcp-files)/files/$fkey"; root=$(get_env FILES_ROOT)
    title "=========== File Transfer [$(svc_state mcp-files)\033[1;35m] ==========="
    echo -e "\033[1;33mFiles Key:\033[0m\n  $fkey"
    echo -e "\033[1;33mWeb file manager (browser, upload/download):\033[0m\n  $fb/"
    echo -e "\033[1;33mRoot folder:\033[0m $root   (paths below are relative to it)"
    echo -e "\033[1;36m▶ Download:\033[0m  curl -O $fb/root/backup.zip"
    echo -e "\033[1;36m▶ Upload:\033[0m    curl -T ./backup.zip $fb/root/backup.zip"
    echo -e "\033[1;36m▶ List:\033[0m      curl $fb/root/"
    echo -e "\033[1;36m▶ AI:\033[0m        MCP tools share_file / upload_link create temporary links automatically"
  fi
  local d; d=$(domain)
  if [ -n "$d" ] && [ -f "/etc/letsencrypt/live/$d/fullchain.pem" ]; then
    echo -e "\n\033[1;33mSSL:\033[0m $(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$d/fullchain.pem" | cut -d= -f2)"
  fi
  echo -e "\n\033[1;31mKeep these keys secret: they give full root access to this server.\033[0m"
}

# -------------------------------
# menu actions
# -------------------------------
pick_service() { # $1 prompt, $2 "only-installed" ; sets PICK to list of services
  PICK=""
  echo "  1) $(svc_label mcp-terminal)   [$(svc_state mcp-terminal)]"
  echo "  2) $(svc_label mcp-files)   [$(svc_state mcp-files)]"
  echo "  3) Both"
  echo "  0) Back"
  read -rp "$1: " c
  case "$c" in
    1) PICK="mcp-terminal" ;;
    2) PICK="mcp-files" ;;
    3) PICK="mcp-terminal mcp-files" ;;
    *) PICK="" ;;
  esac
  if [ "$2" = "only-installed" ]; then
    local out=""
    for s in $PICK; do if is_installed "$s"; then out="$out $s"; else warn "$(svc_label "$s") is not installed"; fi; done
    PICK=$out
  fi
}

action_install() {
  title "1) Install services"
  pick_service "Which services do you want to install"
  [ -z "$PICK" ] && return
  install_requirements || return
  ask_domain
  write_server_files
  for s in $PICK; do
    if [ "$s" = "mcp-terminal" ]; then install_mcp; else install_files; fi
  done
  refresh_hosts
  setup_nginx
  for s in $ALL_SERVICES; do is_installed "$s" && start_and_check "$s"; done
  open_firewall
  install_cli
  echo -e "\n\033[1;35m✅ Installation completed successfully!\033[0m"
  show_info
}

action_rotate() {
  title "2) Change keys"
  pick_service "Which key do you want to change" only-installed
  [ -z "$PICK" ] && return
  for s in $PICK; do
    if [ "$s" = "mcp-terminal" ]; then set_env MCP_TOKEN "$(new_key)"; else set_env FILES_TOKEN "$(new_key)"; fi
    ok "New key generated for $(svc_label "$s")"
  done
  for s in $ALL_SERVICES; do is_installed "$s" && systemctl is-active --quiet "$s" && systemctl restart "$s"; done
  ok "Old keys no longer work"
  show_info
}

action_toggle() {
  title "3) Enable / Disable a service"
  pick_service "Which service" only-installed
  [ -z "$PICK" ] && return
  for s in $PICK; do
    if systemctl is-active --quiet "$s"; then
      systemctl disable --now "$s" > /dev/null 2>&1; warn "$(svc_label "$s") disabled"
    else
      systemctl enable --now "$s" > /dev/null 2>&1; ok "$(svc_label "$s") enabled"
    fi
  done
}

action_remove() {
  title "4) Remove a service"
  pick_service "Which service do you want to remove" only-installed
  [ -z "$PICK" ] && return
  read -rp "Remove:$PICK ? (y/n): " c
  [ "$c" = "y" ] || return
  for s in $PICK; do
    systemctl disable --now "$s" > /dev/null 2>&1
    rm -f "/etc/systemd/system/$s.service"
    if [ "$s" = "mcp-terminal" ]; then del_env MCP_TOKEN; tmux kill-server 2>/dev/null
    else del_env FILES_TOKEN; del_env FILES_PUBLIC_BASE; fi
    ok "$(svc_label "$s") removed"
  done
  systemctl daemon-reload
  refresh_hosts
  is_installed mcp-terminal && systemctl is-active --quiet mcp-terminal && systemctl restart mcp-terminal
  write_nginx_conf
  if ! any_installed; then
    remove_nginx_conf
    read -rp "Nothing is installed anymore. Also remove all files and the 'mcp-terminal' command? (y/n): " c
    if [ "$c" = "y" ]; then
      rm -rf "$INSTALL_DIR"; rm -f "$CLI"
      ok "All files removed (log kept at $LOG_FILE). Bye!"
      exit 0
    fi
  fi
}

action_renew() {
  title "6) Renew SSL certificate"
  local d; d=$(domain)
  if [ -z "$d" ]; then warn "No domain is configured (running on server IP without SSL)."; return; fi
  if [ ! -f "/etc/letsencrypt/live/$d/fullchain.pem" ]; then
    warn "No certificate found for $d - requesting a new one"
    detect_pkg; setup_nginx; return
  fi
  echo "Current certificate expires: $(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$d/fullchain.pem" | cut -d= -f2)"
  read -rp "Force renewal now even if not due? (y/N): " f
  if [[ "$f" =~ ^[Yy]$ ]]; then certbot renew --cert-name "$d" --force-renewal
  else certbot renew --cert-name "$d"; fi
  nginx -t > /dev/null 2>&1 && systemctl reload nginx
  echo "New expiry: $(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$d/fullchain.pem" | cut -d= -f2)"
}

menu() {
  while true; do
    clear 2>/dev/null
    echo -e "\033[1;35m====================================================\033[0m"
    echo -e "\033[1;35m   MCP Terminal v$VERSION  |  hodacloud.com\033[0m"
    echo -e "\033[1;35m====================================================\033[0m"
    echo -e "  MCP Terminal  : $(svc_state mcp-terminal)"
    echo -e "  File Transfer : $(svc_state mcp-files)"
    local d; d=$(domain)
    if [ -n "$d" ]; then echo "  Domain        : $d"
    elif [ -n "$(get_env PUBLIC_HOST)" ]; then echo "  Address       : $(get_env PUBLIC_HOST) (no SSL)"; fi
    echo
    echo "  1) Install services (MCP Terminal / File Transfer)"
    echo "  2) Change keys"
    echo "  3) Enable / Disable a service"
    echo "  4) Remove a service"
    echo "  5) Show keys & connection info"
    echo "  6) Renew SSL certificate"
    echo "  0) Exit"
    echo
    read -rp "Select an option: " opt
    case "$opt" in
      1) action_install; pause ;;
      2) action_rotate; pause ;;
      3) action_toggle; pause ;;
      4) action_remove; pause ;;
      5) show_info; pause ;;
      6) action_renew; pause ;;
      0|q|exit) echo -e "\033[1;35mAuthor: hodacloud.com\033[0m"; exit 0 ;;
    esac
  done
}

main() {
  if [ "$EUID" -ne 0 ]; then err "Please run this script as root (sudo)."; exit 1; fi
  detect_pkg
  migrate_config
  case "$1" in
    ""|menu) menu ;;
    info|keys) show_info ;;
    watch)
      S=${2:-main}
      if tmux has-session -t "=$S" 2>/dev/null; then exec tmux attach -t "=$S"
      else exec tmux -f "$INSTALL_DIR/tmux.conf" new-session -s "$S"; fi ;;
    sessions) tmux list-sessions 2>/dev/null || echo "no sessions" ;;
    logs) tail -n "${2:-50}" -f "$LOG_FILE" ;;
    status) for s in $ALL_SERVICES; do echo -e "$(svc_label "$s"): $(svc_state "$s")"; done ;;
    restart) for s in $ALL_SERVICES; do is_installed "$s" && systemctl restart "$s"; done; echo "restarted" ;;
    version|-v|--version) echo "mcp-terminal $VERSION" ;;
    *) echo "Usage: mcp-terminal [menu|info|watch [session]|sessions|logs [n]|status|restart|version]" ;;
  esac
}

main "$@"
