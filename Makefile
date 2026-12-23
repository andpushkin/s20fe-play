# Galaxy S20 FE 5G (Snapdragon, r8q) -> Ubuntu 26.04 home server.
#
#   make usb          start the Windows->WSL USB bridge (one UAC prompt; keep its window open)
#   make build        docker image + kernel + UEFI + vbmeta + Ubuntu rootfs (no phone needed)
#   make debs         the phone's packages (s20fe-addons, s20fe-kernel, s20fe-llm, s20fe-cdsp) -> work/out/debs
#   make install-debs install them on the running phone over ssh (CI publishes them for apt)
#   make info         check model / bootloader state over adb (Android, USB debugging on)
#   make download     reboot Android into download mode
#   make flash        flash vbmeta + UEFI (phone in download mode)
#   make flash-os     ERASE userdata/cache, write kernel + Ubuntu (phone in download mode)
#   make install      same, alternative path via the UEFI's mass-storage mode
#   make net          set up the PC side of the USB network (Ubuntu booted)
#   make ssh          log in to the phone
#   make deploy-kernel  push a rebuilt kernel to the running phone
#   make update       replace the running phone's Ubuntu with the new build over
#                     ssh (rootfs + kernel; keeps /home, host keys, passwords)
#   make kernel-update  merge the newest 7.3.x release into linux-s20fe5g/ (the kernel
#                     fork); ARGS=--check only says what is available
#   make rescue-kernel  phone does not start after a kernel update: put a kernel package
#                     from work/rescue/ back on its boot partition (download mode)
#   make ramfs        build the RAM system: a small Ubuntu with ssh that runs from RAM with
#                     the disk free; ARGS=--install also puts it on the running phone
#   make mnn          build the GPU LLM engine (MNN) and the model converter, install
#                     s20fe-llm on the phone
#   make llm-convert MODEL=ornith-ai/Ornith-1.5-9B
#                     convert a Hugging Face LLM for the GPU and install it on the phone
#   make chat         chat with the LLM on the phone's GPU (ARGS="-m NAME", ARGS="'question'")
#   make cdsp         build FastRPC for the compute DSP and cdsp-hello, install s20fe-cdsp
#                     on the phone
#   make serve        serve the LLM from the phone's GPU over the OpenAI API, for any chat app
#                     (ARGS="-t -k KEY ...", see scripts/llm-serve.sh -h; ARGS=stop stops it)
#
# Everything except the USB bridge and ssh runs inside the builder container.

SHELL   := /bin/bash
IMAGE   ?= s20fe-builder
UID_GID := $(shell id -u):$(shell id -g)
TTY     := $(shell [ -t 0 ] && echo -t)

DOCKER      = docker run --rm -i $(TTY) -v $(CURDIR):/src -w /src
# build steps: unprivileged, as you
RUN_USER    = $(DOCKER) -u $(UID_GID) -e HOME=/src/work/.home -e KBUILD_QUIET $(IMAGE)
# phone/USB/rootfs steps: root with access to host devices and kernel modules
RUN_ROOT    = $(DOCKER) --privileged -v /dev:/dev -v /lib/modules:/lib/modules:ro \
              -v $(HOME)/.ssh:/hostkeys:ro -e HOST_UID=$(shell id -u) -e HOST_GID=$(shell id -g) \
              -e CONFIRM $(IMAGE)
RUN_NET     = $(DOCKER) --privileged --net=host -v /lib/modules:/lib/modules:ro $(IMAGE)
# hand files created by root containers back to you
FIXOWN      = docker run --rm -v $(CURDIR):/src $(IMAGE) chown -R $(UID_GID) /src/work
WORKDIRS    = mkdir -p work/out work/.home work/.adb

OUT := work/out
MNN_RT := work/mnn/phone/llm_demo
CDSP_RT := work/cdsp/phone/usr/bin/cdsp-hello

.PHONY: help all build ramfs kernel-update rescue-kernel image config usb usb-status info download flash flash-os images install net tether mnn llm-convert chat serve \
        debs addons-deb kernel-deb llm-deb cdsp-deb cdsp install-debs \
        ssh wifi-ip deploy-kernel update kernel uefi vbmeta rootfs rootfs-base shell clean distclean
