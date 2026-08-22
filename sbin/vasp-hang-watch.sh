#!/bin/bash
# Roda a cada 10 min via cron (root, work0). Para cada job RUNNING cujo
# executavel seja vasp_std, verifica se o OUTCAR do WorkDir esta parado
# ha >=15 min (o watchdog do usuario cancela aos ~20 min: capturamos antes
# disso). Uma captura por episodio de travamento (nao repete enquanto o
# job continuar parado; libera de novo se ele voltar a gravar).
set -u
STATE_DIR=/var/log/vasp-hang/.state
CAPTURE=/usr/local/sbin/vasp-hang-capture.sh
WATCHLOG=/var/log/vasp-hang/watch.log
mkdir -p "$STATE_DIR"

# 2026-08-16: criterio alinhado ao watchdog_all.sh do james, que chegou nele por
# medicao (RELATORIO_TRAVAMENTO_VASP.md §15.2). Duas mudancas, pelo mesmo motivo:
#
#   1. 900 -> 3600 s. O OUTCAR e gravado com buffer de bloco, entao o mtime dele
#      nao mede vida. Em 14/08 o limiar curto classificou 16 jobs saudaveis como
#      travados, cada um com ~25 min de vida, num ciclo matar->reiniciar->matar.
#   2. Nao basta o OUTCAR. O stdout do Slurm (slurm-<jobid>.out) recebe uma linha
#      por passo eletronico e e o sinal mais fiel; o OSZICAR tambem. Vale o mais
#      recente dos tres.
#
# Antes disso este watchdog gerava 38 a 54 capturas por dia, quase todas de jobs
# que seguiam rodando normalmente.
FREEZE_SEC=3600

# Segundos desde o sinal de progresso mais recente. Ecoa -1 se nenhum dos tres
# arquivos existir (nada a julgar).
progress_age() {  # $1=workdir $2=jobid
  local d="$1" j="$2" newest=0 t f
  for f in "$d/OUTCAR" "$d/OSZICAR" "$d/slurm-${j}.out"; do
    [ -f "$f" ] || continue
    t=$(stat -c %Y "$f" 2>/dev/null) || continue
    [ "$t" -gt "$newest" ] && newest=$t
  done
  [ "$newest" -eq 0 ] && { echo -1; return; }
  echo $(( $(date +%s) - newest ))
}

# Usuarios cujos jobs recebem a checagem de colisao de pasta (abaixo).
# Configuracao do sitio. Defaults seguros se o arquivo nao existir: manda para
# o root e nao consulta LDAP. Ver heisenberg-monitor.conf.example.
HM_CONF="${HEISENBERG_CONF:-/etc/heisenberg-monitor.conf}"
[ -r "$HM_CONF" ] && . "$HM_CONF"
ADMIN_EMAIL="${ADMIN_EMAIL:-root@localhost}"
LDAP_BASE="${LDAP_BASE:-}"
COLLISION_USERS="${COLLISION_USERS:-}"
COLLISION_TO="${COLLISION_TO:-$ADMIN_EMAIL}"

LOCK=/var/run/vasp-hang-watch.lock
exec 9>"$LOCK"
flock -n 9 || exit 0

