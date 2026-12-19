#!/usr/bin/env python3
"""The local base's build machines: the slice of the Hetzner Cloud API that
factoryd's build VMs use (internal/factoryd/chain_buildvm.go of the code
repository), answered with one throwaway qemu VM at a time on bridge br1.
nodes.sh runs it in the base's container, on 10.0.1.1:8780 of br0.

A server is a qcow2 overlay on the store's copy of upstream-files.txt's
debian-cloud line, a NoCloud seed with the create's user data, and one qemu
process. A firewall's rules become the VM's rules in chain build-vms, the
only forward path into and out of br1 beside the store's edge (nodes.sh).
The state is the processes and the files under /w/build-machines; a start
drops what an earlier run left, since no VM outlives this process."""

import datetime
import glob
import hashlib
import hmac
import http.server
import ipaddress
import json
import os
import pathlib
import re
import shlex
import shutil
import signal
import ssl
import subprocess
import threading
import time
import urllib.parse
import urllib.request

W = "/w"
STATE = f"{W}/build-machines"
TOKEN = pathlib.Path(f"{W}/build-machines.token").read_text().strip()
# the trial's store serves a certificate of the trial's own CA
TRIAL_CA = f"{W}/ca.crt"
# <package>/<version>/<file>@<sha256> of the debian-cloud line, set by base
IMAGE_PATH, IMAGE_SHA = os.environ["BUILD_IMAGE"].split("@")
IMAGE = f"{STATE}/image/{os.path.basename(IMAGE_PATH)}"
STORE = "https://git.aisoftwarefactory.world/api/packages/upstream/generic/"
MIB, CPUS, DISK = int(os.environ["BUILD_VM"]), 2, "40G"
ADDR, MAC, TAP = "10.0.2.10", "52:54:00:00:02:10", "bm0"
TYPE, LOCATION, OS_IMAGE = "local", "local", "debian-12"

lock = threading.Lock()
image_ready = threading.Event()
servers, firewalls = {}, {}
last_id = 0


class Refusal(Exception):
    def __init__(self, status, code, message):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def new_id():
    global last_id
    last_id = max(int(time.time() * 1000), last_id + 1)
    return last_id


def mkdirs(path):
    """path and its parents under STATE, owned by the state's owner, so that
    base can save, restore and remove the state as that user."""
    owner = os.stat(W)
    os.makedirs(path, exist_ok=True)
    while path.startswith(STATE):
        os.chown(path, owner.st_uid, owner.st_gid)
        path = os.path.dirname(path)


def run(*args):
    subprocess.run(args, check=True, capture_output=True, text=True)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def fetch_image():
    """The store's copy of the image, checked against the line's sha256; a
    failure tries again a minute later."""
    mkdirs(os.path.dirname(IMAGE))
    while not (os.path.exists(IMAGE) and sha256(IMAGE) == IMAGE_SHA):
        part = IMAGE + ".part"
        try:
            ctx = ssl.create_default_context()
            if os.path.exists(TRIAL_CA):
                ctx.load_verify_locations(TRIAL_CA)
            with (
                urllib.request.urlopen(
                    STORE + IMAGE_PATH, context=ctx, timeout=60
                ) as r,
                open(part, "wb") as f,
            ):
                shutil.copyfileobj(r, f, 1 << 20)
            got = sha256(part)
            if got != IMAGE_SHA:
                raise ValueError(
                    f"the store serves sha256 {got}, the line pins {IMAGE_SHA}"
                )
            os.replace(part, IMAGE)
        except Exception as e:  # every failure waits and tries again
            print(
                f"build-machines: {STORE + IMAGE_PATH}: {e}; again in a minute",
                flush=True,
            )
            time.sleep(60)
    print(f"build-machines: image {IMAGE_PATH} ready", flush=True)
    image_ready.set()


