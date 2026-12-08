# Cymira OS
#   make docker-build   build everything inside the multi-arch container (host)
#   make run            boot the nucleus under QEMU (host or container)
#   make all            build everything (inside the container)
#   make docker-disk    out/cymira-disk.img: UEFI-bootable disk (CYMIRA_DISK=1 make run)
#   make docker-windows WINDOWS_ISO=/path.iso
#                       opt-in Windows personality (x86_64 or aarch64; docs/WINDOWS.md)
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

# The Windows agent needs mingw-w64, which Alpine has for x86_64 only, so it
# is always built in an amd64 container; Windows on Arm runs it emulated.
docker-cym-win: PLATFORM = linux/amd64
docker-cym-win: docker-image
	mkdir -p $(OUT)
	docker run --rm --platform $(PLATFORM) -v $(OUT):/src/out $(IMAGE) make cym-win

# The Windows personality is built for the ISO's arch (WINDOWS_ARCH, guessed
# from the file name), in a container of that arch (its nucleus must match).
# On macOS the install itself runs on the host, with HVF, when Homebrew's
# qemu can run that arch natively (WINDOWS_INSTALL_HOST=0 to keep it in the
# container). Elsewhere /dev/kvm is passed through when there is one.
# The last step is privileged: build-store.sh loop-mounts the store to copy
# the >2 GiB Windows disk (e2fsprogs' debugfs/mkfs -d corrupt such files).
WINDOWS_ARCH ?= $(if $(or $(findstring arm64,$(WINDOWS_ISO)),$(findstring aarch64,$(WINDOWS_ISO)),$(findstring ARM64,$(WINDOWS_ISO))),aarch64,x86_64)
HOST_ARCH := $(subst arm64,aarch64,$(shell uname -m))
WINDOWS_INSTALL_HOST ?= $(if $(and $(filter Darwin,$(shell uname -s)),$(filter $(WINDOWS_ARCH),$(HOST_ARCH)),$(shell command -v qemu-system-$(WINDOWS_ARCH))),1,0)
docker-windows: PLATFORM = $(if $(filter aarch64,$(WINDOWS_ARCH)),linux/arm64,linux/amd64)
docker-windows: docker-image
	@test -f "$(WINDOWS_ISO)" || { echo "usage: make docker-windows WINDOWS_ISO=/path/to/windows.iso"; exit 1; }
	mkdir -p $(OUT)
	$(MAKE) docker-cym-win
	$(if $(filter 1,$(WINDOWS_INSTALL_HOST)),$(WINDOWS_DOCKER) -e WINDOWS_INSTALL_HOST=1 $(IMAGE) make windows)
	$(if $(filter 1,$(WINDOWS_INSTALL_HOST)),test -f $(OUT)/store/personalities/windows/disk.qcow2 || test -f $(OUT)/cache/windows-install/installed || personalities/windows/install.sh $(OUT)/cache/windows-install "$(abspath $(WINDOWS_ISO))")
	$(WINDOWS_DOCKER) --privileged -v "$(abspath $(WINDOWS_ISO))":/windows.iso:ro -e WINDOWS_ISO=/windows.iso \
	  -e STORE_SIZE=$(or $(STORE_SIZE),64G) -e REIMAGE $(IMAGE) make windows all
WINDOWS_DOCKER = docker run --rm --platform $(PLATFORM) \
	  $(if $(filter 0,$(WINDOWS_INSTALL_HOST)),$(if $(wildcard /dev/kvm),--device /dev/kvm)) -v $(OUT):/src/out \
	  $(foreach v,$(filter WINDOWS_% VIRTIO_WIN_% WINFSP_%,$(.VARIABLES)),$(if $(filter-out WINDOWS_ISO WINDOWS_ARCH WINDOWS_INSTALL_HOST WINDOWS_DOCKER,$(v)),-e $(v)=$($(v))))

docker-run: docker-image
	docker run --rm -it $(if $(PLATFORM),--platform $(PLATFORM)) -v $(OUT):/src/out $(IMAGE) scripts/run.sh

clean:
	rm -rf $(OUT)/nucleus.cpio.gz $(OUT)/store.img $(OUT)/store $(OUT)/bin
distclean:
	rm -rf $(OUT)
