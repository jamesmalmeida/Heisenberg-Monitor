#!/bin/bash
# Instalador do Heisenberg Monitor.
#
#   ./install.sh            instala/atualiza os componentes
#   ./install.sh --check    compara o que esta instalado com o repositorio
#   ./install.sh --dry-run  mostra o que seria feito, sem escrever nada
#
# O modo --check existe por um motivo concreto: as copias dos hooks do Slurm no
# repositorio ja divergiram silenciosamente das que rodavam em /etc/slurm (uma
# era a versao pre-spool, que analisava inline). Um pacote que so copia arquivos
# recria esse problema; rode --check no cron ou antes de commitar.
set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODE=install
case "${1:-}" in
    --check)   MODE=check ;;
    --dry-run) MODE=dryrun ;;
    "")        ;;
    *) echo "uso: $0 [--check|--dry-run]" >&2; exit 2 ;;
esac

CONF="${HEISENBERG_CONF:-/etc/heisenberg-monitor.conf}"
[ -r "$CONF" ] && . "$CONF"
MONITOR_DIR="${MONITOR_DIR:-/root/monitoring}"
SLURM_ETC="${SLURM_ETC:-/etc/slurm}"

# origem:destino:modo
MAP="
bin/ask-iluma:/usr/local/bin/ask-iluma:0755
sbin/slurm-advisor-runner:/usr/local/sbin/slurm-advisor-runner:0755
sbin/slurm-advisor-enqueue:/usr/local/sbin/slurm-advisor-enqueue:0755
sbin/classify-proc:/usr/local/sbin/classify-proc:0755
sbin/slurm-scope-guard:/usr/local/sbin/slurm-scope-guard:0755
sbin/vasp-hang-watch.sh:/usr/local/sbin/vasp-hang-watch.sh:0755
etc/slurm/slurm-prolog-advisor.sh:$SLURM_ETC/slurm-prolog-advisor.sh:0755
etc/slurm/slurm-epilog-advisor.sh:$SLURM_ETC/slurm-epilog-advisor.sh:0755
lib/monitor.sh:$MONITOR_DIR/monitor.sh:0755
lib/daily-report.sh:$MONITOR_DIR/daily-report.sh:0755
lib/graph_mailer.py:$MONITOR_DIR/graph_mailer.py:0755
"

[ "$(id -u)" -eq 0 ] || { echo "precisa ser root" >&2; exit 1; }

rc=0
diverged=0
while IFS=: read -r src dst mode; do
    [ -n "${src:-}" ] || continue
    case "$MODE" in
        check)
            if [ ! -e "$dst" ]; then
                echo "AUSENTE   $dst"; diverged=1
            elif ! cmp -s "$REPO/$src" "$dst"; then
                echo "DIVERGE   $dst"; diverged=1
            else
                echo "ok        $dst"
            fi
            ;;
        dryrun)
            echo "instalaria $REPO/$src -> $dst (modo $mode)"
            ;;
        install)
            install -d -m 0755 "$(dirname "$dst")" || { rc=1; continue; }
            # Copia para nome temporario e move: substituir um arquivo em uso
            # no lugar pode dar SIGBUS se ele estiver mapeado, e um cron que
            # dispare no meio da copia leria um script pela metade.
            if install -m "$mode" "$REPO/$src" "$dst.new" && mv -f "$dst.new" "$dst"; then
                echo "instalado $dst"
            else
                echo "FALHOU    $dst" >&2; rc=1
            fi
            ;;
    esac
done <<< "$MAP"

if [ "$MODE" = install ]; then
    install -d -m 0700 "$MONITOR_DIR/state" "$MONITOR_DIR/advisor-sent/prompts"
    if [ ! -e "$CONF" ]; then
        install -m 0644 "$REPO/heisenberg-monitor.conf.example" "$CONF"
        echo "criado    $CONF (a partir do exemplo — edite antes de usar)"
    fi
    echo
    echo "Faltando ainda, fora do alcance do instalador:"
    echo "  - editar $CONF"
    echo "  - credenciais: $MONITOR_DIR/.llm_key e o graph_mailer.conf (modo 0600)"
    echo "  - ln -sf $MONITOR_DIR/graph_mailer.py /usr/sbin/sendmail"
    echo "  - slurm.conf: PrologSlurmctld/EpilogSlurmctld apontando para $SLURM_ETC"
    echo "  - as entradas de cron listadas no README"
fi

[ "$MODE" = check ] && exit "$diverged"
exit "$rc"
