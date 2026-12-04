#!/usr/bin/env bash
# =====================================================
#  MR VPN CLOUD SERVER - GitHub Codespaces edition
#  Xray (VLESS + WS) + Cloudflare Tunnel + SSH + Web panel
#  Ported from MR VPN TUNNEL v2 (Termux). The Termux script is untouched.
#  Run with:  bash mrvpn-cloud.sh        (menu)
#             bash mrvpn-cloud.sh help   (CLI commands)
# =====================================================
set -u
umask 077

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"

# ---------- Colors ----------
setcolors() {
  R='\033[1;31m'; G='\033[1;32m'; Y='\033[1;33m'; B='\033[1;34m'
  M='\033[1;35m'; C='\033[1;36m'; W='\033[1;37m'; D='\033[0;90m'; N='\033[0m'
}
nocolor() { R=''; G=''; Y=''; B=''; M=''; C=''; W=''; D=''; N=''; }
if [ -t 1 ]; then setcolors; else nocolor; fi
[ "${1:-}" = api ] && nocolor

ok()   { echo -e "${G}[ OK ]${N} $*"; }
err()  { echo -e "${R}[FAIL]${N} $*"; }
inf()  { echo -e "${C}[INFO]${N} $*"; }
warn() { echo -e "${Y}[WARN]${N} $*"; }
pause(){ [ -t 0 ] || return 0; echo; read -rp "$(echo -e "${D}Press Enter to continue...${N}")" _; }

# ---------- Environment ----------
if [ "$(id -u)" -eq 0 ]; then SUDO=""
elif command -v sudo >/dev/null 2>&1; then SUDO="sudo"
else SUDO=""; fi
have_root() { [ "$(id -u)" -eq 0 ] || { [ -n "$SUDO" ] && $SUDO -n true 2>/dev/null; }; }
if [ -n "${CODESPACES:-}" ]; then ENV=codespaces; else ENV=linux; fi

BASE="${MRVPN_HOME:-$HOME/.mrvpn}"
BIN="$BASE/bin"; RUN="$BASE/run"; LOGS="$BASE/logs"
XRAY="${XRAY_BIN:-$BIN/xray}"
CONF="$BASE/config.json"
XLOG="$LOGS/xray.log"; TLOG="$LOGS/tunnel.log"; SLOG="$LOGS/sshd.log"
PLOG="$LOGS/panel.log"; MLOG="$LOGS/monitor.log"
PORT=8080
APIPORT=10085
API="127.0.0.1:$APIPORT"
WSPATH="/ws"
METRICS_PORT="${MRVPN_METRICS_PORT:-20241}"
SSH_PORT="${MRVPN_SSH_PORT:-2200}"
SSH_LISTEN="${MRVPN_SSH_LISTEN:-127.0.0.1}"
SSH_GROUP="mrvpn-ssh"
SSHCONF="$BASE/sshd_config"
PANEL_HOST="${MRVPN_PANEL_HOST:-127.0.0.1}"
PANEL_PORT="${MRVPN_PANEL_PORT:-8088}"
PANEL_PY="$BASE/lib/panel.py"
JX_PY="$BASE/lib/mrvpn_json.py"
mkdir -p "$BASE" "$BIN" "$RUN" "$LOGS" "$BASE/lib"
export MRVPN_HOME="$BASE" MRVPN_CLI="$SCRIPT_PATH" MRVPN_PANEL_HOST="$PANEL_HOST" MRVPN_PANEL_PORT="$PANEL_PORT"


# ---------- Embedded helpers (this script is a single self-contained file) ----------
_emit() { # DEST  (content on stdin) - rewrites only if changed
  cat > "$1.new" && { cmp -s "$1.new" "$1" && rm -f "$1.new" || mv -f "$1.new" "$1"; }
}
write_helpers() {
  _emit "$BASE/lib/mrvpn_json.py" <<'PYEOF'
#!/usr/bin/env python3
"""JSON helper for MR VPN CLOUD SERVER (Python stdlib only; replaces jq).

All config mutations are atomic, locked and backed up (last 10 backups).
"""
import fcntl
import json
import os
import shutil
import sys
import time


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def conf_dir(conf):
    return os.path.dirname(os.path.abspath(conf))


def backup(conf):
    d = os.path.join(conf_dir(conf), "backups")
    os.makedirs(d, mode=0o700, exist_ok=True)
    if os.path.exists(conf):
        dst = os.path.join(d, "config-%s.json" % time.strftime("%Y%m%d-%H%M%S"))
        shutil.copy2(conf, dst)
        os.chmod(dst, 0o600)
        old = sorted(x for x in os.listdir(d) if x.startswith("config-"))
        for x in old[:-10]:
            os.remove(os.path.join(d, x))


def mutate(conf, fn):
    """Apply fn(data) under an exclusive lock. fn returns False for 'no change'."""
    with open(os.path.join(conf_dir(conf), ".lock"), "a+") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        data = load(conf)
        if fn(data) is False:
            return False
        backup(conf)
        tmp = conf + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2)
            f.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, conf)
        return True


def vless(data):
    for ib in data.get("inbounds", []):
        if ib.get("protocol") == "vless":
            return ib
    return data["inbounds"][0]


def clients(data):
    return vless(data).setdefault("settings", {}).setdefault("clients", [])


def cmd_valid(conf):
    load(conf)


def cmd_port(conf):
    print(vless(load(conf)).get("port", 8080))


def cmd_set_port(conf, port):
    p = int(port)
    if not 1 <= p <= 65535:
        sys.exit("bad port")
    mutate(conf, lambda d: vless(d).__setitem__("port", p))


def cmd_clients(conf):
    for c in clients(load(conf)):
        print(c.get("email", ""), c.get("id", ""))


def cmd_has(conf, email):
    sys.exit(0 if any(c.get("email") == email for c in clients(load(conf))) else 1)


def cmd_add(conf, email, uid):
    def fn(d):
        cl = clients(d)
        if any(c.get("email") == email for c in cl):
            return False
        cl.append({"id": uid, "email": email})
    if mutate(conf, fn) is False:
        sys.exit("user exists")


def cmd_del(conf, email):
    def fn(d):
        cl = clients(d)
        n = len(cl)
        cl[:] = [c for c in cl if c.get("email") != email]
        return len(cl) != n
    mutate(conf, fn)


def cmd_upgrade(conf, apiport):
    ap = int(apiport)

    def fn(d):
        if d.get("api", {}).get("tag") == "api":
            return False
        d["stats"] = {}
        d["api"] = {"tag": "api", "services": ["StatsService"]}
        d["policy"] = {"levels": {"0": {"statsUserUplink": True,
                                        "statsUserDownlink": True,
                                        "statsUserOnline": True}}}
        if not any(i.get("tag") == "api" for i in d.get("inbounds", [])):
            d.setdefault("inbounds", []).append(
                {"tag": "api", "listen": "127.0.0.1", "port": ap,
                 "protocol": "dokodemo-door", "settings": {"address": "127.0.0.1"}})
        d.setdefault("routing", {"rules": []}).setdefault("rules", []).append(
            {"type": "field", "inboundTag": ["api"], "outboundTag": "api"})
    if mutate(conf, fn):
        print("upgraded")


def cmd_restore(conf):
    d = os.path.join(conf_dir(conf), "backups")
    files = sorted(x for x in os.listdir(d) if x.startswith("config-")) if os.path.isdir(d) else []
    if not files:
        sys.exit("no backups")
    src = os.path.join(d, files[-1])
    load(src)
    shutil.copy2(src, conf)
    os.chmod(conf, 0o600)
    print(files[-1])


def cmd_jsonok():
    txt = sys.stdin.read()
    if not txt.strip():
        sys.exit(1)
    json.loads(txt)


def cmd_stats():
    try:
        d = json.load(sys.stdin)
    except Exception:
        sys.exit(1)
    for s in d.get("stat") or []:
        n = s.get("name", "")
        if "traffic" in n:
            parts = n.split(">>>")
            if len(parts) > 1:
                print(parts[1], int(float(s.get("value", 0) or 0)))


def cmd_ready():
    try:
        print(int(json.load(sys.stdin).get("readyConnections", 0)))
    except Exception:
        print(0)


def conv(v):
    if v in ("true", "false"):
        return v == "true"
    if v == "null":
        return None
    if v.lstrip("-").isdigit():
        return int(v)
    return v


def cmd_obj(*args):
    out = {}
    for a in args:
        k, _, v = a.partition("=")
        cur = out
        parts = k.split(".")
        for p in parts[:-1]:
            cur = cur.setdefault(p, {})
        cur[parts[-1]] = conv(v)
    print(json.dumps(out))


def cmd_wrap(rc):
    print(json.dumps({"ok": int(rc) == 0, "message": sys.stdin.read().strip()}))


def cmd_users_from_stats():
    users, online = [], 0
    for line in sys.stdin:
        p = line.rstrip("\n").split("|")
        if len(p) < 4:
            continue
        if p[0] == "TOTAL":
            online = int(p[1])
            continue
        users.append({"email": p[0], "traffic": int(float(p[1])),
                      "traffic_h": p[2], "state": p[3]})
    print(json.dumps({"ok": True, "sampled": True, "online": online, "users": users}))


