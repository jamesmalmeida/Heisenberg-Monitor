#!/bin/bash
# Heisenberg — relatorio diario de seguranca, utilizacao e saude do cluster.
# Coleta metricas das ultimas 24h, envia para a LLM interna (iluma) para analise
# e despacha um e-mail HTML ao administrador.
#
# Uso:
#   ./daily-report.sh              # coleta, analisa e envia o e-mail
#   ./daily-report.sh --dry-run    # imprime o relatorio, nao envia
#   ./daily-report.sh --no-llm     # pula a analise da LLM (so os dados brutos)
#
# Cron: 30 7 * * * /root/monitoring/daily-report.sh >/dev/null 2>&1

set -uo pipefail

# O Slurm (sinfo, sacct, scontrol) e o ask-iluma vivem em /usr/local/bin. Hoje o
# cron herda o PATH de /etc/environment e os encontra, mas isso e configuracao
# de sistema que pode mudar; fixamos aqui para o relatorio nao passar a sair sem
# analise, e em silencio, por causa de uma mudanca em outro arquivo.
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

# Configuracao do sitio. Defaults seguros se o arquivo nao existir: manda para
# o root e nao consulta LDAP. Ver heisenberg-monitor.conf.example.
HM_CONF="${HEISENBERG_CONF:-/etc/heisenberg-monitor.conf}"
[ -r "$HM_CONF" ] && . "$HM_CONF"
ADMIN_EMAIL="${ADMIN_EMAIL:-root@localhost}"
LDAP_BASE="${LDAP_BASE:-}"
RECIPIENT="$ADMIN_EMAIL"
# Sem header From: o graph_mailer.py so consome To:, Cc: e Subject:, e envia
# sempre como o SENDER_EMAIL configurado no graph_mailer.conf.
# Um From: aqui e ignorado - mantido fora para nao divergir do monitor.sh.
KEYFILE="/root/monitoring/.llm_key"
AUDIT_LOG="/root/monitoring/audit.log"
# 2026-09-02: o relatorio passou a guardar o proprio corpo. Duas razoes:
# auditoria (ate aqui o unico rastro era a linha do RUN_LOG, sem o conteudo) e
# comparacao -- a execucao de hoje le o ultimo relatorio arquivado e marca o que
# ja constava dele. Guarda so a ANALISE, nao o digest: o digest e o dado bruto,
# reconstruivel, e multiplicaria o tamanho do arquivo por vinte.
#
# Contem achado de seguranca do cluster (IP de origem de login de root, nome em
# grupo docker). Mesmo regime do advisor-sent: 0700 no diretorio, 0600 nos
# arquivos, root-only, fora do git.
REPORT_ARCHIVE_DIR="${REPORT_ARCHIVE_DIR:-${MONITOR_DIR:-/root/monitoring}/daily-reports}"
REPORT_KEEP_DAYS="${REPORT_KEEP_DAYS:-90}"
# Marca gravada no arquivo quando a analise falhou. O arquivamento acontece de
# qualquer jeito (o rastro de que o relatorio saiu sem analise tambem e
# auditoria), mas o carregador pula esses arquivos: alimentar o prompt de amanha
# com "a analise automatica falhou" faria o modelo comparar contra nada.
REPORT_FAIL_MARK="<!-- analise-falhou -->"
DOCKER_BASELINE="/root/monitoring/docker-group-baseline.txt"
NOTIFY_LOG="/root/monitoring/notify.log"
RUN_LOG="/root/monitoring/daily-report.log"
# 2026-08-17: work9 acrescentado. Ele estava fora de TODAS as coletas por no
# (conectividade, temperatura, chassi, BMC), embora o texto do relatorio ja
# afirmasse cobrir "work1-work9". Apareceu quando o no resetou e a pergunta
# "ele tem BMC?" nao tinha resposta no relatorio - tem, e agora e coletado.
NODES="work0 work1 work2 work3 work4 work5 work6 work7 work8 work9"
GPU_NODES="work1 work4 work5 work6 work8"
# Multiplexacao: este relatorio abre ~25 conexoes por no, cada uma com handshake
# completo. Com ControlMaster a primeira conexao a cada no abre o canal e as
# demais viajam dentro dele -- o relatorio fica bem mais rapido e o log de
# autenticacao do no para de registrar centenas de "Accepted publickey for root"
# por dia (eram ~400 nos nos sem GPU e ~700 nos com GPU).
#
# ControlPersist precisa ser MAIOR que a duracao do relatorio (~3 min): com 120
# o master expirava no meio da execucao e as conexoes voltavam a se multiplicar
# (medido: 15 conexoes por no sem multiplexacao, 6 com persist=120, 1 com 600).
#
# O socket vive num diretorio 0700 do root: quem consegue escrever no
# ControlPath entra de carona nas conexoes ja autenticadas.
SSH_MUX_DIR="$(mktemp -d /run/heisenberg-ssh.XXXXXX)"
chmod 0700 "$SSH_MUX_DIR"
SSH="ssh -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=no \
     -o ControlMaster=auto -o ControlPath=$SSH_MUX_DIR/%r@%h:%p -o ControlPersist=600"

