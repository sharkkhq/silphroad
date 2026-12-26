#!/usr/bin/env python3
"""Standalone Silph Road mesh performance benchmark in rootless isolated namespaces.

Measures:
  - Direct path RTT (P50 / P95) & silphroad ping
  - Relay path RTT (P50 / P95)
  - TCP fallback path RTT (P50 / P95, UDP to hub blocked)
  - Throughput (MiB/s) over direct and relay paths (TCP stream across TUN)
  - Client CPU time & RSS memory (KiB) at idle and under load
  - Packet telemetry & drops from `silphroad status --json`
  - Active direct-to-relay failover latency (ms) under live traffic
"""

import argparse
import json
import os
import signal
import socket
import struct
import subprocess
import sys
import time


REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_BIN = os.path.join(REPO_ROOT, "build", "silphroad")
CLK_TCK = os.sysconf(os.sysconf_names["SC_CLK_TCK"])


def run_cmd(cmd, *, input_data=None, cwd=None, check=True):
    return subprocess.run(
        cmd,
        input=input_data,
        cwd=cwd,
        check=check,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )


def ns_cmd(ns, *args):
    return ["ip", "netns", "exec", ns, *args]


def proc_cpu_seconds(pid):
    with open(f"/proc/{pid}/stat", "r", encoding="ascii") as f:
        data = f.read()
    # Fields after the last ')' start at field 3 (state); utime=14, stime=15.
    rest = data[data.rfind(")") + 2 :].split()
    utime = int(rest[11])
    stime = int(rest[12])
    return (utime + stime) / CLK_TCK


def proc_rss_kib(pid):
    rss = 0
    hwm = 0
    with open(f"/proc/{pid}/status", "r", encoding="ascii") as f:
        for line in f:
            if line.startswith("VmRSS:"):
                rss = int(line.split()[1])
            elif line.startswith("VmHWM:"):
                hwm = int(line.split()[1])
    return rss, hwm


def percentile(values, p):
    if not values:
        return 0.0
    s = sorted(values)
    idx = (len(s) - 1) * (p / 100.0)
    lo = int(idx)
    hi = min(lo + 1, len(s) - 1)
    frac = idx - lo
    return s[lo] + (s[hi] - s[lo]) * frac


# ---- Worker subcommands executed inside isolated namespaces ----

def worker_udp_echo(bind_ip, port):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((bind_ip, port))
    while True:
        data, addr = sock.recvfrom(4096)
        sock.sendto(data, addr)


def worker_tcp_sink(bind_ip, port):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((bind_ip, port))
    srv.listen(8)
    while True:
        conn, _ = srv.accept()
        total = 0
        try:
            while True:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                total += len(chunk)
            conn.sendall(struct.pack("<Q", total))
        finally:
            conn.close()


def worker_udp_rtt(dst_ip, port, count, size):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(1.0)
    pad = b"\x5a" * max(0, size - 8)
    samples = []
    lost = 0
    for seq in range(count):
        pkt = struct.pack("<Q", seq) + pad
        t0 = time.perf_counter_ns()
        sock.sendto(pkt, (dst_ip, port))
        while True:
            try:
                data, _ = sock.recvfrom(4096)
            except socket.timeout:
                lost += 1
                break
            t1 = time.perf_counter_ns()
            if len(data) >= 8 and struct.unpack("<Q", data[:8])[0] == seq:
                samples.append((t1 - t0) / 1e6)
                break
        time.sleep(0.005)
    sock.close()
    res = {
        "count": count,
        "received": len(samples),
        "lost": lost,
        "p50_ms": round(percentile(samples, 50), 3),
        "p95_ms": round(percentile(samples, 95), 3),
        "min_ms": round(min(samples), 3) if samples else 0.0,
        "max_ms": round(max(samples), 3) if samples else 0.0,
    }
    print(json.dumps(res), flush=True)