def cmd_users_from_conf(conf):
    users = [{"email": c.get("email", ""), "traffic": None, "traffic_h": "-",
              "state": "unknown"} for c in clients(load(conf))]
    print(json.dumps({"ok": True, "sampled": False, "online": 0, "users": users}))


def cmd_links(host):
    links = []
    for line in sys.stdin:
        if "\t" in line:
            n, l = line.rstrip("\n").split("\t", 1)
            links.append({"name": n, "link": l})
    print(json.dumps({"ok": True, "host": host, "links": links}))


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: mrvpn_json.py <command> [args]")
    name = sys.argv[1].replace("-", "_")
    fn = globals().get("cmd_" + name)
    if fn is None:
        sys.exit("unknown command: " + sys.argv[1])
    try:
        fn(*sys.argv[2:])
    except SystemExit:
        raise
    except Exception as e:  # noqa
        print("error: %s" % e, file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
PYEOF
  _emit "$BASE/lib/panel.py" <<'PYEOF'
#!/usr/bin/env python3
"""MR VPN CLOUD SERVER - password-protected web panel (Python stdlib only).

* Binds to 127.0.0.1 by default; in Codespaces it is reached through port
  forwarding (keep the port Private).
* Password: PBKDF2-SHA256 hash in $MRVPN_HOME/panel_auth.json (never in code).
* Session cookie (HttpOnly, SameSite=Strict) + per-session CSRF token.
* Every action is executed through the CLI (`mrvpn-cloud.sh api ...`).
"""
import getpass
import hashlib
import hmac
import json
import os
import secrets
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

BASE = os.environ.get("MRVPN_HOME", os.path.expanduser("~/.mrvpn"))
AUTH_FILE = os.path.join(BASE, "panel_auth.json")
LOGS = os.path.join(BASE, "logs")
CLI = os.environ.get("MRVPN_CLI") or os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "mrvpn-cloud.sh")
HOST = os.environ.get("MRVPN_PANEL_HOST", "127.0.0.1")
PORT = int(os.environ.get("MRVPN_PANEL_PORT", "8088"))
ITER = 200_000
SESSION_TTL = 8 * 3600
LOG_FILES = {"xray": "xray.log", "tunnel": "tunnel.log", "ssh": "sshd.log",
             "panel": "panel.log", "monitor": "monitor.log"}

sessions = {}            # token -> {"csrf":..., "exp":...}
fail_times = []          # timestamps of failed logins
cli_lock = threading.Lock()


# ---------------------------------------------------------------- password
def hash_pw(pw, salt, iters=ITER):
    return hashlib.pbkdf2_hmac("sha256", pw.encode(), salt, iters).hex()


def set_password():
    pw = ""
    if sys.stdin.isatty():
        pw = getpass.getpass("New panel password (empty = generate random): ")
        if pw and pw != getpass.getpass("Repeat: "):
            sys.exit("Passwords differ.")
    generated = not pw
    if generated:
        pw = secrets.token_urlsafe(15)
    elif len(pw) < 8:
        sys.exit("Password must be at least 8 characters.")
    salt = secrets.token_bytes(16)
    os.makedirs(BASE, mode=0o700, exist_ok=True)
    tmp = AUTH_FILE + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump({"salt": salt.hex(), "iter": ITER, "hash": hash_pw(pw, salt)}, f)
    os.replace(tmp, AUTH_FILE)
    if generated:
        print("Panel password (shown once, store it now): %s" % pw)
    else:
        print("Panel password updated.")


def check_password(pw):
    try:
        with open(AUTH_FILE) as f:
            a = json.load(f)
        h = hash_pw(pw, bytes.fromhex(a["salt"]), int(a["iter"]))
        return hmac.compare_digest(h, a["hash"])
    except Exception:
        return False


# ---------------------------------------------------------------- CLI bridge
def run_cli(*args, timeout=90):
    env = dict(os.environ, MRVPN_SAMPLE="2")
    with cli_lock:
        try:
            p = subprocess.run(["bash", CLI, "api", *args], capture_output=True,
                               text=True, timeout=timeout, env=env)
            return json.loads(p.stdout.strip().splitlines()[-1])
        except subprocess.TimeoutExpired:
            return {"ok": False, "message": "Command timed out."}
        except Exception as e:
            return {"ok": False, "message": "CLI error: %s" % e}


def read_log(name, n):
    fn = LOG_FILES.get(name)
    if not fn:
        return None
    path = os.path.join(LOGS, fn)
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - 256 * 1024))
            data = f.read().decode("utf-8", "replace")
        return "\n".join(data.splitlines()[-n:])
    except FileNotFoundError:
        return ""


# ---------------------------------------------------------------- web assets
CSS = """
:root{--bg:#0f1318;--card:#171d25;--fg:#e6edf3;--mut:#8b98a5;--ok:#2ea043;--bad:#e5534b;--warn:#d29922;--acc:#2f81f7;--bd:#2a323c}
@media (prefers-color-scheme:light){:root{--bg:#f4f6f8;--card:#fff;--fg:#1f2328;--mut:#59636e;--bd:#d0d7de}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.45 system-ui,sans-serif;padding:12px;max-width:900px;margin-inline:auto}
h1{font-size:1.2rem;margin:.3rem 0 .8rem}h2{font-size:1rem;margin:0 0 .6rem}
.card{background:var(--card);border:1px solid var(--bd);border-radius:10px;padding:12px;margin-bottom:12px}
.row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}.grow{flex:1}
.badge{padding:2px 8px;border-radius:99px;font-size:.8rem;font-weight:600;color:#fff;background:var(--bad)}
.badge.RUNNING{background:var(--ok)}.badge.NOT_READY,.badge.DEGRADED{background:var(--warn)}
button{background:var(--acc);color:#fff;border:0;border-radius:6px;padding:7px 12px;font:inherit;cursor:pointer}
button.sec{background:var(--bd);color:var(--fg)}button.bad{background:var(--bad)}
input,select{background:var(--bg);color:var(--fg);border:1px solid var(--bd);border-radius:6px;padding:7px;font:inherit;min-width:0}
table{width:100%;border-collapse:collapse}td,th{text-align:left;padding:6px 4px;border-bottom:1px solid var(--bd);font-size:.9rem}
pre{background:var(--bg);border:1px solid var(--bd);border-radius:6px;padding:8px;overflow:auto;max-height:320px;font-size:.78rem;white-space:pre-wrap;word-break:break-all}
.mut{color:var(--mut);font-size:.85rem}.link{word-break:break-all;font-family:monospace;font-size:.75rem}
#msg{position:sticky;top:0;z-index:5}.err{color:var(--bad)}
"""

LOGIN_HTML = """<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>MR VPN CLOUD - Login</title>
<link rel="stylesheet" href="/app.css"></head><body>
<h1>MR VPN CLOUD SERVER</h1>
<div class="card"><h2>Sign in</h2>
<div class="row"><input id="pw" type="password" class="grow" placeholder="Panel password" autocomplete="current-password">
<button id="go">Login</button></div><p id="e" class="err"></p></div>
<script src="/login.js"></script></body></html>"""

APP_HTML = """<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>MR VPN CLOUD</title>
<link rel="stylesheet" href="/app.css"></head><body>
<div class="row"><h1 class="grow">MR VPN CLOUD SERVER</h1><button class="sec" id="logout">Logout</button></div>
<div id="msg" class="card" hidden></div>
<div class="card"><h2>Services</h2><table id="svc"></table>
<p class="mut">Tunnel domain: <b id="host">-</b></p>
<div class="row"><button data-a="start" data-s="all">Start all</button>
<button data-a="restart" data-s="all" class="sec">Restart all</button>
<button data-a="stop" data-s="all" class="bad">Stop all</button></div></div>
<div class="card"><h2>VLESS users</h2>
<div class="row"><input id="nu" class="grow" placeholder="new user name" maxlength="32">
<button id="add">Add</button><button id="links" class="sec">Show links</button></div>
<table id="users"></table><div id="linkbox"></div></div>
<div class="card"><h2>Logs</h2><div class="row">
<select id="ls"><option>xray</option><option>tunnel</option><option>ssh</option><option>panel</option><option>monitor</option></select>
<select id="ln"><option>50</option><option>150</option><option>400</option></select>
<button id="lr" class="sec">Refresh</button></div><pre id="log"></pre></div>
<script src="/app.js"></script></body></html>"""

LOGIN_JS = """
const $=s=>document.querySelector(s);
async function go(){
  const r=await fetch('/login',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({password:$('#pw').value})});
  if(r.ok){location.reload();return;}
  const j=await r.json().catch(()=>({}));$('#e').textContent=j.message||'Login failed';
}
$('#go').onclick=go;$('#pw').addEventListener('keydown',e=>{if(e.key==='Enter')go();});
"""

