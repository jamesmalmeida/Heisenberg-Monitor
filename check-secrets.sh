#!/bin/bash
# Barreira contra vazar dado de sitio no repositorio publico.
#
#   ./check-secrets.sh          varre os arquivos versionados
#   ./check-secrets.sh --staged varre o que esta no index (use antes de commitar)
#
# Nao tenta adivinhar o que e sensivel: procura os padroes concretos que ja
# estiveram neste repositorio — endereco de e-mail real, IP de maquina, base do
# LDAP, endpoint da LLM. Faixas RFC1918 genericas (10.0.0.0, 172.16.0.0,
# 192.168.0.0, 127.0.0.0) sao definicoes de rede, nao endereco de maquina, e
# por isso ficam de fora.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 2

if [ "${1:-}" = --staged ]; then
    files=$(git diff --cached --name-only --diff-filter=ACM)
else
    files=$(git ls-files)
fi
[ -n "$files" ] || { echo "nada a verificar"; exit 0; }

fail=0
report() { printf '  %-22s %s\n' "$1" "$2"; fail=1; }

while read -r f; do
    [ -f "$f" ] || continue
    case "$f" in check-secrets.sh|*.example) continue ;; esac

    # e-mail real (o .example usa root@localhost e dominios de exemplo)
    while read -r hit; do
        case "$hit" in
            *@localhost|*@example.com|*@dominio.com|*@example.org) continue ;;
        esac
        report "e-mail" "$f: $hit"
    done < <(grep -ohE "[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-z]{2,}" "$f" 2>/dev/null | sort -u)

    # IP de maquina: exclui as faixas-base RFC1918/loopback e mascaras
    while read -r hit; do
        case "$hit" in
            10.0.0.0|172.16.0.0|192.168.0.0|127.0.0.0|127.0.0.1|0.0.0.0|255.255.255.255|172.31.255.255) continue ;;
        esac
        report "IP" "$f: $hit"
    done < <(grep -ohE "\b([0-9]{1,3}\.){3}[0-9]{1,3}\b" "$f" 2>/dev/null | sort -u)

    grep -qE 'dc=[a-z0-9]+,?dc=' "$f" 2>/dev/null && report "base LDAP" "$f"
    grep -qiE 'iluma\.[a-z.]+|cnpem\.br' "$f" 2>/dev/null && report "host interno" "$f"
done <<< "$files"

if [ "$fail" -eq 0 ]; then
    echo "check-secrets: limpo ($(echo "$files" | wc -l) arquivos)"
else
    echo
    echo "check-secrets: ACHADOS ACIMA — mova o valor para heisenberg-monitor.conf" >&2
fi
exit "$fail"
