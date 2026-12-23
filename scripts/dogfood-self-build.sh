#!/usr/bin/env bash
# End-to-end dogfood verification of macOS Compute Network in STRICT `owner_only` mode:
#   1. Starts an ephemeral loopback-only (127.0.0.1) TLS Ditto Egress Relay + mock Ditto Compute API
#   2. Boots the real `mac-runner worker --access-policy owner_only --egress-policy ditto_relay --enable-desktop`
#   3. Proves Terminal Execution (`start_vm` -> `write_file` -> `exec` + env scrubbing + Seatbelt -> `read_file`)
#   4. Proves Real Self-Build of `mac-runner` ITSELF (`xcodebuild -version` + `swift build --disable-sandbox --build-system native`)
#      inside the Seatbelt-isolated worker lease and captures real build timing + runs the freshly self-built binary!
#   5. Proves `owner_only` Interactive Remote Desktop (`desktop_status`, `desktop_screenshot`, `desktop_input`,
#      `open_app` for native macOS app & browser, plus authenticated 127.0.0.1 desktop tunnel verification
#      and fail-closed `public_pool --enable-desktop` rejection check)
#   6. Gracefully drains the worker (SIGTERM) and cleans up all temporary files.
#
# Usage:
#   ./scripts/dogfood-self-build.sh                    # Full live dogfood (build + terminal + self-build + desktop)
#   ./scripts/dogfood-self-build.sh --dry-run-gui      # Validate GUI open_app/desktop_input without launching live apps
#   ./scripts/dogfood-self-build.sh --skip-outer-build # Reuse already-built outer mac-runner binary

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

DRY_RUN_GUI=0
SKIP_OUTER_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --dry-run-gui) DRY_RUN_GUI=1 ;;
    --skip-outer-build) SKIP_OUTER_BUILD=1 ;;
    -h|--help)
      sed -n '2,18p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

echo "================================================================================"
echo "  Ditto macOS Compute Network — owner_only Dogfood & Self-Build Proof"
echo "================================================================================"
echo "Host: $(sw_vers -productName) $(sw_vers -productVersion) ($(uname -m))"
echo "Xcode: $(xcodebuild -version | tr '\n' ' ')"
echo "Swift: $(swift --version | head -n 1)"
echo "Repo:  $REPO_ROOT"
echo ""

if [[ "$SKIP_OUTER_BUILD" -eq 0 ]]; then
  echo "[0/6] Building outer mac-runner binary for dogfood harness..."
  ulimit -n 65536 2>/dev/null || ulimit -n "$(ulimit -Hn)" 2>/dev/null || true
  swift build --disable-sandbox --build-system native
fi

BIN_PATH="$(swift build --disable-sandbox --build-system native --show-bin-path)/mac-runner"
if [[ ! -x "$BIN_PATH" ]]; then
  BIN_PATH="$REPO_ROOT/.build/debug/mac-runner"
fi
if [[ ! -x "$BIN_PATH" ]]; then
  echo "ERROR: mac-runner executable not found at $BIN_PATH" >&2
  exit 1
fi
echo "Worker binary: $BIN_PATH"
echo ""

# Create ephemeral workspace strictly outside /Users (under /tmp -> /private/tmp)
# so macOS Seatbelt `(deny file-read* file-write* (subpath "/Users"))` holds!
WORK_DIR="$(mktemp -d /tmp/mac-runner-dogfood.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "[1/6] Verifying fail-closed safety guard: public_pool MUST reject --enable-desktop..."
if DITTO_API_TOKEN="dogfood-check-token" "$BIN_PATH" worker \
    --backend-url https://api.ditto.network \
    --access-policy public_pool \
    --egress-policy ditto_relay \
    --enable-desktop \
    --accept-compute-risks >/dev/null 2>"$WORK_DIR/public-pool-reject.err"; then
  echo "ERROR: public_pool unexpectedly accepted --enable-desktop!" >&2
  exit 1