def worker_tcp_send(dst_ip, port, total_bytes):
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    sock.connect((dst_ip, port))
    chunk = b"\xa5" * 65536
    sent = 0
    t0 = time.perf_counter()
    while sent < total_bytes:
        n = min(len(chunk), total_bytes - sent)
        sock.sendall(chunk[:n])
        sent += n
    sock.shutdown(socket.SHUT_WR)
    ack = b""
    while len(ack) < 8:
        b = sock.recv(8 - len(ack))
        if not b:
            break
        ack += b
    t1 = time.perf_counter()
    sock.close()
    acked = struct.unpack("<Q", ack)[0] if len(ack) == 8 else 0
    elapsed = t1 - t0
    mib_s = (acked / (1024 * 1024)) / elapsed if elapsed > 0 else 0.0
    print(
        json.dumps(
            {
                "bytes": acked,
                "elapsed_s": round(elapsed, 4),
                "mib_s": round(mib_s, 2),
            }
        ),
        flush=True,
    )


def worker_failover_probe(dst_ip, port, signal_file):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setblocking(False)
    interval_ns = 20_000_000  # 20 ms (50 pkt/s)
    seq = 0
    sent_times = {}
    ready_sent = False
    pre_ok = 0
    t_blackhole_ns = None
    last_pre_recv_ns = None
    first_post_recv_ns = None
    post_ok = 0
    probes_sent_after_blackhole = 0
    probes_replied_after_blackhole = 0
    next_send = time.monotonic_ns()
    deadline = next_send + 15_000_000_000

    while time.monotonic_ns() < deadline:
        now = time.monotonic_ns()
        if t_blackhole_ns is None and ready_sent and os.path.exists(signal_file):
            try:
                with open(signal_file, "r", encoding="ascii") as f:
                    txt = f.read().strip()
                if txt:
                    t_blackhole_ns = int(txt)
            except OSError:
                pass

        if now >= next_send:
            pkt = struct.pack("<QQ", seq, now)
            try:
                sock.sendto(pkt, (dst_ip, port))
                sent_times[seq] = now
                if t_blackhole_ns is not None and now >= t_blackhole_ns and first_post_recv_ns is None:
                    probes_sent_after_blackhole += 1
                seq += 1
            except BlockingIOError:
                pass
            next_send = now + interval_ns

        while True:
            try:
                data, _ = sock.recvfrom(4096)
            except BlockingIOError:
                break
            recv_ns = time.monotonic_ns()
            if len(data) < 16:
                continue
            rseq, rsent = struct.unpack("<QQ", data[:16])
            if t_blackhole_ns is None:
                pre_ok += 1
                last_pre_recv_ns = recv_ns
                if pre_ok >= 5 and not ready_sent:
                    ready_sent = True
                    print("READY", flush=True)
            elif rsent >= t_blackhole_ns:
                probes_replied_after_blackhole += 1
                if first_post_recv_ns is None:
                    first_post_recv_ns = recv_ns
                post_ok += 1
                if post_ok >= 5:
                    break

        if post_ok >= 5:
            break
        time.sleep(0.002)

    sock.close()
    if t_blackhole_ns is None or first_post_recv_ns is None:
        print(json.dumps({"ok": False}), flush=True)
        sys.exit(1)
    failover_ms = (first_post_recv_ns - t_blackhole_ns) / 1e6
    gap_ms = (
        (first_post_recv_ns - last_pre_recv_ns) / 1e6
        if last_pre_recv_ns is not None
        else failover_ms
    )
    print(
        json.dumps(
            {
                "ok": True,
                "failover_ms": round(failover_ms, 2),
                "gap_ms": round(gap_ms, 2),
                "probes_lost": max(0, probes_sent_after_blackhole - 1),
            }
        ),
        flush=True,
    )


# ---- Orchestrator inside `unshare -Urnm` ----

def setup_namespaces():
    run_cmd(["mount", "--make-rprivate", "/"])
    run_cmd(["mount", "-t", "tmpfs", "tmpfs", "/run"])
    os.makedirs("/run/netns", exist_ok=True)
    os.makedirs("/run/road", exist_ok=True)
    os.makedirs("/run/silphroad-client", exist_ok=True)

    run_cmd(["ip", "link", "add", "br0", "type", "bridge"])
    run_cmd(["ip", "link", "set", "br0", "up"])

    for ns, addr in [("hub", "192.0.2.1"), ("n0", "192.0.2.10"), ("n1", "192.0.2.11")]:
        run_cmd(["ip", "netns", "add", ns])
        run_cmd(["ip", "link", "add", f"veth-{ns}", "type", "veth", "peer", "name", "eth0", "netns", ns])
        run_cmd(["ip", "link", "set", f"veth-{ns}", "master", "br0"])
        run_cmd(["ip", "link", "set", f"veth-{ns}", "up"])
        run_cmd(["ip", "-n", ns, "link", "set", "lo", "up"])
        run_cmd(["ip", "-n", ns, "addr", "add", f"{addr}/24", "dev", "eth0"])
        run_cmd(["ip", "-n", ns, "link", "set", "eth0", "up"])