APP_JS = """
const $=s=>document.querySelector(s);let CSRF='';
function say(t,bad){const m=$('#msg');m.hidden=!t;m.textContent=t||'';m.className='card'+(bad?' err':'');}
async function api(path,opt){
  opt=opt||{};opt.headers=Object.assign({'X-CSRF-Token':CSRF},opt.headers||{});
  const r=await fetch(path,opt);
  if(r.status===401){location.reload();return {ok:false};}
  return r.json();
}
function post(path,obj){return api(path,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(obj)});}
function el(tag,txt,cls){const e=document.createElement(tag);if(txt!==undefined)e.textContent=txt;if(cls)e.className=cls;return e;}
async function loadStatus(){
  const s=await api('/api/status');if(!s.xray)return;
  const t=$('#svc');t.replaceChildren();
  [['xray','Xray'],['tunnel','Cloudflare Tunnel'],['ssh','SSH'],['panel','Panel'],['monitor','Monitor']].forEach(([k,n])=>{
    const tr=el('tr');tr.append(el('td',n));
    const b=el('span',String(s[k].state).replace('_',' '),'badge '+s[k].state);const td=el('td');td.append(b);tr.append(td);
    const ac=el('td');
    if(k!=='panel'){['start','restart','stop'].forEach(a=>{const bt=el('button',a,a==='stop'?'bad':'sec');bt.onclick=()=>svc(a,k);ac.append(bt);ac.append(' ');});}
    tr.append(ac);t.append(tr);});
  $('#host').textContent=s.tunnel.host||'-';
}
async function svc(a,s){say(a+' '+s+' ...');const r=await post('/api/service',{action:a,service:s});say(r.message,!r.ok);refresh();}
async function loadUsers(){
  const u=await api('/api/users');if(!u.users)return;
  const t=$('#users');t.replaceChildren();
  const h=el('tr');['User','Traffic','State',''].forEach(x=>h.append(el('th',x)));t.append(h);
  u.users.forEach(x=>{const tr=el('tr');tr.append(el('td',x.email),el('td',x.traffic_h),el('td',x.state));
    const d=el('td');const b=el('button','delete','bad');
    b.onclick=async()=>{if(!confirm('Delete user '+x.email+'?'))return;const r=await post('/api/users/delete',{name:x.email});say(r.message,!r.ok);refresh();};
    d.append(b);tr.append(d);t.append(tr);});
}
async function showLinks(){
  const r=await api('/api/links');const box=$('#linkbox');box.replaceChildren();
  if(!r.links){say(r.message||'No links',true);return;}
  r.links.forEach(l=>{const d=el('div');d.append(el('b',l.name),el('div',l.link,'link'));
    const c=el('button','copy','sec');c.onclick=()=>navigator.clipboard.writeText(l.link).then(()=>say('Copied '+l.name));
    d.append(c);box.append(d);});
}
async function loadLog(){const r=await api('/api/logs?name='+$('#ls').value+'&n='+$('#ln').value);$('#log').textContent=r.text||'';}
function refresh(){loadStatus();loadUsers();loadLog();}
$('#add').onclick=async()=>{const n=$('#nu').value.trim();if(!n)return;say('Adding...');const r=await post('/api/users',{name:n});
  say(r.message,!r.ok);$('#nu').value='';refresh();};
$('#links').onclick=showLinks;$('#lr').onclick=loadLog;
$('#logout').onclick=async()=>{await post('/logout',{});location.reload();};
document.querySelectorAll('button[data-a]').forEach(b=>b.onclick=()=>svc(b.dataset.a,b.dataset.s));
(async()=>{const m=await fetch('/api/me');if(m.status===401){location.reload();return;}CSRF=(await m.json()).csrf;refresh();setInterval(loadStatus,6000);})();
"""

CSP = ("default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; "
       "img-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'")


# ---------------------------------------------------------------- handler
class Handler(BaseHTTPRequestHandler):
    server_version = "MRVPNPanel"
    sys_version = ""

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (time.strftime("%F %T"), fmt % args))

    # -- helpers
    def _send(self, code, body, ctype="application/json", extra=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body)
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype + "; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy", CSP)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _session(self):
        raw = self.headers.get("Cookie", "")
        tok = ""
        for part in raw.split(";"):
            k, _, v = part.strip().partition("=")
            if k == "mrvpn_sid":
                tok = v
        s = sessions.get(tok)
        if s and s["exp"] > time.time():
            return tok, s
        sessions.pop(tok, None)
        return None, None

    def _origin_ok(self):
        o = self.headers.get("Origin")
        if not o:
            return True
        return urlparse(o).netloc == self.headers.get("Host", "")

    def _auth_post(self):
        tok, s = self._session()
        if not s:
            self._send(401, {"ok": False, "message": "Not authenticated"})
            return None
        if not self._origin_ok() or not hmac.compare_digest(
                self.headers.get("X-CSRF-Token", ""), s["csrf"]):
            self._send(403, {"ok": False, "message": "CSRF check failed"})
            return None
        return s

    def _json_body(self):
        n = int(self.headers.get("Content-Length", "0") or 0)
        if n > 4096:
            return {}
        try:
            return json.loads(self.rfile.read(n) or b"{}")
        except Exception:
            return {}

    # -- GET
    def do_GET(self):
        u = urlparse(self.path)
        path = u.path
        if path == "/app.css":
            return self._send(200, CSS, "text/css")
        if path == "/login.js":
            return self._send(200, LOGIN_JS, "application/javascript")
        tok, s = self._session()
        if path == "/":
            return self._send(200, APP_HTML if s else LOGIN_HTML, "text/html")
        if not s:
            return self._send(401, {"ok": False, "message": "Not authenticated"})
        if path == "/app.js":
            return self._send(200, APP_JS, "application/javascript")
        if path == "/api/me":
            return self._send(200, {"csrf": s["csrf"]})
        if path == "/api/status":
            return self._send(200, run_cli("status"))
        if path == "/api/users":
            return self._send(200, run_cli("users"))
        if path == "/api/links":
            return self._send(200, run_cli("links"))
        if path == "/api/logs":
            q = parse_qs(u.query)
            name = (q.get("name") or ["xray"])[0]
            try:
                n = max(10, min(500, int((q.get("n") or ["50"])[0])))
            except ValueError:
                n = 50
            text = read_log(name, n)
            if text is None:
                return self._send(400, {"ok": False, "message": "Unknown log"})
            return self._send(200, {"ok": True, "text": text})
        self._send(404, {"ok": False, "message": "Not found"})

    # -- POST
    def do_POST(self):
        path = urlparse(self.path).path
        if path == "/login":
            if not self._origin_ok():
                return self._send(403, {"ok": False, "message": "Bad origin"})
            now = time.time()
            fail_times[:] = [t for t in fail_times if now - t < 300]
            if len(fail_times) >= 5:
                return self._send(429, {"ok": False, "message": "Too many attempts. Wait 5 minutes."})
            pw = str(self._json_body().get("password", ""))
            if not check_password(pw):
                fail_times.append(now)
                time.sleep(1)
                return self._send(401, {"ok": False, "message": "Wrong password"})
            fail_times.clear()
            for k in [k for k, v in sessions.items() if v["exp"] < now]:
                del sessions[k]
            tok = secrets.token_urlsafe(32)
            sessions[tok] = {"csrf": secrets.token_urlsafe(24), "exp": now + SESSION_TTL}
            cookie = "mrvpn_sid=%s; Path=/; HttpOnly; SameSite=Strict; Max-Age=%d" % (tok, SESSION_TTL)
            if self.headers.get("X-Forwarded-Proto", "") == "https":
                cookie += "; Secure"
            return self._send(200, {"ok": True}, extra={"Set-Cookie": cookie})

        s = self._auth_post()
        if not s:
            return
        body = self._json_body()
        if path == "/logout":
            tok, _ = self._session()
            sessions.pop(tok, None)
            return self._send(200, {"ok": True},
                              extra={"Set-Cookie": "mrvpn_sid=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict"})
        if path == "/api/service":
            a, svc = str(body.get("action", "")), str(body.get("service", ""))
            if a not in ("start", "stop", "restart") or svc not in ("xray", "tunnel", "ssh", "monitor", "all"):
                return self._send(400, {"ok": False, "message": "Invalid action/service"})
            return self._send(200, run_cli("svc", a, svc, timeout=150))
        if path in ("/api/users", "/api/users/delete"):
            name = str(body.get("name", ""))
            if not (1 <= len(name) <= 32) or not all(c.isalnum() or c in "._-" for c in name) or not name.isascii():
                return self._send(400, {"ok": False, "message": "Invalid user name"})
            return self._send(200, run_cli("user-add" if path == "/api/users" else "user-del", name))
        self._send(404, {"ok": False, "message": "Not found"})


def main():
    if "--set-password" in sys.argv:
        return set_password()
    if not os.path.exists(AUTH_FILE):
        sys.exit("No password set. Run: python3 panel.py --set-password")
    srv = ThreadingHTTPServer((HOST, PORT), Handler)
    print("%s panel listening on %s:%d" % (time.strftime("%F %T"), HOST, PORT), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
PYEOF
}
write_helpers

jx() { python3 "$JX_PY" "$@"; }
# The port saved in config.json always wins over the default.
if [ -f "$CONF" ]; then p=$(jx port "$CONF" 2>/dev/null) && [ -n "$p" ] && PORT="$p"; unset p; fi
[ -z "${MRVPN_PORT:-}" ] || [ -f "$CONF" ] || PORT="$MRVPN_PORT"