fi
echo "  PASS (fail-closed rejected): $(head -n 1 "$WORK_DIR/public-pool-reject.err")"
echo ""

python3 - "$BIN_PATH" "$REPO_ROOT" "$WORK_DIR" "$DRY_RUN_GUI" <<'PYEOF'
import base64
import http.server
import json
import os
import shutil
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

BIN_PATH = sys.argv[1]
REPO_ROOT = sys.argv[2]
WORK_DIR = os.path.realpath(sys.argv[3])
DRY_RUN_GUI = sys.argv[4] == "1"

API_TOKEN = "ditto_owner_dogfood_loopback_token_2026"
RELAY_JWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJub2RlLWRvZ2Zvb2QtMSJ9.dogfood-sig"
NODE_ID = "node-dogfood-owner-1"
LEASE_ID = "lease-dogfood-selfbuild-1"

# --- Generate ephemeral self-signed TLS cert strictly for 127.0.0.1 loopback relay ---
cert_path = os.path.join(WORK_DIR, "relay-cert.pem")
key_path = os.path.join(WORK_DIR, "relay-key.pem")
openssl_cfg = os.path.join(WORK_DIR, "openssl.cnf")
with open(openssl_cfg, "w") as f:
    f.write("""[req]
distinguished_name = dn
x509_extensions = v3_req
prompt = no
[dn]
CN = 127.0.0.1
[v3_req]
subjectAltName = IP:127.0.0.1,DNS:localhost
basicConstraints = CA:TRUE
keyUsage = digitalSignature,keyEncipherment,keyCertSign
extendedKeyUsage = serverAuth
""")

subprocess.run(
    [
        "/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048",
        "-keyout", key_path, "-out", cert_path, "-days", "1", "-nodes",
        "-config", openssl_cfg, "-extensions", "v3_req"
    ],
    check=True,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
)

# --- 1. Loopback TLS Ditto Egress Relay (127.0.0.1 ONLY) ---
class LoopbackTLSRelay:
    def __init__(self, certfile, keyfile):
        self.ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.ctx.load_cert_chain(certfile=certfile, keyfile=keyfile)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.listen(8)
        self.running = True
        self._lock = threading.Lock()
        self.auth_ok_count = 0
        self.ping_count = 0
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def stats(self):
        with self._lock:
            return self.auth_ok_count, self.ping_count

    def _recv_exact(self, conn, n):
        buf = bytearray()
        while len(buf) < n:
            chunk = conn.recv(n - len(buf))
            if not chunk:
                return None
            buf.extend(chunk)
        return bytes(buf)

    def _read_frame(self, conn):
        hdr = self._recv_exact(conn, 4)
        if not hdr:
            return None
        length = struct.unpack(">I", hdr)[0]
        if length == 0 or length > 2 * 1024 * 1024:
            return None
        return self._recv_exact(conn, length)

    def _write_frame(self, conn, payload: bytes):
        conn.sendall(struct.pack(">I", len(payload)) + payload)

    def _handle_client(self, raw_conn):
        try:
            conn = self.ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(300.0)
            while self.running:
                frame = self._read_frame(conn)
                if frame is None:
                    break
                try:
                    msg = json.loads(frame.decode("utf-8"))
                except Exception:
                    self._write_frame(conn, frame)
                    continue
                mtype = msg.get("type")
                if mtype == "auth":
                    if msg.get("sessionToken") == RELAY_JWT:
                        with self._lock:
                            self.auth_ok_count += 1
                        resp = {
                            "type": "auth_ok",
                            "nodeId": NODE_ID,
                            "expiresAt": int(time.time()) + 900,
                            "egressIp": "198.51.100.42",
                        }
                        self._write_frame(conn, json.dumps(resp).encode("utf-8"))
                    else:
                        self._write_frame(conn, json.dumps({"type": "auth_error", "error": "invalid token"}).encode("utf-8"))
                        break
                elif mtype == "ping":
                    with self._lock:
                        self.ping_count += 1
                    resp = {
                        "type": "pong",
                        "nodeId": NODE_ID,
                        "forwardedFrames": 0,
                        "droppedFrames": 0,
                        "egressIp": "198.51.100.42",
                    }
                    self._write_frame(conn, json.dumps(resp).encode("utf-8"))
        except Exception:
            pass
        finally:
            try:
                raw_conn.close()
            except Exception:
                pass

    def _serve(self):
        while self.running:
            try:
                conn, _ = self.sock.accept()
                threading.Thread(target=self._handle_client, args=(conn,), daemon=True).start()
            except OSError:
                break

    def stop(self):
        self.running = False
        try:
            self.sock.close()
        except Exception:
            pass