def nft_apply(ns, ruleset):
    run_cmd(ns_cmd(ns, "nft", "-f", "-"), input_data=ruleset.encode("ascii"))


def block_direct():
    rules = """table ip bench_direct {
    chain input {
        type filter hook input priority 0; policy accept;
        iifname "eth0" ip saddr { 192.0.2.10, 192.0.2.11 } drop
    }
}
"""
    nft_apply("n0", rules)
    nft_apply("n1", rules)


def block_n0_hub_udp():
    rules = """table ip bench_udp_hub {
    chain input {
        type filter hook input priority 0; policy accept;
        iifname "eth0" ip saddr 192.0.2.1 udp sport 51800 drop
    }
}
"""
    nft_apply("n0", rules)


def get_status(bin_path):
    res = run_cmd(ns_cmd("n0", bin_path, "status", "--json"))
    return json.loads(res.stdout.decode("utf-8"))


def wait_for(desc, timeout_s, pred, sleep_s=0.05):
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        val = pred()
        if val:
            return val
        time.sleep(sleep_s)
    raise RuntimeError(f"Timed out waiting for {desc}")


def telemetry_delta(before, after):
    keys = [
        "direct_tx",
        "direct_rx",
        "relay_tx",
        "relay_rx",
        "udp_drops",
        "tun_drops",
        "path_failovers",
    ]
    return {k: after.get(k, 0) - before.get(k, 0) for k in keys}


