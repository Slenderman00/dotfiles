# Out-of-tree mhi_pci_generic with patches/ applied on top of the upstream
# pci_generic.c it was written against. See README.md.
#
#   make                      build for the running kernel
#   make KVER=<release>       build for another installed kernel (what DKMS does)
#   make KDIR=<build dir>     build against an unpacked headers tree
#
# The kbuild side is in Kbuild.

KVER ?= $(shell uname -r)
KDIR ?= /usr/lib/modules/$(KVER)/build

# srcversion of the stock module built from upstream/pci_generic.c. It is a
# checksum of the driver source, so a match means the kernel ships exactly the
# file the patches were written against.
BASELINE_SRCVERSION := F0448EDD86102DEB94D3F86
# Installing moves the stock module out of the way into DKMS's archive, so a
# rebuild for the same kernel has to look for it there.
STOCK_MODULE := $(firstword $(wildcard \
	/usr/lib/modules/$(KVER)/kernel/drivers/bus/mhi/host/mhi_pci_generic.ko* \
	/var/lib/dkms/mhi-pci-generic-em160r/original_module/$(KVER)/*/mhi_pci_generic.ko*))

PATCHES := $(sort $(wildcard patches/*.patch))

# BTF is only for BPF introspection; without pahole installed the final link
# step fails outright, so skip it rather than require pahole.
BTF := $(if $(shell command -v pahole),,CONFIG_DEBUG_INFO_BTF_MODULES=)

modules: src/pci_generic.c
	$(MAKE) -C $(KDIR) M=$(CURDIR) $(BTF) modules

# Refuse to build against a kernel whose pci_generic.c has moved on: the
# patches may still apply and silently drop an upstream fix. Rebase instead.
check-baseline:
	@test -n "$(STOCK_MODULE)" || \
		{ echo "no stock mhi_pci_generic for $(KVER)" >&2; exit 1; }
	@sv=$$(modinfo -F srcversion $(STOCK_MODULE)); \
	if [ "$$sv" != "$(BASELINE_SRCVERSION)" ]; then \
		echo "$(KVER) ships a different pci_generic.c than upstream/ (srcversion $$sv, expected $(BASELINE_SRCVERSION))." >&2; \
		echo "Rebase patches/ onto it - see README.md." >&2; \
		exit 1; \
	fi

src/pci_generic.c: upstream/pci_generic.c $(PATCHES) check-baseline
	rm -rf src
	mkdir src
	cp upstream/pci_generic.c src/
	for p in $(PATCHES); do \
		patch -d src -p5 --forward --no-backup-if-mismatch < $$p || exit 1; \
	done

clean:
	rm -rf src .tmp_versions
	rm -f *.o *.ko *.mod *.mod.c .*.cmd .module-common.o Module.symvers modules.order

.PHONY: modules check-baseline clean