# Fecha os canais no fim, inclusive se o script morrer no meio: um master
# esquecido segura a conexao viva por tempo indeterminado.
cleanup_ssh_mux() {
    local sock
    for sock in "$SSH_MUX_DIR"/*; do
        [ -S "$sock" ] || continue
        ssh -o ControlPath="$sock" -O exit placeholder 2>/dev/null
    done
    rm -rf "$SSH_MUX_DIR"
}
trap cleanup_ssh_mux EXIT

DRY_RUN=0; USE_LLM=1
for a in "$@"; do
    case "$a" in
        --dry-run) DRY_RUN=1 ;;
        --no-llm)  USE_LLM=0 ;;
        *) echo "opcao desconhecida: $a" >&2; exit 1 ;;
    esac
done

SINCE_DATE=$(date -d '24 hours ago' '+%Y-%m-%d')
SINCE_TS=$(date -d '24 hours ago' '+%Y-%m-%d %H:%M:%S')
TODAY=$(date '+%Y-%m-%d')
NOW=$(date '+%Y-%m-%d %H:%M')

# ---------------------------------------------------------------- coleta ----
# Tudo abaixo alimenta tanto o e-mail quanto o prompt da LLM. Mantido compacto:
# slurmctld.log tem ~1GB e syslog ~650MB, entao nunca sao lidos por inteiro.

collect() {

echo "## SAUDE DO CLUSTER"
echo "### Estado das particoes (sinfo)"
sinfo -o "%.10P %.5D %.11T %N" 2>/dev/null

echo
echo "### Nos fora de servico"
DOWN=$(sinfo -h -o "%N %T" 2>/dev/null | grep -iE "down|drain|fail|inval" || true)
if [ -n "$DOWN" ]; then echo "$DOWN"; else echo "nenhum - todos os nos operacionais"; fi

echo
echo "### Conectividade e montagens por no"
printf "%-8s %-6s %-10s %-10s %-9s %s\n" NODE PING /home /opt SLURMD GPU
for n in $NODES; do
    if ping -c1 -W2 "$n" >/dev/null 2>&1; then P=ok; else P=FALHA; fi
    if [ "$P" = "FALHA" ]; then
        printf "%-8s %-6s %-10s %-10s %-9s %s\n" "$n" "$P" "-" "-" "-" "-"
        continue
    fi
    if [ "$n" = "work0" ]; then
        H=$($SSH "$n" "findmnt -n /home -o SOURCE 2>/dev/null | head -1" 2>/dev/null)
        O=$($SSH "$n" "findmnt -n /opt  -o SOURCE 2>/dev/null | head -1" 2>/dev/null)
        [ -n "$H" ] && H=local || H=AUSENTE
        [ -n "$O" ] && O=local || O=AUSENTE
    else
        H=$($SSH "$n" "findmnt -n /home -o SOURCE 2>/dev/null | grep -q . && echo ok || echo AUSENTE" 2>/dev/null)
        O=$($SSH "$n" "findmnt -n /opt  -o SOURCE 2>/dev/null | grep -q . && echo ok || echo AUSENTE" 2>/dev/null)
    fi
    S=$($SSH "$n" "systemctl is-active slurmd 2>/dev/null" 2>/dev/null)
    G="-"
    if echo "$GPU_NODES" | grep -qw "$n"; then
        G=$($SSH "$n" "nvidia-smi --query-gpu=count --format=csv,noheader 2>/dev/null | wc -l" 2>/dev/null)
        DRV=$($SSH "$n" "nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1" 2>/dev/null)
        [ -z "$DRV" ] && G="SEM DRIVER" || G="${G}gpu/${DRV}"
    fi
    printf "%-8s %-6s %-10s %-10s %-9s %s\n" "$n" "$P" "${H:-?}" "${O:-?}" "${S:-?}" "${G:-?}"
done

echo
echo "### Uso de disco no head node"
df -h / /home /opt 2>/dev/null | grep -vE "^Filesystem" | awk '{printf "%-28s %6s usado de %6s (%s)\n",$6,$3,$2,$5}'

echo
echo "### Temperaturas de CPU"
# lm-sensors instalado em todos os nos em 2026-08-07. Em AMD (EPYC/Ryzen) o
# valor relevante e Tctl; em Intel e 'Package id'. Reportamos o MAIOR valor de
# cada no, junto da carga, porque temperatura so faz sentido lida contra
# utilizacao: um no quente sob carga baixa e o sinal de refrigeracao degradada.
printf "%-8s %-9s %-8s %-6s %s\n" NODE TEMP_MAX CARGA CPUS OBS
for n in $NODES; do
    ping -c1 -W2 "$n" >/dev/null 2>&1 || { printf "%-8s %-9s %-8s %-6s %s\n" "$n" "-" "-" "-" "inacessivel"; continue; }
    T=$($SSH "$n" "sensors 2>/dev/null | grep -oE 'Tctl:\s+\+[0-9.]+|Package id [0-9]+:\s+\+[0-9.]+' | grep -oE '[0-9]+\.[0-9]+' | sort -rn | head -1" 2>/dev/null)
    L=$($SSH "$n" "uptime | grep -oE 'load average: [0-9.]+' | grep -oE '[0-9.]+$'" 2>/dev/null)
    C=$($SSH "$n" "nproc" 2>/dev/null)
    OBS=""
    if [ -n "$T" ]; then
        # A OBS e DESCRITIVA de proposito: so classifica o numero e diz se a
        # carga estava alta ou baixa. Nao conclui nada sobre refrigeracao.
        # A interpretacao mora inteira no prompt da LLM, que cruza com o IPMI e
        # com o modelo de CPU do no. Antes esta coluna ja mandava "verificar
        # refrigeracao", contradizendo o prompt e fazendo o modelo deliberar
        # para decidir em quem acreditar.
        awk -v t="$T" 'BEGIN{exit !(t>=90)}' && OBS="acima de 90C"
        [ -z "$OBS" ] && awk -v t="$T" 'BEGIN{exit !(t>=80)}' && OBS="acima de 80C"
        if [ -n "$OBS" ] && [ -n "$L" ] && [ -n "$C" ]; then
            if awk -v l="$L" -v c="$C" 'BEGIN{exit !(l < c*0.6)}'; then
                OBS="$OBS - carga baixa"
            else
                OBS="$OBS - carga alta"
            fi
        fi
    else
        OBS="sem leitura"
    fi
    printf "%-8s %-9s %-8s %-6s %s\n" "$n" "${T:-?}C" "${L:-?}" "${C:-?}" "$OBS"
done

echo
echo "### Chassi via IPMI (temperatura de entrada, ventoinhas, energia)"
# Apenas os nos com BMC. work0/work1 sao Dell R7525, work2/work3 sao Dell R6525
# e work8 e Intel S2600STB. work4-work7 sao desktops sem BMC - nada a coletar.
# As ventoinhas NAO aparecem no lm-sensors nesses servidores porque quem as
# controla e o BMC; so o IPMI as expoe. 'Inlet' e a temperatura do ar de
# entrada: se subir em varios nos ao mesmo tempo, o problema e a sala, nao a
# maquina. Ventoinha em estado diferente de 'ok' ou perda de redundancia sao
# falhas de hardware que antecedem superaquecimento.
printf "%-8s %-8s %-7s %-24s %s\n" NODE INLET FANS ESTADO_FANS EVENTOS_BMC
for n in $NODES; do
    ping -c1 -W2 "$n" >/dev/null 2>&1 || continue
    HAS=$($SSH "$n" "[ -e /dev/ipmi0 ] && command -v ipmitool >/dev/null && echo sim" 2>/dev/null)
    [ "$HAS" != "sim" ] && { printf "%-8s %-8s %-7s %-24s %s\n" "$n" "-" "-" "sem BMC (desktop)" "-"; continue; }
    # Nome do sensor de ar de entrada varia por fabricante: Dell usa
    # 'Inlet Temp', a placa Intel S2600STB do work8 usa 'BB Ambient Temp'.
    IN=$($SSH "$n" "ipmitool sdr type temperature 2>/dev/null | grep -iE 'inlet|ambient' | grep -oE '[0-9]+ degrees' | grep -oE '^[0-9]+' | head -1" 2>/dev/null)
    FT=$($SSH "$n" "ipmitool sdr type fan 2>/dev/null | grep -c RPM" 2>/dev/null)
    # Contar apenas linhas de ventoinha real: 'Fan Redundancy' tambem reporta
    # 'ok' e inflava o total (aparecia 17/16).
    FB=$($SSH "$n" "ipmitool sdr type fan 2>/dev/null | grep RPM | grep -c ' ok '" 2>/dev/null)
    RED=$($SSH "$n" "ipmitool sdr type fan 2>/dev/null | grep -i redundancy | grep -oE '(Fully Redundant|Redundancy Lost|Redundancy Degraded)'" 2>/dev/null)
    SEL=$($SSH "$n" "ipmitool sel list 2>/dev/null | grep -icE 'Asserted' " 2>/dev/null)
    ST="${FB:-0}/${FT:-0} ok"
    [ -n "$RED" ] && ST="$ST, ${RED}"
    printf "%-8s %-8s %-7s %-24s %s\n" "$n" "${IN:-?}C" "${FT:-0}" "$ST" "${SEL:-0} asserts"
done

echo
echo "### Diagnostico BMC (eventos de hardware nas ultimas 24h)"
# Criado em 2026-08-17, depois que o work8 desligou sozinho as 09:33 por
# "Power Unit | Failure detected" e nada no relatorio apontou para isso.
#
# A secao acima ja mostrava eventos do BMC, mas como CONTAGEM ACUMULADA de toda
# a vida da maquina: o work8 marcava "396 asserts", numero grande e praticamente
# estatico, que nao muda de forma perceptivel quando algo novo acontece. Serve
# para comparar nos entre si, nao para detectar um evento de ontem.
#
# Aqui vao os eventos das ultimas 24h, ja separados entre o que e falha de
# hardware e o que e administrativo. A separacao vem da distribuicao real dos
# 5 nos com BMC (work0-work3 Dell, work8 Intel S2600STB):
#   falha        -> Power Unit Failure detected, AC lost, Redundancy Lost,
#                   Voltage Critical/Non-critical, Correctable ECC
#   administrativo -> OEM System boot event, Presence detected, Power/Reset
#                   Button pressed, Management Subsys Health, Version Change
# Sem essa separacao um reboot planejado gera meia duzia de linhas e afoga o
# evento que importa.
BMC_FALHA='Failure detected|AC lost|Redundancy Lost|Upper Critical|Upper Non-critical|Correctable ECC|Uncorrectable|Predictive|Thermal|Over-temperature'
D_HOJE=$(date '+%m/%d/%Y'); D_ONTEM=$(date -d yesterday '+%m/%d/%Y')

printf "%-8s %-9s %-22s %-9s %s\n" NODE FALHAS_24H FONTES VOLTAGEM HISTORICO_FALHAS
for n in $NODES; do
    ping -c1 -W2 "$n" >/dev/null 2>&1 || continue
    # Distinguir "nao tem BMC" de "tem BMC mas falta o ipmitool". A condicao
    # anterior era um E entre as duas coisas, entao um no com controlador mas
    # sem a ferramenta era classificado como desktop e sumia do relatorio em
    # silencio - foi o caso do work9 ate 17/08, e por isso nao havia diagnostico
    # quando ele resetou.
    DEV=$($SSH "$n" "[ -e /dev/ipmi0 ] && echo sim" 2>/dev/null)
    TOOL=$($SSH "$n" "command -v ipmitool >/dev/null && echo sim" 2>/dev/null)
    [ "$DEV" != "sim" ] && continue          # desktop sem BMC: nada a coletar
    if [ "$TOOL" != "sim" ]; then
        printf "%-8s %-9s %-22s %-9s %s\n" "$n" "?" "TEM BMC, falta ipmitool" "?" "?"
        continue
    fi
    # Uma unica leitura do SEL por no; o resto e processado aqui.
    SELRAW=$($SSH "$n" "ipmitool sel list 2>/dev/null" 2>/dev/null)
    REC=$(printf '%s' "$SELRAW" | awk -F'|' -v a="$D_HOJE" -v b="$D_ONTEM" \
          'NF>=5 { gsub(/^ +| +$/,"",$2); if ($2==a || $2==b) print }')
    NF24=$(printf '%s' "$REC" | grep -cE "$BMC_FALHA")
    HIST=$(printf '%s' "$SELRAW" | grep -cE "$BMC_FALHA")
    # Redundancia de fonte e falha de tensao no estado ATUAL, nao historico.
    # Dell publica um sensor de redundancia; a placa Intel do work8 expoe as
    # fontes so como 'Event-Only', sem estado. Nesse caso mostramos quantas
    # existem, para o relatorio nao sugerir que o no tem fonte unica quando na
    # verdade tem duas e o BMC e que nao informa o estado delas.
    PSU=$($SSH "$n" "ipmitool sdr type 'Power Supply' 2>/dev/null | grep -oE '(Fully Redundant|Redundancy Lost|Redundancy Degraded)' | head -1" 2>/dev/null)
    if [ -z "$PSU" ]; then
        NPSU=$($SSH "$n" "ipmitool sdr type 'Power Supply' 2>/dev/null | grep -ciE '^PSU|Power Supply [0-9]'" 2>/dev/null)
        [ "${NPSU:-0}" -gt 0 ] 2>/dev/null && PSU="${NPSU} PSU (sem estado)"
    fi
    VF=$($SSH "$n" "ipmitool sensor 2>/dev/null | awk -F'|' '/Voltage Fault/ {gsub(/ /,\"\",\$2); print \$2}' | head -1" 2>/dev/null)
    printf "%-8s %-9s %-22s %-9s %s\n" "$n" "${NF24:-0}" "${PSU:-sem leitura}" "${VF:-n/a}" "${HIST:-0}"
done

echo
echo "Eventos de hardware detalhados (24h; vazio = nenhum):"
for n in $NODES; do
    ping -c1 -W2 "$n" >/dev/null 2>&1 || continue
    # Mesma distincao do laco acima: sem ipmitool nao ha o que listar, mas o
    # resumo ja avisou que o no tem BMC e falta a ferramenta.
    $SSH "$n" "[ -e /dev/ipmi0 ] && command -v ipmitool >/dev/null" 2>/dev/null || continue
    $SSH "$n" "ipmitool sel list 2>/dev/null" 2>/dev/null \
      | awk -F'|' -v a="$D_HOJE" -v b="$D_ONTEM" 'NF>=5 { gsub(/^ +| +$/,"",$2); if ($2==a || $2==b) print }' \
      | grep -E "$BMC_FALHA" \
      | sed "s/^/  $n  /" | tail -6
done

echo
echo "### Unidades systemd falhas (work0)"
systemctl list-units --state=failed --no-pager --plain 2>/dev/null | grep -c "loaded failed" | xargs echo "total:"
systemctl list-units --state=failed --no-pager --plain 2>/dev/null | awk '/loaded failed/{print "  "$1}' | head -12

echo
echo "## APLICACAO DE POLITICA (abusos detectados pelo monitor.sh)"
echo "### Ultimas 24h"
RECENT=$(awk -F, -v d="$SINCE_TS" '$1 >= d' "$AUDIT_LOG" 2>/dev/null || true)
if [ -z "$RECENT" ]; then
    echo "nenhum evento registrado"
else
    echo "$RECENT" | awk -F, '{print $6}' | sort | uniq -c | awk '{printf "%-12s %s\n",$2,$1}'
    echo
    echo "Por tipo:"
    echo "$RECENT" | awk -F, '{print $2}' | sort | uniq -c | awk '{printf "%-12s %s\n",$2,$1}'
    echo
    echo "Por usuario (apenas acoes efetivas - KILLED/CANCELLED):"
    echo "$RECENT" | awk -F, '$6=="KILLED"||$6=="CANCELLED"{print $3}' | sort | uniq -c | sort -rn \
        | awk '{printf "%-20s %s\n",$2,$1}' | head -10
    [ -z "$(echo "$RECENT" | awk -F, '$6=="KILLED"||$6=="CANCELLED"')" ] && echo "nenhuma acao efetiva - apenas avisos"
    echo
    echo "Detalhe dos eventos com acao:"
    echo "$RECENT" | awk -F, '$6=="KILLED"||$6=="CANCELLED"{printf "  %s %s %s no=%s %s %s\n",$1,$2,$3,$4,$6,$7}' | head -20
fi

echo
echo "### Acumulado historico (todo o audit.log)"
awk -F, '{print $6}' "$AUDIT_LOG" 2>/dev/null | sort | uniq -c | awk '{printf "%-12s %s\n",$2,$1}'

echo
echo "### Notificacoes enviadas a usuarios (24h)"
awk -v d="$SINCE_TS" '$0 >= d' "$NOTIFY_LOG" 2>/dev/null | tail -15 || echo "nenhuma"

echo
echo "## UTILIZACAO"
echo "### Jobs finalizados nas ultimas 24h (por estado)"
sacct -n -X -S "$SINCE_DATE" -o State 2>/dev/null | awk '{print $1}' | sort | uniq -c | sort -rn | awk '{printf "%-16s %s\n",$2,$1}'

echo
echo "### Top 10 usuarios por tempo de CPU (24h)"
sacct -n -X -S "$SINCE_DATE" -o User%-24,CPUTimeRAW%-16 2>/dev/null \
  | awk 'NF==2 && $2 ~ /^[0-9]+$/ {t[$1]+=$2} END{for(u in t) printf "%-24s %.1f core-horas\n",u,t[u]/3600}' \
  | sort -k2 -rn | head -10

echo
echo "### Jobs por particao (24h)"
sacct -n -X -S "$SINCE_DATE" -o Partition 2>/dev/null | awk 'NF{print $1}' | sort | uniq -c | awk '{printf "%-12s %s\n",$2,$1}'

echo
echo "### Fila atual"
squeue -h -o "%T" 2>/dev/null | sort | uniq -c | awk '{printf "%-12s %s\n",$2,$1}'
echo "Jobs pendentes com motivo:"
squeue -h -t PENDING -o "%.10i %.12u %.30R" 2>/dev/null | head -10

echo
echo "## SEGURANCA"
echo "### Falhas de autenticacao SSH (24h)"
# NAO contar 'pam_unix(sshd:auth): authentication failure'. O sshd emite essa
# linha ao tentar o primeiro metodo de autenticacao e ela aparece tambem em
# logins BEM-SUCEDIDOS (seguida de 'Accepted' no mesmo segundo). Em 2026-08-07
# isso inflou o relatorio para 52 "falhas" quando havia apenas 5 reais.
# Somente 'Failed password' e 'Invalid user' representam falha de fato.
FAILED=$(journalctl -u ssh --since "$SINCE_TS" --no-pager 2>/dev/null \
         | grep -ciE "Failed password|Invalid user" || true)
PAMNOISE=$(journalctl -u ssh --since "$SINCE_TS" --no-pager 2>/dev/null \
         | grep -c "pam_unix(sshd:auth): authentication failure" || true)
echo "total de falhas reais: $FAILED   (linhas de ruido do PAM ignoradas: $PAMNOISE)"
journalctl -u ssh --since "$SINCE_TS" --no-pager 2>/dev/null \
  | grep -oE "Invalid user [a-zA-Z0-9._-]+|Failed password for( invalid user)? [a-zA-Z0-9._-]+" \
  | awk '{print $NF}' | sort | uniq -c | sort -rn | head -10 | awk '{printf "  %-24s %s tentativas\n",$2,$1}'

echo
echo "### IPs de origem das falhas (24h)"
# Filtra primeiro as linhas de falha - senao os logins bem-sucedidos entram na conta
journalctl -u ssh --since "$SINCE_TS" --no-pager 2>/dev/null \
  | grep -E "Failed password|Invalid user" \
  | grep -oE "from [0-9]{1,3}(\.[0-9]{1,3}){3}" | awk '{print $2}' | sort | uniq -c | sort -rn | head -8 \
  | awk '{printf "  %-18s %s tentativas\n",$2,$1}'
[ -z "$(journalctl -u ssh --since "$SINCE_TS" --no-pager 2>/dev/null | grep -E "Failed password|Invalid user")" ] && echo "  nenhuma falha registrada"

echo
echo "### Logins bem-sucedidos de usuarios (24h, head node)"
journalctl -u ssh --since "$SINCE_TS" --no-pager 2>/dev/null \
  | grep -oE "Accepted (password|publickey) for [a-zA-Z0-9._-]+" | awk '{print $NF}' \
  | grep -v '^root$' \
  | sort | uniq -c | sort -rn | head -10 | awk '{printf "  %-24s %s\n",$2,$1}'
[ -z "$(journalctl -u ssh --since "$SINCE_TS" --no-pager 2>/dev/null \
        | grep -oE "Accepted .* for [a-zA-Z0-9._-]+" | awk '{print $NF}' | grep -v '^root$')" ] \
  && echo "  nenhum login de usuario"

echo
echo "### Logins de ROOT por origem (24h, todos os nos)"
# O root se conecta o dia inteiro por ssh: e assim que este relatorio, o
# monitor.sh e o scope-guard leem os nos. Sao centenas de linhas por dia, todas
# legitimas, e contar o total nao diz nada. O que importa e a ORIGEM: root
# vindo do head node e a propria monitoracao; root vindo de qualquer outro
# lugar nao tem explicacao benigna e precisa saltar aos olhos.
HEAD_IPS=$( (hostname -I 2>/dev/null; echo "127.0.0.1 ::1") | tr ' ' '\n' | grep -v '^$' | sort -u)
printf "%-8s %-14s %s\n" NODE DA_MONITORACAO DE_OUTRAS_ORIGENS
ROOT_ESTRANHO=""
for n in $NODES; do
    ping -c1 -W2 "$n" >/dev/null 2>&1 || { printf "%-8s %-14s %s\n" "$n" "-" "inacessivel"; continue; }
    origens=$($SSH "$n" "journalctl -u ssh --since '$SINCE_TS' --no-pager 2>/dev/null \
              | grep -oE 'Accepted (password|publickey) for root from [0-9a-fA-F.:]+' \
              | awk '{print \$NF}' | sort | uniq -c" 2>/dev/null)
    esperado=0; estranho=""
    while read -r cnt ip; do
        [ -n "${ip:-}" ] || continue
        if echo "$HEAD_IPS" | grep -qxF "$ip"; then
            esperado=$((esperado + cnt))
        else
            estranho="$estranho $ip($cnt)"
            ROOT_ESTRANHO="$ROOT_ESTRANHO $n:$ip"
        fi
    done <<< "$origens"
    printf "%-8s %-14s %s\n" "$n" "$esperado" "${estranho:-nenhuma}"
done
if [ -n "$ROOT_ESTRANHO" ]; then
    echo "ATENCAO: root autenticou a partir de origem fora do head node:$ROOT_ESTRANHO"
fi

echo
echo "### CrowdSec / firewall"
printf "crowdsec:        %s\n" "$(systemctl is-active crowdsec 2>/dev/null)"
printf "firewall-bouncer:%s\n" "$(systemctl is-active crowdsec-firewall-bouncer 2>/dev/null)"
printf "ufw:             %s\n" "$(systemctl is-active ufw 2>/dev/null)"
printf "apparmor:        %s\n" "$(systemctl is-active apparmor 2>/dev/null)"

N_DEC=$(cscli decisions list -o json 2>/dev/null | python3 -c "import json,sys;d=json.load(sys.stdin);print(len(d) if d else 0)" 2>/dev/null || echo 0)
echo "banimentos ativos: ${N_DEC:-0}"
if [ "${N_DEC:-0}" != "0" ]; then
    echo "Decisoes ativas (ate 15):"
    cscli decisions list -o human 2>/dev/null | head -18
fi

N_ALERT=$(cscli alerts list --since 24h -o json 2>/dev/null | python3 -c "import json,sys;d=json.load(sys.stdin);print(len(d) if d else 0)" 2>/dev/null || echo 0)
echo "alertas nas ultimas 24h: ${N_ALERT:-0}"
if [ "${N_ALERT:-0}" != "0" ]; then
    cscli alerts list --since 24h -o human 2>/dev/null | head -15
fi

# Um bouncer que parou de puxar a API deixa de aplicar banimentos mesmo com o
# servico "active" - por isso a data do ultimo pull entra no relatorio.
echo "Ultimo pull do bouncer:"
cscli bouncers list -o json 2>/dev/null \
  | python3 -c "
import json,sys
try:
    for b in json.load(sys.stdin) or []:
        print('  %s  valido=%s  ultimo_pull=%s' % (b.get('name','?'), b.get('revoked') is not True, (b.get('last_pull') or '?')[:19]))
except Exception: print('  indisponivel')
" 2>/dev/null || echo "  indisponivel"

echo
echo "### Uso de sudo (24h)"
journalctl --since "$SINCE_TS" --no-pager 2>/dev/null | grep -c "sudo:.*COMMAND=" | xargs echo "comandos via sudo:"

echo
echo "### Grupo docker (equivale a root)"
# O Docker continua de pe em work0/2/3/7 (Ceph) e work9 (infra da IlumA). Nao da
# para desligar por ora, entao o que se vigia e a porta: quem esta no grupo
# docker faz `docker run -v /:/host` e e root na maquina, sem passar por sudo e
# sem deixar rastro no log de sudo. O grupo estava VAZIO em 17/08/2026, quando o
# Apptainer foi instalado justamente para que ninguem precise entrar nele.
#
# Tambem confere o socket: um /var/run/docker.sock com permissao de escrita para
# outros da o mesmo poder sem precisar do grupo.
for n in $NODES; do
    out=$($SSH "$n" '
        command -v docker >/dev/null 2>&1 || { echo "SEMDOCKER"; exit 0; }
        m=$(getent group docker | cut -d: -f4)
        # usuarios com o docker como grupo PRIMARIO nao aparecem no campo 4
        p=$(getent passwd | awk -F: -v g="$(getent group docker | cut -d: -f3)" \
              "\$4==g {printf \"%s,\", \$1}")
        echo "MEMBROS=${m}${p:+,$p}"
        s=/var/run/docker.sock
        [ -S "$s" ] && echo "SOCKET=$(stat -c %a "$s") $(stat -c %U:%G "$s")"
    ' 2>/dev/null)
    case "$out" in
        SEMDOCKER*|"") continue ;;
    esac
    membros=$(echo "$out" | sed -n 's/^MEMBROS=//p' | sed 's/,*$//;s/^,*//')
    socket=$(echo "$out" | sed -n 's/^SOCKET=//p')
    if [ -n "$membros" ]; then
        # Membro ja aceito na baseline sai como (conhecido); qualquer outro sai
        # como NOVO. Sem isso o work9/ilum viraria alerta critico todo santo dia
        # e o aviso perderia o valor exatamente quando importasse.
        marcados=$(echo "$membros" | tr ',' '\n' | while read -r u; do
            [ -n "$u" ] || continue
            if grep -qE "^[[:space:]]*$n[[:space:]]+$u[[:space:]]*$" "$DOCKER_BASELINE" 2>/dev/null; then
                printf '%s (conhecido), ' "$u"
            else
                printf '%s NOVO, ' "$u"
            fi
        done | sed 's/, $//')
        printf "  %-7s MEMBROS: %s\n" "$n" "$marcados"
    else
        printf "  %-7s vazio\n" "$n"
    fi
    [ -n "$socket" ] && printf "  %-7s socket: %s\n" "" "$socket"
done
# Membro que saiu do grupo mas continua na baseline: nao e risco, e sinal de que
# a baseline envelheceu. Vale uma linha para ela nao virar ficcao com o tempo.
while read -r bn bu; do
    case "$bn" in ''|\#*) continue ;; esac
    # -n e obrigatorio: sem ele o ssh le o stdin do laco, que E o arquivo da
    # baseline, e engole todas as linhas seguintes. Com uma unica entrada (e
    # ainda por cima na ultima linha) o bug fica invisivel; ele aparece na
    # primeira vez que alguem acrescentar um nome aceito aqui.
    $SSH -n "$bn" "getent group docker | cut -d: -f4 | tr ',' '\n' | grep -qx '$bu'" 2>/dev/null \
        || printf "  baseline desatualizada: %s nao esta mais no grupo docker do %s\n" "$bu" "$bn"
done < "$DOCKER_BASELINE"

echo
echo "### Alteracoes de pacotes (24h)"
grep -A3 "^Start-Date: $TODAY\|^Start-Date: $(date -d yesterday +%Y-%m-%d)" /var/log/apt/history.log 2>/dev/null \
  | grep -E "^(Install|Upgrade|Remove)" | head -8 || echo "nenhuma"

echo
echo "### Erros recentes no slurmctld (24h, amostra)"
journalctl -u slurmctld --since "$SINCE_TS" --no-pager -p err 2>/dev/null | tail -8 \
  || grep -c "error:" /var/log/slurm/slurmctld.log 2>/dev/null | xargs echo "erros no arquivo:"

# 2026-08-17: removida a secao "MIGRACAO CEPH -> ZFS /home". Ela lia
# /home/migrate_remaining_users.log e publicava progresso X/80, status
# (em andamento / PARADA / CONCLUIDA) e os ultimos eventos. O script que
# alimentava esse log foi muito modificado desde entao e os numeros ficaram
# desatualizados - o relatorio passou a afirmar um progresso que nao
# correspondia mais a realidade. Saiu junto o gatilho critico de status
# PARADA e as duas regras de observacao sobre o progresso.
#
# NAO foi removida a regra que manda ignorar CephFS fora do ar / unidades
# ceph-* falhas / /mnt/ceph_home desmontado (secao NAO REPORTE): aquilo nao e
# a migracao, e o que impede o relatorio de alarmar sobre o CephFS desativado.

}

