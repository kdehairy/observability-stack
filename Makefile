SHELL     := /bin/bash
# Extra ansible-playbook arguments, e.g. ARGS="--tags prometheus".
ARGS      ?=

.PHONY: help check deploy uninstall

help:
	@echo "Usage: make <target> [ARGS='<ansible-playbook args>']"
	@echo ""
	@echo "  check       Dry run: show what the playbook would change on the host"
	@echo "  deploy      Apply the playbook (ansible/site.yml) to the host"
	@echo "  uninstall   Stop the containers, remove their units and network (data kept)"
	@echo ""
	@echo "Examples:"
	@echo "  make check ARGS='--tags prometheus'"
	@echo "  make deploy ARGS='--tags containers'"

check:
	cd ansible && ansible-playbook site.yml --check --diff $(ARGS)

deploy:
	cd ansible && ansible-playbook site.yml $(ARGS)

uninstall:
	cd ansible && ansible-playbook playbooks/uninstall.yml $(ARGS)
