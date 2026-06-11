#!/bin/bash

RECIPIENT="james.almeida@ilum.cnpem.br"
KILL=0
KILL_THRESHOLD=3
STATE_DIR="/root/monitoring/state"
mkdir -p "$STATE_DIR"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -k|--kill) KILL=1 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
    shift
done

nocheck="167
avahi
colord
cups-browsed
fwupd-refresh
gdm
gnome-remote-desktop
grafana
kernoops
lp
messagebus
munge
nobody
nslcd
nvidia-persistenced
nvidia_persistenced
nvidia_gpu_exporter
openldap
polkitd
postfix
prometheus
root
_rpc
rtkit
slurm
statd
syslog
systemd-oom
systemd-resolve
systemd-timesync
USER
whoopsie
www-data
mysql
wazuh"

# Login/session processes spawned automatically on SSH login — filtered from
# the process listing so only real compute processes remain visible.
session_procs="(sd-pam)
ar
as
atop
bash
btop
c++
cc
cmake
dbus-daemon
emacs
g++
gcc
gedit
gfortran
glances
gmake
htop
hx
icc
icx
ifort
ifx
iotop
joe
kate
ld
make
meson
micro
nano
ne
ninja
nmon
nvim
pico
pip
pip3
conda
pipewire
pipewire-pulse
sftp-server
sh
snapd-desktop-i
snapd-desktop-integration
ssh
sshd
systemd
top
vi
vim
watch
wireplumber
xdg-document-po
xdg-document-portal
xdg-permission-
xdg-permission-store"

is_session_proc() {
    for p in $session_procs; do [[ "$1" == "$p" ]] && return 0; done
    return 1
}

gpu_nodes=$(sinfo -h -p gpu -o "%n" 2>/dev/null | sort -u)
all_nodes=$(sinfo -h -o "%n" 2>/dev/null | sort -u)

is_gpu_node() {
    for gnode in $gpu_nodes; do [[ "$1" == "$gnode" ]] && return 0; done
    return 1
}

is_nocheck() {
    for u in $nocheck; do [[ "$1" == "$u" ]] && return 0; done
    return 1
}

warn() {
    local msg="$1"
    echo "  WARNING: $msg"
    warnings+="  - ${msg}"$'\n'
}

get_user_email() {
    ldapsearch -x -b "dc=work0" "(uid=$1)" mail 2>/dev/null | awk '/^mail:/ {print $2; exit}'
}

notify_user() {
    local user_email="$1" subject="$2" body="$3"
    local log="/root/monitoring/notify.log"
    {
        if [[ -n "$user_email" ]]; then
            printf 'To: %s\r\n' "$user_email"
            printf 'Cc: %s\r\n' "$RECIPIENT"
        else
            printf 'To: %s\r\n' "$RECIPIENT"
        fi
        printf 'Subject: %s\r\n' "$subject"
        printf 'MIME-Version: 1.0\r\n'
        printf 'Content-Type: text/html; charset=UTF-8\r\n'
        printf '\r\n'
        printf '%s\r\n' "$body"
    } | sendmail -t 2>>"$log"
    local rc=$?
    echo "$(date '+%Y-%m-%d %H:%M:%S') notify_user to=${user_email:-ADMIN_FALLBACK} subject='$subject' sendmail_rc=$rc" >> "$log"
}

warnings=""

# Remove stale GPU idle state files for jobs no longer in the queue
for _sf in "$STATE_DIR"/gpuidle_*; do
    [[ -f "$_sf" ]] || continue
    _jid="${_sf##*/gpuidle_}"
    squeue -j "$_jid" -h &>/dev/null || rm -f "$_sf"
done

