# Heisenberg Monitor

**Version:** 2.1.0 (2026-08-22)

Monitoring, policy enforcement and LLM-assisted advice for a Slurm cluster.
Built for and running on **Heisenberg** (Ilum School of Sciences / CNPEM),
packaged so it can be installed elsewhere.

What started as a single enforcement script (`monitor.sh` v1.8.0) is now a
toolchain: queue-bypass and GPU-usage enforcement, per-job advice at submission
and efficiency reports at completion, a daily health digest, a cgroup-scope
repair guard, and a VASP freeze watchdog.

Everything is shell plus one Perl script — no build step, no runtime deps
beyond what a Slurm head node already has.

## Install

```bash
git clone https://github.com/jamesmalmeida/Heisenberg-Monitor.git
cd Heisenberg-Monitor
sudo ./install.sh                 # deploys everything, creates the config
sudo $EDITOR /etc/heisenberg-monitor.conf
```

| Command | What it does |
|---|---|
| `make install` | Deploy to system paths (root) |
| `make check` | Diff deployed files against the repo; non-zero exit on divergence |
| `make test` | Syntax check + secret scan — run before committing |
| `make dry-run` | Show what would be installed, write nothing |

`make check` is not decoration. The repo's copies of the Slurm hooks had already
drifted from the deployed ones — the tracked version was a pre-spool variant
that analysed jobs inline, while production ran the enqueue-only wrapper. Any
package that merely copies files recreates that. Put `make check` in cron.

## Configuration

Site-specific values live in `/etc/heisenberg-monitor.conf`, never in git
(see `heisenberg-monitor.conf.example`): admin address, LDAP search base,
`MIN_CLUSTER_UID`, runtime directory, the VASP directory-collision watch list,
and `REPORT_ICON` — an emoji prefixed to the daily report's subject so it stands
out among the cluster's other automated mail. Keep it stable: an icon that
changes is useless both as a filter and as something the eye recognises. Every component sources it and falls back to safe defaults — mail to
`root@localhost`, no LDAP lookup — so a missing config degrades rather than
breaks.

Secrets stay outside both the repo and that file:

| File | Mode | Holds |
|---|---|---|
| `$MONITOR_DIR/.llm_key` | 0600 | LLM endpoint and API key |
| `graph_mailer.conf` | 0600 | Microsoft Graph OAuth2 client credentials |

`./check-secrets.sh` scans tracked (or staged) files for real e-mail addresses,
machine IPs and LDAP bases. Generic RFC1918 network definitions are deliberately
allowed — scrubbing those would make the network documentation incoherent.

Patterns that are specific to *your* site (institution domain, internal network
prefixes, server names) go in `check-secrets.local`, which is gitignored — see
`check-secrets.local.example`. The scanner itself stays versioned: a security
gate nobody can read or review is worth little, and `make test` depends on it.
But it must not *carry* the data it looks for. It did until 2026-08-23 — the
institution's domain was hardcoded in the pattern list, and the file excluded
itself from its own scan, so it never reported itself. The self-exclusion is now
limited to `*.example` files.

## Repository layout

| Path | Installs to |
|---|---|
| `bin/` | `/usr/local/bin` |
| `sbin/` | `/usr/local/sbin` |
| `etc/slurm/` | `/etc/slurm` (Slurm hooks) |
| `lib/` | `$MONITOR_DIR` (default `/root/monitoring`) |

`lib/graph_mailer.py` **is Perl**, despite the extension — `/usr/sbin/sendmail`
is a symlink to it, so the name is load-bearing and was left alone.

---

## Architecture