# ------------------------------------------------------------- analise LLM --
# ------------------------------------------------- arquivo e comparacao ----
# Guarda a analise de hoje. Nunca falha o relatorio: se o diretorio nao puder
# ser criado, retorna 0 e o e-mail sai igual.
archive_report() {
    local analysis="$1" f
    install -d -m 0700 "$REPORT_ARCHIVE_DIR" 2>/dev/null || return 0
    f="$REPORT_ARCHIVE_DIR/${TODAY}.html"
    {
        printf '<!-- heisenberg daily-report %s -->\n' "$NOW"
        case "$analysis" in
            *ERRO_LLM*|*"analise automatica falhou"*|*"desativada"*)
                printf '%s\n' "$REPORT_FAIL_MARK" ;;
        esac
        printf '%s\n' "$analysis"
    } > "$f" 2>/dev/null && chmod 0600 "$f" 2>/dev/null
    find "$REPORT_ARCHIVE_DIR" -name '*.html' -mtime "+$REPORT_KEEP_DAYS" -delete 2>/dev/null
    return 0
}

# Devolve na saida padrao o CAMINHO do ultimo relatorio aproveitavel.
#
# Devolve o caminho e nao o conteudo de proposito: quem chama precisa tanto do
# texto quanto da DATA, e a data so existe no nome do arquivo. Uma versao
# anterior desta funcao imprimia o conteudo e atribuia a data a uma variavel
# global -- que se perdia, porque a funcao roda dentro de $( ), ou seja, num
# subshell. O sintoma era a analise sair com "ja constava em " sem data nenhuma,
# e o `bash -n` passava. Nao volte a atribuir variavel do pai aqui dentro.
#
# NAO usa "ontem": se o cron nao rodou, se o head estava fora do ar ou se o
# sendmail falhou, nao existe arquivo de D-1 e a cadeia se quebraria em silencio.
# Pega o mais recente que existir, exclui o de hoje (o script pode ser rodado
# duas vezes no mesmo dia) e pula os que tem a marca de falha.
find_prev_report() {
    local f d
    for f in $(ls -1r "$REPORT_ARCHIVE_DIR"/????-??-??.html 2>/dev/null); do
        d=$(basename "$f" .html)
        [ "$d" = "$TODAY" ] && continue
        grep -qF "$REPORT_FAIL_MARK" "$f" 2>/dev/null && continue
        printf '%s' "$f"
        return 0
    done
    return 1
}