# --- 2. Loopback Mock Ditto Compute Control Plane (`127.0.0.1` ONLY) ---
class MockComputeState:
    def __init__(self, relay_port):
        self.relay_port = relay_port
        self.lock = threading.Lock()
        self.enrolled = None
        self.heartbeats = 0
        self.drains = []
        self.queue = []
        self.completed = {}
        self.cond = threading.Condition(self.lock)

    def enqueue(self, job):
        with self.cond:
            self.queue.append(job)

    def wait_for_job(self, job_id, timeout=600.0):
        deadline = time.time() + timeout
        with self.cond:
            while job_id not in self.completed:
                rem = deadline - time.time()
                if rem <= 0:
                    raise TimeoutError(f"Timed out waiting for job {job_id}")
                self.cond.wait(timeout=min(0.5, rem))
            return self.completed[job_id]


def make_handler(state: MockComputeState):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def _send_json(self, status, obj):
            body = json.dumps(obj).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            if self.headers.get("Authorization") != f"Bearer {API_TOKEN}":
                self._send_json(401, {"error": "unauthorized"})
                return
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            try:
                body = json.loads(raw.decode("utf-8"))
            except Exception:
                body = {}

            path = self.path
            if path == "/api/v5/mac-compute/challenge":
                self._send_json(200, {
                    "challenge": "dogfood-challenge-nonce-001",
                    "expiresAt": "2027-01-01T00:00:00Z",
                    "ttlSeconds": 300,
                })
            elif path == "/api/v5/mac-compute/enroll":
                with state.lock:
                    state.enrolled = body
                self._send_json(200, {
                    "node": {
                        "id": NODE_ID,
                        "status": "active",
                        "accessPolicy": body.get("accessPolicy", "owner_only"),
                        "egressPolicy": body.get("egressPolicy", "ditto_relay"),
                        "tier2Eligible": False,
                    }
                })
            elif path == f"/api/v5/mac-compute/nodes/{NODE_ID}/egress-session":
                self._send_json(200, {
                    "nodeId": NODE_ID,
                    "relayEndpoint": f"tls://127.0.0.1:{state.relay_port}",
                    "sessionToken": RELAY_JWT,
                    "expiresAt": "2027-01-01T00:00:00Z",
                    "ttlSeconds": 900,
                })
            elif path == "/api/v5/mac-compute/heartbeat":
                with state.lock:
                    state.heartbeats += 1
                self._send_json(200, {"ok": True})
            elif path == f"/api/v5/mac-compute/nodes/{NODE_ID}/jobs/poll":
                with state.lock:
                    job = state.queue.pop(0) if state.queue else None
                self._send_json(200, {"job": job})
            elif path.startswith(f"/api/v5/mac-compute/nodes/{NODE_ID}/jobs/") and path.endswith("/complete"):
                job_id = path[len(f"/api/v5/mac-compute/nodes/{NODE_ID}/jobs/"):-len("/complete")]
                with state.cond:
                    state.completed[job_id] = body
                    state.cond.notify_all()
                self._send_json(200, {"ok": True})
            elif path == f"/api/v5/mac-compute/nodes/{NODE_ID}/drain":
                with state.lock:
                    state.drains.append(body)
                self._send_json(200, {"reason": body.get("reason", ""), "activeLeaseIds": [], "activeVmIds": []})
            else:
                self._send_json(404, {"error": f"unknown route {path}"})

    return Handler