# ---------- Banner ----------
banner() {
  clear
  echo -e "${C}"
  echo "███╗   ███╗██████╗ ██╗   ██╗██████╗ ███╗   ██╗"
  echo "████╗ ████║██╔══██╗██║   ██║██╔══██╗████╗  ██║"
  echo "██╔████╔██║██████╔╝██║   ██║██████╔╝██╔██╗ ██║"
  echo "██║╚██╔╝██║██╔══██╗╚██╗ ██╔╝██╔═══╝ ██║╚██╗██║"
  echo "██║ ╚═╝ ██║██║  ██║ ╚████╔╝ ██║     ██║ ╚████║"
  echo "╚═╝     ╚═╝╚═╝  ╚═╝  ╚═══╝  ╚═╝     ╚═╝  ╚═══╝"
  echo -e "${M}        M R V P N   -   C L O U D   S E R V E R${N}"
  echo -e "${D}   Xray + Cloudflare + SSH + Panel  [$ENV]${N}"
  echo
}

# ---------- Process helpers (PID files, no systemd) ----------
pat_of() {
  case "$1" in
    xray) echo "xray run";; tunnel) echo "cloudflared";; ssh) echo "sshd";;
    panel) echo "panel.py";; monitor) echo "monitor-loop";; *) echo "__none__";;
  esac
}
pid_of() { local f="$RUN/$1.pid"; [ -s "$f" ] && cat "$f"; }
# True only if the PID is alive, not a zombie, and its command line matches (guards PID reuse)
proc_match() {
  local pid="${1:-}" pat="${2:-}"
  [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ] || return 1
  grep -q '^State:[[:space:]]*Z' "/proc/$pid/status" 2>/dev/null && return 1
  tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q -- "$pat"
}
svc_alive() { local pid; pid=$(pid_of "$1") || return 1; proc_match "$pid" "$(pat_of "$1")"; }
port_open() { timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$1" 2>/dev/null; }
rotate_log() {
  local f="$1" max=$((5*1024*1024))
  [ -f "$f" ] && [ "$(stat -c %s "$f" 2>/dev/null || echo 0)" -gt "$max" ] && mv -f "$f" "$f.1"
  return 0
}
# spawn NAME LOGFILE CMD...  -> detached, own session, PID written by the process itself
spawn() {
  local name="$1" log="$2"; shift 2
  rm -f "$RUN/$name.pid"
  rotate_log "$log"
  setsid bash -c 'pf=$1; lf=$2; shift 2; echo $$ > "$pf"; exec "$@" >>"$lf" 2>&1' _ \
    "$RUN/$name.pid" "$log" "$@" </dev/null >/dev/null 2>&1 &
  disown $! 2>/dev/null || true
}
# stop_svc NAME -> 0 if a running process was stopped
stop_svc() {
  local s="$1" pid sx="" was=1 i pat
  pat=$(pat_of "$s"); pid=$(pid_of "$s")
  [ "$s" = ssh ] && sx="$SUDO"
  if [ -n "$pid" ] && proc_match "$pid" "$pat"; then
    $sx kill "$pid" 2>/dev/null
    for i in $(seq 1 20); do proc_match "$pid" "$pat" || break; sleep 0.5; done
    proc_match "$pid" "$pat" && $sx kill -9 "$pid" 2>/dev/null
    was=0
  fi
  $sx rm -f "$RUN/$s.pid"
  [ "$s" = tunnel ] && rm -f "$RUN/tunnel.host"
  return $was
}
want()   { touch "$RUN/want.$1"; }
unwant() { rm -f "$RUN/want.$1"; }

# ---------- Xray helpers ----------
xray_ok() { [ -x "$XRAY" ] && "$XRAY" version >/dev/null 2>&1; }
ws_probe() { # prints HTTP status of a local WebSocket upgrade (101 = OK)
  curl -s -o /dev/null -m 3 -w '%{http_code}' --http1.1 \
    -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "http://127.0.0.1:$PORT$WSPATH" 2>/dev/null
}
new_uuid() { cat /proc/sys/kernel/random/uuid; }
valid_name() { [[ "${1:-}" =~ ^[A-Za-z0-9._-]{1,32}$ ]]; }

ensure_config() {
  [ -f "$CONF" ] && return
  cat > "$CONF" <<EOF
{
  "log": {"loglevel": "warning"},
  "stats": {},
  "api": {"tag": "api", "services": ["StatsService"]},
  "policy": {"levels": {"0": {"statsUserUplink": true, "statsUserDownlink": true, "statsUserOnline": true}}},
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": $PORT,
      "protocol": "vless",
      "settings": {"clients": [], "decryption": "none"},
      "streamSettings": {"network": "ws", "wsSettings": {"path": "$WSPATH"}}
    },
    {
      "tag": "api",
      "listen": "127.0.0.1",
      "port": $APIPORT,
      "protocol": "dokodemo-door",
      "settings": {"address": "127.0.0.1"}
    }
  ],
  "outbounds": [{"protocol": "freedom"}],
  "routing": {"rules": [{"type": "field", "inboundTag": ["api"], "outboundTag": "api"}]}
}
EOF
  chmod 600 "$CONF"
}

# Adds the stats API to an older config (keeps existing users)
upgrade_config() {
  [ -f "$CONF" ] || return 0
  local r; r=$(jx upgrade "$CONF" "$APIPORT" 2>/dev/null)
  [ "$r" = upgraded ] && ok "Config upgraded (stats API enabled)."
  return 0
}

# ---------- Install ----------
apt_install() {
  have_root || { err "Root/sudo is required to install: $*"; return 1; }
  inf "apt: installing $*"
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null 2>&1 || warn "apt update reported errors (continuing)."
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"
}

install_packages() {
  inf "Checking packages..."
  local need=()
  command -v curl    >/dev/null || need+=(curl)
  command -v unzip   >/dev/null || need+=(unzip)
  command -v python3 >/dev/null || need+=(python3)
  command -v flock   >/dev/null || need+=(util-linux)
  command -v timeout >/dev/null || need+=(coreutils)
  [ -n "$(ls /etc/ssl/certs/ca-certificates.crt 2>/dev/null)" ] || need+=(ca-certificates)
  [ -x /usr/sbin/sshd ] || need+=(openssh-server)
  if [ ${#need[@]} -gt 0 ]; then apt_install "${need[@]}" || return 1; fi
  install_cloudflared || return 1
  ok "Packages ready."
}

install_cloudflared() {
  local A
  if [ -x "$BIN/cloudflared" ] && "$BIN/cloudflared" --version >/dev/null 2>&1; then
    ok "cloudflared: $("$BIN/cloudflared" --version 2>&1 | head -1)"; return 0
  fi
  if command -v cloudflared >/dev/null 2>&1; then
    ok "cloudflared (system): $(cloudflared --version 2>&1 | head -1)"; return 0
  fi
  case "$(uname -m)" in
    x86_64|amd64)  A=amd64;;
    aarch64|arm64) A=arm64;;
    armv7l|armv8l) A=arm;;
    i386|i686)     A=386;;
    *) err "Unsupported CPU: $(uname -m)"; return 1;;
  esac
  inf "Downloading cloudflared (linux-$A)..."
  curl -fL --retry 5 -o "$BIN/cloudflared.tmp" \
    "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$A" \
    || { err "cloudflared download failed."; rm -f "$BIN/cloudflared.tmp"; return 1; }
  chmod +x "$BIN/cloudflared.tmp" && mv -f "$BIN/cloudflared.tmp" "$BIN/cloudflared"
  if "$BIN/cloudflared" --version >/dev/null 2>&1; then
    ok "cloudflared: $("$BIN/cloudflared" --version 2>&1 | head -1)"
  else err "cloudflared binary does not run on this machine."; return 1; fi
}
cf_bin() {
  if [ -x "$BIN/cloudflared" ]; then echo "$BIN/cloudflared"
  elif command -v cloudflared >/dev/null 2>&1; then command -v cloudflared
  else return 1; fi
}

install_xray() {
  local A URL want got
  case "$(uname -m)" in
    aarch64|arm64) A="arm64-v8a";;
    armv7l|armv8l) A="arm32-v7a";;
    x86_64|amd64)  A="64";;
    i386|i686)     A="32";;
    *) err "Unsupported CPU: $(uname -m)"; return 1;;
  esac
  URL="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-$A.zip"
  inf "Downloading Xray (linux-$A)..."
  rm -f "$BASE/xray.zip" "$BASE/xray.zip.dgst"
  curl -fL --retry 5 -o "$BASE/xray.zip" "$URL" || { err "Download failed. Check your internet and retry."; return 1; }
  if curl -fsL --retry 3 -o "$BASE/xray.zip.dgst" "$URL.dgst" 2>/dev/null; then
    want=$(grep -i '^SHA2-256' "$BASE/xray.zip.dgst" | awk '{print $NF}' | head -1)
    got=$(sha256sum "$BASE/xray.zip" | awk '{print $1}')
    if [ -z "$want" ]; then warn "Checksum file unreadable; skipping verification."
    elif [ "$want" != "$got" ]; then err "Checksum mismatch - download discarded."; rm -f "$BASE/xray.zip"; return 1
    else ok "SHA-256 verified."; fi
  else warn "No checksum file available; skipping verification."; fi
  unzip -o "$BASE/xray.zip" xray -d "$BIN" >/dev/null && chmod +x "$BIN/xray"
  rm -f "$BASE/xray.zip" "$BASE/xray.zip.dgst"
  if xray_ok; then
    ok "Xray ready: $("$XRAY" version | head -1)"
    ensure_config
    upgrade_config
  else err "Xray binary does not run on this machine."; return 1; fi
}