# ---------------------------------------------------------------------------
# Colisao: dois jobs do mesmo usuario rodando no MESMO WorkDir.
#
# O VASP grava sempre nos mesmos nomes - OUTCAR, CONTCAR, WAVECAR, CHGCAR,
# OSZICAR, vasprun.xml. Dois calculos simultaneos na mesma pasta truncam os
# arquivos um do outro e cada um le o WAVECAR/CONTCAR que o outro esta
# reescrevendo. O resultado nao e "mais lento": e invalido.
#
# Aconteceu em 16/ago com dois pares do james, em paralelo perfeito:
#   14097 x 14098  Fe_OOH_s45  13:26:56 -> 17:02:56  (work9 e work1)
#   14099 x 14100  Mo_OOH_s45  13:52:26 -> 17:02:56  (work2 e work1)
# Cerca de 440 CPU-horas, e CONTCAR/OSZICAR/WAVECAR ficaram com 0 byte.
# Nada no sistema avisou: o relatorio de eficiencia ate elogiou os 100% de
# CPU, que eram reais - os processadores estavam ocupados produzindo lixo.
#
# So alerta, nunca cancela: qual dos dois jobs preservar e decisao de quem
# submeteu. E so avisa uma vez por par, senao repetiria a cada 10 min.
#
# Exige INCAR na pasta para nao alarmar em fluxos que compartilham diretorio
# de forma legitima (pos-processamento que so le, saidas em subpastas).
check_collisions() {
    local u dirs wd jobs n first
    for u in $COLLISION_USERS; do
        dirs=$(squeue -h -u "$u" -t R -o "%Z" 2>/dev/null | sort | uniq -d)
        [ -z "$dirs" ] && continue
        while read -r wd; do
            [ -n "$wd" ] || continue
            [ -f "$wd/INCAR" ] || continue
            jobs=$(squeue -h -u "$u" -t R -o "%i %Z" 2>/dev/null \
                   | awk -v d="$wd" '$2==d{print $1}' | sort -n | tr '\n' ' ')
            n=$(echo "$jobs" | wc -w)
            [ "$n" -ge 2 ] || continue

            # Uma marca por conjunto de jobs: se a composicao mudar, avisa de novo.
            first="$STATE_DIR/collision.$(echo "$jobs" | tr -d ' ')"
            [ -e "$first" ] && continue
            touch "$first"

            {
                printf 'To: %s\r\n' "$COLLISION_TO"
                printf 'Subject: [VASP] %s jobs gravando na MESMA pasta - resultado sendo corrompido\r\n' "$n"
                printf 'MIME-Version: 1.0\r\n'
                printf 'Content-Type: text/html; charset=UTF-8\r\n'
                printf '\r\n'
                printf '<html><body>\r\n'
                printf '<p><b>%s jobs do usuario %s estao rodando agora no mesmo diretorio:</b></p>\r\n' "$n" "$u"
                printf '<p><code>%s</code></p>\r\n' "$wd"
                printf '<p>Jobs: <b>%s</b></p>\r\n' "$jobs"
                printf '<p>O VASP grava sempre nos mesmos arquivos (OUTCAR, CONTCAR, WAVECAR, CHGCAR, OSZICAR, vasprun.xml). Com dois calculos na mesma pasta, cada um trunca o que o outro escreveu e le arquivos que o outro esta reescrevendo. <b>O resultado dos dois fica invalido</b>, mesmo que a eficiencia de CPU pareca otima.</p>\r\n'
                printf '<p>Nenhum job foi cancelado &mdash; escolher qual preservar e sua decisao. Para separar os proximos, use um diretorio por calculo, por exemplo:</p>\r\n'
                printf '<p><code>#SBATCH -D /caminho/do/calculo/$SLURM_JOB_ID</code></p>\r\n'
                printf '</body></html>\r\n'
            } | /usr/sbin/sendmail -t
            # rc registrado como nos demais scripts: sem isso nao da para saber
            # depois se o aviso chegou a sair.
            echo "$(date '+%F %T') COLISAO user=$u dir=$wd jobs=$jobs sendmail_rc=${PIPESTATUS[1]}" \
                >> "$WATCHLOG"
        done <<< "$dirs"
    done
    # Marcas de colisoes cujos jobs ja sairam da fila.
    find "$STATE_DIR" -maxdepth 1 -name 'collision.*' -mmin +1440 -delete 2>/dev/null
}

check_collisions

squeue -h -t R -o "%i" | while read -r jobid; do
    workdir=$(scontrol show job "$jobid" 2>/dev/null | grep -oP 'WorkDir=\K\S+')
    [ -z "$workdir" ] && continue
    # A existencia do OUTCAR e o que identifica um calculo VASP. Sem esta porta,
    # os tres sinais de progresso aceitam qualquer job que tenha um slurm-*.out -
    # foi assim que o job 9822 (root, WorkDir=/root, sem OUTCAR) gerou captura.
    # O watchdog_all.sh do james nao precisa disso porque so percorre os
    # diretorios da .watchlist_all, todos de VASP.
    [ -f "$workdir/OUTCAR" ] || continue

    age=$(progress_age "$workdir" "$jobid")
    [ "$age" -lt 0 ] && continue          # nenhum dos tres arquivos existe: nada a julgar
    flag="$STATE_DIR/$jobid.flagged"

    if [ "$age" -ge "$FREEZE_SEC" ]; then
        if [ ! -e "$flag" ]; then
            touch "$flag"
            "$CAPTURE" "$jobid" >> /var/log/vasp-hang/watch.log 2>&1
        fi
    else
        rm -f "$flag"
    fi
done