analyze() {
    local digest="$1" prev="${2:-}"
    # O ask-iluma le o $KEYFILE sozinho; conferimos aqui so para falhar com
    # mensagem clara em vez de erro generico da ferramenta.
    [ ! -r "$KEYFILE" ] && { echo "ERRO: $KEYFILE ilegivel"; return 1; }
    command -v ask-iluma >/dev/null || { echo "ERRO: ask-iluma nao encontrado"; return 1; }
    echo "=== $(date '+%F %T') analise LLM ===" >>"$RUN_LOG"

    local instruction
    instruction=$(cat <<'EOF'
Voce e um analista de infraestrutura HPC. Abaixo estao as metricas das ultimas
24 horas do cluster Heisenberg (head node work0 + nos de computacao work1-work9,
Slurm, NFS, LDAP, GPUs NVIDIA).

COMO TRABALHAR - leia antes de tudo:
Sua tarefa e CLASSIFICAR os dados abaixo segundo as listas de gatilhos, nao
investigar. Cada gatilho tem uma condicao objetiva. Percorra as listas UMA vez,
na ordem: para cada gatilho, a condicao aparece nos dados ou nao aparece. Se
aparece, registre. Se nao aparece, passe ao proximo e NAO volte atras.
Nao calcule nada: use os numeros como vieram.
Reporte SOMENTE condicoes que estao nas listas. Nada fora delas e problema, por
mais que pareca. Item que nao esta na lista, ignore.

Escreva o relatorio em portugues do Brasil com esta estrutura exata, usando
apenas HTML simples (<h3>, <p>, <ul>, <li>, <b>). Nao use markdown.

<h3>Situacao geral</h3> - dois a tres periodos dizendo se o cluster esta saudavel.
<h3>Pontos de atencao</h3> - lista com o que fugiu do normal. Se nada fugiu, diga isso.
<h3>O que persiste</h3> - comparacao com o relatorio anterior. Regra mecanica abaixo.
<h3>Acoes recomendadas</h3> - lista priorizada do que o administrador deve fazer.
Se nao houver nada a fazer, escreva exatamente: <p>Nenhuma acao necessaria.</p>

Sao QUATRO secoes, nesta ordem. Nao omita nenhuma.

Seja concreto e cite os numeros dos dados. Nao invente informacao ausente.

=== SECAO "O QUE PERSISTE" - REGRA MECANICA ===
Depois dos dados pode vir um bloco delimitado por
"----- RELATORIO ANTERIOR (data) -----". Ele traz as secoes "Pontos de atencao"
e "Acoes recomendadas" do ultimo relatorio gerado.

Se o bloco NAO existir, escreva exatamente
<p>Sem relatorio anterior para comparar.</p>
e passe para a proxima secao. Nao procure o bloco duas vezes.

Se existir, percorra UMA vez a sua propria lista de "Pontos de atencao" de hoje
e compare com a lista do bloco. Dois itens sao O MESMO quando citam O MESMO NO e
A MESMA CONDICAO (ex.: "work2" + "fonte sem AC"). So isso conta. Nao compare a
prosa da "Situacao geral", nao julgue semelhanca e nao volte atras.
- Item nas DUAS listas: <li><b>NO</b> CONDICAO - ja constava em DATA</li>
- Item so no bloco anterior, ausente hoje: <li>resolvido: NO CONDICAO</li>
- Item so de hoje: nao escreva nada sobre ele nesta secao.
Nao acrescente item que nao esteja em nenhuma das duas listas.
Se nenhum item se repetiu e nada foi resolvido, escreva exatamente
<p>Nenhum item do relatorio anterior se repetiu.</p>

Em "Acoes recomendadas", item que voce marcou como persistente vem PRIMEIRO na
lista, antes dos que apareceram hoje pela primeira vez.

=== GATILHOS CRITICOS ===
- No que nao responde ao ping.
- /home ou /opt ausente em algum no.
- slurmd inativo em algum no.
- No sem driver NVIDIA.
- Disco acima de 90%.
- Temperatura de CPU acima de 95 C em work4, work5, work6 ou work7.
- Temperatura de CPU acima de 90 C em qualquer no que NAO seja work4-work7.
- Temperatura de CPU entre 85 e 95 C em work4-work7 COM CARGA BAIXA.
- Ventoinha com estado diferente de "ok".
- Perda de redundancia de ventoinha ou de fonte.
- Inlet acima de 30 C em qualquer no, exceto work8.
- Inlet acima de 45 C no work8.
- Servico crowdsec ou firewall-bouncer inativo.
- Ultimo pull do firewall-bouncer com mais de 1 hora: os banimentos deixam de
  ser aplicados mesmo com o servico rodando.
- Qualquer evento na secao "Diagnostico BMC" das ultimas 24h contendo
  "Failure detected", "AC lost", "Redundancy Lost" ou "Upper Critical": e falha
  de energia ou de tensao no hardware. Cite o no, o horario e o evento, e diga
  que exige inspecao fisica. Nao confunda com carga alta.
- Coluna FONTES com "Redundancy Lost" ou "Redundancy Degraded": o no esta
  rodando com uma fonte so; a proxima falha derruba a maquina.
- Coluna VOLTAGEM diferente de 0x0: falha de tensao ativa no chassi.
- "Correctable ECC" nas ultimas 24h: memoria degradando. Nao derruba o no hoje,
  mas antecede erro nao-corrigivel, que derruba. Reporte como critico se
  aparecer mais de uma vez no mesmo no.
- Inlet acima do limiar em TRES ou mais nos ao mesmo tempo: neste caso diga
  EXPLICITAMENTE que o problema e a refrigeracao da SALA, nao das maquinas.
- Qualquer valor na coluna DE_OUTRAS_ORIGENS da secao "Logins de ROOT por
  origem", ou a linha que comeca com "ATENCAO: root autenticou": alguem entrou
  como root a partir de uma maquina que nao e o head node. Nenhuma tarefa
  automatica do cluster faz isso. Cite o no, o IP e a contagem, e trate como
  possivel comprometimento: a acao e identificar a origem do IP e, nao sendo
  reconhecida, revogar a chave em ~root/.ssh/authorized_keys daquele no.
- Nome marcado como NOVO na secao "Grupo docker": alguem entrou no grupo docker
  desde a ultima revisao. Membro desse grupo vira root na maquina com um comando
  (`docker run -v /:/host`), sem sudo e sem rastro no log de sudo. Cite o no e o
  nome, e recomende remover com `gpasswd -d <usuario> docker` -- e usar o
  Apptainer, que ja esta instalado nos 10 nos e nao exige grupo nenhum. Vale
  mesmo que a pessoa seja de confianca: o ponto e que o acesso nao passa por
  auditoria. Se o acesso for mesmo necessario, a acao e registrar o nome em
  /root/monitoring/docker-group-baseline.txt, nunca ignorar o aviso.
- Socket do Docker com permissao terminada em 6 ou 7 no ultimo digito (ex.: 666,
  777): da o mesmo poder de root a QUALQUER usuario da maquina, mesmo fora do
  grupo. O normal e 660.

=== GATILHOS DE ATENCAO ===
- Muitas falhas de autenticacao.
- Mesmo usuario reincidente em abuso.
- Fila com muitos jobs pendentes.
- Unidade systemd falha que nao esteja na lista de nao-reportaveis abaixo.

=== OBSERVACOES (citar no texto, NUNCA como acao recomendada) ===
- Temperatura de 90 a 95 C em work4, work5, work6 ou work7 COM CARGA ALTA: e o
  comportamento projetado. Sao AMD Ryzen serie 7000, cujo Tjmax e 95 C, e o
  algoritmo de boost sobe a frequencia ate encostar nesse limite. Nao e defeito.
- CrowdSec com zero banimentos e zero alertas: e o estado normal e saudavel.
  Diga isso em uma frase curta, sem alarmar.
- Coluna HISTORICO_FALHAS do BMC: e o acumulado da vida inteira da maquina, nao
  do dia. Numero alto ali NAO e evento novo. Serve so para comparar os nos entre
  si: se um deles estiver muito acima dos demais, vale citar como maquina com
  historico de problemas de hardware, em uma frase, sem tratar como incidente.
  O work8 esta nessa condicao desde 17/08.
- FALHAS_24H igual a zero em todos os nos: diga em uma frase que o BMC nao
  registrou falha de hardware no periodo.
- Secao "Grupo docker" so com "vazio" e nomes marcados "(conhecido)": e o estado
  correto. Diga em UMA frase curta que nenhum acesso root novo apareceu por essa
  via, sem alarmar e sem recomendar acao. Nos que nao rodam Docker simplesmente
  nao aparecem ali, e isso e esperado.
- Nome marcado "(conhecido)" na secao "Grupo docker": ja foi revisado e aceito
  pelo administrador. NAO reporte como problema e NAO recomende remover. Isso
  vale para o work9/ilum, que e a conta que opera a stack da IlumA em Docker.
- Linha "baseline desatualizada" na secao "Grupo docker": nao e incidente de
  seguranca, e so limpeza de cadastro. Cite como observacao de uma linha.
- Coluna DA_MONITORACAO da secao "Logins de ROOT por origem": e o proprio
  relatorio, o monitor.sh e o scope-guard lendo os nos por ssh. Centenas por dia
  e o normal. NAO reporte como problema, NAO comente o volume e NAO recomende
  reduzir. So vale citar se a coluna estiver ZERADA em algum no acessivel: ai
  quem parou foi a monitoracao daquele no.

=== NAO REPORTE, EM NENHUMA HIPOTESE ===
- "Refrigeracao degradada" quando o Inlet do no estiver normal E as ventoinhas
  estiverem todas "ok" E a redundancia estiver intacta. Nesse caso a
  refrigeracao ESTA funcionando, por mais alta que esteja a temperatura da CPU.
  So suspeite de refrigeracao quando o chassi acusar o problema (ventoinha fora
  de "ok", redundancia perdida, Inlet alto) ou quando nao houver dados de chassi.
- Ausencia de dados de chassi em work4, work5, work6 e work7: sao desktops sem
  BMC e nunca publicam esses dados. E esperado.
- "0 ventoinhas" como se fosse ventoinha parada: significa que o BMC daquele no
  nao publica RPM. E ausencia de dado, nunca falha.
- Comparacao de temperatura entre nos de hardware diferente. Compare apenas
  work0 com work1, work2 com work3, e work5 com work6. Dois nos identicos com
  temperaturas parecidas sao normais, ainda que ambas sejam altas.
- Eventos administrativos do BMC como se fossem falha: "OEM System boot event",
  "Presence detected", "Power Button pressed", "Reset Button pressed",
  "Management Subsys Health", "Version Change". Sao registro de operacao normal
  e ja ficam de fora da secao de diagnostico.
- Ausencia de dados de BMC em work4, work5, work6 e work7: sao desktops sem
  controlador de gerenciamento e nunca aparecem nessa secao. E esperado.
  Os nos COM BMC sao work0, work1, work2, work3, work8 e work9.
- Que o BMC do work9 tenha poucos eventos: aquela placa (ASUS Pro WS WRX80E)
  so registra temperatura, nunca energia nem reset. Silencio dela sobre um
  reset NAO significa que nada aconteceu.
- CephFS fora do ar, qualquer unidade ceph-* falha, /mnt/ceph_home nao montado.
- node_exporter.service ou prometheus-node-exporter inativo em qualquer no.
- motd-news.service falho.
- Se, descartadas essas tres ultimas, nao sobrar nenhuma unidade falha, escreva
  que nao ha unidades systemd falhas relevantes.
EOF
)

    # A chamada e delegada ao ask-iluma, que trata a janela de contexto
    # (100000 tokens somando entrada e saida) e faz a recuperacao quando o
    # content volta vazio: reamostra com os mesmos parametros e, se travar de
    # novo, repete sem raciocinio. Ver o cabecalho do ask-iluma.
    #
    # 12000 tokens de saida: o relatorio final tem ~800 tokens, mas a
    # deliberacao sobre estas regras ja passou de 6000 - foi assim que o e-mail
    # de 2026-08-09 saiu sem analise. Aumentar este numero NAO protege contra a
    # falha por laco, que consome qualquer teto; o que protege e a reamostragem
    # do ask-iluma e regras escritas como gatilho binario, sem pedir contas.
    #
    # NAO existe mais fallback para message.reasoning. O raciocinio nao e um
    # relatorio: sai em ingles, cheio de rascunhos abandonados e de duvidas do
    # proprio modelo, e chega ao administrador como ruido. Se a analise falhar,
    # o e-mail sai dizendo isso em uma linha - os dados brutos completos vao
    # logo abaixo e continuam sendo a parte confiavel do relatorio.
    # O relatorio anterior entra depois dos dados, delimitado, e so quando
    # existe. Ausente o bloco, a regra mecanica ja tem o ramo "sem relatorio
    # anterior" -- o prompt nao muda de forma.
    local payload="$digest"
    if [ -n "$prev" ]; then
        payload="$digest

----- RELATORIO ANTERIOR ($PREV_DATE) -----
$prev
----- FIM DO RELATORIO ANTERIOR -----"
    fi

    printf '%s' "$payload" \
        | ask-iluma --raw --max-tokens 12000 "$instruction" \
              2>>"$RUN_LOG" \
        || echo "ERRO_LLM_VAZIO"
}