install_all() { install_packages && install_xray; }
update_all()  { rm -f "$BIN/cloudflared"; install_cloudflared; install_xray; }

# ---------- Xray ----------
start_xray() {
  xray_ok || { err "Xray is not installed or broken. Use option 1."; return 1; }
  ensure_config; upgrade_config
  if ! "$XRAY" run -test -c "$CONF" >/dev/null 2>&1; then
    err "Config is invalid:"; "$XRAY" run -test -c "$CONF" 2>&1 | tail -n 5; return 1
  fi
  want xray
  stop_svc xray >/dev/null
  if port_open "$PORT"; then err "Port 127.0.0.1:$PORT is already used by another process."; return 1; fi
  spawn xray "$XLOG" "$XRAY" run -c "$CONF"
  local i
  for i in $(seq 1 20); do
    sleep 1
    svc_alive xray || break
    port_open "$PORT" && break
  done
  if svc_alive xray && port_open "$PORT"; then
    ok "Xray is running on 127.0.0.1:$PORT (pid $(pid_of xray))"
    local c; c=$(ws_probe)
    if [ "$c" = 101 ]; then ok "WebSocket probe on $WSPATH: OK (101)"
    else warn "WebSocket probe on $WSPATH returned HTTP ${c:-none} (expected 101)."; fi
  else
    err "Xray failed to start:"; tail -n 8 "$XLOG" 2>/dev/null
    stop_svc xray >/dev/null; return 1
  fi
}
stop_xray() { unwant xray; stop_svc xray && ok "Xray stopped." || warn "Xray was not running."; }

# ---------- Cloudflare Tunnel ----------
extract_host() {
  grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$TLOG" 2>/dev/null \
    | sed 's#https://##' | grep -v '^api\.' | tail -1
}
# True only if cloudflared has a live registered connection to Cloudflare's edge
tunnel_ready() {
  svc_alive tunnel || return 1
  local r n
  r=$(curl -s -m 2 "http://127.0.0.1:$METRICS_PORT/ready" 2>/dev/null)
  if [ -n "$r" ]; then
    n=$(printf '%s' "$r" | jx ready 2>/dev/null)
    [ "${n:-0}" -ge 1 ] 2>/dev/null; return
  fi
  grep -E 'Registered tunnel connection|Unregistered tunnel connection' "$TLOG" 2>/dev/null \
    | tail -1 | grep -q 'Registered tunnel connection'
}
get_host() { # only while the tunnel process is alive
  svc_alive tunnel || return 1
  if [ -s "$RUN/tunnel.host" ]; then cat "$RUN/tunnel.host"; return 0; fi
  local h; h=$(extract_host); [ -n "$h" ] && echo "$h"
}
tunnel_public_code() { # HTTP status of a WS upgrade through the public hostname
  curl -s -o /dev/null -m 8 -w '%{http_code}' --http1.1 \
    -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "https://$1$WSPATH" 2>/dev/null
}

start_tunnel() {
  local cf; cf=$(cf_bin) || { err "cloudflared missing. Use option 1."; return 1; }
  want tunnel
  if [ "$(svc_state tunnel)" = RUNNING ]; then
    ok "Tunnel already running - keeping domain: ${W}$(get_host)${N}"; return 0
  fi
  stop_svc tunnel >/dev/null
  if ! port_open "$PORT"; then
    err "Nothing is listening on 127.0.0.1:$PORT. Start Xray first (option 3)."; return 1
  fi
  [ -f "$TLOG" ] && mv -f "$TLOG" "$TLOG.prev"
  : > "$TLOG"
  spawn tunnel "$TLOG" "$cf" tunnel --no-autoupdate --protocol http2 \
    --metrics "127.0.0.1:$METRICS_PORT" --url "http://127.0.0.1:$PORT"
  inf "Waiting for tunnel to register with Cloudflare..."
  local i H=""
  for i in $(seq 1 60); do
    sleep 1
    svc_alive tunnel || break
    H=$(extract_host)
    if [ -n "$H" ] && tunnel_ready; then break; fi
    H=""
  done
  if [ -n "$H" ] && svc_alive tunnel && tunnel_ready && port_open "$PORT"; then
    echo "$H" > "$RUN/tunnel.host"
    ok "Tunnel RUNNING (pid $(pid_of tunnel)) -> http://127.0.0.1:$PORT"
    ok "Tunnel domain: ${W}$H${N}"
    warn "The domain changes every time the tunnel restarts."
  else
    if svc_alive tunnel; then err "Tunnel process is alive but never registered a connection."
    else err "Tunnel process exited."; fi
    tail -n 8 "$TLOG" 2>/dev/null
    stop_svc tunnel >/dev/null; return 1
  fi
}
stop_tunnel()    { unwant tunnel; stop_svc tunnel && ok "Tunnel stopped." || warn "Tunnel was not running."; }
restart_tunnel() { stop_svc tunnel >/dev/null; start_tunnel; }

# ---------- V2Ray users ----------
add_user() {
  ensure_config
  local NAME="${1:-}"
  if [ -z "$NAME" ]; then read -rp "$(echo -e "${Y}Username: ${N}")" NAME; fi
  [ -z "$NAME" ] && { err "Empty name."; return 1; }
  valid_name "$NAME" || { err "Invalid name (A-Z a-z 0-9 . _ - ; max 32 chars)."; return 1; }
  jx has "$CONF" "$NAME" && { err "User already exists: $NAME"; return 1; }
  local U; U=$(new_uuid)
  jx add "$CONF" "$NAME" "$U" || { err "Could not add user."; return 1; }
  ok "User added: $NAME"
  svc_alive xray && start_xray
  print_link "$U" "$NAME"
}

del_user() {
  local NAME="${1:-}"
  if [ -z "$NAME" ]; then list_users; read -rp "$(echo -e "${Y}Username to delete: ${N}")" NAME; fi
  [ -z "$NAME" ] && return 1
  valid_name "$NAME" || { err "Invalid name."; return 1; }
  jx has "$CONF" "$NAME" || { warn "No such user: $NAME"; return 1; }
  jx del "$CONF" "$NAME" || { err "Could not delete user."; return 1; }
  ok "Deleted: $NAME"
  svc_alive xray && start_xray
  return 0
}

list_users() {
  echo -e "${B}--- V2Ray users ---${N}"
  [ -f "$CONF" ] || { warn "No config yet."; return; }
  jx clients "$CONF" | while read -r E U; do echo "$E  $U"; done
}

make_link() { # uuid name host
  echo "vless://$1@$3:443?encryption=none&security=tls&type=ws&host=$3&sni=$3&path=%2Fws#MRVPN-$2"
}
print_link() {
  local H
  if [ "$(svc_state tunnel)" != RUNNING ] || ! H=$(get_host) || [ -z "$H" ]; then
    warn "Tunnel is not RUNNING - start it first (option 5) to get a working link."; return 1
  fi
  echo -e "${G}$(make_link "$1" "$2" "$H")${N}"
}
show_links() {
  [ -f "$CONF" ] || { warn "No config yet."; return 1; }
  local H
  if [ "$(svc_state tunnel)" != RUNNING ] || ! H=$(get_host) || [ -z "$H" ]; then
    warn "Tunnel is not RUNNING - start it first (option 5) to get links."; return 1
  fi
  jx clients "$CONF" | while read -r N_ U_; do
    echo -e "${W}$N_${N}"; echo -e "${G}$(make_link "$U_" "$N_" "$H")${N}"; echo
  done
}

# ---------- Connected users ----------
stats_raw() { "$XRAY" api statsquery --server="$API" -pattern "user>>>" 2>/dev/null; }

