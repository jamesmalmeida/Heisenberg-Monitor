# CrowdSec — estreitamento da allowlist (2026-08-06)

## O problema

O parser `crowdsecurity/whitelists` (padrão do hub) isentava **todas** as faixas
privadas:

```
127.0.0.0/8    192.168.0.0/16    10.0.0.0/8    172.16.0.0/12
```

Como `172.16.0.0/12` cobre de 172.16.0.0 a 172.31.255.255 — toda a rede
172.20.x.x da instituição — e `10.0.0.0/8` cobre toda a rede 10.x, o CrowdSec
**só agia contra IPs públicos**. Qualquer máquina interna comprometida, ou
qualquer conta de aluno usada de dentro da rede, tinha tentativas ilimitadas de
força bruta em SSH sem qualquer bloqueio.

## O que foi feito

### 1. Allowlist nativa `admin-workstations` (nova)

```
10.0.105.6      admin james - origem de login SSH observada em 7 dias
172.20.60.56    admin james - origem de login SSH observada em 7 dias
```

**Por que existe:** a análise de 7 dias de `journalctl -u ssh` mostrou que o
administrador entra a partir desses dois IPs. `172.20.60.56` já estava coberto
por `storage-networks`, mas **`10.0.105.6` só sobrevivia graças ao `10.0.0.0/8`
do parser padrão**. Sem esta allowlist, estreitar o parser poderia banir o
próprio administrador — com o `openipmi` falhando, a recuperação fora de banda
é duvidosa.

### 2. Parser `crowdsecurity/whitelists` removido do hub

Substituído por `/etc/crowdsec/parsers/s02-enrich/whitelists-local.yaml`
(`local/whitelists-loopback`), que mantém apenas:

```
::1    127.0.0.0/8
```

Feito como parser **local** em vez de editar o arquivo do hub — o original era
symlink para `/etc/crowdsec/hub/`, e edições ali são revertidas por
`cscli hub upgrade`. Verificado antes que nenhuma coleção instalada dependia
dele (não consta nos parsers de `crowdsecurity/linux`).

### 3. Duração do ban: 4h → 15m

Em `/etc/crowdsec/profiles.yaml`, ambos os perfis (`default_ip_remediation` e
`default_range_remediation`). Pune força bruta, mas quem apenas errou a senha se
recupera sozinho antes de abrir chamado.

## Estado resultante

| Origem | Situação |
|---|---|
| `10.0.105.6`, `172.20.60.56` | protegido — `admin-workstations` |
| `172.20.10.0/24`, `172.20.60.0/23` | protegido — `storage-networks` (nós, Ceph, NFS/ZFS) |
| work0–work8 (IPs individuais) | protegido — parser `whitelist-compute-nodes` |
| `127.0.0.0/8`, `::1` | protegido — `local/whitelists-loopback` |
| **`172.20.80.x`, `172.20.81.x`, `10.1.x`, `10.15.x`** | **vigiado** (rede institucional / VPN) |
| IPs públicos | vigiado |

Três camadas de isenção continuam existindo e **não são redundantes**:
allowlists nativas também isentam das blocklists comunitárias do CAPI, o que
whitelists de parser não fazem. Note que `cscli allowlists check` consulta
**apenas** a camada nativa — um IP coberto só pelo parser aparece como
"not allowlisted" mesmo estando isento.

## Risco assumido

Foi aplicado **direto em produção**, sem fase de simulação, por decisão
explícita (o modo de teste seria esquecido e nunca promovido).

Consequência: alunos que errarem a senha repetidamente serão banidos por 15 min.
Isso deve gerar alguns chamados. O **relatório diário das 7:30** é a rede de
segurança — ele já reporta banimentos ativos, alertas das últimas 24 h e a data
do último pull do bouncer. Se o volume de banimentos vier alto na primeira
semana, o problema não é a allowlist e sim outra coisa.

## Como reverter

Backup completo em `/root/monitoring/crowdsec-backup-2026-08-06/`:

```bash
cd /root/monitoring/crowdsec-backup-2026-08-06
cp profiles.yaml /etc/crowdsec/profiles.yaml          # volta ban para 4h
cscli parsers install crowdsecurity/whitelists        # restaura o parser amplo
rm /etc/crowdsec/parsers/s02-enrich/whitelists-local.yaml
systemctl reload crowdsec
```

Para remover apenas a allowlist administrativa:

```bash
cscli allowlists delete admin-workstations
```

## Manutenção

Se o administrador passar a acessar de um IP novo, **adicione antes** que ele
seja banido:

```bash
cscli allowlists add admin-workstations <IP> -d "motivo"
cscli allowlists check <IP>          # confirmar
```

Para liberar alguém banido por engano:

```bash
cscli decisions delete --ip <IP>
```
