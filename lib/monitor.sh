#!/bin/bash

# Configuracao do sitio. Defaults seguros se o arquivo nao existir: manda para
# o root e nao consulta LDAP. Ver heisenberg-monitor.conf.example.
HM_CONF="${HEISENBERG_CONF:-/etc/heisenberg-monitor.conf}"
[ -r "$HM_CONF" ] && . "$HM_CONF"
ADMIN_EMAIL="${ADMIN_EMAIL:-root@localhost}"
LDAP_BASE="${LDAP_BASE:-}"
RECIPIENT="$ADMIN_EMAIL"
KILL=0
KILL_THRESHOLD=2

# Intervalo entre execucoes, em minutos. TEM de bater com o crontab
# (*/10 * * * * /root/monitoring/monitor.sh --kill); e so usado para dizer ao
# usuario quantos minutos faltam antes do cancelamento.
CYCLE_MIN=10

# Job que reservou N GPUs e usa menos que N: avisa a cada 2 ciclos (~20 min) e
# cancela no 6o (~1 h). Sao dois avisos antes do cancelamento. A hora de
# tolerancia protege job multi-fase, que roda um pre-processamento longo em uma
# GPU so antes de distribuir para as demais.
GPU_PARTIAL_WARN_EVERY=2
GPU_PARTIAL_KILL_CYCLES=6

STATE_DIR="/root/monitoring/state"
AUDIT_LOG="/root/monitoring/audit.log"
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
wazuh
ilum"

# So faz sentido cobrar uso da fila de quem TEM conta no cluster. As contas do
# LDAP ocupam uma faixa alta e contigua (confira no seu diretorio); tudo
# abaixo disso e conta local ou de sistema do proprio no - `man` (6),
# `_chrony` (988), `ilum` (1000), `gdm-greeter` (60578), `nobody` (65534).
# O corte em 1.000.000 fica com folga larga dos dois lados.
#
# Isso substitui a lista `nocheck` mantida a mao, que sempre ficava para tras:
# em 15/jul o script matou o `mandb` do usuario `man` como se fosse bypass de
# fila, so porque `man` nao estava listado. A lista continua valendo como
# reforco para nomes conhecidos.
#
# O UID e lido do `ps` do NO ONDE O PROCESSO RODA, nunca resolvido aqui no
# work0: contas locais de no (gdm-greeter, _chrony) simplesmente nao existem no
# head node, entao `id -u` falharia e elas voltariam a ser tratadas como
# usuario comum - foi o que aconteceu na primeira versao deste fix.
MIN_CLUSTER_UID=1000000

is_cluster_user() {
    local uid="$1"
    [[ "$uid" =~ ^[0-9]+$ ]] || return 1
    [[ "$uid" -ge "$MIN_CLUSTER_UID" ]]
}

# Login/session processes spawned automatically on SSH login — filtered from
# the process listing so only real compute processes remain visible.
#
# 2026-08-15: acrescentados os que apareciam no audit.log como bypass sem nunca
# terem sido calculo. Em ordem de frequencia nos 101 eventos registrados:
# nvidia-smi (9x, comando de inspecao), claude (8x, esta CLI), snap e
# snap-confine (9x) e desktop-launch (3x), todos ruido de sessao grafica, e
# dart:firmware-n (3x). Marcar isso custava caro: bastavam duas verificacoes
# seguidas para o usuario perder a sessao inteira por ter rodado nvidia-smi.
# Nao entram aqui python, node nem postgres - esses PODEM ser calculo fora da
# fila, que e exatamente o que o script existe para pegar.
session_procs="(sd-pam)
gdk-pixbuf-quer
gnome-calendar
gnome-character
gnome-clocks
gnome-control-c
gnome-shell
ibus-extension-
nautilus
store
zip
claude
dart:firmware-n
desktop-launch
mandb
nvidia-smi
snap
snap-confine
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

