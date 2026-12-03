# LB parameter sweep tooling

Scripts for the sending-rate sweep in
[`specs/12-03-26-parameter-sweep-test.md`](../../specs/12-03-26-parameter-sweep-test.md). The
sender (`e2sar-root --send`) runs on ejfat-fs and the receiver (`e2sar-root --recv --nosave`) on
one Perlmutter login node, both in the `e2sar-utils` image, through the EJFAT load balancer.
Everything is driven over ssh from a workstation.

| File | Runs on | Purpose |
| --- | --- | --- |
| `run_point.sh` | workstation | Runs one sweep point: receiver up and registered, samplers, sender, drain, receiver stop (SIGINT, so it deregisters), collect, parse |
| `sample_host.sh` | both hosts (copied over by `run_point.sh`) | Every 1 s: CPU (total and per CPU), NIC bytes/packets/drops, UDP counters, and per-thread CPU of `e2sar-root` processes, read from `/proc` |
| `remote.sh` | workstation | Runs a command (or a stdin script, or `--uri` with `EJFAT_URI` exported) on `sender` or `recv`, under bash, with the ssh options and jump host from `sweep.conf` |
| `nic_sampler.sh` | either host (copy over) | Every 1 s, all `ethtool -S` counters of the given interfaces (NIC pause, drop and discard counters; Slingshot `rx_ok_ieee`/`rx_pkt_drop_*`). Used to locate packet loss (report section 1.4.1) |
| `parse_runs.py` | workstation | Run directory → one row of `results.csv` (goodput, loss, CPU, NIC, UDP errors, a bottleneck hint); also prints markdown tables |
| `sweep.conf.example` | — | Template for `sweep.conf` (hosts, LB URI file, image, paths, interfaces) |

## Setup

1. `cp tests/lb_sweep/sweep.conf.example tests/lb_sweep/sweep.conf` and fill it in.
   `sweep.conf` is git-ignored.
2. Put the LB instance URI (one line, `ejfats://<token>@...`) in the file named by
   `EJFAT_URI_FILE`, outside the repo. The runner sends it to the hosts on stdin. It never
   appears on a command line, in `ps`, or in any log.
3. Passwordless ssh (`BatchMode`) to both hosts. For Perlmutter, use the sshproxy key
   (`~/.ssh/nersc`, valid 24 h). You can't reach individual login nodes from outside NERSC,
   so the runner jumps through `perlmutter.nersc.gov` to the pinned node's internal name
   (`RECV_HOST=login15`, `RECV_PROXY`, `RECV_SSH_OPTS` in `sweep.conf`). Check it with
   `ssh -o ProxyCommand='ssh perlmutter.nersc.gov -W %h:%p' -o HostKeyAlias=login15.chn.perlmutter.nersc.gov login15 hostname`.
4. Pull the image on both hosts (`podman pull` on ejfat-fs, `podman-hpc pull` on Perlmutter).

## Running a point

```bash
tests/lb_sweep/run_point.sh --run-id p4-n08 --phase 4 --repeat 8 --files 8
tests/lb_sweep/run_point.sh --run-id p2b-r3-t4 --phase 2b --repeat 8 --parallel 2 --rate 3 --recv-threads 4
tests/lb_sweep/run_point.sh --run-id x --repeat 8 --dry-run      # print the remote commands only
```

Each run writes `LOCAL_OUT_DIR/<run-id>/` (default `tmp/sweep/`, untracked):
- `params.env`
- `sender.log` and `receiver.log`
- `{sender,recv}_{host,threads}.csv` and `{sender,recv}_meta.txt`
- `lb_status_{before,registered,after}.txt`
- `runner.log`, plus `failure.txt` if the run could not complete

It also adds or replaces the run's row in `LOCAL_OUT_DIR/results.csv`.

The runner refuses to start if an `e2sar` container or a start-script loop is already running
on either host, or if any worker is registered on the LB. On any failure, and on Ctrl+C, it
stops the receiver with SIGINT and kills the samplers.

## Ad hoc commands on the hosts

```bash
tests/lb_sweep/remote.sh sender 'uptime; podman ps'
tests/lb_sweep/remote.sh recv 'df -h /images'
tests/lb_sweep/remote.sh recv --uri 'podman-hpc run --rm --network=host -e EJFAT_URI <image> -- lbadm -4 -v --status'
tests/lb_sweep/remote.sh sender < some_check.sh
```

To run the sweep without approval prompts, allow these in `.claude/settings.local.json`:
`Bash(tests/lb_sweep/run_point.sh *)`, `Bash(tests/lb_sweep/remote.sh *)`,
`Bash(tests/lb_sweep/parse_runs.py *)`, `Bash(python3 tests/lb_sweep/parse_runs.py *)`.

## Results

```bash
tests/lb_sweep/parse_runs.py --table tmp/sweep/results.csv --phase 4     # markdown table
tests/lb_sweep/parse_runs.py --show tmp/sweep/p4-n08                    # all metrics of a run
tests/lb_sweep/parse_runs.py --append tmp/sweep/results.csv tmp/sweep/*/ # re-parse everything
```

`status` is one of these:

| Status | Meaning |
| --- | --- |
| `ok` | Loss ≤ 0.01%, no data ID mismatches |
| `loss` | Loss above 0.01%, or data ID mismatches |
| `incomplete` | The receiver's final statistics are missing |
| `failed` | The runner or the sender failed |

`limit_hint` applies the bottleneck table from the spec mechanically. It is a starting point
for reading the run, not a verdict.