def selected(labels, selector):
    for term in filter(None, selector.split(",")):
        k, eq, v = term.partition("=")
        if not eq or not re.fullmatch(r"[A-Za-z0-9._/-]+", k):
            raise Refusal(
                400, "invalid_input", f"label_selector {selector!r}: only k=v terms"
            )
        if labels.get(k) != v:
            return False
    return True


def checked_rules(rules):
    for r in rules:
        ips = (
            r.get("source_ips" if r.get("direction") == "in" else "destination_ips")
            or []
        )
        if (
            r.get("direction") not in ("in", "out")
            or r.get("protocol") not in ("tcp", "udp")
            or not re.fullmatch(r"\d+(-\d+)?", r.get("port", ""))
            or not ips
        ):
            raise Refusal(
                400,
                "invalid_input",
                f"rule {r}: want in or out, tcp or udp, a port and addresses",
            )
        for ip in ips:
            try:
                if ipaddress.ip_network(ip, strict=False).version != 4:
                    raise ValueError
            except ValueError:
                raise Refusal(
                    400,
                    "invalid_input",
                    f"rule {r}: {ip!r} is no IPv4 address or network",
                ) from None
    return rules


def iptables_rules(sid, rules):
    out = []
    for r in rules:
        port = r["port"].replace("-", ":")
        for ip in r.get("source_ips" if r["direction"] == "in" else "destination_ips"):
            ends = (
                ["-s", ip, "-d", ADDR]
                if r["direction"] == "in"
                else ["-s", ADDR, "-d", ip]
            )
            out.append(
                ends
                + [
                    "-p",
                    r["protocol"],
                    "--dport",
                    port,
                    "-m",
                    "comment",
                    "--comment",
                    f"server-{sid}",
                    "-j",
                    "ACCEPT",
                ]
            )
    return out


def drop_rules(sid):
    listed = subprocess.run(
        ["iptables", "-S", "build-vms"], check=True, capture_output=True, text=True
    ).stdout
    for line in listed.splitlines():
        args = shlex.split(line)
        if args[:1] == ["-A"] and f"server-{sid}" in args:
            run("iptables", "-D", *args[1:])


def stop_qemu(pid, sid):
    """Kills the VM's qemu; a pid that no longer names this VM's qemu is
    left alone."""
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            if f"build-vm-{sid}".encode() not in f.read().split(b"\0"):
                return
        os.kill(pid, signal.SIGKILL)
    except (FileNotFoundError, ProcessLookupError):
        return
    try:
        while pathlib.Path(f"/proc/{pid}/stat").read_text().split()[2] != "Z":
            time.sleep(0.1)
    except FileNotFoundError:
        pass


def teardown(sid):
    s = servers.pop(sid, None)
    if s:
        stop_qemu(s["proc"].pid, sid)
        s["proc"].wait()
    subprocess.run(["ip", "link", "del", TAP], capture_output=True, check=False)
    drop_rules(sid)
    shutil.rmtree(f"{STATE}/servers/{sid}", ignore_errors=True)


def server_json(sid):
    s = servers[sid]
    return {
        "id": sid,
        "name": s["name"],
        "status": "running" if s["proc"].poll() is None else "off",
        "labels": s["labels"],
        "created": s["created"],
        "server_type": {"name": TYPE},
        "datacenter": {"location": {"name": LOCATION}},
        "image": {"name": OS_IMAGE},
        "public_net": {
            "ipv4": {"ip": ADDR},
            "ipv6": None,
            "firewalls": [{"id": f, "status": "applied"} for f in s["firewalls"]],
        },
    }