# ------------------------------------------------------------------ envio ---
DIGEST=$(collect 2>/dev/null)

# Carrega ANTES de arquivar o de hoje, senao o glob acharia o proprio arquivo.
# Corta a "Situacao geral" do anterior: e prosa, nao entra na comparacao, e cada
# token a mais no prompt conta -- ver o comentario do --max-tokens acima.
PREV_FILE=$(find_prev_report || true)
PREV_DATE=""
PREV_REPORT=""
if [ -n "$PREV_FILE" ]; then
    PREV_DATE=$(basename "$PREV_FILE" .html)
    PREV_REPORT=$(sed -n '/<h3>Pontos de aten/,$p' "$PREV_FILE" 2>/dev/null)
fi

ANALYSIS=""
if [ "$USE_LLM" -eq 1 ]; then
    ANALYSIS=$(analyze "$DIGEST" "$PREV_REPORT" 2>/dev/null)
    case "$ANALYSIS" in
        ERRO_LLM*|"") ANALYSIS="<p><b>A analise automatica falhou.</b> Os dados brutos coletados seguem abaixo, sem interpretacao.</p>" ;;
    esac
else
    ANALYSIS="<p><i>Analise por LLM desativada (--no-llm).</i></p>"
fi

# Contadores para o assunto do e-mail
N_DOWN=$(sinfo -h -o "%N %T" 2>/dev/null | grep -ciE "down|drain|fail|inval" || true)
N_ENF=$(awk -F, -v d="$SINCE_TS" '$1>=d && ($6=="KILLED"||$6=="CANCELLED")' "$AUDIT_LOG" 2>/dev/null | wc -l)
# Icone no inicio do assunto: e o que permite achar este relatorio de relance
# no meio dos outros e-mails automaticos do cluster (aviso de job, epilogo,
# monitor, scope-guard, VASP). Fica SEMPRE no comeco e SEMPRE o mesmo, senao
# deixa de servir para filtro e para reconhecimento visual.
#
# Vai como UTF-8 cru: o graph_mailer nao reescreve o assunto, so escapa aspas e
# barras antes de montar o JSON, e JSON e UTF-8 por definicao. Verificado
# ponta a ponta.
SUBJECT="${REPORT_ICON:+$REPORT_ICON }[Heisenberg] Relatorio diario $TODAY - ${N_DOWN} no(s) com problema, ${N_ENF} acao(oes) de politica"

