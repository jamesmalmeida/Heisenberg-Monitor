# Heisenberg Monitor — atalhos. A logica toda esta no install.sh.
.PHONY: install check check-secrets dry-run syntax test help

help:
	@echo "make install        instala/atualiza os componentes (precisa de root)"
	@echo "make check          compara o instalado com o repositorio"
	@echo "make check-secrets  procura dado de sitio nos arquivos versionados"
	@echo "make syntax         bash -n / perl -c / py_compile em tudo"
	@echo "make test           syntax + check-secrets (rode antes de commitar)"
	@echo "make dry-run        mostra o que a instalacao faria"

install:
	@./install.sh

check:
	@./install.sh --check

dry-run:
	@./install.sh --dry-run

check-secrets:
	@./check-secrets.sh

syntax:
	@for f in sbin/* lib/*.sh etc/slurm/* install.sh check-secrets.sh; do \
	    bash -n "$$f" || exit 1; done
	@perl -c lib/graph_mailer.py 2>/dev/null || { echo "graph_mailer.py: erro"; exit 1; }
	@python3 -c "import py_compile,sys; py_compile.compile('bin/ask-iluma', doraise=True)" \
	    || { echo "ask-iluma: erro"; exit 1; }
	@rm -rf bin/__pycache__
	@echo "sintaxe: ok"

test: syntax check-secrets