for node in $all_nodes; do
    echo "=== Node: $node ==="

    # One pdsh call: per-user CPU% sum and process count
    # Output lines: "node: user cpu_pct proc_count"
    ps_summary=$(pdsh -w "$node" \
        "ps ax -o uname:32=,pcpu= | awk '{cpu[\$1]+=\$2; cnt[\$1]++} END {for(u in cpu) print u, cpu[u], cnt[u]}'" \
        2>/dev/null)

    # All running SLURM jobs on this node: jobid user cpus partition
    node_jobs=$(squeue -h -w "$node" --states=running --format="%i %u %C %P" 2>/dev/null)

    # Per-process detail for all nodes: used for bypass listing and GPU PID lookup
    # Output lines: "node: user pid comm"
    ps_detail=$(pdsh -w "$node" "ps ax -o uname:32=,pid=,pcpu=,comm=" 2>/dev/null)

    nvidia_output=""
    if is_gpu_node "$node"; then
        nvidia_output=$(pdsh -w "$node" "nvidia-smi" 2>/dev/null)
    fi

    # --- Phase 1: process owners vs SLURM allocations (queue bypass detection) ---
    nocheck_cpu_total=0

    while read -r _pfx user cpuusage processes; do
        [[ -z "$user" || "$user" =~ : ]] && continue

        if is_nocheck "$user"; then
            nocheck_cpu_total=$(awk -v total="$nocheck_cpu_total" -v add="${cpuusage:-0}" \
                'BEGIN {printf "%.2f", total + add}')
            continue
        fi

        user_jobs=$(echo "$node_jobs" | awk -v u="$user" '$2 == u {print $1}')
        allocatedcpus=0
        for job in $user_jobs; do
            job_cpus=$(scontrol show job "$job" | grep -o 'NumCPUs=[0-9]*' | cut -d= -f2)
            allocatedcpus=$((allocatedcpus + ${job_cpus:-0}))
        done

        echo "$user: $processes processes, ${cpuusage}% CPU, $allocatedcpus CPUs allocated in SLURM"
        if [[ -z "$user_jobs" ]]; then
            proc_list=$(echo "$ps_detail" | awk -v u="$user" -v skip="$session_procs" '
                BEGIN { n = split(skip, a, "\n"); for (i in a) ex[a[i]] = 1 }
                $2 == u && !ex[$5] && $4+0 >= 25 { cnt[$5]++ }
                END { for (p in cnt) out = out p "(" cnt[p] ") "; print out }
            ')
            if [[ -n "$proc_list" ]]; then
                _sf="$STATE_DIR/bypass_${user}_${node}"
                _count=$(cat "$_sf" 2>/dev/null || echo 0)
                _count=$((_count + 1))
                echo "$_count" > "$_sf"

                echo "    Processes: ${proc_list} [flagged ${_count}/${KILL_THRESHOLD}]"
                warnings+="    Processes: ${proc_list} [${_count}/${KILL_THRESHOLD}]"$'\n'

                if [[ $KILL -eq 1 && $_count -ge $KILL_THRESHOLD ]]; then
                    pdsh -w "$node" "pkill -u $user" 2>/dev/null
                    rm -f "$_sf"
                    warn "$user had processes on $node with no SLURM allocation - flagged ${_count}/${KILL_THRESHOLD}, processes killed"
                    user_email=$(get_user_email "$user")
                    notify_user "$user_email" \
                        "[SLURM] Seus processos no no $node foram encerrados" \
                        "<html><body>
<p>Prezado(a) <b>$user</b>,</p>
<p>Seus processos no no <b>$node</b> foram encerrados em $(date '+%d/%m/%Y %H:%M') porque voce estava utilizando recursos computacionais sem uma alocacao no SLURM por ${_count} verificacoes consecutivas (${KILL_THRESHOLD} necessarias para encerramento automatico).</p>
<p><b>Processos encerrados:</b> $proc_list</p>
<p>Por favor, submeta seus jobs atraves do SLURM. Executar jobs diretamente nos nos ignora a fila e prejudica outros usuarios.</p>
</body></html>"
                elif [[ $_count -ge $KILL_THRESHOLD ]]; then
                    warn "$user has processes on $node with no SLURM allocation - flagged ${_count}/${KILL_THRESHOLD} (threshold reached, enable --kill to enforce)"
                else
                    warn "$user has processes on $node with no SLURM allocation - flagged ${_count}/${KILL_THRESHOLD} (possible queue bypass)"
                fi
            else
                rm -f "$STATE_DIR/bypass_${user}_${node}"
                echo "  $user has processes on $node but no SLURM allocation - login session only"
            fi
        else
            rm -f "$STATE_DIR/bypass_${user}_${node}"
        fi
    done <<< "$ps_summary"

    echo "System users CPU total on $node: ${nocheck_cpu_total}%"
    echo ""

    # --- Phase 2: SLURM job utilization and GPU idle detection ---
    while IFS=' ' read -r job user cpus partition; do
        [[ -z "$job" ]] && continue

        # CPU ratio reuses the cached ps_summary — no extra pdsh call needed
        user_cpu=$(echo "$ps_summary" | awk -v u="$user" '$2 == u {print $3; exit}')
        cpu_usage=$(awk "BEGIN {printf \"%.2f\", ${user_cpu:-0}/100/${cpus:-1}}")
        echo "JOB $job USER $user CPUS $cpus CPU_USAGE $cpu_usage"

        if is_gpu_node "$node" && [[ "$partition" == "gpu" ]]; then
            pids=$(echo "$ps_detail" | awk -v u="$user" '$2 == u {print $3}')
            gpu_used=0
            declare -A reported_gpus

            for pid in $pids; do
                gpu_line=$(echo "$nvidia_output" | grep -w "$pid")
                [[ -z "$gpu_line" ]] && continue
                gpu_used=1
                gpu=$(echo "$gpu_line" | awk '{print $3}')
                if [[ -z "${reported_gpus[$gpu]:-}" ]]; then
                    gpu_util=$(echo "$nvidia_output" | grep -A1 "$gpu  NVIDIA" | tail -n1 | awk '{print $14}')
                    echo "  job $job is using $gpu_util of GPU $gpu"
                    reported_gpus[$gpu]=1
                fi
            done

            if [[ $gpu_used -eq 1 ]]; then
                rm -f "$STATE_DIR/gpuidle_${job}"
            else
                _sf="$STATE_DIR/gpuidle_${job}"
                _count=$(cat "$_sf" 2>/dev/null || echo 0)
                _count=$((_count + 1))
                echo "$_count" > "$_sf"

                if [[ $KILL -eq 1 && $_count -ge $KILL_THRESHOLD ]]; then
                    scancel "$job"
                    rm -f "$_sf"
                    warn "job $job (user $user) on GPU node $node had no GPU processes - flagged ${_count}/${KILL_THRESHOLD}, job cancelled"
                    user_email=$(get_user_email "$user")
                    notify_user "$user_email" \
                        "[SLURM] Seu job $job foi cancelado" \
                        "<html><body>
<p>Prezado(a) <b>$user</b>,</p>
<p>Seu job <b>$job</b> no no de GPU <b>$node</b> foi cancelado em $(date '+%d/%m/%Y %H:%M') porque estava alocado na particao GPU mas nenhum processo estava utilizando a GPU por ${_count} verificacoes consecutivas (${KILL_THRESHOLD} necessarias para cancelamento automatico).</p>
<p>Por favor, certifique-se de que seu codigo utiliza a GPU (por exemplo, via CUDA) antes de submeter para a particao GPU. Se voce precisa apenas de CPUs, submeta para a particao CPU.</p>
</body></html>"
                elif [[ $_count -ge $KILL_THRESHOLD ]]; then
                    warn "job $job (user $user) on GPU node $node has no GPU processes - flagged ${_count}/${KILL_THRESHOLD} (threshold reached, enable --kill to enforce)"
                else
                    warn "job $job (user $user) on GPU node $node has no GPU processes - flagged ${_count}/${KILL_THRESHOLD} (possible GPU idle)"
                fi
            fi

            unset reported_gpus
        fi
    done <<< "$node_jobs"

    echo ""
done

if [[ -n "$warnings" ]]; then
    html_items=$(printf '%s' "$warnings" | awk '
        /^  - /         { if (item != "") print "<li>" item "</li>"
                          item = substr($0, 5); next }
        /^    Processes:/ { item = item "<br><small>" substr($0, 5) "</small>"; next }
        END             { if (item != "") print "<li>" item "</li>" }
    ')
    {
        printf 'To: %s\r\n' "$RECIPIENT"
        printf 'Subject: [SLURM Monitor] Issues detected on %s - %s\r\n' \
            "$(hostname)" "$(date '+%Y-%m-%d %H:%M')"
        printf 'MIME-Version: 1.0\r\n'
        printf 'Content-Type: text/html; charset=UTF-8\r\n'
        printf '\r\n'
        printf '<html><body>\r\n'
        printf '<p>The following issues were detected during the SLURM monitoring run on <b>%s</b>:</p>\r\n' \
            "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '<ul>\r\n%s\r\n</ul>\r\n' "$html_items"
        printf '</body></html>\r\n'
    } | sendmail -t
fi
