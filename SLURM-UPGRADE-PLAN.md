# Plano de atualização do Slurm — 25.11.1 → 25.11.7

Escrito em 2026-08-12. Cluster Heisenberg, 10 nós (work0 head + work1-work9).

> **EXECUTADO EM 2026-08-13, 13:33–14:26.** Sem parada do cluster: os 15 jobs em
> execução sobreviveram, nenhum nó ficou em DRAIN/DOWN.
> Artefatos em `/root/slurm-upgrade-2026-08-13/` (backups, logs de build,
> `deploy-slurm.sh`, `upgrade-node.sh`).
>
> **Resultado do motivo principal** — mesmo teste antes e depois (4 tarefas
> queimando CPU por 60 s):
>
> | | step TotalCPU |
> |---|---|
> | 25.11.1 (job 13873) | `00:00:00` |
> | 25.11.7 (job 13883) | **`03:59.052`** |
>
> Job **cancelado** no meio (13888) gravou `06:11.345` — o caso original do
> 13707. Job de 6 min em 8 tarefas (13889): `47:53` de `48:00` = 100%.
>
> **Duas coisas que o plano não previa, achadas na execução:**
>
> 1. **Não reciclar o `slurmstepd infinity` à mão.** Ele é quem cria e segura
>    `/sys/fs/cgroup/system.slice/slurmstepd.scope`. Matá-lo num nó ocioso
>    esvazia o scope, o kernel remove o cgroup, e todo job seguinte morre em
>    `launch failed requeued held` com `fatal: Couldn't load all plugins`
>    (aconteceu no work4, jobs 13875/13876). O `systemctl restart slurmd` já
>    recicla o infinity quando o nó está vazio; em nó com job rodando o infinity
>    velho sobrevive, e isso é **inofensivo** — o `slurmd` faz `exec` do
>    `/usr/local/sbin/slurmstepd` novo a cada step (verificado no work8: o inode
>    da lib mapeada pelo stepd recém-lançado == o inode em disco).
>
> 2. **`work4` estava com IP errado em 9 dos 10 `/etc/hosts`** —
>    `172.20.60.14` em vez de `172.20.60.15`. O `.14` é outro equipamento da
>    rede, que responde ping e recusa conexão; por isso o PMIx dava `errno=111`.
>    Bug **pré-existente**, sem relação com o upgrade, que quebrava qualquer job
>    multi-nó envolvendo o work4. Corrigido nos 10 nós e em
>    `hosts-append.dat` (origem). Matriz MPI foi de 96 s com timeouts para 6 s.

## Por que

Dois bugs que já nos custaram caro, **ambos confirmados no changelog oficial**
(`CHANGELOG/slurm-25.11.md`):

| release | correção | o que isso é para nós |
|---|---|---|
| 25.11.2 | *Prevent PMIx 5.0.8 and 5.0.9 clients from hanging when connecting to the PMIx server* | o travamento do `srun` que corrigimos com patch local em 11/ago |
| **25.11.3** | *Fix regression from af2c0bd which caused **usercpu and systemcpu to be missing for job steps*** | **a contabilidade zerada** — `TotalCPU` é `UserCPU + SystemCPU` |
| 25.11.4 | *cgroup/v2 — Fix issue which caused memory.peak to be inconsistently used* | afeta o `MaxRSS`, base dos relatórios de memória |

Sobre o segundo: medimos 79 de 86 jobs CANCELLED e 15 de 22 FAILED com 0% de
CPU. O job 13707 rodou VASP por 9 h em 48 CPUs, com o OUTCAR convergindo até o
`scancel`, e o `sacct` gravou `00:00:00` no step. O `sstat` mostrava o valor
certo durante a execução e o `cpu.stat` do cgroup acusava centenas de CPU-horas.
É exatamente "usercpu e systemcpu ausentes nos steps", e é **regressão** — não
era assim antes.

Nota: uma versão anterior deste plano mirava o 25.11.2. Estava errado — o
25.11.2 corrige só o PMIx. O alvo mínimo para resolver os dois é o **25.11.3**,
e não há razão para parar antes do **25.11.7**, o último da série.

## Por que não o 26.05