# collect_users SECONDS -> lines "name|bytes|human|ONLINE/offline" + "TOTAL|online|count"
collect_users() {
  svc_alive xray || { echo "Xray is not running." >&2; return 1; }
  upgrade_config
  local a b T="$RUN/tmp"; mkdir -p "$T"
  a=$(stats_raw)
  if ! printf '%s' "$a" | jx jsonok 2>/dev/null; then
    echo "Stats API is not reachable (restart Xray to load the stats config)." >&2; return 1
  fi
  sleep "${1:-5}"
  b=$(stats_raw)
  jx clients "$CONF" | awk '{print $1}' > "$T/u_users.txt"
  printf '%s' "$a" | jx stats > "$T/u_s1.txt"
  printf '%s' "$b" | jx stats > "$T/u_s2.txt"
  "$XRAY" api statsgetallonlineusers --server="$API" 2>/dev/null \
    | grep -o 'user>>>[^>]*>>>online' | sed 's/user>>>\(.*\)>>>online/\1/' > "$T/u_on.txt"
  [ -f "$T/u_on.txt" ] || : > "$T/u_on.txt"
  awk -v F1="$T/u_users.txt" -v F2="$T/u_s1.txt" -v F3="$T/u_s2.txt" -v F4="$T/u_on.txt" '
    function hr(x,   i, u) { split("B KB MB GB TB", u, " "); i = 1; while (x >= 1024 && i < 5) { x /= 1024; i++ } return sprintf("%.1f %s", x, u[i]) }
    FILENAME == F1 { users[++n] = $1; next }
    FILENAME == F2 { t1[$1] += $2; next }
    FILENAME == F3 { t2[$1] += $2; next }
    FILENAME == F4 { on[$1] = 1; next }
    END {
      for (i = 1; i <= n; i++) {
        u = users[i]; d = t2[u] - t1[u]; act = (d > 0 || on[u])
        printf "%s|%.0f|%s|%s\n", u, t2[u], hr(t2[u]), (act ? "ONLINE" : "offline")
        if (act) c++
      }
      printf "TOTAL|%d|%d|-\n", c + 0, n
    }' "$T/u_users.txt" "$T/u_s1.txt" "$T/u_s2.txt" "$T/u_on.txt"
}

connected_users() {
  if ! svc_alive xray; then err "Xray is not running. Use option 3 first."; return 1; fi
  inf "Sampling activity (5 seconds)..."
  local out; out=$(collect_users 5) || { err "Stats API is not reachable."; warn "Restart Xray with option 3, then try again."; return 1; }
  echo
  echo -e "${B}========= CONNECTED USERS =========${N}"
  printf "${W}%-16s %-12s %s${N}\n" "USER" "TRAFFIC" "STATUS"
  echo -e "${D}-----------------------------------${N}"
  local u raw t s
  while IFS='|' read -r u raw t s; do
    if [ "$u" = "TOTAL" ]; then
      echo -e "${D}-----------------------------------${N}"
      echo -e "${W}Online now: ${G}$raw${N}${W} / $t users${N}"
    elif [ "$s" = "ONLINE" ]; then printf "%-16s %-12s ${G}%s${N}\n" "$u" "$t" "$s"
    else printf "%-16s %-12s ${R}%s${N}\n" "$u" "$t" "$s"; fi
  done <<< "$out"
  echo
  echo -e "${D}Traffic = total since Xray started. ONLINE = active connection or data moved in the last 5s.${N}"
}

# ---------- SSH (no systemd: sshd is started directly) ----------
ssh_members() { getent group "$SSH_GROUP" 2>/dev/null | cut -d: -f4 | tr ',' '\n' | sed '/^$/d'; }

start_ssh() {
  have_root || { err "SSH server needs root/sudo."; return 1; }
  [ -x /usr/sbin/sshd ] || apt_install openssh-server || return 1
  $SUDO groupadd -f "$SSH_GROUP"
  $SUDO mkdir -p /run/sshd
  $SUDO ssh-keygen -A >/dev/null 2>&1
  cat > "$SSHCONF" <<EOF
Port $SSH_PORT
ListenAddress $SSH_LISTEN
PidFile $RUN/ssh.pid
HostKey /etc/ssh/ssh_host_ed25519_key
HostKey /etc/ssh/ssh_host_rsa_key
PermitRootLogin no
PasswordAuthentication yes
KbdInteractiveAuthentication no
UsePAM yes
AllowGroups $SSH_GROUP
AllowTcpForwarding yes
X11Forwarding no
PrintMotd no
ClientAliveInterval 60
EOF
  chmod 644 "$SSHCONF"
  if ! $SUDO /usr/sbin/sshd -t -f "$SSHCONF" 2>/tmp/mrvpn_sshd_test.$$; then
    err "sshd config test failed:"; cat /tmp/mrvpn_sshd_test.$$; rm -f /tmp/mrvpn_sshd_test.$$; return 1
  fi
  rm -f /tmp/mrvpn_sshd_test.$$
  want ssh
  stop_svc ssh >/dev/null
  port_open "$SSH_PORT" && { err "Port $SSH_PORT is already in use (set MRVPN_SSH_PORT)."; return 1; }
  : >> "$SLOG"; chmod 644 "$SLOG"
  ( umask 022; $SUDO /usr/sbin/sshd -f "$SSHCONF" -E "$SLOG" )
  local i
  for i in $(seq 1 10); do sleep 1; svc_alive ssh && port_open "$SSH_PORT" && break; done
  if svc_alive ssh && port_open "$SSH_PORT"; then
    ok "SSH running on $SSH_LISTEN:$SSH_PORT (pid $(pid_of ssh)) - group: $SSH_GROUP"
    [ -z "$(ssh_members)" ] && warn "No SSH users yet - add one (option 11); only group members can log in."
    inf "Codespaces does not expose this port publicly. Use: gh codespace ports forward $SSH_PORT:$SSH_PORT"
  else
    err "sshd failed to start:"; tail -n 8 "$SLOG" 2>/dev/null; stop_svc ssh >/dev/null; return 1
  fi
}
stop_ssh() { unwant ssh; stop_svc ssh && ok "SSH stopped." || warn "SSH was not running."; }

ssh_add_user() {
  have_root || { err "Root/sudo required."; return 1; }
  local U="${1:-}" P="${MRVPN_SSH_PASS:-}"
  if [ -z "$U" ]; then read -rp "$(echo -e "${Y}SSH username: ${N}")" U; fi
  valid_name "$U" || { err "Invalid username (A-Z a-z 0-9 . _ - ; max 32)."; return 1; }
  id "$U" >/dev/null 2>&1 && { err "A system user named '$U' already exists - refusing to touch it."; return 1; }
  if [ -z "$P" ]; then
    if [ -t 0 ]; then read -rsp "$(echo -e "${Y}Password: ${N}")" P; echo; else read -r P; fi
  fi
  [ -z "$P" ] && { err "Empty password."; return 1; }
  $SUDO groupadd -f "$SSH_GROUP"
  $SUDO useradd -m -s /bin/false -G "$SSH_GROUP" "$U" && echo "$U:$P" | $SUDO chpasswd \
    && ok "SSH user created: $U (restricted to group $SSH_GROUP)"
}
ssh_del_user() {
  have_root || { err "Root/sudo required."; return 1; }
  local U="${1:-}"
  if [ -z "$U" ]; then ssh_list_users; read -rp "$(echo -e "${Y}SSH user to delete: ${N}")" U; fi
  [ -z "$U" ] && return 1
  ssh_members | grep -qx -- "$U" || { err "'$U' is not a managed SSH user."; return 1; }
  $SUDO pkill -KILL -u "$U" 2>/dev/null
  $SUDO userdel -r "$U" 2>/dev/null && ok "SSH user deleted: $U" || err "userdel failed."
}
ssh_list_users() { echo -e "${B}--- SSH users ---${N}"; ssh_members; }

# ---------- Web panel ----------
start_panel() {
  command -v python3 >/dev/null || { err "python3 is required for the panel."; return 1; }
  [ -f "$PANEL_PY" ] || { err "Missing $PANEL_PY"; return 1; }
  if [ ! -f "$BASE/panel_auth.json" ]; then
    inf "First start: generating a random panel password..."
    python3 "$PANEL_PY" --set-password || return 1
  fi
  want panel
  stop_svc panel >/dev/null
  port_open "$PANEL_PORT" && { err "Port $PANEL_PORT is already in use (set MRVPN_PANEL_PORT)."; return 1; }
  spawn panel "$PLOG" python3 "$PANEL_PY"
  local i
  for i in $(seq 1 10); do sleep 1; svc_alive panel && port_open "$PANEL_PORT" && break; done
  if svc_alive panel && port_open "$PANEL_PORT"; then
    ok "Panel running on $PANEL_HOST:$PANEL_PORT (pid $(pid_of panel))"
    inf "Open the PORTS tab in Codespaces and open port $PANEL_PORT (keep it Private)."
  else err "Panel failed to start:"; tail -n 8 "$PLOG" 2>/dev/null; stop_svc panel >/dev/null; return 1; fi
}
stop_panel() { unwant panel; stop_svc panel && ok "Panel stopped." || warn "Panel was not running."; }
panel_passwd() { python3 "$PANEL_PY" --set-password; }

# ---------- Monitor (detect crashes + auto-restart) ----------
monitor_loop() {
  local iv="${MRVPN_MONITOR_INTERVAL:-15}" bad=0
  ts() { date '+%F %T'; }
  echo "$(ts) monitor started (interval ${iv}s)"
  while true; do
    sleep "$iv"
    if [ -e "$RUN/want.xray" ] && ! svc_alive xray; then
      echo "$(ts) xray is down -> restarting"; start_xray 2>&1 | sed 's/^/    /'
    fi
    if [ -e "$RUN/want.tunnel" ]; then
      if ! svc_alive tunnel; then
        echo "$(ts) tunnel process is down -> restarting"
        start_tunnel 2>&1 | sed 's/^/    /'
        [ "$(svc_state tunnel)" = RUNNING ] && echo "$(ts) new tunnel domain: $(get_host)" || sleep 45
        bad=0
      elif ! tunnel_ready; then
        bad=$((bad+1))
        if [ "$bad" -ge 4 ]; then
          echo "$(ts) tunnel not connected for $((bad*iv))s -> restarting"
          restart_tunnel 2>&1 | sed 's/^/    /'; bad=0
        fi
      else bad=0; fi
    fi
    if [ -e "$RUN/want.panel" ] && ! svc_alive panel; then
      echo "$(ts) panel is down -> restarting"; start_panel 2>&1 | sed 's/^/    /'
    fi
  done
}
start_monitor() {
  want monitor
  stop_svc monitor >/dev/null
  spawn monitor "$MLOG" bash "$SCRIPT_PATH" monitor-loop
  sleep 1
  svc_alive monitor && ok "Monitor running (auto-restart of crashed services)." || { err "Monitor failed to start."; return 1; }
}
stop_monitor() { unwant monitor; stop_svc monitor && ok "Monitor stopped." || warn "Monitor was not running."; }