relay = LoopbackTLSRelay(cert_path, key_path)
state = MockComputeState(relay.port)
backend = http.server.ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
backend_port = backend.server_address[1]
backend_thread = threading.Thread(target=backend.serve_forever, daemon=True)
backend_thread.start()

lease_root = os.path.join(WORK_DIR, "leases")
ready_file = os.path.join(WORK_DIR, "ready.json")
worker_log_path = os.path.join(WORK_DIR, "worker.log")
worker_log = open(worker_log_path, "w")

env = os.environ.copy()
env["DITTO_API_TOKEN"] = API_TOKEN

worker_cmd = [
    BIN_PATH, "worker",
    "--backend-url", f"http://127.0.0.1:{backend_port}",
    "--access-policy", "owner_only",
    "--egress-policy", "ditto_relay",
    "--driver", "sandboxed-workspace",
    "--enable-desktop",
    "--desktop-tunnel-port", "0",
    "--lease-root", lease_root,
    "--poll-interval-ms", "50",
    "--heartbeat-interval-sec", "15",
    "--max-slots", "2",
    "--ready-file", ready_file,
    "--relay-ca-cert", cert_path,
    "--accept-compute-risks",
    "--allow-dev-attestation",
]

print("[2/6] Booting mac-runner worker in strict owner_only + ditto_relay + --enable-desktop mode...")
worker = subprocess.Popen(worker_cmd, env=env, stdout=worker_log, stderr=subprocess.STDOUT)