O 26.05.2 existe e nada na nossa configuração o bloquearia — conferido: não
usamos `ExclusiveUser`, `ExclusiveTopo` nem
`SchedulerParameters=enable_job_state_cache`, que são o que mudou ou saiu.

Mesmo assim, **não é o alvo agora**. Salto de série maior migra o esquema do
banco do slurmdbd, é demorado e é de mão única; o 25.11.7 é a mesma série, sem
migração nenhuma, e já entrega as duas correções que nos interessam. Atualizar
para o 26.05 é um projeto próprio, para depois que o cluster estiver estável.

## Estado atual

| item | valor |
|---|---|
| versão | 25.11.1 (`slurmctld`, `slurmd`, clientes) |
| árvore de build | `/opt/node-install-scripts/slurm-25.11.1` |
| prefixo | `/usr/local` — `sysconfdir=/etc/slurm` |
| plugins | 91 `.so` em `/usr/local/lib/slurm` |
| banco | MariaDB 10.11.14, `/var/lib/mysql` com 394 MB |
| papéis do work0 | `slurmctld` + `slurmdbd` + `slurmd` + `munge` |
| distribuição | `pdcp`/`scp` + `install-slurm.bash`, staging em `slurm-bin/` |

Linha de `configure` em uso — **reutilizar exatamente**, senão plugins somem:

```
--with-hdf5=no --sysconfdir=/etc/slurm \
--with-pmix=/opt/libraries/pmix/5.0.9 \
--with-hwloc=/opt/libraries/hwloc/2.12.2 \
--without-nvml --enable-salloc-kill-cmd --enable-cgroupv2
```

## O que torna isto de baixo risco

25.11.1 → 25.11.7 é release de **manutenção**: não há migração de esquema do
banco nem mudança de formato dos arquivos de estado. Não é o caso de um salto
de versão maior, onde a ordem e a irreversibilidade pesam muito mais.

Ainda assim vale a regra do Slurm para a ordem: **slurmdbd → slurmctld → slurmd
→ clientes**. Nunca o inverso.

## Riscos específicos deste cluster

- **`slurmstepd infinity`.** É um processo de vida longa, fora do systemd, que
  mantém os `.so` mapeados. Reiniciar o `slurmd` **não** basta para o plugin
  novo entrar; é preciso reciclá-lo. Aprendido em 11/ago.
- **Jobs em execução sobrevivem**, porque cada um tem seu próprio `slurmstepd`
  com PPID=1, independente do `infinity`.
- **Nunca `cp` por cima de um `.so` mapeado** — dá SIGBUS no processo que o usa.
  Copiar para nome temporário e `mv` (atômico no mesmo filesystem).
- **`pdcp`/`scp` dereferenciam symlink.** Foi assim que `mpi_pmix.so` virou
  arquivo real em work1-9 em vez de link para `mpi_pmix_v5.so`, e o patch não
  fez efeito. Conferir depois de distribuir.
- **`pkill -f` casa com a própria linha do `ssh`.** Já derrubou seis sessões e
  deixou `slurmd` parado. Usar `pgrep -x slurmstepd` + `grep` em
  `/proc/<pid>/cmdline`.
- Havia **15 jobs rodando** quando este plano foi escrito, incluindo VASP de
  várias horas.

## Passos

### 0. Antes de tudo

- Reproduzir o bug da contabilidade no 25.11.1, para ter medida "antes":
  submeter um job que queime CPU, cancelar, conferir `TotalCPU`. O changelog já
  confirma a correção no 25.11.3; isto é só para termos o par antes/depois.
- Backups: `mysqldump` do banco do slurmdbd; cópia de `/usr/local/sbin/slurm*`,
  `/usr/local/bin/s*`, `/usr/local/lib/libslurm*`, `/usr/local/lib/slurm/`, e
  `/etc/slurm/`.
- Anotar `squeue` completo, para comparar depois.

### 1. Build no work0, sem tocar em nada

Compilar com a mesma linha de `configure` e instalar numa árvore **staged**,
para que `/usr/local` só mude quando estivermos prontos:

```
make -j && make install DESTDIR=/opt/slurm-stage-25.11.7
```

Conferir que o `_client_connected` do plugin novo chama o `cbfunc` — é a
verificação que prova que o motivo 1 foi resolvido upstream:

```
objdump -d .../mpi_pmix_v5.so | grep -A12 '<_client_connected>:'
```

### 2. slurmdbd

Parar, substituir binário e bibliotecas, subir, conferir. Um `sacct` de job
antigo deve responder normalmente. Se o slurmdbd não subir, nada mais avança.

### 3. slurmctld

Parar, substituir, subir. **Jobs em execução não morrem** com restart do
controlador. Conferir `scontrol ping` e que a contagem de jobs bate com a de
antes.

### 4. Nós, um de cada vez

Para cada nó, nesta ordem: `work4`, `work5`, `work6` (ociosos primeiro), depois
os demais conforme forem esvaziando.

1. `scontrol update NodeName=<n> State=DRAIN Reason="upgrade 25.11.7"`
2. esperar os jobs daquele nó terminarem (ou aceitar que sobrevivem, conforme
   decidido na hora)
3. copiar binários/libs/plugins para nome temporário e `mv`
4. `systemctl restart slurmd`
5. reciclar o `slurmstepd infinity` com `pgrep -x` (nunca `pkill -f`)
6. conferir o symlink `mpi_pmix.so -> ./mpi_pmix_v5.so`
7. `scontrol update NodeName=<n> State=RESUME`

### 5. Clientes

`srun`, `sbatch`, `squeue`, `scontrol`, `sinfo`, `sacct`, `scancel` e os demais
nos 10 nós, **e** em `/opt/node-install-scripts/slurm-bin/`, senão o próximo nó
instalado nasce na versão velha.

### 6. Arrumar o instalador

`install-slurm.bash` precisa instalar `mpi_pmix.so` como **symlink**, não como
cópia. Hoje o `pdcp` dereferencia e o problema volta a cada nó novo.

## Verificação

1. `scontrol ping`, `sinfo` sem nó em `DRAIN`/`DOWN`/`INVALID_REG`. — **OK**
2. Contagem de jobs em execução igual à de antes. — **OK, 15/15**
3. **Matriz de MPI**, a mesma de 11/ago: `srun --mpi=pmix` com OpenMPI 5,
   OpenMPI 4.1.8 e Intel MPI. — **OK** em `work[4-6]` (gpu) e `work[0-1,9]`
   (cpu), 3 ranks nos 3 stacks, depois do fix do `/etc/hosts`.
4. `sacct` de um job antigo responde. — **OK**, banco íntegro.
5. Job novo: tempo em CONFIGURING. — **OK**, 12 s de submit até start
   (era 30–370 s só de CF antes do spool).
6. **Teste da contabilidade.** — **OK**, ver a tabela no topo. O guard
   `nao medida (job interrompido)` foi **removido** do epilog do advisor.
   Ficou no lugar um guard **temporário e auto-expirável**: quem contabiliza um
   job é o `slurmstepd` criado quando ele *começou*, então os 15 jobs que já
   rodavam durante o upgrade seguem com stepd antigo e ainda vão gravar zero.
   O guard só age em job iniciado antes de 2026-08-13 14:20 com `TotalCPU` < 60 s
   e duração > 30 min. Quando o último desses terminar, a condição nunca mais
   ocorre e o bloco pode sair (está marcado no código).

## Reversão

A árvore staged do 25.11.1 continua em `/opt/node-install-scripts/slurm-25.11.1`
e os binários atuais ficam no backup do passo 0. Reverter é o mesmo
procedimento, na mesma ordem, com os arquivos antigos. O banco só precisa ser
restaurado se o slurmdbd tiver migrado algo — o que não é esperado num release
de manutenção, mas o dump do passo 0 cobre.

## Janela

O restart do `slurmctld` e do `slurmd` não mata job em execução, mas reciclar o
`slurmstepd infinity` é o passo que pede cuidado. Melhor fazer com a fila curta.
Os nós `work4`, `work5` e `work6` estavam ociosos e servem de piloto.

## Depois

- Remover o guard do epilog (passo 6 da verificação) e reavaliar o cálculo de
  memória: o `MaxRSS` fica mais confiável com a correção de `memory.peak` do
  25.11.4, mas a distinção por-tarefa vs total do job continua valendo e a
  multiplicação em bash deve ficar como está.
- O 26.05 fica como decisão separada, com janela própria por causa da migração
  do banco.
