# Cymira OS
#   make docker-build   build everything inside the multi-arch container (host)
#   make run            boot the nucleus under QEMU (host or container)
#   make all            build everything (inside the container)
IMAGE   ?= cymira-os$(if $(PLATFORM),-$(subst /,-,$(PLATFORM)))
PLATFORM?=
OUT     ?= $(CURDIR)/out
# Personalities to build into the store (each has personalities/<name>/build.sh).
PERSONALITIES ?= alpine freebsd

.PHONY: all cym kernel guest-boot personalities nucleus store run test docker-image docker-build docker-run clean distclean

all: store nucleus

cym:
	scripts/build-cym.sh
kernel:
	scripts/build-kernel.sh
guest-boot: kernel
	scripts/build-guest-boot.sh
personalities: cym kernel
	@set -e; for p in $(PERSONALITIES); do personalities/$$p/build.sh; done
nucleus: cym kernel
	scripts/build-nucleus.sh
store: guest-boot personalities
	scripts/build-store.sh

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

docker-run: docker-image
	docker run --rm -it $(if $(PLATFORM),--platform $(PLATFORM)) -v $(OUT):/src/out $(IMAGE) scripts/run.sh

clean:
	rm -rf $(OUT)/nucleus.cpio.gz $(OUT)/store.img $(OUT)/store $(OUT)/bin
distclean:
	rm -rf $(OUT)
