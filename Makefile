SCENARIO ?= smoke
ISO ?=
E2E_ARGS ?=

.PHONY: e2e e2e-list

# Two KVM guests, real installs from a real ISO, and the evidence in a run
# directory. Needs /dev/kvm, qemu, OVMF, ~3 GB RAM per VM and the ISO; the
# harness refuses before starting anything if one of them is missing.
e2e:
	@tests/e2e/run.py --scenario "$(SCENARIO)" $(if $(ISO),--iso "$(ISO)") $(E2E_ARGS)

e2e-list:
	@tests/e2e/run.py --list