| Component | In repo | Trigger | Purpose |
|---|---|---|---|
| `monitor.sh` | `lib/` → `$MONITOR_DIR` | `*/10min --kill` | Queue-bypass + GPU-usage enforcement |
| `daily-report.sh` | `lib/` → `$MONITOR_DIR` | `07:30` | Daily health digest e-mailed to the admin |
| `slurm-prolog-advisor.sh` | `etc/slurm/` | PrologSlurmctld | Enqueues job for advice (must return instantly) |
| `slurm-epilog-advisor.sh` | `etc/slurm/` | EpilogSlurmctld | Enqueues finished job for efficiency report |
| `slurm-advisor-enqueue` | `sbin/` | called by hooks | Spool writer (queue in `/root/monitoring/`) |
| `slurm-advisor-runner` | `sbin/` | queue drain, `MAX_PAR=3` | The advisor brain: builds prompts, calls IlumA, e-mails users |
| `ask-iluma` | `bin/` | library | LLM client with retry ladder (see below) |
| `classify-proc` | `sbin/` | called by monitor.sh | LLM-assisted process classification |
| `slurm-scope-guard` | `sbin/` | cron `*/15min` | Repairs the `slurmstepd.scope` cgroup holder |
| `vasp-hang-watch.sh` | `sbin/` | cron `*/10min` | Captures genuinely frozen VASP jobs; directory-collision alerts |
| `graph_mailer.py` | `lib/`, symlink `sendmail` | all e-mail | Delivery via Microsoft Graph API (no local MTA) |

The LLM is reached through `ask-iluma`, which speaks the OpenAI chat-completions
API — any compatible endpoint works (configured in `.llm_key`). The reference
deployment uses a Qwen3.5-MoE served by vLLM. All prompt/response pairs are
archived; see [Auditability](#auditability).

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
- **The admin is e-mailed only when something was actually killed.** Previously
  every detection sent mail; over a sample week that was 43 flag-only events
  against 10 real actions, so four in five messages asked for attention on
  something that resolved itself next cycle — and the mail stopped being read.
  Flag-only detections still land in `audit.log` and surface once a day in the
  daily report. Immediate mail for the irreversible, daily digest for the rest.
- Stale flag counters expire after `BYPASS_STALE_MIN=25` min, so an old
  `[1/2]` from yesterday can't turn today's first offence into a kill.
- Every enforcement action is appended to `audit.log` (CSV: timestamp, node,
  user, PIDs/job, action) — the daily report reads it.

---

## daily-report.sh (new)

> **Site-specific.** Its LLM triage rules encode this cluster's hardware —
> which nodes have a BMC, per-node inlet-temperature thresholds, which nodes
> are comparable to each other. Node names and the `NODES`/`GPU_NODES` lists
> are meant to be edited for another site; a blind find-and-replace produces
> nonsense rules. Treat this file as a worked example, not a drop-in.

Collects,every morning: node connectivity and mounts, slurmd state, disk, CPU/GPU
temperatures, chassis data via IPMI, **BMC event-log diagnostics** (24 h window,
per-PSU vs aggregate power events, voltage, ECC), SSH failures and their source
IPs, CrowdSec state including bouncer last-pull, sudo usage, package changes,
slurmctld errors, and the **docker group watch** (see Security). The digest goes
through IlumA with objective classification triggers (no free-form investigation
allowed) and is e-mailed to the admin.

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

## Cron

```
*/10 * * * * $MONITOR_DIR/monitor.sh --kill
30 7  * * * $MONITOR_DIR/daily-report.sh
*/10 * * * * /usr/local/sbin/vasp-hang-watch.sh
*/15 * * * * /usr/local/sbin/slurm-scope-guard
```

Optionally, to catch drift between the repo and what is deployed:

```
0 6 * * 1 cd /opt/heisenberg-monitor && ./install.sh --check
```

## E-mail

`sendmail` is a symlink to `graph_mailer.py` (Perl; Microsoft Graph API, OAuth2
client credentials in `graph_mailer.conf`, not in git). There is no local MTA.
User addresses are resolved from LDAP using `LDAP_BASE`; if it is empty or the
lookup fails, mail falls back to `ADMIN_EMAIL` so nothing is silently lost.

Sites not using Microsoft Graph can point `/usr/sbin/sendmail` at a real MTA —
every component shells out to `sendmail` and parses nothing back.

User-facing messages are written in Brazilian Portuguese.
