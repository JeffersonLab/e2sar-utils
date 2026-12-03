#!/usr/bin/env python3
"""Parse LB parameter-sweep runs (specs/12-03-26-parameter-sweep-test.md).

Each run directory (written by run_point.sh) holds params.env, sender.log, receiver.log,
and the sample_host.sh outputs for both hosts. This turns one run into one row of
metrics.

Usage:
  parse_runs.py --append results.csv RUN_DIR [RUN_DIR ...]   add or replace rows by run_id
  parse_runs.py --show RUN_DIR [RUN_DIR ...]                 print the metrics of runs
  parse_runs.py --table results.csv [--phase NAME]           markdown table of key columns

Rates are in Gbps (1e9 bit/s). The "steady" window of a host is the stretch of 1 s
samples whose NIC rate (tx on the sender, rx on the receiver) is above 10% of that run's
peak, minus 2 samples at each end; host CPU and per-thread CPU use the same window.
"""

import argparse
import csv
import os
import re
import statistics
import sys

COLUMNS = [
    # identity and parameters
    "run_id", "phase", "started", "status",
    "parallel", "repeat", "numsocks", "bufsize_mb", "rate", "max_inflight", "sendmmsg",
    "recv_threads", "event_timeout_ms", "files",
    # sender, from its log
    "send_sockets", "inflight_limit", "optimizations", "sender_wall_s",
    "batches_read", "batches_submitted", "batches_sent", "payload_sent_mb",
    "goodput_steady_gbps", "goodput_avg_gbps", "est_throughput_gbps",
    "inflight_at_limit_frac", "inflight_low_frac", "send_errors",
    # receiver, from its log
    "batches_received", "loss_frac", "delivered_gbps", "reas_batch_loss", "reas_enqueue_loss",
    "reas_data_errors", "lost_batches_listed", "lost_frags_median", "dataid_mismatches",
    # sender host samples
    "snd_tx_gbps", "snd_tx_kpps", "snd_cpu_cores", "snd_parent_cores", "snd_reader_cores",
    "snd_max_thread_pct", "snd_tx_drop", "snd_udp_sndbuferr",
    # receiver host samples
    "rcv_rx_gbps", "rcv_rx_kpps", "rcv_cpu_cores", "rcv_proc_cores", "rcv_max_thread_pct",
    "rcv_rx_drop", "rcv_udp_rcvbuferr", "rcv_udp_inerr", "rcv_udp_noports",
    # loss attribution: host_drops = receiver RcvbufErrors + InErrors + rx_drop + sender
    # SndbufErrors + tx_drop; with no host drops, lost batches are attributed to the path.
    "host_drops", "path_loss_batches",
    # flags
    "worker_left_registered", "limit_hint",
]

TABLE_COLUMNS = [  # noqa
    "run_id", "parallel", "repeat", "numsocks", "send_sockets", "bufsize_mb", "rate", "recv_threads",
    "goodput_steady_gbps", "delivered_gbps", "loss_frac", "snd_tx_gbps", "rcv_rx_gbps",
    "snd_cpu_cores", "snd_reader_cores", "inflight_at_limit_frac", "rcv_max_thread_pct",
    "rcv_udp_rcvbuferr", "host_drops", "path_loss_batches", "limit_hint", "status",
]

FLOAT = r"([-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)"

# Loss threshold for status "ok" (fraction of batches). 0.02% since 2026-12-03: at 12-24 Gbps
# about 1 packet in 10^7 is lost on the ESnet/LB path (partial batches, no drop counter rising
# on either host), which alone reaches ~0.011% at 24 Gbps. Receiver health is judged by its
# own drop counters (RcvbufErrors, InErrors, rx_drop, Enqueue loss); see path_loss_batches.
LOSS_THRESHOLD = 2e-4


