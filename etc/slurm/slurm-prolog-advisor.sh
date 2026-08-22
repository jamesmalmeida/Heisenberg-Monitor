#!/bin/bash
# PrologSlurmctld — apenas enfileira. NAO analise nada aqui.
#
# O slurmctld segura o job em CONFIGURING ate ver EOF nos descritores que este
# wrapper herda, e nao ate o processo terminar. Qualquer coisa demorada aqui
# (mesmo em background, mesmo com disown) prende o job na fila. Ver o cabecalho
# de /usr/local/sbin/slurm-advisor-enqueue.
exec /usr/local/sbin/slurm-advisor-enqueue prolog