# Classificacao assistida: nomes que a IlumA (ou uma correcao manual) ja marcou
# como FERRAMENTA entram no MESMO filtro da lista fixa acima.
#
# A lista escrita a mao envelhece - dos 35 nomes ja flagrados no audit.log, 10
# eram ambiente grafico que ninguem tinha listado, e o ritmo de nomes novos
# cresce (6 em junho, 14 em julho, 21 em agosto). O classificador cobre a
# diferenca sem exigir manutencao.
#
# A trava esta no classify-proc e vale repetir: a IlumA so ABSOLVE. FERRAMENTA
# isenta; CALCULO nao promove nada, o processo ainda tem de passar por >= 25% de
# CPU, sem alocacao e duas verificacoes consecutivas. Se ela falhar, a lista
# volta a ser so a fixa e o comportamento e o de antes.
CLASSIFIER="/usr/local/sbin/classify-proc"
if [[ -x "$CLASSIFIER" ]]; then
    _exempt=$("$CLASSIFIER" --exempt 2>/dev/null)
    [[ -n "$_exempt" ]] && session_procs="${session_procs}"$'\n'"${_exempt}"
fi

# Nomes vistos nesta rodada que ainda nao estao em lugar nenhum. Sao
# classificados NO FIM da execucao, nunca no meio: uma consulta a IlumA leva
# dezenas de segundos e nao pode atrasar a varredura dos nos. A classificacao
# passa a valer no ciclo seguinte, o que ainda e antes do encerramento
# automatico - que so ocorre na segunda deteccao consecutiva.
declare -A _unknown_procs
CLASSIFY_MAX_PER_RUN=5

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

# Acao IRREVERSIVEL de fato executada (processo encerrado ou job cancelado).
# So isto dispara e-mail ao administrador -- ver o bloco de envio no fim do
# arquivo. Deteccao que ainda nao virou acao vai para warn() e sai no relatorio
# diario, que le o audit.log.
enforce() {
    local msg="$1"
    echo "  ENFORCED: $msg"
    enforcements+="  - ${msg}"$'\n'
}

log_audit() {
    # Fields: timestamp, type (BYPASS|GPU_IDLE), user, location (node|jobID), flag_count, action, detail
    printf '%s,%s,%s,%s,%s,%s,%s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" "$3" "$4" "$5" "$6" >> "$AUDIT_LOG"
}

get_user_email() {
    [ -n "$LDAP_BASE" ] && ldapsearch -x -b "$LDAP_BASE" "(uid=$1)" mail 2>/dev/null | awk '/^mail:/ {print $2; exit}'
}

