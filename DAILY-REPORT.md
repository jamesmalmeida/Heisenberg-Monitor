# Relatório diário — Heisenberg HPC

**Script:** `/root/monitoring/daily-report.sh`
**Agendamento:** `30 7 * * *` (cron do root)
**Destinatário:** `james.almeida@ilum.cnpem.br`
**Análise:** LLM interna `iluma` em `https://iluma.cnpem.br:4000/v1`

Coleta métricas das últimas 24 h, envia para a LLM interpretar e despacha um
e-mail HTML com o resumo seguido dos dados brutos.

---

## Uso

```bash
/root/monitoring/daily-report.sh              # coleta, analisa e envia
/root/monitoring/daily-report.sh --dry-run    # imprime na tela, não envia
/root/monitoring/daily-report.sh --no-llm     # pula a LLM, só dados brutos
```

Combinar `--dry-run --no-llm` dá uma coleta em ~30 s, útil para testar
alterações sem gastar tempo de inferência.

---

## O que é coletado

### Saúde do cluster
- Estado das partições (`sinfo`) e nós fora de serviço
- Por nó: ping, `/home`, `/opt`, `slurmd`, contagem de GPUs e versão do driver
- Uso de disco em `/`, `/home`, `/opt`
- **Temperatura de CPU por nó** (lm-sensors, instalado em 2026-08-07) — reporta o
  maior valor de cada nó junto da carga e do número de CPUs. Em AMD lê `Tctl`,
  em Intel `Package id`. Limiares: 80 °C = quente, 90 °C = crítico (Tjmax típico
  95 °C nestas CPUs).

  A leitura **sempre acompanha a carga**, porque o sinal útil não é a temperatura
  absoluta e sim a razão temperatura/utilização. Um nó a 80 °C com carga próxima
  do total de CPUs pode ser normal; o mesmo nó a 80 °C ocioso indica refrigeração
  degradada. O script marca esse caso explicitamente com
  `carga baixa, verificar refrigeracao`.
- Unidades systemd falhas no head node

### Aplicação de política (abusos)
Lido de `/root/monitoring/audit.log`, alimentado pelo `monitor.sh --kill`
(que roda a cada 10 min). Formato CSV:

```
data,TIPO,usuario,no,contador,ACAO,detalhe
2026-08-05 14:50:04,BYPASS,lseixas,work0,2,KILLED,python(1)
```

- `TIPO`: `BYPASS` (uso sem alocação) ou `GPU_IDLE` (job GPU sem usar a GPU)
- `ACAO`: `FLAGGED` (aviso) ou `KILLED`/`CANCELLED` (ação efetiva)

O relatório separa avisos de ações efetivas, agrupa por usuário e lista o
detalhe de cada cancelamento. Também mostra o acumulado histórico.

### Utilização
- Jobs finalizados por estado (`sacct`)
- Top 10 usuários por core-horas
- Jobs por partição
- Fila atual e motivos de pendência

### Segurança
- Falhas de autenticação SSH e usuários alvo
- IPs de origem **das falhas** (filtra as linhas de falha antes de extrair o IP —
  sem isso os logins bem-sucedidos inflam a contagem)
- Logins bem-sucedidos por usuário
- **CrowdSec** — estado do serviço e do `firewall-bouncer`, banimentos ativos,
  alertas das últimas 24 h e **data do último pull do bouncer**. Um bouncer que
  parou de puxar a API deixa de aplicar banimentos mesmo com o serviço `active`,
  então essa data é o sinal que importa. Também reporta `ufw` e `apparmor`.
- Uso de `sudo`
- Alterações de pacotes (`apt`)
- Erros do `slurmctld`

---

## A LLM

Modelo `iluma` — **é um modelo de raciocínio**: emite `message.reasoning` antes
de `message.content`. Com `max_tokens` baixo o `content` volta `null` porque o
orçamento é consumido no raciocínio. O script usa `max_tokens: 6000` e, se ainda
assim o `content` vier vazio, cai para o `reasoning` marcando a resposta como
truncada — assim o relatório nunca é perdido.

O prompt instrui a ignorar dois problemas crônicos já conhecidos, para não
poluir o relatório todo dia:
- CephFS fora do ar (unidades `ceph-*` falhas, `/mnt/ceph_home` não montado)
- `prometheus-node-exporter` inativo

**Se algum desses for corrigido, remova a exceção do prompt** — caso contrário
uma regressão futura passaria despercebida.

Falha da LLM não impede o envio: o e-mail sai com aviso e os dados brutos.

Tempo típico de execução: **2–3 min**, quase todo em inferência.

---

## Credenciais

A chave da API fica em `/root/monitoring/.llm_key`, modo **0600**, fora do
script e listada no `.gitignore`.

```
LLM_ENDPOINT="https://iluma.cnpem.br:4000/v1"
LLM_MODEL="iluma"
LLM_API_KEY="sk-..."
```

Para rotacionar a chave basta editar esse arquivo — o script não muda.

---

## E-mail

Enviado via `/usr/sbin/sendmail`, que é symlink para `graph_mailer.py`
(Microsoft Graph API, sem MTA local) — mesmo caminho usado pelo `monitor.sh`.

Assunto traz os dois números que mais importam:

```
[Heisenberg] Relatorio diario AAAA-MM-DD - N no(s) com problema, M acao(oes) de politica
```

Cada execução registra uma linha em `/root/monitoring/daily-report.log` com
destinatário, assunto, código de retorno do sendmail e os contadores.

---

## Volume dos logs

`slurmctld.log` tem ~1 GB e `syslog` ~650 MB. O script **nunca** os lê por
inteiro — usa `journalctl --since` e recortes por data. Não substitua isso por
`cat`/`grep` no arquivo todo, ou a execução passa a levar minutos e pode
estourar a memória ao montar o prompt.

---

## Manutenção

| Situação | O que fazer |
|---|---|
| Trocar destinatário | `RECIPIENT` no topo do script |
| Trocar horário | `crontab -e`, linha `30 7 * * *` |
| Rotacionar chave | editar `/root/monitoring/.llm_key` |
| Ceph consertado | remover a exceção do prompt em `analyze()` |
| Relatório não chegou | ver `daily-report.log` (`sendmail_rc`) e `notify.log` |
| Análise vazia/truncada | aumentar `max_tokens` em `analyze()` |