.DEFAULT_GOAL := help

help:
	@sed -n '2,/^$$/p' Makefile | sed 's/^# \{0,1\}//'

all: build

build: image config kernel uefi vbmeta rootfs images
	@ls -lh $(OUT)

# ---------- host / windows ----------
image:
	docker build -t $(IMAGE) .

config: config.env
config.env: config.env.example
	./scripts/init-config.sh

usb:
	./scripts/usb-helper.sh

usb-status:
	@./scripts/usb-status.sh

# ---------- build (no phone needed) ----------
kernel: $(OUT)/Image
$(OUT)/Image: work/linux.rev config/server.config versions.env scripts/build-kernel.sh $(wildcard initramfs/*.sh)
	@$(WORKDIRS)
	$(RUN_USER) ./scripts/build-kernel.sh

# the kernel source, a submodule
linux-s20fe5g/Makefile:
	git submodule update --init linux-s20fe5g
# changes with the commit of linux-s20fe5g/ and with uncommitted edits in it, and only then
work/linux.rev: linux-s20fe5g/Makefile FORCE
	@mkdir -p work
	@{ git -C linux-s20fe5g rev-parse HEAD; git -C linux-s20fe5g diff HEAD | sha1sum; } > $@.new
	@if cmp -s $@.new $@; then rm $@.new; else mv $@.new $@; fi
FORCE:

kernel-update:
	./scripts/update-kernel.sh $(ARGS)

uefi: $(OUT)/Mu-r8q.img
$(OUT)/Mu-r8q.img: versions.env scripts/build-uefi.sh
	@$(WORKDIRS)
	$(RUN_USER) ./scripts/build-uefi.sh

vbmeta: $(OUT)/vbmeta.img
$(OUT)/vbmeta.img:
	@$(WORKDIRS)
	$(RUN_USER) ./scripts/make-vbmeta.sh

# the base system needs no kernel (CI builds both at the same time); the modules go
# in last
rootfs: $(OUT)/rootfs.tar.zst
rootfs-base: $(OUT)/rootfs-base.tar.zst
$(OUT)/rootfs-base.tar.zst: config.env scripts/build-rootfs.sh scripts/build-debs.sh scripts/chroot.sh $(shell find overlay keys packaging/addons -type f)
	@$(WORKDIRS)
	$(RUN_ROOT) ./scripts/build-rootfs.sh; rc=$$?; $(FIXOWN); exit $$rc
$(OUT)/rootfs.tar.zst: $(OUT)/rootfs-base.tar.zst $(OUT)/Image $(MNN_RT) $(CDSP_RT) scripts/finish-rootfs.sh scripts/build-debs.sh scripts/chroot.sh \
                       $(shell find packaging/kernel packaging/llm packaging/cdsp -type f) scripts/llm-chat.sh
	@$(WORKDIRS)
	$(RUN_ROOT) ./scripts/finish-rootfs.sh; rc=$$?; $(FIXOWN); exit $$rc

# the RAM system (s20fe-ram on the phone)
ramfs: $(OUT)/ram.tar.gz
	@[ "$(ARGS)" != --install ] || ./scripts/install-ramfs.sh
$(OUT)/ram.tar.gz: $(OUT)/rootfs-base.tar.zst scripts/build-ramfs.sh scripts/chroot.sh
	$(RUN_ROOT) ./scripts/build-ramfs.sh; rc=$$?; $(FIXOWN); exit $$rc

images: $(OUT)/userdata.simg
$(OUT)/userdata.simg: $(OUT)/rootfs.tar.zst $(OUT)/Image scripts/make-images.sh
	@$(WORKDIRS)
	$(RUN_ROOT) ./scripts/make-images.sh; rc=$$?; $(FIXOWN); exit $$rc

# ---------- phone ----------
info:
	@$(WORKDIRS)
	$(RUN_ROOT) ./scripts/phone-info.sh; rc=$$?; $(FIXOWN); exit $$rc

download:
	@$(WORKDIRS)
	$(RUN_ROOT) bash -c 'HOME=/src/work/.adb adb reboot download'; rc=$$?; $(FIXOWN); exit $$rc

flash: $(OUT)/vbmeta.img $(OUT)/Mu-r8q.img
	@$(WORKDIRS)
	$(RUN_ROOT) ./scripts/flash.sh; rc=$$?; $(FIXOWN); exit $$rc

flash-os: $(OUT)/userdata.simg
	@$(WORKDIRS)
	$(RUN_ROOT) ./scripts/flash-os.sh; rc=$$?; $(FIXOWN); exit $$rc

# boot partition only; ARGS=--build makes the image without flashing it
rescue-kernel:
	@$(WORKDIRS)
	$(RUN_ROOT) ./scripts/rescue-kernel.sh $(ARGS); rc=$$?; $(FIXOWN); exit $$rc

install: $(OUT)/Image $(OUT)/rootfs.tar.zst
	@$(WORKDIRS)
	$(RUN_ROOT) ./scripts/install.sh; rc=$$?; $(FIXOWN); exit $$rc

net:
	$(RUN_NET) ./scripts/host-net.sh

tether:
	$(RUN_NET) ./scripts/host-net.sh tether

ssh:
	@./scripts/ssh.sh $(CMD)

# ---------- packages ----------
# s20fe-addons is also built by the rootfs build, s20fe-kernel and s20fe-llm by finish-rootfs
debs: addons-deb kernel-deb llm-deb cdsp-deb
addons-deb:
	@$(WORKDIRS)
	$(RUN_USER) ./scripts/build-debs.sh addons
kernel-deb: $(OUT)/Image
	@$(WORKDIRS)
	$(RUN_USER) ./scripts/build-debs.sh kernel
llm-deb: $(MNN_RT)
	@$(WORKDIRS)
	$(RUN_USER) ./scripts/build-debs.sh llm
cdsp-deb: $(CDSP_RT)
	@$(WORKDIRS)
	$(RUN_USER) ./scripts/build-debs.sh cdsp
install-debs:
	./scripts/install-debs.sh

# ---------- compute DSP (FastRPC) ----------
# qualcomm/fastrpc and cdsp-hello for the phone (for the s20fe-cdsp package)
$(CDSP_RT): scripts/cdsp-build.sh $(wildcard tools/cdsp/*.c) $(wildcard tools/cdsp-llm/*.c tools/cdsp-llm/build.sh tools/cdsp-llm/cdsp-qwen)
	./scripts/cdsp-build.sh

cdsp:
	./scripts/cdsp-build.sh
	$(MAKE) cdsp-deb
	./scripts/install-debs.sh $(OUT)/debs/s20fe-cdsp_*.deb

# ---------- LLM on the GPU (MNN) ----------
# the phone runtime alone (for the s20fe-llm package)
$(MNN_RT): scripts/mnn-build.sh $(wildcard scripts/mnn/*.patch)
	./scripts/mnn-build.sh --runtime

mnn:
	./scripts/mnn-build.sh
	$(MAKE) llm-deb
	./scripts/install-debs.sh $(OUT)/debs/s20fe-llm_*.deb

llm-convert:
	@[ -n "$(MODEL)" ] || { echo 'usage: make llm-convert MODEL=<huggingface-repo> [LLM_NAME=<name-on-phone>]'; exit 1; }
	./scripts/llm-convert.sh $(MODEL) $(LLM_NAME)

chat:
	@./scripts/llm-chat.sh $(ARGS)

serve:
	@./scripts/llm-serve.sh $(ARGS)

# remember the phone's Wi-Fi address (asked over USB) for later `make ssh`
wifi-ip:
	@./scripts/ssh.sh "ip -4 -o addr show wlan0 | awk '{print \$$4}' | cut -d/ -f1" | tee work/phone-ip

deploy-kernel: $(OUT)/Image
	./scripts/deploy-kernel.sh

update: $(OUT)/rootfs.tar.zst $(OUT)/Image
	./scripts/update.sh

shell:
	$(RUN_ROOT) bash

# ---------- cleanup ----------
clean:
	$(RUN_ROOT) rm -rf /src/work/out /src/work/kbuild /src/work/modules /src/work/initramfs

distclean:
	$(RUN_ROOT) rm -rf /src/work