def read_text(path):
    try:
        with open(path, errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def last_match(pattern, text, cast=float):
    m = re.findall(pattern, text, re.M)
    if not m:
        return None
    v = m[-1]
    if isinstance(v, tuple):
        v = v[0]
    try:
        return cast(v)
    except ValueError:
        return None


def parse_params(run_dir):
    params = {}
    for line in read_text(os.path.join(run_dir, "params.env")).splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            params[k.strip()] = v.strip()
    return params


# ------------------------------------------------------------------ sender log
SEND_LINE = re.compile(
    r"^\[Send\] " + FLOAT + r" s \| batches sent (\d+) \(\+(\d+)\) \| " + FLOAT + r" MB"
    r" \| goodput (.*?) \| in flight (\d+)/(\d+) \| errors (\d+)", re.M)


def parse_sender(text):
    out = {}
    out["send_sockets"] = last_match(r"^\s*Send sockets:\s*(\d+)", text, int)
    out["optimizations"] = last_match(r"^\s*Optimizations:\s*(\S+)", text, str)
    out["inflight_limit"] = last_match(r"^In-flight limit:\s*(\d+)", text, int)
    out["batches_submitted"] = last_match(r"^Total batches submitted:\s*(\d+)", text, int)
    out["batches_sent"] = last_match(r"^Total batches sent:\s*(\d+)", text, int)
    out["payload_sent_mb"] = last_match(r"^Total payload sent \(MB\):\s*" + FLOAT, text)
    out["goodput_avg_gbps"] = last_match(r"^Goodput \(Gbps\):\s*" + FLOAT, text)
    out["est_throughput_gbps"] = last_match(r"^Estimated effective throughput \(Gbps\):\s*" + FLOAT, text)
    out["send_errors"] = last_match(r"^Send errors:\s*(\d+)", text, int)

    # Batches read: last progress line per file index.
    last_read = {}
    for idx, n in re.findall(r"^\[File (\d+)\]\s+Batches read:\s*(\d+)", text, re.M):
        last_read[idx] = int(n)
    out["batches_read"] = sum(last_read.values()) if last_read else None

    # Periodic [Send] lines (not the final one): interval goodput and in-flight level.
    intervals, at_limit, low = [], 0, 0
    periodic = 0
    for m in SEND_LINE.finditer(text):
        goodput_txt = m.group(5)
        if "(final)" in goodput_txt:
            continue
        periodic += 1
        g = re.match(FLOAT + r" Gbps \(last", goodput_txt)
        if g:
            intervals.append(float(g.group(1)))
        k, limit = int(m.group(6)), int(m.group(7))
        at_limit += k >= limit
        low += k <= 1
    if intervals:
        core = intervals[2:-2] if len(intervals) >= 6 else intervals
        out["goodput_steady_gbps"] = statistics.median(core)
    else:
        out["goodput_steady_gbps"] = out["goodput_avg_gbps"]
    out["inflight_at_limit_frac"] = at_limit / periodic if periodic else None
    out["inflight_low_frac"] = low / periodic if periodic else None
    return out


# ------------------------------------------------------------------ receiver log
def parse_receiver(text):
    out = {}
    final = text.split("Reception Complete", 1)[1] if "Reception Complete" in text else ""
    src = final or text
    out["batches_received"] = last_match(r"^\s*Batches received:\s*(\d+)", src, int)
    out["dataid_mismatches"] = last_match(r"DataID mismatches:\s*(\d+)", src, int)
    out["reas_batch_loss"] = last_match(r"^\s*Batch loss:\s*(\d+)", final, int) if final else None
    out["reas_enqueue_loss"] = last_match(r"^\s*Enqueue loss:\s*(\d+)", final, int) if final else None
    out["reas_data_errors"] = last_match(r"^\s*Data errors:\s*(\d+)", final, int) if final else None
    lost_line = re.search(r"Batches lost so far.*?\):(.*)$", final, re.M) if final else None
    frags = [int(f) for f in re.findall(r"<\d+:\d+/(\d+)>", lost_line.group(1))] if lost_line else []
    out["lost_batches_listed"] = len(frags) if final else None
    out["lost_frags_median"] = statistics.median(frags) if frags else None
    out["receiver_final"] = bool(final)
    return out


# ------------------------------------------------------------------ host samples
def load_meta(run_dir, prefix):
    meta = {}
    for line in read_text(os.path.join(run_dir, f"{prefix}_meta.txt")).splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            meta[k] = v
    return meta


def load_rows(path):
    try:
        with open(path, newline="") as f:
            return list(csv.DictReader(f))
    except OSError:
        return []


def active_window(rows, byte_col):
    """Indices [lo, hi) of the steady window, from per-interval rates of byte_col."""
    if len(rows) < 3:
        return None, []
    ts = [float(r["ts"]) for r in rows]
    vals = [int(r[byte_col]) for r in rows]
    rates = []
    for i in range(1, len(rows)):
        dt = ts[i] - ts[i - 1]
        rates.append((vals[i] - vals[i - 1]) * 8 / dt / 1e9 if dt > 0 else 0.0)
    peak = max(rates) if rates else 0.0
    if peak <= 0:
        return None, rates
    active = [i for i, r in enumerate(rates) if r > 0.1 * peak]
    lo, hi = active[0], active[-1] + 1
    if hi - lo > 6:
        lo, hi = lo + 2, hi - 2
    return (lo, hi), rates


def host_metrics(run_dir, prefix, byte_col, pkt_col):
    """NIC rate, packet rate and CPU over the steady window, plus whole-run counter deltas."""
    rows = load_rows(os.path.join(run_dir, f"{prefix}_host.csv"))
    meta = load_meta(run_dir, prefix)
    out = {"window": None}
    if len(rows) < 3:
        return out
    win, rates = active_window(rows, byte_col)
    first, last = rows[0], rows[-1]
    for col in ("rx_drop", "tx_drop", "udp_rcvbuferr", "udp_sndbuferr", "udp_inerr", "udp_noports"):
        out[col] = int(last[col]) - int(first[col])
    if win is None:
        return out
    lo, hi = win
    out["window"] = (float(rows[lo]["ts"]), float(rows[hi]["ts"]))
    out["gbps"] = statistics.median(rates[lo:hi])
    a, b = rows[lo], rows[hi]
    dt = float(b["ts"]) - float(a["ts"])
    if dt > 0:
        out["kpps"] = (int(b[pkt_col]) - int(a[pkt_col])) / dt / 1e3
        ncpu = int(meta.get("ncpu", "0") or 0) or len(a["percpu"].split(";"))
        dbusy = int(b["cpu_busy"]) - int(a["cpu_busy"])
        dtotal = int(b["cpu_total"]) - int(a["cpu_total"])
        out["cpu_cores"] = dbusy / dtotal * ncpu if dtotal > 0 else None
    return out


def thread_metrics(run_dir, prefix, window):
    """CPU of e2sar-root threads over the window: parent process, reader children, busiest thread."""
    rows = load_rows(os.path.join(run_dir, f"{prefix}_threads.csv"))
    meta = load_meta(run_dir, prefix)
    if not rows or window is None:
        return {}
    clk = float(meta.get("clk_tck", "100") or 100)
    t0, t1 = window
    pids = {r["pid"] for r in rows}
    # The main e2sar-root process is the one whose parent is not another e2sar-root.
    parents = {r["pid"] for r in rows if r["ppid"] not in pids}
    first, last = {}, {}
    for r in rows:
        ts = float(r["ts"])
        if ts < t0 - 0.5 or ts > t1 + 0.5:
            continue
        key = (r["pid"], r["tid"])
        jiffies = int(r["utime"]) + int(r["stime"])
        if key not in first:
            first[key] = (ts, jiffies, r["pid"] in parents)
        last[key] = (ts, jiffies)
    span = t1 - t0
    if span <= 0:
        return {}
    parent_cores = child_cores = 0.0
    max_pct = 0.0
    for key, (ts0, j0, is_parent) in first.items():
        ts1, j1 = last[key]
        cpu_s = (j1 - j0) / clk
        cores = cpu_s / span
        if ts1 > ts0:
            max_pct = max(max_pct, 100.0 * cpu_s / (ts1 - ts0))
        if is_parent:
            parent_cores += cores
        else:
            child_cores += cores
    return {"parent_cores": parent_cores, "child_cores": child_cores, "max_thread_pct": max_pct}


# ------------------------------------------------------------------ one run
def limit_hint(m):
    """Rough reading of the bottleneck signals table in the spec. A hint, not a verdict."""
    hints = []
    loss = m.get("loss_frac")
    if (m.get("rcv_udp_rcvbuferr") or 0) > 0:
        hints.append("receiver-sockets")
    if (m.get("reas_enqueue_loss") or 0) > 0:
        hints.append("receiver-consumer")
    # Receive-thread CPU% is not used: E2SAR's receive loop busy-polls (select() timeout is
    # not reset), so its threads sit near 100% at any rate. See the spec's findings.
    if loss is not None and loss > LOSS_THRESHOLD and not hints:
        hints.append("path-loss")
    if (m.get("send_errors") or 0) > 0 or (m.get("snd_udp_sndbuferr") or 0) > 0:
        hints.append("sender-socket-errors")
    at_limit = m.get("inflight_at_limit_frac")
    low = m.get("inflight_low_frac")
    if low is not None and low >= 0.5:
        hints.append("reading")
    elif at_limit is not None and at_limit >= 0.5:
        hints.append("send-side")
    return "+".join(hints) if hints else ""


def parse_run(run_dir):
    params = parse_params(run_dir)
    m = {c: None for c in COLUMNS}
    for k in ("run_id", "phase", "started", "parallel", "repeat", "numsocks", "bufsize_mb", "rate",
              "max_inflight", "sendmmsg", "recv_threads", "event_timeout_ms", "files"):
        m[k] = params.get(k)
    m["run_id"] = m["run_id"] or os.path.basename(os.path.normpath(run_dir))
    m["sender_wall_s"] = params.get("sender_wall_s")
    m["worker_left_registered"] = params.get("worker_left_registered", "false")

    m.update(parse_sender(read_text(os.path.join(run_dir, "sender.log"))))
    recv = parse_receiver(read_text(os.path.join(run_dir, "receiver.log")))
    receiver_final = recv.pop("receiver_final")
    m.update(recv)

    sent, received = m.get("batches_sent"), m.get("batches_received")
    if sent and received is not None:
        m["loss_frac"] = max(0.0, 1.0 - received / sent)
        if m.get("goodput_steady_gbps") is not None:
            m["delivered_gbps"] = m["goodput_steady_gbps"] * min(1.0, received / sent)

    snd = host_metrics(run_dir, "sender", "tx_bytes", "tx_packets")
    rcv = host_metrics(run_dir, "recv", "rx_bytes", "rx_packets")
    m["snd_tx_gbps"], m["snd_tx_kpps"], m["snd_cpu_cores"] = snd.get("gbps"), snd.get("kpps"), snd.get("cpu_cores")
    m["snd_tx_drop"], m["snd_udp_sndbuferr"] = snd.get("tx_drop"), snd.get("udp_sndbuferr")
    m["rcv_rx_gbps"], m["rcv_rx_kpps"], m["rcv_cpu_cores"] = rcv.get("gbps"), rcv.get("kpps"), rcv.get("cpu_cores")
    m["rcv_rx_drop"], m["rcv_udp_rcvbuferr"] = rcv.get("rx_drop"), rcv.get("udp_rcvbuferr")
    m["rcv_udp_inerr"], m["rcv_udp_noports"] = rcv.get("udp_inerr"), rcv.get("udp_noports")

    st = thread_metrics(run_dir, "sender", snd.get("window"))
    m["snd_parent_cores"], m["snd_reader_cores"] = st.get("parent_cores"), st.get("child_cores")
    m["snd_max_thread_pct"] = st.get("max_thread_pct")
    rt = thread_metrics(run_dir, "recv", rcv.get("window"))
    if rt:
        m["rcv_proc_cores"] = rt["parent_cores"] + rt["child_cores"]
        m["rcv_max_thread_pct"] = rt["max_thread_pct"]

    drops = [m.get(k) for k in ("rcv_udp_rcvbuferr", "rcv_rx_drop", "snd_udp_sndbuferr", "snd_tx_drop")]
    if all(d is not None for d in drops):
        # InErrors already includes RcvbufErrors, so count it only beyond that.
        extra_inerr = max(0, (m.get("rcv_udp_inerr") or 0) - (m.get("rcv_udp_rcvbuferr") or 0))
        m["host_drops"] = sum(drops) + extra_inerr + (m.get("reas_enqueue_loss") or 0)
        lost = (sent - received) if (sent is not None and received is not None) else None
        if lost is not None:
            m["path_loss_batches"] = lost if m["host_drops"] == 0 else 0

    if os.path.exists(os.path.join(run_dir, "failure.txt")) or params.get("sender_rc", "0") != "0":
        m["status"] = "failed"
    elif not receiver_final or sent is None:
        m["status"] = "incomplete"
    elif (m.get("loss_frac") or 0) > LOSS_THRESHOLD or (m.get("dataid_mismatches") or 0) > 0:
        m["status"] = "loss"
    else:
        m["status"] = "ok"
    m["limit_hint"] = limit_hint(m)
    return m


def fmt(v):
    if v is None:
        return ""
    if isinstance(v, float):
        return f"{v:.6g}" if abs(v) < 1e-3 and v != 0 else f"{v:.4f}".rstrip("0").rstrip(".")
    return str(v)


# ------------------------------------------------------------------ commands
def append(results, run_dirs):
    rows = load_rows(results)
    new = [parse_run(d) for d in run_dirs]
    ids = {r["run_id"] for r in new}
    rows = [r for r in rows if r.get("run_id") not in ids]
    rows.extend({c: fmt(r.get(c)) for c in COLUMNS} for r in new)
    os.makedirs(os.path.dirname(os.path.abspath(results)), exist_ok=True)
    tmp = results + ".tmp"
    with open(tmp, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=COLUMNS, extrasaction="ignore")
        w.writeheader()
        for r in rows:
            w.writerow({c: r.get(c, "") for c in COLUMNS})
    os.replace(tmp, results)
    for r in new:
        print(f"{r['run_id']}: {r['status']}, goodput {fmt(r.get('goodput_steady_gbps'))} Gbps, "
              f"loss {fmt(r.get('loss_frac'))}, hint {r['limit_hint'] or '-'}")


def show(run_dirs):
    for d in run_dirs:
        m = parse_run(d)
        print(f"== {m['run_id']}")
        for c in COLUMNS:
            if m.get(c) is not None:
                print(f"  {c:24s} {fmt(m[c])}")


def table(results, phase):
    rows = load_rows(results)
    if phase:
        rows = [r for r in rows if r.get("phase") == phase]
    print("| " + " | ".join(TABLE_COLUMNS) + " |")
    print("|" + "|".join(" --- " for _ in TABLE_COLUMNS) + "|")
    for r in rows:
        print("| " + " | ".join(r.get(c, "") for c in TABLE_COLUMNS) + " |")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--append", metavar="RESULTS_CSV")
    g.add_argument("--show", action="store_true")
    g.add_argument("--table", metavar="RESULTS_CSV")
    ap.add_argument("--phase")
    ap.add_argument("run_dirs", nargs="*")
    a = ap.parse_args()
    if a.table:
        table(a.table, a.phase)
    elif a.show:
        show(a.run_dirs)
    else:
        if not a.run_dirs:
            ap.error("--append needs at least one run directory")
        append(a.append, a.run_dirs)


if __name__ == "__main__":
    sys.exit(main())
