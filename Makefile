SHELL     := /bin/bash
BASE_DIR  := $(shell pwd)
KCONFIG   := $(BASE_DIR)/Kconfig
DOTCONFIG := $(BASE_DIR)/.config
# Extra ansible-playbook arguments, e.g. ARGS="--tags prometheus".
ARGS      ?=

.PHONY: help menuconfig check deploy uninstall

help:
	@echo "Usage: make <target> [ARGS='<ansible-playbook args>']"
	@echo ""
	@echo "  menuconfig  Choose parameters via a curses menu, write $(DOTCONFIG)"
	@echo "  check       Dry run: show what the playbook would change on the host"
	@echo "  deploy      Apply the playbook (ansible/site.yml) to the host"
	@echo "  uninstall   Stop the containers, remove their units and network (data kept)"
	@echo ""
	@echo "Examples:"
	@echo "  make check ARGS='--tags prometheus'"
	@echo "  make deploy ARGS='--tags containers'"

menuconfig:
	@command -v menuconfig >/dev/null || { echo "Error: menuconfig not found. Install with: sudo pacman -S python-kconfiglib"; exit 1; }
	BASE_DIR="$(BASE_DIR)" KCONFIG_CONFIG="$(DOTCONFIG)" menuconfig "$(KCONFIG)"
	@[ ! -f "$(DOTCONFIG)" ] || chmod 600 "$(DOTCONFIG)"

check:
	cd ansible && ansible-playbook site.yml --check --diff $(ARGS)

deploy:
	cd ansible && ansible-playbook site.yml $(ARGS)

uninstall:
	cd ansible && ansible-playbook playbooks/uninstall.yml $(ARGS)