# Encerra APENAS os processos identificados como bypass, nunca a sessao inteira.
#
# A versao anterior fazia `pkill -u <usuario>` no no. Isso derruba tudo o que a
# pessoa tem ali - shell de login, editor, compilacao em andamento, tmux - e nao
# so o processo que levantou a suspeita. Num falso positivo (e havia varios:
# nvidia-smi, claude, snap) alguem perdia a sessao inteira por ter rodado um
# comando de monitoramento.
#
# Aqui vao os PIDs exatos que a deteccao apontou. Como eles foram lidos no
# inicio do ciclo, o PID pode ter sido reciclado para outro processo nesse
# meio-tempo; por isso, antes de matar, o no reconfere que o PID ainda existe e
# que o dono continua sendo o mesmo usuario. TERM primeiro, 5 s de folga para o
# processo fechar arquivos, e KILL so em quem sobrar.
# Devolve a lista de PIDs efetivamente encerrados.
kill_bypass_procs() {
    local node="$1" user="$2" pids="$3"

    [[ -n "$pids" ]] || return 1
    # O nome vem da saida do ps; so segue se for um nome de usuario plausivel,
    # para nao interpolar nada estranho no comando remoto.
    [[ "$user" =~ ^[a-zA-Z0-9._-]+$ ]] || { echo "usuario invalido: $user" >&2; return 1; }

    ssh -o BatchMode=yes -o ConnectTimeout=10 "$node" \
        "bash -s -- '$user' $(echo "$pids" | tr '\n' ' ')" <<'REMOTE' 2>/dev/null
target_user="$1"; shift
killed=""
for p in "$@"; do
    [ -d "/proc/$p" ] || continue
    [ "$(stat -c %U "/proc/$p" 2>/dev/null)" = "$target_user" ] || continue
    kill -TERM "$p" 2>/dev/null && killed="$killed $p"
done
[ -n "$killed" ] && sleep 5
for p in $killed; do
    [ -d "/proc/$p" ] && kill -KILL "$p" 2>/dev/null
done
printf '%s' "${killed# }"
REMOTE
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
enforcements=""

# Remove stale GPU state files for jobs no longer in the queue.
# Sao tres familias, uma por caso: gpuidle_ (pediu GPU e nao usa), gpunogres_
# (esta na particao gpu sem pedir GPU) e gpupartial_ (usa menos do que pediu -
# este ultimo existe so para o aviso nao se repetir a cada 10 min).
#
# O teste NAO pode ser so o codigo de saida do squeue: para um job que acabou de
# terminar ele devolve 0 com saida vazia, porque o slurmctld ainda guarda o
# registro por alguns minutos (MinJobAge). Com isso o estado so era removido
# quando o job envelhecia da memoria do controlador. O que vale e o job ainda
# estar ATIVO, entao filtramos por estado e exigimos saida nao vazia.
for _sf in "$STATE_DIR"/gpuidle_* "$STATE_DIR"/gpunogres_* "$STATE_DIR"/gpupartial_*; do
    [[ -f "$_sf" ]] || continue
    _jid="${_sf##*_}"
    if [[ -z "$(squeue -j "$_jid" -h -t PENDING,RUNNING,SUSPENDED,COMPLETING -o %i 2>/dev/null)" ]]; then
        rm -f "$_sf"
    fi
done

# O contador de bypass conta deteccoes CONSECUTIVAS, mas so era zerado quando o
# usuario reaparecia no `ps` daquele no. Quem simplesmente ia embora deixava o
# contador parado para sempre: em 15/ago havia um do mateus25032 em work4
# marcando 1 desde 25 de julho. O efeito e serio - na proxima marcacao, mesmo
# falso positivo, ele iria direto a 2 e seria encerrado sem a folga de duas
# verificacoes que o KILL_THRESHOLD deveria garantir.
#
# Se a ultima deteccao foi ha mais de duas rodadas e meia (o cron roda de 10 em
# 10 min), ela nao e mais consecutiva por definicao, entao o contador expira.
BYPASS_STALE_MIN=25
find "$STATE_DIR" -maxdepth 1 -name 'bypass_*' -type f -mmin "+$BYPASS_STALE_MIN" -delete 2>/dev/null

for node in $all_nodes; do
    echo "=== Node: $node ==="

    # One pdsh call: per-user CPU% sum and process count
    # Output lines: "node: user cpu_pct proc_count"
    # O uid vai junto: e o do no remoto, unica forma confiavel de saber se o
    # dono do processo e usuario do cluster (ver is_cluster_user).
    ps_summary=$(pdsh -w "$node" \
        "ps ax -o uname:32=,uid=,pcpu= | awk '{cpu[\$1]+=\$3; cnt[\$1]++; uid[\$1]=\$2} END {for(u in cpu) print u, cpu[u], cnt[u], uid[u]}'" \
        2>/dev/null)

    # All running SLURM jobs on this node: jobid user cpus partition gres
    # %b traz o TRES por no ("gres/gpu:2"), que diz quantas GPUs o job PEDIU.
    node_jobs=$(squeue -h -w "$node" --states=running --format="%i %u %C %P %b" 2>/dev/null)

    # Per-process detail for all nodes: used for bypass listing and GPU PID lookup
    # Output lines: "node: user pid comm"
    ps_detail=$(pdsh -w "$node" "ps ax -o uname:32=,pid=,pcpu=,comm=" 2>/dev/null)

    gpu_apps=""
    job_pids=""
    if is_gpu_node "$node"; then
        # Saida legivel por maquina em vez de raspar a tabela do nvidia-smi.
        # Linhas: "no: <pid>, GPU-<uuid>". Um mesmo PID aparece uma vez POR GPU
        # que ele usa - o job 12326 usa duas GPUs com um unico processo - entao
        # o que se conta aqui e uuid distinto, nunca PID distinto.
        gpu_apps=$(pdsh -w "$node" \
            "nvidia-smi --query-compute-apps=pid,gpu_uuid --format=csv,noheader" 2>/dev/null)

        # PIDs exatos de cada job, lidos do cgroup. Antes usava-se todos os
        # processos DO USUARIO no no, o que confunde dois jobs do mesmo dono
        # rodando ali. Os PIDs ficam nos sub-cgroups dos steps, nao no topo,
        # por isso a busca e recursiva. Linhas: "no: <jobid> <pid>".
        job_pids=$(pdsh -w "$node" '
            for d in /sys/fs/cgroup/system.slice/slurmstepd.scope/job_*; do
                [ -d "$d" ] || continue
                j=${d##*/job_}
                find "$d" -name cgroup.procs 2>/dev/null | while read -r f; do
                    while read -r p; do
                        [ -n "$p" ] && echo "$j $p"
                    done < "$f"
                done
            done' 2>/dev/null)
    fi

    # --- Phase 1: process owners vs SLURM allocations (queue bypass detection) ---
    nocheck_cpu_total=0

    while read -r _pfx user cpuusage processes useruid; do
        [[ -z "$user" || "$user" =~ : ]] && continue

        if is_nocheck "$user" || ! is_cluster_user "$useruid"; then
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
            # Mesmo criterio, mas guardando os PIDs: sao exatamente estes que
            # serao encerrados, em vez de tudo o que o usuario tiver no no.
            pid_list=$(echo "$ps_detail" | awk -v u="$user" -v skip="$session_procs" '
                BEGIN { n = split(skip, a, "\n"); for (i in a) ex[a[i]] = 1 }
                $2 == u && !ex[$5] && $4+0 >= 25 { print $3 }
            ')
            # Anota os nomes ainda nao classificados para consultar no fim.
            if [[ -n "$proc_list" && -x "$CLASSIFIER" ]]; then
                for _p in $(printf '%s' "$proc_list" | tr ' ' '\n' | sed 's/([0-9]*)//' | grep -v '^$'); do
                    "$CLASSIFIER" --list 2>/dev/null | cut -f1 | grep -qxF "$_p" || _unknown_procs["$_p"]=1
                done
            fi

            if [[ -n "$proc_list" ]]; then
                _sf="$STATE_DIR/bypass_${user}_${node}"
                _count=$(cat "$_sf" 2>/dev/null || echo 0)
                _count=$((_count + 1))
                echo "$_count" > "$_sf"

                echo "    Processes: ${proc_list} [flagged ${_count}/${KILL_THRESHOLD}]"
                warnings+="    Processes: ${proc_list} [${_count}/${KILL_THRESHOLD}]"$'\n'

                if [[ $KILL -eq 1 && $_count -ge $KILL_THRESHOLD ]]; then
                    killed_pids=$(kill_bypass_procs "$node" "$user" "$pid_list")
                    rm -f "$_sf"
                    if [[ -z "$killed_pids" ]]; then
                        # Os processos sairam sozinhos entre a deteccao e o
                        # encerramento, ou o PID mudou de dono. Nada a fazer, e
                        # nada a comunicar - avisar que "seus processos foram
                        # encerrados" quando nenhum foi seria falso.
                        log_audit "BYPASS" "$user" "$node" "$_count" "NOOP" "$proc_list"
                        warn "$user tinha processos em $node sem alocacao - ao encerrar, nenhum continuava vivo"
                    else
                        log_audit "BYPASS" "$user" "$node" "$_count" "KILLED" "$proc_list pids=[$killed_pids]"
                        enforce "$user had processes on $node with no SLURM allocation - flagged ${_count}/${KILL_THRESHOLD}, processes killed (PIDs: $killed_pids)"
                        user_email=$(get_user_email "$user")
                        notify_user "$user_email" \
                            "[SLURM] Seus processos no no $node foram encerrados" \
                            "<html><body>
<p>Prezado(a) <b>$user</b>,</p>
<p>Seus processos no no <b>$node</b> foram encerrados em $(date '+%d/%m/%Y %H:%M') porque voce estava utilizando recursos computacionais sem uma alocacao no SLURM por ${_count} verificacoes consecutivas (${KILL_THRESHOLD} necessarias para encerramento automatico).</p>
<p><b>Processos encerrados:</b> $proc_list</p>
<p><b>PIDs:</b> $killed_pids &mdash; apenas estes foram encerrados; sua sessao e demais processos no no nao foram afetados.</p>
<p>Por favor, submeta seus jobs atraves do SLURM. Executar jobs diretamente nos nos ignora a fila e prejudica outros usuarios.</p>
</body></html>"
                    fi
                elif [[ $_count -ge $KILL_THRESHOLD ]]; then
                    log_audit "BYPASS" "$user" "$node" "$_count" "FLAGGED" "$proc_list"
                    warn "$user has processes on $node with no SLURM allocation - flagged ${_count}/${KILL_THRESHOLD} (threshold reached, enable --kill to enforce)"
                else
                    log_audit "BYPASS" "$user" "$node" "$_count" "FLAGGED" "$proc_list"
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
    while IFS=' ' read -r job user cpus partition gres; do
        [[ -z "$job" ]] && continue

        # CPU ratio reuses the cached ps_summary — no extra pdsh call needed
        user_cpu=$(echo "$ps_summary" | awk -v u="$user" '$2 == u {print $3; exit}')
        cpu_usage=$(awk "BEGIN {printf \"%.2f\", ${user_cpu:-0}/100/${cpus:-1}}")
        echo "JOB $job USER $user CPUS $cpus CPU_USAGE $cpu_usage"

        if is_gpu_node "$node" && [[ "$partition" == "gpu" ]]; then
            # Quantas GPUs o job PEDIU. "gres/gpu:2" ou "gres/gpu:a100:2".
            gpus_req=$(echo "$gres" | grep -oE 'gres/gpu(:[a-zA-Z0-9_]+)?:[0-9]+' \
                       | grep -oE '[0-9]+$' | head -1)
            gpus_req=${gpus_req:-0}

            # Quantas GPUs distintas os processos DESTE job ocupam.
            mypids=$(echo "$job_pids" | awk -v j="$job" '$2 == j {print $3}' | sort -u)
            if [[ -n "$mypids" ]]; then
                gpus_used=$(echo "$gpu_apps" | tr -d ',' | awk -v pids="$mypids" '
                    BEGIN { n = split(pids, a, "\n"); for (i in a) want[a[i]] = 1 }
                    want[$2] { u[$3] = 1 }
                    END { c = 0; for (g in u) c++; print c }')
            else
                gpus_used=0
            fi
            echo "  job $job: GPUs pedidas=$gpus_req em uso=$gpus_used"

            # CASO A - job na particao gpu que nunca pediu GPU nenhuma.
            #
            # Era tratado junto com "alocou e nao usa", e o e-mail mandava a
            # pessoa conferir se o codigo usa CUDA. Diagnostico errado: sem
            # --gres o cgroup do Slurm nem da acesso ao dispositivo, entao o
            # codigo NAO TEM como usar a GPU. Quem seguia o conselho revisava o
            # codigo, resubmetia igual e era morto de novo. Todos os 15
            # cancelamentos registrados ate 15/ago eram deste caso.
            if [[ "$gpus_req" -eq 0 ]]; then
                _sf="$STATE_DIR/gpunogres_${job}"
                _count=$(cat "$_sf" 2>/dev/null || echo 0)
                _count=$((_count + 1))
                echo "$_count" > "$_sf"

                if [[ $KILL -eq 1 && $_count -ge $KILL_THRESHOLD ]]; then
                    scancel "$job"
                    rm -f "$_sf"
                    log_audit "GPU_NOGRES" "$user" "$node" "$_count" "CANCELLED" "job=$job"
                    enforce "job $job (user $user) esta na particao gpu sem pedir GPU (--gres ausente) - cancelado"
                    user_email=$(get_user_email "$user")
                    notify_user "$user_email" \
                        "[SLURM] Seu job $job foi cancelado - faltou pedir GPU" \
                        "<html><body>
<p>Prezado(a) <b>$user</b>,</p>
<p>Seu job <b>$job</b> foi cancelado em $(date '+%d/%m/%Y %H:%M') porque foi enviado para a particao <b>gpu</b> mas <b>nao pediu nenhuma GPU</b>. Sem essa solicitacao o Slurm nao da ao job acesso ao dispositivo, entao o calculo nao teria como usar a placa mesmo que o codigo estivesse correto.</p>
<p><b>Se voce precisa de GPU</b>, acrescente ao script:</p>
<p><code>#SBATCH --gres=gpu:1</code></p>
<p><b>Se voce precisa apenas de CPUs</b>, envie para a particao cpu:</p>
<p><code>#SBATCH -p cpu</code></p>
<p>Os nos de GPU sao poucos; ocupa-los sem usar a placa deixa outros calculos esperando na fila.</p>
</body></html>"
                else
                    log_audit "GPU_NOGRES" "$user" "$node" "$_count" "FLAGGED" "job=$job"
                    warn "job $job (user $user) na particao gpu sem --gres - marcado ${_count}/${KILL_THRESHOLD}"
                fi

            # CASO B - pediu GPU e usa menos do que pediu, mas usa alguma.
            #
            # Diferente da GPU totalmente ociosa, aqui o job esta produzindo:
            # cancelar de imediato destruiria calculo real por um problema de
            # dimensionamento. Mas a GPU parada custa - sao 9 no cluster e a
            # espera media de um job de GPU foi de 57 min nos ultimos 30 dias.
            #
            # Entao a escalada e lenta e avisada: alerta nos ciclos 2 e 4, e
            # cancelamento no 6. Com o cron de 10 em 10 min isso da ~20 e ~40
            # min de aviso e ~1 h de tolerancia total. A hora existe para nao
            # matar job multi-fase, que roda um pre-processamento longo numa
            # GPU so antes de distribuir para as demais; quem passou uma hora
            # sem tocar na segunda placa nao vai tocar.
            #
            # Vale notar o que a deteccao mede: GPUs com CONTEXTO CUDA criado,
            # nao GPUs computando neste instante. Um job que inicializou as duas
            # placas conta 2 mesmo se so uma estiver ocupada agora. Ou seja,
            # "usa 1 de 2" quer dizer que o job nunca tocou na segunda.
            elif [[ "$gpus_used" -gt 0 && "$gpus_used" -lt "$gpus_req" ]]; then
                rm -f "$STATE_DIR/gpuidle_${job}" "$STATE_DIR/gpunogres_${job}"
                _sf="$STATE_DIR/gpupartial_${job}"
                _count=$(cat "$_sf" 2>/dev/null || echo 0)
                _count=$((_count + 1))
                echo "$_count" > "$_sf"
                _mins=$((_count * CYCLE_MIN))
                _restam=$(( (GPU_PARTIAL_KILL_CYCLES - _count) * CYCLE_MIN ))

                if [[ $KILL -eq 1 && $_count -ge $GPU_PARTIAL_KILL_CYCLES ]]; then
                    scancel "$job"
                    rm -f "$_sf"
                    log_audit "GPU_PARTIAL" "$user" "$node" "$_count" "CANCELLED" "job=$job usa=$gpus_used pediu=$gpus_req"
                    enforce "job $job (user $user) reservou $gpus_req GPUs e usou $gpus_used por ${_mins} min - cancelado"
                    user_email=$(get_user_email "$user")
                    notify_user "$user_email" \
                        "[SLURM] Seu job $job foi cancelado - $gpus_req GPUs reservadas, $gpus_used em uso" \
                        "<html><body>
<p>Prezado(a) <b>$user</b>,</p>
<p>Seu job <b>$job</b> foi cancelado em $(date '+%d/%m/%Y %H:%M'). Ele reservou <b>$gpus_req GPUs</b> e usou apenas <b>$gpus_used</b> durante ${_mins} minutos, mesmo depois de dois avisos.</p>
<p>O cluster tem poucas GPUs e a espera na fila costuma passar de uma hora, entao placas reservadas sem uso atrasam o trabalho de outras pessoas.</p>
<p>No proximo envio, peca o que o calculo realmente usa:</p>
<p><code>#SBATCH --gres=gpu:${gpus_used}</code></p>
<p>Se a intencao era usar as $gpus_req, vale conferir se o codigo enxerga todas &mdash; em PyTorch, por exemplo, o padrao e usar apenas <code>cuda:0</code> a menos que se use DataParallel ou DistributedDataParallel.</p>
</body></html>"
                elif [[ $((_count % GPU_PARTIAL_WARN_EVERY)) -eq 0 ]]; then
                    log_audit "GPU_PARTIAL" "$user" "$node" "$_count" "WARNED" "job=$job usa=$gpus_used pediu=$gpus_req"
                    warn "job $job (user $user) reservou $gpus_req GPUs e usa $gpus_used ha ${_mins} min - avisado, cancela em ${_restam} min"
                    user_email=$(get_user_email "$user")
                    notify_user "$user_email" \
                        "[SLURM] Job $job usa $gpus_used de $gpus_req GPUs - sera cancelado em ${_restam} min" \
                        "<html><body>
<p>Prezado(a) <b>$user</b>,</p>
<p>Seu job <b>$job</b>, em execucao no no <b>$node</b>, reservou <b>$gpus_req GPUs</b> mas usa <b>$gpus_used</b> ha ${_mins} minutos. As demais ficam bloqueadas para outros usuarios sem produzir nada.</p>
<p><b>O job segue rodando</b>, mas sera cancelado automaticamente em cerca de <b>${_restam} minutos</b> se continuar assim.</p>
<p>Se o calculo usa menos GPUs do que voce pediu, cancele e reenvie com o numero certo:</p>
<p><code>#SBATCH --gres=gpu:${gpus_used}</code></p>
<p>Se a intencao era usar as $gpus_req, confira se o codigo enxerga todas &mdash; em PyTorch, por exemplo, o padrao e usar apenas <code>cuda:0</code> a menos que se use DataParallel ou DistributedDataParallel. Se o job tem uma fase inicial longa em uma GPU so e vai usar as demais depois, me avise que ajustamos a tolerancia.</p>
</body></html>"
                else
                    log_audit "GPU_PARTIAL" "$user" "$node" "$_count" "FLAGGED" "job=$job usa=$gpus_used pediu=$gpus_req"
                fi

            # Job usando tudo o que pediu: zera qualquer contador pendente.
            # O gpupartial_ tem de sair tambem, senao um job que comeca em uma
            # GPU e depois passa a usar as duas carrega o contador antigo e
            # pode ser cancelado por um periodo que ja corrigiu.
            elif [[ $gpus_used -gt 0 ]]; then
                rm -f "$STATE_DIR/gpuidle_${job}" "$STATE_DIR/gpunogres_${job}" \
                      "$STATE_DIR/gpupartial_${job}"
            else
                _sf="$STATE_DIR/gpuidle_${job}"
                _count=$(cat "$_sf" 2>/dev/null || echo 0)
                _count=$((_count + 1))
                echo "$_count" > "$_sf"

                if [[ $KILL -eq 1 && $_count -ge $KILL_THRESHOLD ]]; then
                    scancel "$job"
                    rm -f "$_sf"
                    log_audit "GPU_IDLE" "$user" "$node" "$_count" "CANCELLED" "job=$job"
                    enforce "job $job (user $user) on GPU node $node had no GPU processes - flagged ${_count}/${KILL_THRESHOLD}, job cancelled"
                    user_email=$(get_user_email "$user")
                    notify_user "$user_email" \
                        "[SLURM] Seu job $job foi cancelado - GPU reservada sem uso" \
                        "<html><body>
<p>Prezado(a) <b>$user</b>,</p>
<p>Seu job <b>$job</b> no no <b>$node</b> foi cancelado em $(date '+%d/%m/%Y %H:%M'). Ele reservou <b>${gpus_req} GPU(s)</b>, mas nenhum processo do job apareceu usando a placa em ${_count} verificacoes consecutivas (${KILL_THRESHOLD} bastam para o cancelamento automatico).</p>
<p>Diferente do caso em que falta o <code>--gres</code>, aqui a GPU <b>estava reservada para voce</b> &mdash; o que sugere que o codigo nao chegou a usa-la. Vale conferir:</p>
<ul>
<li>se o programa foi compilado ou instalado com suporte a CUDA;</li>
<li>se ele nao caiu em modo CPU por nao achar a GPU (muitos avisam isso na saida);</li>
<li>se a etapa que usa GPU chega a ser alcancada &mdash; um pre-processamento longo em CPU pode passar dos ${KILL_THRESHOLD} ciclos antes de tocar na placa. Se for esse o caso, me avise que ajustamos a tolerancia.</li>
</ul>
<p>Se o calculo nao precisa de GPU, envie para a particao cpu:</p>
<p><code>#SBATCH -p cpu</code></p>
</body></html>"
                elif [[ $_count -ge $KILL_THRESHOLD ]]; then
                    log_audit "GPU_IDLE" "$user" "$node" "$_count" "FLAGGED" "job=$job"
                    warn "job $job (user $user) on GPU node $node has no GPU processes - flagged ${_count}/${KILL_THRESHOLD} (threshold reached, enable --kill to enforce)"
                else
                    log_audit "GPU_IDLE" "$user" "$node" "$_count" "FLAGGED" "job=$job"
                    warn "job $job (user $user) on GPU node $node has no GPU processes - flagged ${_count}/${KILL_THRESHOLD} (possible GPU idle)"
                fi
            fi


        fi
    done <<< "$node_jobs"

    echo ""
done

# Classificacao dos nomes novos, depois de toda a varredura. Fica no fim de
# proposito: cada consulta a IlumA leva dezenas de segundos e nao pode segurar a
# checagem dos nos. O teto por rodada evita que um dia atipico, com muitos nomes
# novos, faca a execucao passar do intervalo do cron.
if [[ -x "$CLASSIFIER" && ${#_unknown_procs[@]} -gt 0 ]]; then
    _n=0
    for _p in "${!_unknown_procs[@]}"; do
        [[ $_n -ge $CLASSIFY_MAX_PER_RUN ]] && break
        _r=$("$CLASSIFIER" "$_p" 2>/dev/null)
        echo "classificacao: $_p -> ${_r:-DESCONHECIDO}"
        [[ "$_r" == "FERRAMENTA" ]] && \
            warnings+="  - '$_p' foi classificado como FERRAMENTA (nao e calculo) e deixa de ser marcado como bypass. Confira em /root/monitoring/proc-classification.tsv se discordar."$'\n'
        _n=$((_n + 1))
    done
fi

# So manda e-mail quando alguma coisa foi REALMENTE encerrada. Antes qualquer
# deteccao disparava mensagem, e a maior parte nunca virava acao: em 7 dias de
# agosto/2026 foram 43 eventos apenas sinalizados contra 10 acoes de fato
# (6 processos encerrados, 4 jobs cancelados). Quatro em cada cinco e-mails
# pediam atencao para algo que se resolvia sozinho no ciclo seguinte, e o efeito
# foi o previsivel: a mensagem virou ruido e deixou de ser lida.
#
# O que apenas foi sinalizado NAO se perde -- continua no audit.log (linhas
# FLAGGED/WARNED), que o relatorio diario le e resume uma vez por dia. E a
# divisao certa: e-mail imediato para o que e irreversivel, digest diario para
# o resto.
if [[ -n "$enforcements" ]]; then
    to_html() {
        printf '%s' "$1" | awk '
            /^  - /           { if (item != "") print "<li>" item "</li>"
                                item = substr($0, 5); next }
            /^    Processes:/ { item = item "<br><small>" substr($0, 5) "</small>"; next }
            END               { if (item != "") print "<li>" item "</li>" }
        '
    }
    n_enf=$(printf '%s' "$enforcements" | grep -c '^  - ')
    {
        printf 'To: %s\r\n' "$RECIPIENT"
        printf 'Subject: %s[SLURM Monitor] %s acao(oes) executada(s) em %s - %s\r\n' \
            "${MONITOR_ICON:+$MONITOR_ICON }" "$n_enf" "$(hostname)" "$(date '+%Y-%m-%d %H:%M')"
        printf 'MIME-Version: 1.0\r\n'
        printf 'Content-Type: text/html; charset=UTF-8\r\n'
        printf '\r\n'
        printf '<html><body style="font-family:Arial,Helvetica,sans-serif;font-size:14px;color:#222">\r\n'
        printf '<p>Processos encerrados ou jobs cancelados na execucao de <b>%s</b>:</p>\r\n' \
            "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '<ul>\r\n%s\r\n</ul>\r\n' "$(to_html "$enforcements")"
        if [[ -n "$warnings" ]]; then
            printf '<p style="color:#666;margin-top:18px"><b>Contexto</b> &mdash; tambem detectado nesta execucao, sem acao tomada:</p>\r\n'
            printf '<ul style="color:#666">\r\n%s\r\n</ul>\r\n' "$(to_html "$warnings")"
        fi
        printf '<p style="color:#aaa;font-size:11px;margin-top:20px">Deteccoes sem acao nao geram e-mail; elas saem no relatorio diario.</p>\r\n'
        printf '</body></html>\r\n'
    } | sendmail -t
fi
