# Heisenberg Monitor

**Version:** 2.0.0 (2026-08-22)
**Cluster:** Heisenberg — Ilum School of Sciences / CNPEM
**Head node:** work0
**Compute nodes:** work0–work9 (GPU nodes: work1 3×T4, work4 1×4090, work5–6 2×4090, work8 1×3060)

What started as a single policy-enforcement script (`monitor.sh`, v1.8.0) is now
the monitoring and advising toolchain for the whole cluster. This repository
holds the scripts that live in `/root/monitoring`; the components deployed to
system paths are listed in [Architecture](#architecture) with their locations.

---

## Architecture

| Component | Path | Trigger | Purpose |
|---|---|---|---|
| `monitor.sh` | repo / cron | `*/10min --kill` | Queue-bypass + GPU-usage enforcement |
| `daily-report.sh` | repo / cron | `07:30` | Daily health digest e-mailed to the admin |
| `slurm-prolog-advisor.sh` | repo → `/etc/slurm/` | PrologSlurmctld | Enqueues job for advice (must return instantly) |
| `slurm-epilog-advisor.sh` | repo → `/etc/slurm/` | EpilogSlurmctld | Enqueues finished job for efficiency report |
| `slurm-advisor-enqueue` | `/usr/local/sbin/` | called by hooks | Spool writer (queue in `/root/monitoring/`) |
| `slurm-advisor-runner` | `/usr/local/sbin/` | queue drain, `MAX_PAR=3` | The advisor brain: builds prompts, calls IlumA, e-mails users |
| `ask-iluma` | `/usr/local/bin/` | library | LLM client with retry ladder (see below) |
| `classify-proc` | `/usr/local/sbin/` | called by monitor.sh | LLM-assisted process classification |
| `slurm-scope-guard` | `/usr/local/sbin/` | cron `*/15min` | Repairs the `slurmstepd.scope` cgroup holder |
| `vasp-hang-watch.sh` | `/usr/local/sbin/` | cron `*/10min` | Captures genuinely frozen VASP jobs; directory-collision alerts |
| `graph_mailer.py` | repo, symlinked as `sendmail` | all e-mail | Delivery via Microsoft Graph API (no local MTA) |

The LLM ("IlumA") is a Qwen3.5-MoE 122B served by vLLM on work9 (Docker stack,
outside this repo). All prompt/response pairs are archived (see
[Auditability](#auditability)).

---

## monitor.sh — what changed since 1.8.0

### Detection is now UID-based, not name-based
Cluster users are identified by UID range (`MIN_CLUSTER_UID=1000000`; LDAP UIDs
start above it), with the UID read from the **remote node's** `ps`, never
resolved on work0. This removed an entire class of false positives that
name-lists could not keep up with: `Claude`, `snap`, `nvidia-smi`'s persistence
daemon, `_chrony`, `gdm-greeter` — system accounts whose names vary per node.

### Enforcement kills exact PIDs, never `pkill -u`
`kill_bypass_procs()` ships the offending PID list to the node, re-verifies
each PID's owner there (`stat -c %U /proc/<pid>`), TERMs, waits 5 s, KILLs the
survivors. v1.8 used `pkill -u`, which also killed the user's SSH sessions and
editors. Usernames are regex-validated before any remote interpolation.

### GPU enforcement has three cases instead of one
Per job, counting **distinct `gpu_uuid`** in `nvidia-smi --query-compute-apps`
(one PID can drive two GPUs):

| Case | Response |
|---|---|
| 0 GPUs used | warn each cycle, cancel at `KILL_THRESHOLD` (2 cycles ≈ 20 min) |
| some but not all reserved GPUs used | warn every 2 cycles, cancel at cycle 6 (≈ 1 h) |
| all GPUs used | counters reset |

The 1-hour grace for partial use protects multi-phase jobs (long single-GPU
pre-processing before distributing). The user gets two warnings before the
cancel, each stating the deadline.

### LLM-assisted classification of unknown processes
Processes that are neither session tools nor known compute codes go to
`classify-proc` (cache: `proc-classification.tsv`, ≤5 novel names per run).
The design is fail-closed and asymmetric: only a `FERRAMENTA` verdict can
exonerate a process; `CALCULO`/`DESCONHECIDO` never soften enforcement, and an
LLM failure changes nothing.

### Other fixes
- `KILL_THRESHOLD` default is now **2** (≈ 20 min).
- Stale flag counters expire after `BYPASS_STALE_MIN=25` min, so an old
  `[1/2]` from yesterday can't turn today's first offence into a kill.
- Every enforcement action is appended to `audit.log` (CSV: timestamp, node,
  user, PIDs/job, action) — the daily report reads it.

---

## daily-report.sh (new)

Collects,every morning: node connectivity and mounts, slurmd state, disk, CPU/GPU
temperatures, chassis data via IPMI, **BMC event-log diagnostics** (24 h window,
per-PSU vs aggregate power events, voltage, ECC), SSH failures and their source
IPs, CrowdSec state including bouncer last-pull, sudo usage, package changes,
slurmctld errors, and the **docker group watch** (see Security). The digest goes
through IlumA with objective classification triggers (no free-form investigation
allowed) and is e-mailed to the admin. Details: `DAILY-REPORT.md`.

## IlumA job advisor (new)

- **Prolog**: advice at submission (missing `-t`, oversized CPUs, GPU requested
  but never used by the script, `/mnt/ceph_home` leftovers…). Informative tone,
  job is never blocked.
- **Epilog**: efficiency report after ≥5 min jobs — measured CPU efficiency,
  memory peak vs request, and a concrete `--mem` suggestion computed in bash
  (1.5× observed, capped at 95% of the largest node — never by the LLM).
- Guards learned the hard way: the Slurm ≤25.11.2 accounting regression
  (TotalCPU=0 on COMPLETED jobs), OOM-inverted advice, lower-bound labelling on
  interrupted jobs, MaxRSS×ntasks shared-page overestimation, binary submit
  scripts, jobs already dead at prolog time.
- `ask-iluma` retry ladder: empty answer (reasoning loop) → retry same params →
  retry with `enable_thinking=false`. `--max-tokens 10000` after measuring that
  loops at 20000 burned ~4 min of GPU each (58 loops = 4.7 GPU-hours in 4 days).

## slurm-scope-guard (new)

slurmd only creates the `slurmstepd.scope` cgroup when the directory does not
exist; if the permanent holder process dies, the next job on the node fails with
`launch failed requeued held`. The guard detects `NOSCOPE`/`NOHOLDER`, repairs
(restart slurmd / recreate holder), and e-mails the admin. Found the hard way —
root cause in `_init_slurmd_system_scope()` (Slurm cgroup/v2 plugin).

## vasp-hang-watch.sh (new)

Captures diagnostics (stack traces of all ranks) when a VASP job shows no
progress for 3600 s across **three** files (OUTCAR, OSZICAR, `slurm-<id>.out` —
OUTCAR mtime alone lies under block buffering). One capture per freeze episode.
Also detects two same-user jobs writing to the **same directory** (mutual
corruption; alert-only, never cancels).

---

## Security

- The `docker` group equals root (`docker run -v /:/host`). The daily report
  diffs its membership on every node against `docker-group-baseline.txt`
  (not in git); any name outside the baseline is flagged `NOVO` as a critical
  trigger. Sockets are checked for permissive modes.
- User-supplied strings (usernames, process names) are regex-validated before
  entering any remote shell command.
- The advisor reads user files only via `runuser` as the job owner — root never
  opens paths a user controls (symlink-attack surface).
- `advisor-sent/` (user job data) is 0700/0600, root-only, ignored by git.
- Never `pkill -f` anywhere in the toolchain: it matches the invoking command
  line itself.

## Auditability

| Artifact | Where | Retention |
|---|---|---|
| Enforcement actions | `audit.log` | unbounded (CSV) |
| Every e-mail sent | `advisor-sent/<job>-<mode>.html` | 90 days |
| Every LLM consult (prompt + raw response) | `advisor-sent/prompts/<job>-<mode>.txt` | 90 days |
| E-mail delivery receipts | `notify.log` | unbounded |

The prompt log exists because "OK" verdicts send no e-mail — without it, most
consults would leave no trace of what was asked.

---

## Cron (currently active)

```
*/10 * * * * /root/monitoring/monitor.sh --kill
30 7  * * * /root/monitoring/daily-report.sh
*/10 * * * * /usr/local/sbin/vasp-hang-watch.sh
*/15 * * * * /usr/local/sbin/slurm-scope-guard
```

## E-mail

Unchanged from v1.8: `sendmail` is a symlink to `graph_mailer.py` (Microsoft
Graph API, OAuth2 client credentials in `graph_mailer.conf`, not in git). User
addresses resolved from LDAP; unresolvable addresses fall back to the admin so
nothing is silently lost. User-facing messages are written in Brazilian
Portuguese.
