# Cymira OS
#   make docker-build   build everything inside the multi-arch container (host)
#   make run            boot the nucleus under QEMU (host or container)
#   make all            build everything (inside the container)
#   make docker-disk    out/cymira-disk.img: UEFI-bootable disk (CYMIRA_DISK=1 make run)
#   make docker-windows WINDOWS_ISO=/path.iso
#                       opt-in Windows personality (x86_64; see docs/WINDOWS.md)
IMAGE   ?= cymira-os$(if $(PLATFORM),-$(subst /,-,$(PLATFORM)))
PLATFORM?=
OUT     ?= $(CURDIR)/out
# Personalities to build into the store (each has personalities/<name>/build.sh).
PERSONALITIES ?= alpine freebsd ubuntu

.PHONY: disk docker-disk all cym cym-win windows docker-cym-win docker-windows kernel guest-boot personalities nucleus store run test docker-image docker-build docker-run clean distclean

all: store nucleus

cym:
	scripts/build-cym.sh
cym-win:
	scripts/build-cym-win.sh
kernel:
	scripts/build-kernel.sh
guest-boot: kernel
	scripts/build-guest-boot.sh
personalities: cym kernel
	@set -e; for p in $(PERSONALITIES); do personalities/$$p/build.sh; done
# Opt-in, never part of `personalities`: needs a user-supplied WINDOWS_ISO.
# Build it before `store` so the store image picks it up: make windows all
windows: cym-win
	personalities/windows/build.sh
nucleus: cym kernel
	scripts/build-nucleus.sh
store: guest-boot personalities
	scripts/build-store.sh

# Firmware-bootable disk: ESP with a unified kernel image + the store (#12).
disk:
	scripts/build-disk.sh

run:
	scripts/run.sh

test:
	docker run --rm -v $(CURDIR):/src $(IMAGE) tests/smoke-cym.sh
	tests/boot.py

docker-image:
	docker build $(if $(PLATFORM),--platform $(PLATFORM)) -t $(IMAGE) .

docker-build: docker-image
	mkdir -p $(OUT)
	docker run --rm $(if $(PLATFORM),--platform $(PLATFORM)) -e REIMAGE -e STORE_RESET -v $(OUT):/src/out $(IMAGE) make all PERSONALITIES="$(PERSONALITIES)"

docker-disk: docker-build
	docker run --rm $(if $(PLATFORM),--platform $(PLATFORM)) -e DISK_CONSOLE -e DISK_CMDLINE -v $(OUT):/src/out $(IMAGE) make disk

# Windows needs mingw-w64 (x86_64-only in Alpine) and an x86_64 nucleus, so
# these always use an amd64 container. Pass /dev/kvm through when there is one.
docker-cym-win: PLATFORM = linux/amd64
docker-cym-win: docker-image
	mkdir -p $(OUT)
	docker run --rm --platform $(PLATFORM) -v $(OUT):/src/out $(IMAGE) make cym-win

docker-windows: PLATFORM = linux/amd64
docker-windows: docker-image
	@test -f "$(WINDOWS_ISO)" || { echo "usage: make docker-windows WINDOWS_ISO=/path/to/windows.iso"; exit 1; }
	mkdir -p $(OUT)
	docker run --rm --platform $(PLATFORM) $(if $(wildcard /dev/kvm),--device /dev/kvm) \
	  -v $(OUT):/src/out -v $(abspath $(WINDOWS_ISO)):/windows.iso:ro \
	  -e WINDOWS_ISO=/windows.iso -e STORE_SIZE=$(or $(STORE_SIZE),64G) \
	  $(foreach v,$(filter WINDOWS_% VIRTIO_WIN_% WINFSP_%,$(.VARIABLES)),$(if $(filter-out WINDOWS_ISO,$(v)),-e $(v)=$($(v)))) \
	  $(IMAGE) make windows all

docker-run: docker-image
	docker run --rm -it $(if $(PLATFORM),--platform $(PLATFORM)) -v $(OUT):/src/out $(IMAGE) scripts/run.sh

clean:
	rm -rf $(OUT)/nucleus.cpio.gz $(OUT)/store.img $(OUT)/store $(OUT)/bin
distclean:
	rm -rf $(OUT)