def run_benchmark(args):
    bin_path = os.path.abspath(args.bin)
    if not os.access(bin_path, os.X_OK):
        raise RuntimeError(f"silphroad binary not found or not executable: {bin_path}")

    setup_namespaces()
    os.umask(0o077)

    keys = {}
    pubs = {}
    for name in ("hub", "n0", "n1"):
        key_bytes = run_cmd([bin_path, "genkey"]).stdout
        key_path = f"/run/{name}.key"
        with open(key_path, "wb") as f:
            f.write(key_bytes)
        keys[name] = key_path
        pubs[name] = run_cmd([bin_path, "pubkey"], input_data=key_bytes).stdout.decode("ascii").strip()

    def road(*rargs, input_data=None):
        return run_cmd([bin_path, "road", *rargs], cwd="/run/road", input_data=input_data).stdout.decode("ascii").strip()

    road("init", "42")
    inv0 = road("invite", "0").encode("ascii") + b"\n"
    inv1 = road("invite", "1").encode("ascii") + b"\n"
    road("enroll", "0", pubs["n0"], "192.0.2.10:51820", input_data=inv0)
    road("enroll", "1", pubs["n1"], "192.0.2.11:51821", input_data=inv1)
    road("approve", "0", pubs["n0"])
    road("approve", "1", pubs["n1"])
    road("grant", "0", "1")
    road("grant", "1", "0")
    ver = road("version")

    procs = []
    log_files = []

    def spawn(cmd, *, stdin_path=None, cwd=None, err_path=None):
        fin = open(stdin_path, "rb") if stdin_path else subprocess.DEVNULL
        ferr = open(err_path, "wb") if err_path else subprocess.DEVNULL
        if err_path:
            log_files.append(ferr)
        try:
            p = subprocess.Popen(cmd, stdin=fin, stdout=subprocess.DEVNULL, stderr=ferr, cwd=cwd)
        finally:
            if stdin_path:
                fin.close()
        procs.append(p)
        return p

    try:
        hub_p = spawn(
            ns_cmd("hub", bin_path, "hub", "[::]:51800", "--tcp-listen", "192.0.2.1:443"),
            stdin_path=keys["hub"],
            cwd="/run/road",
            err_path="/run/hub.err",
        )
        wait_for(
            "hub UDP/TCP bind",
            5.0,
            lambda: b":51800" in run_cmd(ns_cmd("hub", "ss", "-Hlun", "sport = :51800")).stdout
            and b":443" in run_cmd(ns_cmd("hub", "ss", "-Hltn", "sport = :443")).stdout,
        )

        n0_p = spawn(
            ns_cmd(
                "n0",
                bin_path,
                "mesh-service",
                "192.0.2.1:51800",
                pubs["hub"],
                "42",
                ver,
                "0",
                "--tcp-hub",
                "192.0.2.1:443",
            ),
            stdin_path=keys["n0"],
            cwd="/run/silphroad-client",
            err_path="/run/n0.err",
        )
        n1_p = spawn(
            ns_cmd(
                "n1",
                bin_path,
                "mesh",
                "sr0",
                "192.0.2.11:51821",
                "192.0.2.1:51800",
                pubs["hub"],
                "42",
                ver,
                "1",
                "0",
            ),
            stdin_path=keys["n1"],
            err_path="/run/n1.err",
        )

        wait_for("n1 sr0", 5.0, lambda: run_cmd(["ip", "-n", "n1", "link", "show", "dev", "sr0"], check=False).returncode == 0)
        run_cmd(["ip", "-n", "n1", "addr", "add", "10.10.0.2/24", "dev", "sr0"])
        run_cmd(["ip", "-n", "n1", "link", "set", "sr0", "up"])

        # Start echo and TCP sink servers on n1.
        spawn(ns_cmd("n1", sys.executable, os.path.abspath(__file__), "--worker", "udp-echo", "10.10.0.2", "19001"))
        spawn(ns_cmd("n1", sys.executable, os.path.abspath(__file__), "--worker", "tcp-sink", "10.10.0.2", "19002"))

        # Wait for direct path convergence.
        def direct_ready():
            if run_cmd(ns_cmd("n0", "ping", "-q", "-W", "1", "-c", "1", "10.10.0.2"), check=False).returncode != 0:
                return False
            st = get_status(bin_path)
            return any(p.get("slot") == 1 and p.get("path") == "direct" for p in st.get("peers", []))

        wait_for("direct mesh convergence", 15.0, direct_ready, sleep_s=0.2)

        # 1. Idle client CPU & RSS (2.0s window)
        idle_cpu0 = proc_cpu_seconds(n0_p.pid)
        idle_t0 = time.monotonic()
        time.sleep(2.0)
        idle_dt = time.monotonic() - idle_t0
        idle_cpu_s = proc_cpu_seconds(n0_p.pid) - idle_cpu0
        idle_rss_kib, _ = proc_rss_kib(n0_p.pid)

        # 2. Direct path RTT (UDP echo across TUN + silphroad ping check)
        direct_rtt = json.loads(
            run_cmd(
                ns_cmd(
                    "n0",
                    sys.executable,
                    os.path.abspath(__file__),
                    "--worker",
                    "udp-rtt",
                    "10.10.0.2",
                    "19001",
                    str(args.pings),
                    "64",
                )
            ).stdout.decode("utf-8")
        )
        sr_ping_direct = run_cmd(ns_cmd("n0", bin_path, "ping", "10.10.0.2")).stdout.decode("utf-8").strip()

        # 3. Direct path throughput + client CPU & RSS under load
        st_before_direct = get_status(bin_path)
        cpu0 = proc_cpu_seconds(n0_p.pid)
        direct_tp = json.loads(
            run_cmd(
                ns_cmd(
                    "n0",
                    sys.executable,
                    os.path.abspath(__file__),
                    "--worker",
                    "tcp-send",
                    "10.10.0.2",
                    "19002",
                    str(args.bytes),
                )
            ).stdout.decode("utf-8")
        )
        direct_cpu_s = proc_cpu_seconds(n0_p.pid) - cpu0
        direct_rss_kib, direct_hwm_kib = proc_rss_kib(n0_p.pid)
        time.sleep(0.25)
        st_after_direct = get_status(bin_path)
        direct_tel = telemetry_delta(st_before_direct.get("telemetry", {}), st_after_direct.get("telemetry", {}))

        # 4. Active direct-to-relay failover under live traffic
        signal_file = "/run/failover.block"
        if os.path.exists(signal_file):
            os.remove(signal_file)
        st_before_failover = get_status(bin_path)
        probe_p = subprocess.Popen(
            ns_cmd(
                "n0",
                sys.executable,
                os.path.abspath(__file__),
                "--worker",
                "failover-probe",
                "10.10.0.2",
                "19001",
                signal_file,
            ),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        ready_line = probe_p.stdout.readline().strip()
        if ready_line != "READY":
            raise RuntimeError(f"failover-probe failed to warm up: {ready_line!r}")
        block_direct()
        t_blackhole_ns = time.monotonic_ns()
        with open(signal_file, "w", encoding="ascii") as f:
            f.write(f"{t_blackhole_ns}\n")
        probe_out, probe_err = probe_p.communicate(timeout=20)
        if probe_p.returncode != 0:
            raise RuntimeError(f"failover-probe failed: {probe_err}")
        failover_res = json.loads(probe_out.strip())
        wait_for(
            "status relay after failover",
            5.0,
            lambda: any(p.get("slot") == 1 and p.get("path") == "relay" for p in get_status(bin_path).get("peers", [])),
        )
        st_after_failover = get_status(bin_path)
        failover_count_delta = (
            st_after_failover.get("telemetry", {}).get("path_failovers", 0)
            - st_before_failover.get("telemetry", {}).get("path_failovers", 0)
        )

        # 5. Relay path RTT
        relay_rtt = json.loads(
            run_cmd(
                ns_cmd(
                    "n0",
                    sys.executable,
                    os.path.abspath(__file__),
                    "--worker",
                    "udp-rtt",
                    "10.10.0.2",
                    "19001",
                    str(args.pings),
                    "64",
                )
            ).stdout.decode("utf-8")
        )

        # 6. Relay path throughput + client/hub CPU & RSS under load
        st_before_relay = get_status(bin_path)
        cpu0 = proc_cpu_seconds(n0_p.pid)
        hub_cpu0 = proc_cpu_seconds(hub_p.pid)
        relay_tp = json.loads(
            run_cmd(
                ns_cmd(
                    "n0",
                    sys.executable,
                    os.path.abspath(__file__),
                    "--worker",
                    "tcp-send",
                    "10.10.0.2",
                    "19002",
                    str(args.relay_bytes),
                )
            ).stdout.decode("utf-8")
        )
        relay_cpu_s = proc_cpu_seconds(n0_p.pid) - cpu0
        relay_hub_cpu_s = proc_cpu_seconds(hub_p.pid) - hub_cpu0
        relay_rss_kib, relay_hwm_kib = proc_rss_kib(n0_p.pid)
        time.sleep(0.25)
        st_after_relay = get_status(bin_path)
        relay_tel = telemetry_delta(st_before_relay.get("telemetry", {}), st_after_relay.get("telemetry", {}))

        # 7. TCP fallback path RTT (UDP to hub blocked on n0)
        block_n0_hub_udp()
        wait_for(
            "TCP fallback activation",
            20.0,
            lambda: get_status(bin_path).get("hub_transport") == "tcp"
            and run_cmd(ns_cmd("n0", "ping", "-q", "-W", "1", "-c", "1", "10.10.0.2"), check=False).returncode == 0,
            sleep_s=0.2,
        )
        tcp_rtt = json.loads(
            run_cmd(
                ns_cmd(
                    "n0",
                    sys.executable,
                    os.path.abspath(__file__),
                    "--worker",
                    "udp-rtt",
                    "10.10.0.2",
                    "19001",
                    str(args.pings),
                    "64",
                )
            ).stdout.decode("utf-8")
        )
        final_status = get_status(bin_path)
        final_tel = final_status.get("telemetry", {})

        results = {
            "binary": bin_path,
            "version": final_status.get("software_version"),
            "direct_bytes": args.bytes,
            "relay_bytes": args.relay_bytes,
            "pings": args.pings,
            "rtt_ms": {
                "direct": direct_rtt,
                "relay": relay_rtt,
                "tcp_fallback": tcp_rtt,
            },
            "silphroad_ping_direct": sr_ping_direct,
            "throughput": {
                "direct": {
                    **direct_tp,
                    "client_cpu_s": round(direct_cpu_s, 4),
                    "client_cpu_pct": round(100.0 * direct_cpu_s / direct_tp["elapsed_s"], 1)
                    if direct_tp["elapsed_s"] > 0
                    else 0.0,
                    "client_rss_kib": direct_rss_kib,
                    "client_hwm_kib": direct_hwm_kib,
                    "telemetry_delta": direct_tel,
                },
                "relay": {
                    **relay_tp,
                    "client_cpu_s": round(relay_cpu_s, 4),
                    "client_cpu_pct": round(100.0 * relay_cpu_s / relay_tp["elapsed_s"], 1)
                    if relay_tp["elapsed_s"] > 0
                    else 0.0,
                    "hub_cpu_s": round(relay_hub_cpu_s, 4),
                    "client_rss_kib": relay_rss_kib,
                    "client_hwm_kib": relay_hwm_kib,
                    "telemetry_delta": relay_tel,
                },
            },
            "idle": {
                "window_s": round(idle_dt, 3),
                "client_cpu_ms": round(idle_cpu_s * 1000.0, 2),
                "client_cpu_pct": round(100.0 * idle_cpu_s / idle_dt, 3) if idle_dt > 0 else 0.0,
                "client_rss_kib": idle_rss_kib,
            },
            "failover": {
                **failover_res,
                "path_failovers_delta": failover_count_delta,
            },
            "final_telemetry": {
                k: final_tel.get(k, 0)
                for k in (
                    "direct_tx",
                    "direct_rx",
                    "relay_tx",
                    "relay_rx",
                    "udp_drops",
                    "tun_drops",
                    "path_failovers",
                )
            },
            "final_hub_transport": final_status.get("hub_transport"),
        }

        if args.json:
            print(json.dumps(results, indent=2))
        else:
            print_table(results)
    except Exception:
        for path in ("/run/hub.err", "/run/n0.err", "/run/n1.err"):
            if os.path.exists(path) and os.path.getsize(path) > 0:
                print(f"=== {path} ===", file=sys.stderr)
                with open(path, "r", encoding="utf-8", errors="replace") as f:
                    print(f.read(), file=sys.stderr)
        raise
    finally:
        for p in reversed(procs):
            if p.poll() is None:
                try:
                    p.send_signal(signal.SIGTERM)
                except OSError:
                    pass
        for p in reversed(procs):
            try:
                p.wait(timeout=2)
            except subprocess.TimeoutExpired:
                p.kill()
        for f in log_files:
            try:
                f.close()
            except OSError:
                pass


def print_table(r):
    d_rtt = r["rtt_ms"]["direct"]
    rel_rtt = r["rtt_ms"]["relay"]
    tcp_rtt = r["rtt_ms"]["tcp_fallback"]
    d_tp = r["throughput"]["direct"]
    rel_tp = r["throughput"]["relay"]
    idle = r["idle"]
    fo = r["failover"]
    tel = r["final_telemetry"]

    print(f"Silph Road Benchmark ({r['version']}) — isolated rootless unshare -Urnm namespaces")
    print()
    print("| Metric | Measured |")
    print("| --- | --- |")
    print(f"| Direct path RTT (P50 / P95, n={d_rtt['received']}/{d_rtt['count']}) | {d_rtt['p50_ms']:.3f} ms / {d_rtt['p95_ms']:.3f} ms (min {d_rtt['min_ms']:.3f} / max {d_rtt['max_ms']:.3f} ms) |")
    print(f"| Relay path RTT (P50 / P95, n={rel_rtt['received']}/{rel_rtt['count']}) | {rel_rtt['p50_ms']:.3f} ms / {rel_rtt['p95_ms']:.3f} ms (min {rel_rtt['min_ms']:.3f} / max {rel_rtt['max_ms']:.3f} ms) |")
    print(f"| TCP fallback RTT (P50 / P95, n={tcp_rtt['received']}/{tcp_rtt['count']}) | {tcp_rtt['p50_ms']:.3f} ms / {tcp_rtt['p95_ms']:.3f} ms (min {tcp_rtt['min_ms']:.3f} / max {tcp_rtt['max_ms']:.3f} ms) |")
    print(f"| Direct TCP throughput ({d_tp['bytes'] // (1024*1024)} MiB) | {d_tp['mib_s']:.2f} MiB/s ({d_tp['elapsed_s']:.3f} s) |")
    print(f"| Relay TCP throughput ({rel_tp['bytes'] // (1024*1024)} MiB) | {rel_tp['mib_s']:.2f} MiB/s ({rel_tp['elapsed_s']:.3f} s) |")
    print(f"| Active direct->relay failover (live 50 pkt/s) | {fo['failover_ms']:.1f} ms (gap {fo['gap_ms']:.1f} ms, {fo['probes_lost']} probes lost, failovers +{fo['path_failovers_delta']}) |")
    print(f"| Client CPU & RSS (idle, {idle['window_s']:.1f} s) | {idle['client_cpu_ms']:.2f} ms ({idle['client_cpu_pct']:.2f}% CPU), {idle['client_rss_kib']} KiB RSS |")
    print(f"| Client CPU & RSS (direct load) | {d_tp['client_cpu_s']:.3f} s ({d_tp['client_cpu_pct']:.1f}% CPU), {d_tp['client_rss_kib']} KiB RSS (HWM {d_tp['client_hwm_kib']} KiB) |")
    print(f"| Client CPU & RSS (relay load) | {rel_tp['client_cpu_s']:.3f} s ({rel_tp['client_cpu_pct']:.1f}% CPU), hub {rel_tp['hub_cpu_s']:.3f} s, {rel_tp['client_rss_kib']} KiB RSS (HWM {rel_tp['client_hwm_kib']} KiB) |")
    print(
        "| Telemetry (`silphroad status --json`) | "
        f"direct_tx={tel['direct_tx']}, direct_rx={tel['direct_rx']}, "
        f"relay_tx={tel['relay_tx']}, relay_rx={tel['relay_rx']}, "
        f"udp_drops={tel['udp_drops']}, tun_drops={tel['tun_drops']}, "
        f"path_failovers={tel['path_failovers']} |"
    )


def main():
    parser = argparse.ArgumentParser(description="Standalone Silph Road mesh performance benchmark")
    parser.add_argument("--bin", default=DEFAULT_BIN, help="Path to silphroad binary")
    parser.add_argument("--bytes", type=int, default=32 * 1024 * 1024, help="Direct TCP stream bytes (default 32 MiB)")
    parser.add_argument("--relay-bytes", type=int, default=16 * 1024 * 1024, help="Relay TCP stream bytes (default 16 MiB)")
    parser.add_argument("--pings", type=int, default=50, help="Number of UDP RTT samples per path (default 50)")
    parser.add_argument("--json", action="store_true", help="Emit JSON instead of markdown table")
    parser.add_argument("--worker", nargs="+", help=argparse.SUPPRESS)
    args = parser.parse_args()

    if args.worker:
        kind = args.worker[0]
        if kind == "udp-echo":
            worker_udp_echo(args.worker[1], int(args.worker[2]))
        elif kind == "tcp-sink":
            worker_tcp_sink(args.worker[1], int(args.worker[2]))
        elif kind == "udp-rtt":
            worker_udp_rtt(args.worker[1], int(args.worker[2]), int(args.worker[3]), int(args.worker[4]))
        elif kind == "tcp-send":
            worker_tcp_send(args.worker[1], int(args.worker[2]), int(args.worker[3]))
        elif kind == "failover-probe":
            worker_failover_probe(args.worker[1], int(args.worker[2]), args.worker[3])
        else:
            raise ValueError(f"unknown worker: {kind}")
        return

    if os.environ.get("SILPHROAD_BENCH_ISOLATED") != "1":
        env = dict(os.environ)
        env["SILPHROAD_BENCH_ISOLATED"] = "1"
        os.execvpe(
            "unshare",
            ["unshare", "-Urnm", sys.executable, os.path.abspath(__file__), *sys.argv[1:]],
            env,
        )

    run_benchmark(args)


if __name__ == "__main__":
    main()