BODY=$(cat <<EOF
<html><body style="font-family:Arial,Helvetica,sans-serif;font-size:14px;color:#222">
<h2 style="border-bottom:2px solid #444;padding-bottom:4px">Relatorio diario - Heisenberg HPC</h2>
<p style="color:#666">Gerado em $NOW - janela analisada: ultimas 24 horas</p>
$ANALYSIS
<hr>
<h3>Dados coletados</h3>
<pre style="background:#f5f5f5;border:1px solid #ddd;padding:10px;font-size:12px;white-space:pre-wrap">$(printf '%s' "$DIGEST" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')</pre>
<p style="color:#888;font-size:11px">Gerado por /root/monitoring/daily-report.sh - analise via LLM interna (iluma)</p>
</body></html>
EOF
)

if [ "$DRY_RUN" -eq 1 ]; then
    echo "===================== ANALISE ====================="
    echo "$ANALYSIS"
    echo
    echo "===================== DADOS ======================="
    echo "$DIGEST"
    echo
    if [ -n "$PREV_REPORT" ]; then
        echo "(comparado com o relatorio de $PREV_DATE, $(printf '%s' "$PREV_REPORT" | wc -l) linhas)"
    else
        echo "(sem relatorio anterior arquivado para comparar)"
    fi
    echo "(dry-run: e-mail nao enviado e nada arquivado; assunto seria: $SUBJECT)"
    exit 0
fi

# Arquiva antes do envio: a analise ja existe e vale guardar mesmo que o
# sendmail falhe -- senao um problema de e-mail quebraria tambem a cadeia de
# comparacao do dia seguinte.
archive_report "$ANALYSIS"

{
    printf 'To: %s\r\n' "$RECIPIENT"
    printf 'Subject: %s\r\n' "$SUBJECT"
    printf 'MIME-Version: 1.0\r\n'
    printf 'Content-Type: text/html; charset=UTF-8\r\n'
    printf '\r\n'
    printf '%s\r\n' "$BODY"
} | /usr/sbin/sendmail -t
RC=$?

printf '%s daily-report to=%s subject=%q sendmail_rc=%d nodes_down=%s enforcement=%s comparado_com=%s\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$RECIPIENT" "$SUBJECT" "$RC" "$N_DOWN" "$N_ENF" \
    "${PREV_DATE:-nenhum}" >> "$RUN_LOG"

exit $RC