def create_server(req):
    if (req.get("server_type"), req.get("location"), req.get("image")) != (
        TYPE,
        LOCATION,
        OS_IMAGE,
    ):
        raise Refusal(
            400,
            "invalid_input",
            f"server_type, location and image must be {TYPE}, {LOCATION} and {OS_IMAGE}",
        )
    if servers:
        raise Refusal(
            403, "resource_limit_exceeded", "this base runs one build VM at a time"
        )
    if not image_ready.is_set():
        raise Refusal(503, "unavailable", "the base image is not in place yet")
    fws = [f["firewall"] for f in req.get("firewalls") or []]
    if any(f not in firewalls for f in fws):
        raise Refusal(400, "invalid_input", f"firewalls {fws}: not every one exists")
    sid = new_id()
    d = f"{STATE}/servers/{sid}"
    try:
        mkdirs(f"{d}/seed")
        run(
            "qemu-img",
            "create",
            "-q",
            "-f",
            "qcow2",
            "-F",
            "qcow2",
            "-b",
            IMAGE,
            f"{d}/disk.qcow2",
            DISK,
        )
        seed = {
            "user-data": req.get("user_data", ""),
            "meta-data": json.dumps(
                {"instance-id": f"build-vm-{sid}", "local-hostname": "build-vm"}
            ),
            "network-config": json.dumps(
                {
                    "version": 2,
                    "ethernets": {
                        "vm": {
                            "match": {"macaddress": MAC},
                            "addresses": [f"{ADDR}/24"],
                            "gateway4": "10.0.2.1",
                            "nameservers": {"addresses": ["10.0.2.1"]},
                        }
                    },
                }
            ),
        }
        if os.path.exists(TRIAL_CA):
            seed["vendor-data"] = "#cloud-config\n" + json.dumps(
                {"ca_certs": {"trusted": [pathlib.Path(TRIAL_CA).read_text()]}}
            )
        for name, text in seed.items():
            with open(f"{d}/seed/{name}", "w") as f:
                f.write(text)
        run(
            "xorriso",
            "-as",
            "mkisofs",
            "-quiet",
            "-o",
            f"{d}/seed.iso",
            "-V",
            "cidata",
            "-J",
            "-r",
            f"{d}/seed",
        )
        run("ip", "tuntap", "add", TAP, "mode", "tap")
        run("ip", "link", "set", TAP, "master", "br1", "up")
        for fw in fws:
            for rule in iptables_rules(sid, firewalls[fw]["rules"]):
                run("iptables", "-A", "build-vms", *rule)
        with open(f"{d}/qemu.log", "w") as log:
            proc = subprocess.Popen(
                [
                    "qemu-system-x86_64",
                    "-enable-kvm",
                    "-cpu",
                    "host",
                    "-smp",
                    str(CPUS),
                    "-m",
                    str(MIB),
                    "-name",
                    f"build-vm-{sid}",
                    "-display",
                    "none",
                    "-serial",
                    f"file:{d}/console.log",
                    "-drive",
                    f"file={d}/disk.qcow2,if=virtio,cache=none,aio=native,discard=unmap",
                    "-drive",
                    f"file={d}/seed.iso,if=virtio,format=raw,readonly=on",
                    "-netdev",
                    f"tap,id=n0,ifname={TAP},script=no,downscript=no",
                    "-device",
                    f"virtio-net-pci,netdev=n0,mac={MAC}",
                ],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=log,
            )
        with open(f"{d}/pid", "w") as f:
            f.write(str(proc.pid))
    except Exception:
        teardown(sid)
        raise
    servers[sid] = {
        "name": req.get("name", ""),
        "labels": req.get("labels") or {},
        "created": now(),
        "firewalls": fws,
        "proc": proc,
    }
    print(
        f"build-machines: server {sid} ({servers[sid]['name']}) started, qemu pid {proc.pid}",
        flush=True,
    )
    return {
        "server": server_json(sid),
        "action": {"id": sid, "command": "create_server", "status": "running"},
    }


def create_firewall(req):
    fid = new_id()
    firewalls[fid] = {
        "id": fid,
        "name": req.get("name", ""),
        "labels": req.get("labels") or {},
        "created": now(),
        "rules": checked_rules(req.get("rules") or []),
    }
    return {"firewall": firewalls[fid]}


PRICE = {
    "location": LOCATION,
    "price_hourly": {"net": "0", "gross": "0"},
    "price_monthly": {"net": "0", "gross": "0"},
}