# ---------- Service state ----------
# RUNNING only when the process is alive AND the service really answers.
svc_state() {
  local s="$1"
  if svc_alive "$s"; then
    case "$s" in
      xray)    port_open "$PORT"       && echo RUNNING || echo NOT_READY;;
      ssh)     port_open "$SSH_PORT"   && echo RUNNING || echo NOT_READY;;
      panel)   port_open "$PANEL_PORT" && echo RUNNING || echo NOT_READY;;
      tunnel)  if ! tunnel_ready; then echo NOT_READY
               elif ! port_open "$PORT"; then echo DEGRADED
               else echo RUNNING; fi;;
      *)       echo RUNNING;;
    esac
  elif [ -e "$RUN/$s.pid" ]; then echo CRASHED
  else echo STOPPED; fi
}
paint() {
  case "$1" in
    RUNNING)   echo -e "${G}RUNNING${N}";;
    NOT_READY) echo -e "${Y}NOT READY${N}";;
    DEGRADED)  echo -e "${Y}DEGRADED (origin down)${N}";;
    CRASHED)   echo -e "${R}CRASHED (exited unexpectedly)${N}";;
    *)         echo -e "${R}STOPPED${N}";;
  esac
}

status() {
  local xs ts ss ps ms H
  xs=$(svc_state xray); ts=$(svc_state tunnel); ss=$(svc_state ssh)
  ps=$(svc_state panel); ms=$(svc_state monitor)
  H=""; [ "$ts" = RUNNING ] && H=$(get_host)
  xray_ok && echo -e " Xray binary : ${G}OK${N}" || echo -e " Xray binary : ${R}MISSING / BROKEN${N}"
  echo -e " Xray        : $(paint "$xs") ${D}127.0.0.1:$PORT${N}"
  echo -e " Tunnel      : $(paint "$ts") ${D}${H}${N}"
  echo -e " SSH         : $(paint "$ss") ${D}($SSH_LISTEN:$SSH_PORT)${N}"
  echo -e " Panel       : $(paint "$ps") ${D}($PANEL_HOST:$PANEL_PORT)${N}"
  echo -e " Monitor     : $(paint "$ms")"
  [ "$xs" = CRASHED ] && echo -e "   ${D}last Xray log: $(tail -n 1 "$XLOG" 2>/dev/null)${N}"
  [ "$ts" = CRASHED ] && echo -e "   ${D}last tunnel log: $(tail -n 1 "$TLOG" 2>/dev/null)${N}"
  return 0
}

status_json() {
  local H=""; [ "$(svc_state tunnel)" = RUNNING ] && H=$(get_host)
  local nu=0; [ -f "$CONF" ] && nu=$(jx clients "$CONF" 2>/dev/null | wc -l)
  jx obj \
    "xray.state=$(svc_state xray)" "xray.pid=$(pid_of xray)" "xray.port=$PORT" \
    "xray.binary=$(xray_ok && echo true || echo false)" \
    "tunnel.state=$(svc_state tunnel)" "tunnel.pid=$(pid_of tunnel)" "tunnel.host=$H" \
    "ssh.state=$(svc_state ssh)" "ssh.port=$SSH_PORT" \
    "panel.state=$(svc_state panel)" "monitor.state=$(svc_state monitor)" "users=$nu"
}

# ---------- Service actions ----------
svc_action() { # ACTION NAME
  local a="${1:-}" s="${2:-}"
  case "$s" in
    all)
      case "$a" in
        start)   start_xray && start_tunnel;;
        stop)    stop_tunnel; stop_xray;;
        restart) stop_tunnel; start_xray && start_tunnel;;
        *) err "Unknown action: $a"; return 1;;
      esac;;
    xray|tunnel|ssh|panel|monitor)
      case "$a" in
        start)   "start_$s";;
        stop)    "stop_$s";;
        restart) if [ "$s" = tunnel ]; then restart_tunnel; else "start_$s"; fi;;
        *) err "Unknown action: $a"; return 1;;
      esac;;
    *) err "Unknown service: $s"; return 1;;
  esac
}

quick_start() {
  start_xray || return 1
  start_tunnel || return 1
  start_monitor
  echo
  show_links
}

autostart() { # restore what was running before the Codespace stopped
  local s did=0
  for s in xray tunnel ssh panel monitor; do
    [ -e "$RUN/want.$s" ] || continue
    did=1; echo "$(date '+%F %T') autostart: $s"
    case "$s" in
      xray) start_xray;; tunnel) start_tunnel;; ssh) start_ssh;;
      panel) start_panel;; monitor) start_monitor;;
    esac
  done
  [ $did -eq 0 ] && echo "autostart: nothing to restore"
  return 0
}

# ---------- Logs ----------
log_file() {
  case "$1" in
    xray) echo "$XLOG";; tunnel) echo "$TLOG";; ssh) echo "$SLOG";;
    panel) echo "$PLOG";; monitor) echo "$MLOG";; *) return 1;;
  esac
}
show_logs() { # NAME [N] [errors]
  local f; f=$(log_file "${1:-xray}") || { err "Unknown log: ${1:-}"; return 1; }
  local n="${2:-40}"
  [ -f "$f" ] || { warn "No log yet: $f"; return 0; }
  echo -e "${B}--- $f (last $n lines) ---${N}"
  if [ "${3:-}" = errors ]; then grep -iE 'error|fail|fatal|panic|refused|denied|ERR' "$f" | tail -n "$n"
  else tail -n "$n" "$f"; fi
}
logs_menu() {
  local c
  echo " 1) Xray   2) Tunnel   3) SSH   4) Panel   5) Monitor   6) All errors"
  read -rp "$(echo -e "${Y}Choose: ${N}")" c
  case $c in
    1) show_logs xray 60;; 2) show_logs tunnel 60;; 3) show_logs ssh 60;;
    4) show_logs panel 60;; 5) show_logs monitor 60;;
    6) for s in xray tunnel ssh panel monitor; do show_logs "$s" 15 errors; done;;
  esac
}

# ---------- Config tools ----------
config_cmd() {
  case "${1:-show}" in
    show)    [ -f "$CONF" ] && cat "$CONF" || warn "No config yet.";;
    test)    xray_ok || { err "Xray not installed."; return 1; }
             "$XRAY" run -test -c "$CONF" && ok "Config is valid.";;
    backup)  mkdir -p "$BASE/backups"; cp "$CONF" "$BASE/backups/config-manual-$(date +%Y%m%d-%H%M%S).json" && ok "Backup saved in $BASE/backups";;
    restore) local f; f=$(jx restore "$CONF") && ok "Restored $f (restart Xray to apply)." || err "No backup to restore.";;
    port)    [ -n "${2:-}" ] || { err "Usage: config port N"; return 1; }
             jx set-port "$CONF" "$2" && ok "Port set to $2 (restart Xray and the tunnel)." || err "Invalid port.";;
    *)       echo "config show|test|backup|restore|port N";;
  esac
}

