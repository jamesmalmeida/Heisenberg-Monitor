#!/bin/bash
# EpilogSlurmctld — apenas enfileira. NAO gere relatorio aqui.
#
# Mesma razao do prolog: o slurmctld espera EOF nos descritores herdados. Ver o
# cabecalho de /usr/local/sbin/slurm-advisor-enqueue.
exec /usr/local/sbin/slurm-advisor-enqueue epilog