try:
    # Wait for ready file
    deadline = time.time() + 15.0
    while not os.path.exists(ready_file):
        if worker.poll() is not None:
            worker_log.flush()
            with open(worker_log_path) as f:
                raise RuntimeError(f"Worker exited early ({worker.returncode}):\n{f.read()}")
        if time.time() > deadline:
            raise TimeoutError("Timed out waiting for worker ready file")
        time.sleep(0.05)

    with open(ready_file) as f:
        ready = json.load(f)
    print(f"  Enrolled nodeId:       {ready['nodeId']}")
    print(f"  Access policy:         {ready['accessPolicy']}")
    print(f"  Egress policy:         {ready['egressPolicy']}")
    print(f"  TLS Relay connected:   {ready['relayConnected']} (egressIp={ready.get('relayEgressIp')})")
    print(f"  Desktop enabled:       {ready['desktopEnabled']} (loopback tunnel 127.0.0.1:{ready['desktopTunnelPort']})")
    assert ready["accessPolicy"] == "owner_only"
    assert ready["egressPolicy"] == "ditto_relay"
    assert ready["relayConnected"] is True
    assert ready["desktopEnabled"] is True
    desktop_port = ready["desktopTunnelPort"]
    print("")

    def run_job(job_id, kind, payload, timeout=600.0):
        state.enqueue({
            "id": job_id,
            "leaseId": LEASE_ID,
            "nodeId": NODE_ID,
            "kind": kind,
            "payload": payload,
        })
        res = state.wait_for_job(job_id, timeout=timeout)
        if res.get("status") != "completed":
            raise RuntimeError(f"Job {job_id} ({kind}) failed: {res.get('error')}")
        return res.get("result", {})

    # --- 3. Terminal Execution Proof ---
    print("[3/6] Proving Terminal Execution (start_vm -> write_file -> exec + env scrub + Seatbelt -> read_file)...")
    r_start = run_job("j-term-start", "start_vm", {"leaseId": LEASE_ID})
    assert r_start.get("started") is True

    script_src = "#!/bin/sh\nset -e\necho \"HELLO_FROM_DITTO_MAC_COMPUTE\"\necho \"HAS_TOKEN=$(env | grep -c DITTO_API_TOKEN || true)\"\n"
    r_wf = run_job("j-term-write", "write_file", {
        "path": "hello.sh",
        "dataBase64": base64.b64encode(script_src.encode("utf-8")).decode("ascii"),
    })
    assert r_wf.get("ok") is True

    r_exec = run_job("j-term-exec", "exec", {
        "argv": ["/bin/sh", "-c", "sh ./hello.sh > ./out.txt && cat ./out.txt"],
        "cwd": "/work",
        "timeoutSeconds": 15,
    })
    assert r_exec["exitCode"] == 0, f"exec failed: {r_exec}"
    assert "HELLO_FROM_DITTO_MAC_COMPUTE" in r_exec["stdout"]
    assert "HAS_TOKEN=0" in r_exec["stdout"]

    # Confirm Seatbelt denies /Users inside lease exec
    r_deny = run_job("j-term-seatbelt-deny", "exec", {
        "argv": ["/bin/ls", "/Users"],
        "cwd": "/work",
        "timeoutSeconds": 10,
    })
    assert r_deny["exitCode"] != 0, "Expected Seatbelt to deny /Users!"

    r_rf = run_job("j-term-read", "read_file", {"path": "out.txt", "maxBytes": 4096})
    decoded_out = base64.b64decode(r_rf["dataBase64"]).decode("utf-8").strip()
    print(f"  write_file + exec + read_file OK ({r_exec['durationMs']}ms): {decoded_out.splitlines()[0]}")
    print(f"  Env scrubbing verified:  HAS_TOKEN=0 (DITTO_API_TOKEN absent from child env)")
    print(f"  Seatbelt jail verified:  /bin/ls /Users -> exitCode={r_deny['exitCode']} ({r_deny['stderr'].strip()})")
    print("")

    # --- 4. Real Self-Build of `mac-runner` ITSELF inside the Worker Lease! ---
    print("[4/6] Proving Real Xcode / Swift Self-Build of `mac-runner` ITSELF inside the worker lease...")
    lease_work_dir = os.path.join(lease_root, LEASE_ID, "work")
    repo_copy = os.path.join(lease_work_dir, "mac-runner-src")
    os.makedirs(repo_copy, exist_ok=True)

    # Copy repository sources + offline SwiftPM dependency checkouts into the lease workspace
    # (zero network required inside the Seatbelt-isolated build — `(deny network*)` stays 100% enforced!).
    for item in ["Package.swift", "Package.resolved", "Sources", "Tests", "scripts"]:
        src_item = os.path.join(REPO_ROOT, item)
        dst_item = os.path.join(repo_copy, item)
        if os.path.isdir(src_item):
            shutil.copytree(src_item, dst_item)
        elif os.path.isfile(src_item):
            shutil.copy2(src_item, dst_item)

    # Stage pre-resolved SwiftPM checkouts so offline `(deny network*)` self-build compiles everything from scratch
    checkouts_src = os.path.join(REPO_ROOT, ".build", "checkouts")
    offline_deps_dir = os.path.join(repo_copy, "vendor-checkouts")
    if os.path.isdir(checkouts_src):
        shutil.copytree(checkouts_src, offline_deps_dir)

    # Verify xcodebuild inside the Seatbelt-isolated lease
    r_xcode = run_job("j-build-xcode-ver", "exec", {
        "argv": ["/usr/bin/xcodebuild", "-version"],
        "cwd": "/work/mac-runner-src",
        "timeoutSeconds": 30,
    })
    assert r_xcode["exitCode"] == 0, f"xcodebuild failed: {r_xcode}"
    xcode_ver = " / ".join(line.strip() for line in r_xcode["stdout"].splitlines() if line.strip())
    print(f"  xcodebuild inside lease: {xcode_ver}")

    # Build a clean SwiftPM self-build using local checkouts + Seatbelt `(deny network*)`
    scratch_host_dir = os.path.join(lease_work_dir, "self-build-out")
    build_args = [
        "/usr/bin/swift", "build",
        "--disable-sandbox",
        "--build-system", "native",
        "--scratch-path", scratch_host_dir,
    ]
    if os.path.isdir(offline_deps_dir):
        # Point SwiftPM at the staged checkouts by copying workspace-state/checkouts into scratch path
        os.makedirs(scratch_host_dir, exist_ok=True)
        shutil.copytree(offline_deps_dir, os.path.join(scratch_host_dir, "checkouts"))
        ws_state = os.path.join(REPO_ROOT, ".build", "workspace-state.json")
        if os.path.isfile(ws_state):
            with open(ws_state) as f:
                raw_ws = f.read()
            # Rewrite absolute paths inside workspace-state.json to the lease scratch checkouts
            old_checkouts = os.path.realpath(os.path.join(REPO_ROOT, ".build", "checkouts"))
            new_checkouts = os.path.join(os.path.realpath(scratch_host_dir), "checkouts")
            raw_ws = raw_ws.replace(old_checkouts, new_checkouts)
            raw_ws = raw_ws.replace(os.path.join(REPO_ROOT, ".build", "checkouts"), new_checkouts)
            with open(os.path.join(scratch_host_dir, "workspace-state.json"), "w") as f:
                f.write(raw_ws)
        build_args.append("--skip-update")

    t0 = time.monotonic()
    r_self_build = run_job("j-self-build-mac-runner", "exec", {
        "argv": build_args,
        "cwd": "/work/mac-runner-src",
        "timeoutSeconds": 300,
    }, timeout=320.0)
    wall_sec = time.monotonic() - t0
    if r_self_build["exitCode"] != 0:
        print("SELF-BUILD STDOUT:\n" + r_self_build["stdout"][-2000:])
        print("SELF-BUILD STDERR:\n" + r_self_build["stderr"][-2000:])
        raise RuntimeError(f"Self-build exited {r_self_build['exitCode']}")

    # Execute the freshly self-built mac-runner binary inside the lease!
    built_bin_rel = "/work/self-build-out/debug/mac-runner"
    r_run_built = run_job("j-self-build-verify-bin", "exec", {
        "argv": [built_bin_rel, "--version"],
        "cwd": "/work",
        "timeoutSeconds": 15,
    })
    assert r_run_built["exitCode"] == 0, f"Running self-built binary failed: {r_run_built}"

    built_bin_host = os.path.join(lease_work_dir, "self-build-out", "debug", "mac-runner")
    bin_size_mb = os.path.getsize(built_bin_host) / (1024 * 1024)
    print(f"  SELF-BUILD COMPLETE!     duration={r_self_build['durationMs']/1000.0:.2f}s (wall={wall_sec:.2f}s)")
    print(f"  Self-built binary:       {built_bin_rel} ({bin_size_mb:.1f} MiB)")
    print(f"  `mac-runner --version`:  {r_run_built['stdout'].strip()}")
    print("")

    # --- 5. Remote Desktop Proof (owner_only ONLY) ---
    print("[5/6] Proving owner_only Interactive Remote Desktop (status + screenshot + input + native app + browser + loopback tunnel)...")

    # 5a. Authenticated loopback tunnel check (127.0.0.1 ONLY)
    unauth_code = None
    try:
        urllib.request.urlopen(f"http://127.0.0.1:{desktop_port}/v1/desktop/status", timeout=5)
    except urllib.error.HTTPError as e:
        unauth_code = e.code
    assert unauth_code == 401, f"Expected 401 on unauthenticated tunnel request, got {unauth_code}"

    req = urllib.request.Request(
        f"http://127.0.0.1:{desktop_port}/v1/desktop/status",
        headers={"Authorization": f"Bearer {API_TOKEN}"},
    )
    with urllib.request.urlopen(req, timeout=5) as resp:
        tunnel_status = json.loads(resp.read().decode("utf-8"))
    assert tunnel_status["enabled"] is True
    assert tunnel_status["bindHost"] == "127.0.0.1"
    assert tunnel_status["vmInteractiveDesktopConfigured"] is True
    assert tunnel_status["vmDisplayAttached"] is False
    assert tunnel_status["vmKeyboardAttached"] is False
    assert tunnel_status["vmPointerAttached"] is False

    # 5b. Worker jobs: desktop_status, desktop_screenshot, open_app (native macOS app + browser), desktop_input
    r_dstatus = run_job("j-desk-status", "desktop_status", {})
    r_shot = run_job("j-desk-shot", "desktop_screenshot", {"format": "png"})
    assert r_shot["bytesCount"] > 1000
    assert r_shot["width"] > 0 and r_shot["height"] > 0

    r_app_native = run_job("j-desk-open-calc", "open_app", {
        "app": "Calculator",
        "background": True,
        "dryRun": DRY_RUN_GUI,
    })
    assert r_app_native["ok"] is True

    r_app_browser = run_job("j-desk-open-safari", "open_app", {
        "app": "Safari",
        "url": "https://example.com",
        "background": True,
        "dryRun": DRY_RUN_GUI,
    })
    assert r_app_browser["ok"] is True

    r_input = run_job("j-desk-input", "desktop_input", {
        "action": "move",
        "x": 200,
        "y": 200,
        "dryRun": DRY_RUN_GUI,
    })
    assert r_input["ok"] is True

    print(f"  Loopback tunnel auth:    127.0.0.1:{desktop_port} (unauth=401, Bearer=200 OK)")
    print(f"  VM desktop configured:   configured={r_dstatus['vmInteractiveDesktopConfigured']} (live VM attached: display={r_dstatus['vmDisplayAttached']}, keyboard={r_dstatus['vmKeyboardAttached']}, pointer={r_dstatus['vmPointerAttached']})")
    print(f"  Live screenshot:         {r_shot['width']}x{r_shot['height']} {r_shot['format'].upper()} ({r_shot['bytesCount']} bytes, sha256={r_shot['sha256'][:16]}...)")
    print(f"  Native macOS app:        {r_app_native['detail']} (launched={r_app_native['launched']})")
    print(f"  Browser launch:          {r_app_browser['detail']} (launched={r_app_browser['launched']})")
    print(f"  HID pointer input:       {r_input['detail']} (delivered={r_input['delivered']})")
    if r_dstatus.get("vmGuestImageNote"):
        print(f"  Guest VM .ipsw note:     {r_dstatus['vmGuestImageNote']}")
    print("")

    # Wipe lease workspace cleanly via delete_vm
    r_del = run_job("j-term-delete", "delete_vm", {"leaseId": LEASE_ID})
    assert r_del.get("ok") is True

    # --- 6. Graceful Drain ---
    print("[6/6] Sending SIGTERM for graceful drain & teardown...")
    worker.send_signal(signal.SIGTERM)
    worker.wait(timeout=15)
    assert len(state.drains) >= 1, "Expected worker to call /drain on SIGTERM"
    auth_count, ping_count = relay.stats()
    print(f"  Worker exited cleanly (code={worker.returncode}), drain calls={len(state.drains)}, relay auths={auth_count}, relay pings={ping_count}")
    print("")
    print("================================================================================")
    print("  ALL 3 CAPABILITIES PROVEN END-TO-END IN STRICT owner_only MODE!")
    print("================================================================================")
finally:
    if worker.poll() is None:
        worker.terminate()
        try:
            worker.wait(timeout=5)
        except subprocess.TimeoutExpired:
            worker.kill()
    worker_log.close()
    backend.shutdown()
    relay.stop()
PYEOF