# ---------- Diagnostics ----------
chk() { local label="$1"; shift; if "$@" >/dev/null 2>&1; then echo -e " ${G}[PASS]${N} $label"; else echo -e " ${R}[FAIL]${N} $label"; fi; }
diagnose() {
  echo -e "${B}=== MR VPN CLOUD diagnostics ===${N}"
  echo " Env: $ENV  arch: $(uname -m)  user: $(id -un)  codespace: ${CODESPACE_NAME:-n/a}"
  echo -e "${B}-- Tools --${N}"
  for t in curl unzip python3 flock timeout; do chk "$t installed" command -v "$t"; done
  chk "Xray binary runs" xray_ok
  chk "cloudflared binary runs" bash -c "$(declare -f cf_bin); BIN='$BIN'; \"\$(cf_bin)\" --version"
  [ -x /usr/sbin/sshd ] && chk "sshd installed" true || chk "sshd installed" false
  echo -e "${B}-- Xray --${N}"
  [ -f "$CONF" ] && chk "config.json is valid JSON" jx valid "$CONF"
  xray_ok && [ -f "$CONF" ] && chk "Xray accepts config (run -test)" "$XRAY" run -test -c "$CONF"
  echo " state: $(svc_state xray)   pid: $(pid_of xray || echo -)"
  chk "TCP 127.0.0.1:$PORT answers" port_open "$PORT"
  local c; c=$(ws_probe); echo " WebSocket upgrade on $WSPATH -> HTTP ${c:-none} (101 expected)"
  echo -e "${B}-- Tunnel --${N}"
  echo " state: $(svc_state tunnel)   pid: $(pid_of tunnel || echo -)"
  chk "internet: DNS api.trycloudflare.com" getent hosts api.trycloudflare.com
  chk "internet: HTTPS to cloudflare.com" curl -sS -m 6 -o /dev/null https://www.cloudflare.com
  chk "outbound TCP 7844 (tunnel edge)" timeout 5 bash -c 'exec 3<>/dev/tcp/region1.v2.argotunnel.com/7844'
  if svc_alive tunnel; then
    chk "tunnel has a registered edge connection" tunnel_ready
    local H; H=$(get_host)
    if [ -n "$H" ]; then
      echo " domain: $H"
      c=$(tunnel_public_code "$H")
      if [ "$c" = 101 ] || [ "$c" = 400 ] || [ "$c" = 426 ]; then echo -e " ${G}[PASS]${N} public check via https://$H$WSPATH -> HTTP $c"
      else echo -e " ${R}[FAIL]${N} public check via https://$H$WSPATH -> HTTP ${c:-none} (NOT verified reachable)"; fi
    fi
  else echo " tunnel process is not running"; fi
  echo -e "${B}-- SSH --${N}"
  echo " state: $(svc_state ssh)  listen: $SSH_LISTEN:$SSH_PORT  users: $(ssh_members | wc -l)"
  echo -e "${B}-- Codespaces network notes --${N}"
  echo " Xray   : 127.0.0.1:$PORT  private (reached only through the Cloudflare tunnel)"
  echo " Panel  : $PANEL_HOST:$PANEL_PORT  reached through Codespaces port forwarding (private)"
  echo " SSH    : $SSH_LISTEN:$SSH_PORT  NOT public; use 'gh codespace ports forward'"
  command -v gh >/dev/null && [ -n "${CODESPACE_NAME:-}" ] && { echo " Forwarded ports:"; gh codespace ports -c "$CODESPACE_NAME" 2>&1 | sed 's/^/   /' | head -n 12; }
  echo -e "${B}-- Recent errors --${N}"
  local s; for s in xray tunnel; do show_logs "$s" 5 errors; done
}

# ---------- JSON API (used by the web panel) ----------
api_wrap() { local out rc; out=$("$@" 2>&1); rc=$?; printf '%s' "$out" | jx wrap "$rc"; }
api_cmd() {
  local c="${1:-}"; shift || true
  case "$c" in
    status)   status_json;;
    users)    local rows
              if rows=$(collect_users "${MRVPN_SAMPLE:-3}" 2>/dev/null); then printf '%s\n' "$rows" | jx users-from-stats
              else jx users-from-conf "$CONF"; fi;;
    links)    local H
              if [ "$(svc_state tunnel)" = RUNNING ] && H=$(get_host) && [ -n "$H" ]; then
                jx clients "$CONF" | while read -r N_ U_; do printf '%s\t%s\n' "$N_" "$(make_link "$U_" "$N_" "$H")"; done | jx links "$H"
              else echo "Tunnel is not RUNNING" | jx wrap 1; fi;;
    user-add) api_wrap add_user "${1:-}";;
    user-del) api_wrap del_user "${1:-}";;
    svc)      api_wrap svc_action "${1:-}" "${2:-}";;
    *) echo "unknown api command" | jx wrap 1;;
  esac
}

# ---------- Help / CLI ----------
usage() {
  cat <<'EOF'
MR VPN CLOUD SERVER - usage: bash mrvpn-cloud.sh [command]

  (no command)            interactive menu
  install                 install packages + cloudflared + Xray
  update                  re-download Xray and cloudflared
  start | stop | restart  Xray + Cloudflare tunnel (+ monitor on start)
  quick                   Xray + tunnel + monitor + print links
  status                  service states (RUNNING only if really answering)
  xray|tunnel|ssh|panel|monitor  start|stop|restart
  user add|del|list [NAME]       VLESS users
  ssh-user add|del|list [NAME]   SSH users (password via prompt or $MRVPN_SSH_PASS)
  links                   VLESS links for all users
  users                   connected users + traffic
  logs [xray|tunnel|ssh|panel|monitor] [N]
  config show|test|backup|restore|port N
  diagnose                connectivity + process diagnostics
  panel-passwd            set/reset the web panel password
  autostart               restore services that were running (used on Codespace start)
EOF
}

cli() {
  local c="${1:-}"; shift || true
  case "$c" in
    install)  install_all;;
    update)   update_all;;
    start)    svc_action start all && start_monitor;;
    stop)     stop_monitor; svc_action stop all;;
    restart)  svc_action restart all;;
    quick)    quick_start;;
    status)   status;;
    xray|tunnel|ssh|panel|monitor) svc_action "${1:-}" "$c";;
    user)     case "${1:-list}" in add) add_user "${2:-}";; del) del_user "${2:-}";; list) list_users;; *) usage;; esac;;
    ssh-user) case "${1:-list}" in add) ssh_add_user "${2:-}";; del) ssh_del_user "${2:-}";; list) ssh_list_users;; *) usage;; esac;;
    links)    show_links;;
    users)    connected_users;;
    logs)     show_logs "${1:-xray}" "${2:-40}";;
    config)   config_cmd "$@";;
    diagnose) diagnose;;
    panel-passwd) panel_passwd;;
    autostart) autostart;;
    monitor-loop) monitor_loop;;
    api)      api_cmd "$@";;
    help|-h|--help) usage;;
    *) err "Unknown command: $c"; usage; return 1;;
  esac
}

# ---------- Menu ----------
menu() {
  local CH X
  while true; do
    banner
    status
    echo
    echo -e "${B}=============== MENU ===============${N}"
    echo -e " ${G}1${N})  Install packages + Xray + cloudflared"
    echo -e " ${G}2${N})  ${W}Quick start${N} (Xray + Tunnel + monitor + links)"
    echo -e " ${G}3${N})  Start / Restart Xray"
    echo -e " ${G}4${N})  Stop Xray"
    echo -e " ${G}5${N})  Start Cloudflare Tunnel"
    echo -e " ${G}6${N})  Stop Tunnel"
    echo -e " ${G}7${N})  Add V2Ray user"
    echo -e " ${G}8${N})  Delete V2Ray user"
    echo -e " ${G}9${N})  Show V2Ray links"
    echo -e " ${G}10${N}) Start SSH"
    echo -e " ${G}11${N}) Add SSH user"
    echo -e " ${G}12${N}) ${W}Connected users + traffic${N}"
    echo -e " ${G}13${N}) Restart Tunnel (new domain)"
    echo -e " ${G}14${N}) Stop SSH"
    echo -e " ${G}15${N}) Delete SSH user / list SSH users"
    echo -e " ${G}16${N}) Start web panel"
    echo -e " ${G}17${N}) Stop web panel / reset panel password"
    echo -e " ${G}18${N}) Logs"
    echo -e " ${G}19${N}) Diagnose"
    echo -e " ${G}20${N}) Config tools (show/test/backup/restore)"
    echo -e " ${G}21${N}) Start monitor / Stop monitor"
    echo -e " ${G}22${N}) Restart everything / Stop everything"
    echo -e " ${G}23${N}) Update Xray + cloudflared"
    echo -e " ${R}0${N})  Exit"
    echo -e "${B}====================================${N}"
    read -rp "$(echo -e "${Y}Choose: ${N}")" CH
    echo
    case $CH in
      1)  install_all; pause;;
      2)  quick_start; pause;;
      3)  start_xray; pause;;
      4)  stop_xray; pause;;
      5)  start_tunnel; pause;;
      6)  stop_tunnel; pause;;
      7)  add_user; pause;;
      8)  del_user; pause;;
      9)  show_links; pause;;
      10) start_ssh; pause;;
      11) ssh_add_user; pause;;
      12) connected_users; pause;;
      13) restart_tunnel; pause;;
      14) stop_ssh; pause;;
      15) read -rp "$(echo -e "${Y}d = delete, l = list: ${N}")" X; [ "$X" = d ] && ssh_del_user || ssh_list_users; pause;;
      16) start_panel; pause;;
      17) read -rp "$(echo -e "${Y}s = stop panel, p = reset password: ${N}")" X; [ "$X" = p ] && panel_passwd || stop_panel; pause;;
      18) logs_menu; pause;;
      19) diagnose; pause;;
      20) read -rp "$(echo -e "${Y}show / test / backup / restore: ${N}")" X; config_cmd $X; pause;;
      21) read -rp "$(echo -e "${Y}start / stop: ${N}")" X; [ "$X" = stop ] && stop_monitor || start_monitor; pause;;
      22) read -rp "$(echo -e "${Y}restart / stop: ${N}")" X; if [ "$X" = stop ]; then stop_monitor; svc_action stop all; else svc_action restart all && start_monitor; fi; pause;;
      23) update_all; pause;;
      0)  echo -e "${C}Bye - MR VPN CLOUD SERVER${N}"; exit 0;;
      *)  err "Invalid option"; sleep 1;;
    esac
  done
}

if [ $# -gt 0 ]; then cli "$@"; else menu; fi