def answer(method, path, query, body):
    parts = path.strip("/").split("/")
    if parts[:1] != ["v1"] or len(parts) not in (2, 3):
        raise Refusal(404, "not_found", f"{method} {path}")
    kind, ident = parts[1], parts[2] if len(parts) == 3 else None
    selector = query.get("label_selector", [""])[0]
    if (method, kind, ident) == ("GET", "pricing", None):
        return 200, {
            "pricing": {
                "currency": "EUR",
                "server_types": [{"name": TYPE, "prices": [PRICE]}],
                "primary_ips": [{"type": "ipv4", "prices": [PRICE]}],
                "volume": {"price_per_gb_month": {"net": "0", "gross": "0"}},
            }
        }
    if method == "GET" and kind in ("volumes", "primary_ips") and ident is None:
        return 200, {kind: [], "meta": {"pagination": {"next_page": None}}}
    if kind not in ("servers", "firewalls"):
        raise Refusal(404, "not_found", f"{method} {path}")
    store, one = (
        (servers, server_json)
        if kind == "servers"
        else (firewalls, lambda i: firewalls[i])
    )
    if ident is None:
        if method == "GET":
            return 200, {
                kind: [
                    one(i)
                    for i in sorted(store)
                    if selected(store[i]["labels"], selector)
                ],
                "meta": {
                    "pagination": {"page": 1, "per_page": len(store), "next_page": None}
                },
            }
        if method == "POST":
            return 201, create_server(body) if kind == "servers" else create_firewall(
                body
            )
        raise Refusal(405, "method_not_allowed", f"{method} {path}")
    if not ident.isdigit() or int(ident) not in store:
        raise Refusal(404, "not_found", f"{kind[:-1]} {ident} not found")
    i = int(ident)
    if method == "GET":
        return 200, {kind[:-1]: one(i)}
    if method == "DELETE":
        if kind == "servers":
            teardown(i)
            print(f"build-machines: server {i} deleted", flush=True)
        else:
            del firewalls[i]
        return 200, {
            "action": {"id": i, "command": f"delete_{kind[:-1]}", "status": "success"}
        }
    raise Refusal(405, "method_not_allowed", f"{method} {path}")


class Handler(http.server.BaseHTTPRequestHandler):
    def handle_one(self):
        status, out = 500, None
        try:
            given = self.headers.get("Authorization", "")
            if not hmac.compare_digest(given.encode(), f"Bearer {TOKEN}".encode()):
                raise Refusal(401, "unauthorized", "unable to authenticate")
            u = urllib.parse.urlsplit(self.path)
            n = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(n) or b"{}") if n else {}
            with lock:
                status, out = answer(
                    self.command, u.path, urllib.parse.parse_qs(u.query), body
                )
        except Refusal as r:
            status, out = r.status, {"error": {"code": r.code, "message": r.message}}
        except Exception as e:  # the client gets Hetzner's error shape
            status, out = 500, {"error": {"code": "server_error", "message": str(e)}}
        data = json.dumps(out).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_DELETE = handle_one

    def log_message(self, format, *args):
        print(f"build-machines: {self.address_string()} {format % args}", flush=True)


def clear():
    """Drops what an earlier run left: its VMs, their taps, rules and files."""
    for d in glob.glob(f"{STATE}/servers/*"):
        sid = os.path.basename(d)
        try:
            stop_qemu(int(pathlib.Path(f"{d}/pid").read_text()), sid)
        except (FileNotFoundError, ValueError):
            pass
        shutil.rmtree(d, ignore_errors=True)
    subprocess.run(["ip", "link", "del", TAP], capture_output=True, check=False)
    run("iptables", "-F", "build-vms")


if __name__ == "__main__":
    clear()
    threading.Thread(target=fetch_image, daemon=True).start()
    http.server.ThreadingHTTPServer(("10.0.1.1", 8780), Handler).serve_forever()
