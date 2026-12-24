# Galaxy S20 FE 5G → Ubuntu home server

Turn an old **Samsung Galaxy S20 FE 5G (Snapdragon, SM-G781B, codename r8q)** into a
small, always-on **Ubuntu 26.04 LTS server**. Android is gone: the phone boots a
mainline Linux kernel straight into Ubuntu and joins your Wi-Fi. You manage it over SSH.

The build runs in Docker with one `make` command, so you install nothing on your PC
besides Docker. Flashing works from Linux, or from Windows through WSL2.

> **Read this first**
> - Unlocking the bootloader **erases the phone** and permanently trips Samsung Knox.
> - Only the **Snapdragon** model is supported. Exynos S20 FE phones (SM-G780F) are a
>   different device. US carrier models (SM-G781U) usually cannot be unlocked.
> - It worked on one SM-G781B. You could brick your phone. You do this at your own risk.

## What you get

| | |
|---|---|
| OS | Ubuntu 26.04 LTS (arm64), minimal server install |
| Kernel | Linux 7.3.x stable + the phone's patches: [andpushkin/linux-s20fe5g](https://github.com/andpushkin/linux-s20fe5g), branch `s20fe-7.3` (the `linux-s20fe5g/` submodule); most come from [r8q-arch](https://github.com/sitsirK/r8q-arch) |
| Storage | the whole `userdata` partition as `/` (about 106 GB on a 128 GB phone), grown on first boot; ext4, or btrfs with zstd compression ([`ROOT_FS`](#compressed-root-filesystem-btrfs)) |
| Memory | the phone's RAM (6 or 8 GB by model), with swap in compressed RAM (zram, half the RAM, `ZRAM_SIZE`); no swap on the disk by default (`SWAP_SIZE`, [why](#crashes-when-memory-runs-out)) |
| Network | Wi-Fi (QCA6390, joins your network at boot), USB Ethernet gadget (`172.16.42.1`) |
| Power | battery held at 75–80 % while plugged in (adjustable), [9 V fast charging](#fast-charging-and-battery-temperature) (AFC, QC 2.0; up to 15 W), suspend disabled |
| Screen | text console that shows the IP address whenever the network changes; landscape with a large font; turns off after 1 min (AMOLED burn-in), on again by touch or any button |
| GPU | Adreno 650 for compute: OpenCL 3.1 (Mesa rusticl) and Vulkan (Mesa turnip), e.g. to run LLMs ([below](#gpu-and-local-llms-opencl)) |
| DSP | Hexagon 698 compute DSP (cDSP, v66 with HVX) through FastRPC on `/dev/fastrpc-cdsp` ([below](#compute-dsp-hexagon-cdsp)) |
| Login | `ubuntu` / `ubuntu` (change it with `passwd`), SSH key or password |
| Updates | `sudo apt update && sudo apt upgrade` installs new versions of the phone's own packages (kernel, system files, GPU LLM engine) from GitHub CI; `cloudupdate` reinstalls the whole system from it; `make update` installs your own build. No download mode or button presses. |

**Not supported:** cellular modem, camera, audio, the NPU, the audio and sensor DSPs, GPU graphics
output (the screen is a text console). This is a headless server.

## How it boots

```
Samsung bootloader ─► BOOT: Mu-Silicium UEFI ─► ESP (cache partition, FAT32):
    EFI/BOOT/BOOTAA64.EFI = Linux kernel with a small built-in initramfs, r8q.dtb
        └─► userdata partition (ext4 or btrfs) = Ubuntu root filesystem ─► systemd
```

`vbmeta` is replaced by an image that turns off verification, so the bootloader runs the UEFI.

## Requirements

- A PC running Linux, or Windows 10/11 with **WSL2**.
- **Docker** (Docker Desktop with WSL integration on Windows).
- On Windows: [usbipd-win](https://github.com/dorssel/usbipd-win), which passes the phone's USB through to WSL.
- About 30 GB of free disk space and a USB-C data cable.
- Your Wi-Fi name and password.

## Install

### 1. Build everything (no phone needed)

```sh
git clone https://github.com/andpushkin/s20fe-play.git
cd s20fe-play
make config                 # creates config.env; set WIFI_SSID / WIFI_PASSWORD / TIMEZONE in it
make build                  # docker image, kernel, UEFI, vbmeta, Ubuntu rootfs, flash images
```

The first build takes a while. After that, only what changed is rebuilt.

### 2. Unlock the bootloader (on the phone)

1. In Android, enable **Developer options → OEM unlocking**. The phone may need to be
   online for a while before this option appears.
2. Power the phone off. Hold **Volume Up + Volume Down** and plug in the USB cable.
3. On the blue warning screen, **long-press Volume Up**, then press Volume Up again to confirm.
   The phone wipes itself and reboots into Android. Skip the setup screens.

> Once the phone is unlocked, **never long-press Volume Up on that warning screen
> again**. Doing so re-locks the bootloader, and a locked phone will not boot this system.

### 3. Flash the UEFI

On Windows/WSL only, first start the USB bridge with `make usb`. It shows one admin prompt;
keep its window open.

```sh
make download               # Android → download mode (needs USB debugging), or use the buttons below
make flash                  # writes vbmeta + UEFI to the phone
```

To enter **download mode with the buttons**, keep the cable plugged in to the PC:
1. Hold **Volume Down + Side** for about 7 s until the screen goes off.
2. Immediately hold **Volume Up + Volume Down**.
3. On the warning screen, **short-press** Volume Up.

### 4. Flash Ubuntu

After `make flash`, Android no longer starts. Put the phone into download mode again with
the buttons, then run:

```sh
make flash-os               # ERASES userdata + cache, writes the ESP and the Ubuntu image
```

- The phone may say *"An error has occurred while updating the device software"*. This
  screen still accepts a flash, so just run the command again.
- After flashing, the phone may open **Android Recovery** once. Choose
  **Reboot system now**. Do **not** wipe anything.

Ubuntu then boots. The screen shows a login prompt with the phone's IP address.

### 5. Connect

```sh
ssh ubuntu@<ip shown on the phone's screen>     # password: ubuntu
make ssh                                        # same, using the project's key
```

Without Wi-Fi, connect over the USB cable: `make net` sets up the PC side, then
`ssh ubuntu@172.16.42.1`.

Change the password with `passwd`. To keep the IP fixed, reserve it in your router for the
phone's Wi-Fi MAC address (`WIFI_MAC` in `config.env`, which stays the same across reboots).

## Updating the phone

### With apt: the phone's packages

Everything this project adds to Ubuntu comes as four Debian packages:

| Package | Contents |
|---|---|
| `s20fe-kernel` | the kernel (with its built-in initramfs), both device trees and the kernel modules |
| `s20fe-addons` | the files from `overlay/` (services, scripts, settings, `cloudupdate`), r8q-arch's Wi-Fi, USB and idle services, the Wi-Fi and GPU firmware, and the apt source below |
| `s20fe-llm` | MNN built for the GPU (`/usr/lib/s20fe-llm`) and `llm-chat` ([GPU and local LLMs](#gpu-and-local-llms-opencl)) |
| `s20fe-cdsp` | FastRPC for the compute DSP (`libcdsprpc`) and `cdsp-hello` ([Compute DSP](#compute-dsp-hexagon-cdsp)) |

GitHub CI builds them on every push, puts them into the image and publishes them with
each release, which is also a signed apt repository. The phone's apt source
(`/etc/apt/sources.list.d/s20fe.sources`) points at the latest release, so the usual
commands update them along with Ubuntu:

```sh
sudo apt update && sudo apt upgrade     # new s20fe-* versions with everything else
apt policy s20fe-kernel s20fe-addons s20fe-llm    # what is installed, what is available
```

- **The kernel.** Installing `s20fe-kernel` puts the new kernel and device tree on the
  boot partition; the previous ones stay as `BOOTAA64.EFI.bak` and `r8q.dtb.bak`. The new
  kernel starts after the next reboot, on trial ([if it does not work](#if-a-new-kernel-does-not-work)).
- **Only changed packages update.** A package's version comes from the last commit that
  changed it, so a push that only touches the scripts does not reinstall the kernel.
- **Your settings stay.** Files this phone was built with (Wi-Fi, host name, swap size,
  charge limit, screen and SSH options) are not in any package. If you edit a file the
  package owns in `/etc`, apt asks before replacing it.
- **Signed.** apt installs only what CI signed with the release signing key (the same
  key as `cloudupdate` checks, as OpenPGP: `/usr/share/keyrings/s20fe-archive-keyring.gpg`,
  from `keys/apt-signing.asc`).
- **Phones built before the packages** get them with a one-time install. The first
  install sets aside the image's copies of the configuration files that differ from the
  package as `*.dpkg-old`:

  ```sh
  sudo cloudupdate          # once: a system that has the apt source; or from the PC:
  make debs install-debs    # build the packages here and install them over ssh
  ```

To try your own changes before CI publishes them: `make debs install-debs`.

### Your own build: `make update`

Change something (packages in `scripts/build-rootfs.sh`, files in `overlay/`, kernel
config, Wi-Fi settings), then:

```sh
make build
make update                 # over Wi-Fi or USB; the phone reboots by itself
```

1. `make update` uploads the new root filesystem and kernel and unpacks them next to the
   running system.
2. It reboots the phone. The swap happens at startup, before Ubuntu itself loads.
   - The swap is a series of file renames, so it takes seconds.
   - If the power fails mid-swap, it resumes on the next boot.
   - If a step fails, it puts the old system back.
3. These are kept: `/home`, `/root`, `/srv`, the SSH host keys, the machine ID (so the
   router gives the same IP), logs, the swap file, every password, and which users'
   services run without a login (`loginctl enable-linger`). Add your own paths, one per
   line, to `/etc/s20fe/preserve.local` on the phone: updates keep that file too.
   (`/etc/s20fe/preserve` is the package's default list, and each update brings a new one;
   lines added there by hand are moved to `preserve.local` at the next update.)
4. Packages you installed with `apt` that the new build lacks are installed again on the
   first boot with a network (`s20fe-reinstall.service`; see `journalctl -u s20fe-reinstall`),
   with their extra apt sources, and users are put back in their groups (`docker`, ...).
   Their data is kept only if `/etc/s20fe/preserve.local` lists it (`var/lib/docker`, ...).
   (Updating the phone's own packages with apt keeps everything, see above.)
5. The previous system stays in `/.s20fe-old` until the next update.

To push a new kernel without changing the rootfs, use `make deploy-kernel`.

### A new kernel release

The kernel source is the `linux-s20fe5g/` submodule:
[andpushkin/linux-s20fe5g](https://github.com/andpushkin/linux-s20fe5g), a fork
of the stable kernel. Its branch `s20fe-7.3` is Linux 7.3.x with the phone's patches on top,
one commit each. When kernel.org publishes a new 7.3.x:

```sh
make kernel-update ARGS=--check          # is there a newer 7.3.x?
make kernel-update                       # merge it into linux-s20fe5g/ and commit it here
make debs install-debs                   # optional: build it here, try it on the phone (reboot it)
git -C linux-s20fe5g push && git push    # publish: the kernel first, then this repository
```

CI then builds the `s20fe-kernel` package, and the phone gets it with
`sudo apt update && sudo apt upgrade`. If a patch conflicts with the new release, the
merge stops: fix the files in `linux-s20fe5g/`, `git add` and `git commit` them there,
and run `make kernel-update` again.

Keep the package that works now in `work/rescue/` before you update (it is on the
[releases page](https://github.com/andpushkin/s20fe-play/releases)): `make rescue-kernel` needs it.

- **Clone and pull.** `make` fetches `linux-s20fe5g/` when it is missing (about 300 MB, no
  history). After a `git pull` that changes the kernel, run `git submodule update`.
- **Change a patch or add one.** Commit it in `linux-s20fe5g/` on its branch
  (`cd linux-s20fe5g && git switch s20fe-7.3 && git pull` first), then
  `git commit linux-s20fe5g` here and push as above.
- **See the patches:** [everything the branch has on top of 7.3.x](https://github.com/gregkh/linux/compare/linux-7.3.y...andpushkin:linux-s20fe5g:s20fe-7.3).
- **The next series (7.4).** Make a branch `s20fe-7.4` from `v7.4` in the fork, cherry-pick
  the patches onto it, and point `branch` in `.gitmodules` at it.

### If a new kernel does not work

A new kernel is on trial until the phone has been up for 10 minutes with the network it had
before (`journalctl -u s20fe-kernel-check`, `logs/kernel-trial.txt` on the boot partition).

| What happens | What to do |
|---|---|
| It crashes while starting, or cannot mount Ubuntu | nothing: after two such starts the previous kernel comes back by itself |
| It hangs while starting | hold **Volume Down + Side** until the phone restarts; after the second time the previous kernel comes back |
| It starts without a network | nothing: after 15 minutes it restarts with the previous kernel |
| It runs, but something is broken | `echo 0 \| sudo tee /boot/efi/s20fe-trial && sudo reboot` puts the previous kernel back |
| The disk cannot be mounted | the [RAM system](#ram-system-ssh-with-the-disk-free) starts, if it is installed: `ssh` in and repair the disk |
| It dies so early that nothing of the above helps | `make usb`, `make rescue-kernel`: writes a kernel package from `work/rescue/` to the boot partition in download mode; Ubuntu and your files stay |

### From GitHub CI: `cloudupdate`

Every push to this repository that changes the system is built by GitHub Actions
(`.github/workflows/build.yml`; the kernel and the rootfs build in parallel, and an unchanged kernel or toolchain is reused from cache) and published as a
[release](https://github.com/andpushkin/s20fe-play/releases). On the phone:

```sh
cloudupdate --check         # is a newer build available?
cloudupdate                 # download it, check its checksums, install, reboot
cloudupdate --no-reboot     # install on the next reboot instead
```

The CI build is generic. It contains no Wi-Fi password and no keys. `cloudupdate`
therefore also keeps the phone's own settings: Wi-Fi, host name, time zone, locale,
swap size, charge limit and SSH options. It also keeps everything `make update` keeps,
including users and their group memberships.

**What is checked before anything is installed:**

1. **Signature.** CI signs the checksum list (`SHA256SUMS`) with a private key held only
   as a GitHub Actions secret. The phone checks it with `ssh-keygen -Y verify` against
   the public key it already has (`/etc/s20fe/release-signers`, from
   `keys/release-signing.pub`). A release that someone replaced or uploaded without that
   key is refused, even if it comes from the right repository. The check always uses the
   key on the phone, never one from the release.
2. **Checksums.** Every downloaded file must match the signed list.
3. **No downgrades.** A release older than the running build is refused unless you pass
   `--allow-downgrade`. This blocks replaying an old build that has known problems.
4. **HTTPS.** Downloads use HTTPS only, with certificate checks, including on redirects.

The command installs releases from the repository named in `/etc/s20fe/cloudupdate.conf`
(`CLOUDUPDATE_REPO` in `config.env`).

**Forks and new keys.** CI refuses to build without the signing secret. To sign your
own releases:

```sh
ssh-keygen -t ed25519 -N '' -C s20fe-release -f work/signing/release-signing
cp work/signing/release-signing.pub keys/release-signing.pub      # commit this
gh secret set RELEASE_SIGNING_KEY < work/signing/release-signing  # private key -> CI
```

The apt repository is signed with the same key. apt only checks OpenPGP signatures, so CI
turns the SSH key into an OpenPGP key with the same key material
(`scripts/ssh-to-openpgp.py`, with a fixed creation date, so the fingerprint never changes).
Phones trust its public half, which a new key also needs:

```sh
python3 scripts/ssh-to-openpgp.py --public < work/signing/release-signing > keys/apt-signing.asc   # commit this
```

Keep a backup of the private key. Phones trust the public keys that their installed
build carries. Install a build with a new key through `make update` once, and
`cloudupdate` and `apt` accept releases signed with them from then on.

## Compressed root filesystem (btrfs)

`ROOT_FS=btrfs` in `config.env` makes `make flash-os` and `make install` format `userdata`
as btrfs with `compress=zstd:1`. The kernel stays on its own partition (the ESP), so
no separate `/boot` is needed. Programs and source code shrink to about 40-50 %. LLM weights
hardly shrink (about 90 %), and btrfs mostly stores such files uncompressed.
Level 1 is the fastest that `mkfs.btrfs` accepts: on the phone it compresses 1.5 times as fast as
the default level 3 (310-370 against 210-230 MB/s on one core) and takes about 2 % more space.

One build runs on both filesystems: the initramfs mounts what it finds and makes the line for
`/` in `/etc/fstab` match, so updates work the same way. To set other options, edit that line;
it is kept until the next `make update` or `cloudupdate`.

**Changing a running phone from ext4 to btrfs** keeps every file. It needs the
[RAM system](#ram-system-ssh-with-the-disk-free). Back up first. In tests ext4 was intact after
the conversion was cut off halfway, but only a backup covers every accident.

```sh
sudo s20fe-ram boot                # on the phone: restart into the RAM system, log in again
sudo s20fe-to-btrfs convert        # e2fsck, btrfs-convert, btrfs check, compares every file
sudo reboot                        # the normal system, now on btrfs
sudo s20fe-to-btrfs finish         # drops the ext4 snapshot, compresses, rebalances
```

With 40 GB in use, `convert` takes about 10 minutes and `finish` about 20 (the phone works
meanwhile). Until `finish` it can be undone from the RAM system:
`sudo btrfs-convert -r /dev/disk/by-partlabel/userdata`.

A converted phone logs one line per start, `tree block not nodesize aligned`, and `btrfs check`
prints many like it. They are harmless with the phone's 4 KB pages, and a rebalance does not
remove them. Only a freshly formatted btrfs (`make flash-os`, which erases the phone) has none.

**Older kernels cannot start a btrfs phone.** Builds from before `ROOT_FS` mount only ext4.
`cloudupdate --allow-downgrade` refuses them, but `apt` and `make rescue-kernel` do not check:
keep a newer `s20fe-kernel` package in `work/rescue/`.

## RAM system: ssh with the disk free

A small Ubuntu on the boot partition that runs from RAM (about 370 MB of it). The phone's disk
is not mounted there, so it can be checked, converted, repaired or restored from a backup.
It has the phone's own address, ssh keys and password.

```sh
make ramfs ARGS=--install          # on the PC: build it and put it on the running phone
sudo s20fe-ram boot                # on the phone: start it once; about a minute later, ssh as usual
sudo reboot                        # back to the normal system
```

- The disk is `/dev/disk/by-partlabel/userdata`. `e2fsck`, `btrfs`, `rsync` and `sgdisk` are there.
- It also **starts by itself when the disk cannot be mounted**.
- Everything written there is gone after a restart.
- It keeps a copy of the phone's settings and kernel modules. Kernel updates renew it; after
  changing Wi-Fi, the password or ssh keys run `sudo s20fe-ram refresh`.
- That copy includes the Wi-Fi password and ssh host keys, readable only by root.

## Battery charge limit

A phone that is plugged in 24/7 lasts longer when its battery is not kept at 100 %.
The kernel's charger driver (patched in [the kernel fork](https://github.com/andpushkin/linux-s20fe5g/commit/70e0909f5092163e98f872cf0d1aba6dd5c87eb2)) has the standard Linux
charge-threshold controls:

```sh
cd /sys/class/power_supply/max77705-charger
cat charge_control_end_threshold              # 80: charging stops here
cat charge_control_start_threshold            # 75: charging starts again here
echo 90 | sudo tee charge_control_end_threshold    # change it now
echo 100 | sudo tee charge_control_end_threshold   # no limit
cat charge_behaviour                          # [auto] inhibit-charge = charging on
```

While charging is stopped, the phone runs from USB power. If the battery is above the
limit (for example at 100 % after install), the input current is cut so the battery
slowly drains down to it. The driver checks the battery once a minute.

Changes made through sysfs last until the next reboot. To change the default, set
`CHARGE_LIMIT` / `CHARGE_RESUME` in `config.env` and run `make build update`, or edit
`/etc/modprobe.d/s20fe-charge-limit.conf` on the phone.

## Fast charging and battery temperature

With a wall charger that supports **Samsung AFC** or **Qualcomm Quick Charge 2.0/3.0**, the
phone asks for 9 V when it is plugged in: about 15 W instead of 10 W. To see what it got:

```sh
journalctl -k | grep max77705-usbc | tail     # "charger switched to 9 V (AFC)"
cat /sys/class/power_supply/max77705-charger/temp              # battery, 262 = 26.2 °C
cat /sys/class/power_supply/max170xx_battery/current_now       # into the battery, in µA
```

- **A PC's USB port gives 5 V only**, and the phone takes 0.7 A from it.
- **USB PD is not supported yet**, nor is Samsung's 25 W charging (PD PPS). A charger with
  only those works at 5 V.
- **The [charge limit](#battery-charge-limit) still applies**: between 75 and 80 % the battery
  is not charged, whatever the charger.
- **The battery's temperature limits charging**, as on the stock system: nothing below 0 °C
  and from 50 °C, 400 mA below 5 °C, 1 A below 15 °C, 1.55 A and 4.15 V from 42 °C. If the
  sensor cannot be read, the limit is 1 A and the charger stays at 5 V.
  (`max170xx_battery/temp`, from the fuel gauge, is not a measurement.)

`FAST_CHARGE` (`yes`/`no`) and `CHARGE_CURRENT` (mA) are in `/etc/s20fe/charge.conf` on the
phone and count from the next boot; for new builds set them in `config.env`. To change them
until the next reboot:

```sh
echo 0 | sudo tee /sys/module/max77705_usbc/parameters/hv_charging    # from the next plug-in
echo 1000000 | sudo tee /sys/class/power_supply/max77705-charger/constant_charge_current   # 1 A
```

## GPU and local LLMs (OpenCL)

The phone's Adreno 650 GPU can run AI models through **OpenCL 3.1**, provided by Mesa's
open-source driver rusticl (Vulkan through Mesa turnip works too). The screen stays a
text console. These steps set the system up for it and run a Qwen model on the GPU.

### 1. Enable the GPU in the build

`GPU=yes` in `config.env` is the default. A build with it:

- loads the GPU driver at boot (`s20fe-gpu.service`, late in boot, once);
- includes the GPU firmware, the Mesa OpenCL and Vulkan drivers, the OpenCL loader
  (`libOpenCL.so`), `clinfo` and `vulkaninfo`;
- puts `PHONE_USER` in the `render` group, which may open the GPU (`/dev/dri/renderD128`).

Install it as usual: `make build update`, or `cloudupdate` on the phone. A phone flashed
with an older build gets all of it from that update.

The GPU also needs a **zap shader signed by Samsung**, which cannot ship in this build.
Every phone has its own copy on its `apnhlos` partition. `s20fe-gpu` copies it from
there into `/usr/lib/firmware/qcom/sm8250/` on the first boot and after each update, so
there is nothing to do by hand.

To turn the GPU off, set `GPU=no` in `config.env` and rebuild, or set it in
`/etc/s20fe/device.conf` on the phone and reboot. Never unload the driver
(`rmmod msm`): that hangs the kernel.

### 2. Check that OpenCL works

```sh
systemctl status s20fe-gpu       # active (exited)
ls -l /dev/dri/renderD128        # group render
id                               # your user is in "render"
clinfo -l                        # Platform #0: rusticl  `-- Device #0: FD650
sudo dmesg | grep -i zap         # "gpu-zap-shader" reserved at 0x100000000, no "zap auth failed"
```

- `clinfo` lists no device: your user is not in `render`. Run
  `sudo usermod -aG render,video $USER`, then log out and in again.
- `s20fe-gpu` failed: `journalctl -u s20fe-gpu` says why (for example, no zap shader
  found on `apnhlos`).
- The warning `Rusticl warning: Patched Mesa libclc not detected` is harmless.
- Nothing else is needed: no `RUSTICL_ENABLE` or other environment variables.

### 3. The LLM engine (MNN with OpenCL)

[MNN](https://github.com/alibaba/MNN) is the LLM engine that runs correctly on this GPU.
The image has it: the `s20fe-llm` package holds MNN built for the phone with this
project's patches, and `llm-chat`. It updates with `apt upgrade` like the other packages.
A phone built before the packages gets it with `sudo apt install s20fe-llm` once it has
the apt source ([Updating the phone](#with-apt-the-phones-packages)), or with `make mnn`
from the PC.

```sh
ls /usr/lib/s20fe-llm      # llm_demo, llm_bench, libMNN*.so; libMNN_CL.so is the OpenCL backend
llm-chat -h                # chat with a model in ~/models (step 5)
```

To build another MNN version on the phone yourself:

```sh
sudo apt install build-essential cmake ninja-build git
git clone --depth 1 https://github.com/alibaba/MNN ~/MNN && cd ~/MNN
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DMNN_BUILD_LLM=ON \
  -DMNN_LOW_MEMORY=ON -DMNN_CPU_WEIGHT_DEQUANT_GEMM=ON -DMNN_SUPPORT_TRANSFORMER_FUSE=ON \
  -DMNN_ARM82=ON -DMNN_OPENCL=ON -DMNN_BUILD_TOOLS=OFF -DMNN_BUILD_CONVERTER=OFF
cmake --build build -j8
```

`-DMNN_OPENCL=ON` builds the OpenCL backend as its own library,
`build/source/backend/opencl/libMNN_CL.so`. Use your build's paths instead of
`/usr/lib/s20fe-llm` below.

### 4. Download a model and point it at OpenCL

Use a 4-bit model already converted for MNN from [taobao-mnn](https://huggingface.co/taobao-mnn),
for example `Qwen3-4B-MNN` (2.3 GB) or `Qwen3-8B-MNN` (5 GB):

```sh
M=Qwen3-4B-MNN; mkdir -p ~/models/$M && cd ~/models/$M
for f in config.json llm.mnn llm.mnn.json llm.mnn.weight llm_config.json tokenizer.mtok embeddings_bf16.bin; do
  [ -s $f ] || curl -fLsS -o $f https://huggingface.co/taobao-mnn/$M/resolve/main/$f || rm -f $f   # embeddings_bf16.bin: 8B only
done
sed 's/"backend_type": *"cpu"/"backend_type": "opencl"/' config.json > gpu.json
```

The settings in `gpu.json` that matter for the GPU:

| Key | Value | Meaning |
|---|---|---|
| `backend_type` | `"opencl"` | run on the GPU (`"cpu"` runs on the CPU) |
| `precision` | `"low"` | fp16 math on the GPU (the fastest) |
| `memory` | `"low"` | keep the weights 4-bit in memory |
| `thread_num` | `4` (as shipped) | for OpenCL this is a set of mode flags, not a thread count: 4 = "wide" kernel tuning, +64 = buffer memory, +128 = image memory. Keep `4` (buffer memory by default) or `68`: both are equally fast. `132` (image memory) is slower. |

### 5. Run

```sh
cd ~/models/Qwen3-4B-MNN
echo 'What is the capital of France? /no_think' > prompt.txt
L=/usr/lib/s20fe-llm
LD_LIBRARY_PATH=$L LD_PRELOAD=$L/libMNN_CL.so $L/llm_demo gpu.json prompt.txt
llm-chat -m Qwen3-4B-MNN 'What is the capital of France?'   # the same, with the settings made for you
```

- `LD_PRELOAD` loads the OpenCL backend library. Without it MNN prints
  `Can't Find type=3 backend, use 0 instead` and quietly runs on the CPU. The same
  happens when `/usr/lib/aarch64-linux-gnu/libOpenCL.so` is missing (it comes from
  `ocl-icd-opencl-dev`, which the build includes).
- Without a prompt file, `llm_demo gpu.json` opens an interactive chat.
- The first run tunes the GPU kernels and saves the result in a `tmp_*` folder next to
  the model, so later runs start faster.
- To see that the GPU is working, run
  `watch cat /sys/class/devfreq/3d00000.gpu/cur_freq` while it generates. The value
  rises to 587000000, the maximum.

### Build and convert from the PC (Qwen3.5 and Ornith models)

The PC builds MNN in Docker, the same way CI builds `s20fe-llm`: with a patch that lets
MNN build its GPU kernels for Qwen3.5-family models (Ornith included). It also builds a
converter that turns any Hugging Face model into a 4-bit MNN model:

```sh
make mnn                                          # build MNN and the converter, install s20fe-llm on the phone
make llm-convert MODEL=ornith-ai/Ornith-1.5-9B    # -> ~/models/Ornith-1.5-9B-MNN on the phone
make chat                                         # chat with Ornith on the GPU
make chat ARGS="-m Qwen3.5-0.8B-MNN 'Why is the sky blue?'"   # one answer from another model
```

- `scripts/llm-chat.sh` is on the phone too, as `llm-chat` (from `s20fe-llm`), with the
  same options: `-m` model, `-t` let the model think, `-c` CPU instead of GPU,
  `-n` longest answer, `-l` list the models, `-h` help.
- Converting a 9B model downloads 19 GB of original weights to `work/llm/<name>/hf` and
  needs about 18 GB of RAM plus swap on the PC; it takes about 20 minutes.
  `DELETE_HF=1` removes the download afterwards.
- The patch (`scripts/mnn/`): rusticl cannot link `sin`, `cos` and `tan` from Mesa's
  libclc, and Qwen3.5 models compute them on the GPU. Without the patch MNN stops with
  `nir_shader not fully linked`.
- The converter is built from the same MNN commit as the exporter. The converter in the
  `MNN` pip package is older and leaves a weights file of a few MB without any error.

### LLM server: the model in any chat app (OpenAI API)

`llm-serve` runs the model on the GPU behind the standard **OpenAI API**, so any app,
SDK or tool that can talk to OpenAI (or to an "OpenAI-compatible" server) can use it:
Open WebUI, LibreChat, Jan, Chatbox, AnythingLLM, Continue, the `openai` Python and JS
packages, LangChain and so on. The **Anthropic Messages API** works too (`/v1/messages`).

```sh
make serve                       # on the PC: turn it on for the phone, load the model, print the address
make serve ARGS="-t -k secret"   # think by default, require an API key
make serve ARGS=stop             # unload the model and stop listening
```

**The model loads on request, not at boot.** `make serve` enables the systemd user socket
`llm-serve.socket` (from `s20fe-llm`): port 8000 listens from boot without anything in
RAM. The first request loads the model (about 40 s for Ornith-9B, which then takes 5.5 GB)
and waits for it; later requests answer at once. After 15 minutes without a request the
model is unloaded and the RAM is free again, until the next request. On the phone:

- `~/.config/llm-serve.conf` holds the options: `LLM_SERVE_ARGS=...` (see `llm-serve -h`)
  and `LLM_SERVE_IDLE=15min` (how long it stays loaded without requests).
- `systemctl --user enable|disable --now llm-serve.socket` turns it on or off;
  `systemctl --user stop llm-serve` unloads the model now.
- `journalctl --user -u llm-serve` shows the server's log.
- Another port: `systemctl --user edit llm-serve.socket` (`[Socket]`, `ListenStream=`,
  `ListenStream=PORT`).

A 9B model leaves little RAM for anything else, and this phone can freeze when memory
runs out during heavy disk use (see [Crashes when memory runs out](#crashes-when-memory-runs-out)), so it is not kept
loaded when no one uses it. In an app, set:

| Setting | Value |
|---|---|
| Base URL | `http://<phone>:8000/v1` |
| API key | anything, or the `-k` key |
| Model | `Ornith-1.5-9B` (any name works: one model is served) |

```sh
curl http://s20fe:8000/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"model": "Ornith-1.5-9B", "messages": [{"role": "user", "content": "Hello!"}]}'
```

Open `http://<phone>:8000/` in a browser for a minimal built-in chat page.

**Why MNN and not llama.cpp, vLLM or Ollama.** Only MNN runs this GPU well. llama.cpp's
OpenCL backend refuses the Adreno 650; patched to accept it, it gives only `????`
(NaN) for Qwen3.5 models and is 4 times slower. Its Vulkan backend runs at under 1
token/s. Ollama and LM Studio are built on llama.cpp, so they have the same problem.
vLLM has no backend for mobile GPUs at all. MNN's own server (`mnncli serve`), with this
project's patches (`scripts/mnn/0002-*`, `0003-*`), speaks the same API as those servers:

- **Chats are fast after the first turn.** The KV cache stays between requests, and a
  request that continues the previous conversation prefills only its new tokens, as
  llama-server does. Usage reports them as `prompt_tokens_details.cached_tokens`. A new
  or edited conversation is prefilled in full (about 20 tokens/s, so a 2000-token chat
  takes about 100 s).
- **Thinking** is off by default (`-t` turns it on) and each request can choose:
  `"chat_template_kwargs": {"enable_thinking": true}` (as with vLLM and llama-server),
  `"reasoning_effort"`, or Anthropic's `"thinking"`. The reasoning comes back apart from
  the answer, as `reasoning_content` (or Anthropic `thinking` blocks), which Open WebUI
  and most apps show folded.
- `temperature`, `top_p`, `top_k`, `min_p`, `presence_penalty`, `frequency_penalty`,
  `max_tokens`, streaming and `stream_options.include_usage` work. Options it cannot
  honour (`stop`, `seed`, `response_format`, `logit_bias`) are ignored, as llama-server
  and Ollama do, instead of failing the request.

**Limits.** One request at a time (others wait). No tool or function calling (requests
with `tools` get HTTP 400). Text only by default: `-v` accepts images too, but the vision
encoder costs 250 MB more RAM. Conversations are capped at 8192 tokens (`-x`); past that
the request fails with `context_length_exceeded` and a new chat is needed.

**RAM.** The loaded model holds about 5.3 GB of the phone's 7.4 GB, so `llm-chat` (and
anything else that loads a model) refuses to run while the server is up. Stop it first
with `make serve ARGS=stop`. The server prefills long prompts in 128-token pieces, which
keeps its GPU buffers from growing past about 300 MB above the weights. See
[Crashes when memory runs out](#crashes-when-memory-runs-out).

### Speed and limits

**Measured speed** (tokens per second, 4-bit models; generation is what you wait for):

| Model | GPU, MNN OpenCL | CPU, MNN (4 big cores) | CPU, llama.cpp (4 big cores) |
|---|---|---|---|
| Qwen3-4B (2.3 GB) | prompt 31, generation **6** | prompt 35, generation 9.1 | prompt 42, generation 9.7 |
| Qwen3-8B (5 GB, peak RAM 5.5 GB) | prompt 19, generation **3.8** | prompt 19, generation 5.2 | prompt 14, generation 4.0 |
| Ornith-1.5-9B (Qwen3.5, 4.5 GB) | prompt 22, generation **3.7** | prompt 17, generation 5.0 | prompt 7.0, generation 3.6 |

The GPU leaves the CPU almost idle (about 11 % load while generating), so it suits a
model that runs next to other services, or a second model at the same time. The CPU
is still faster at generating on its own.

**Heat** (Ornith-1.5-9B, about 10 minutes of load, room temperature): on the GPU
the hottest CPU sensor stays near 50 °C on average and peaks at 73 °C. On the CPU,
MNN and llama.cpp both average 78 °C and peak at 86 °C. Neither throttled: the trip
points are 85 °C and 90 °C, and the clocks stayed at their maximum.

Served for 30 minutes (`tools/stress/chat-cycle.sh`: the model loaded 5 times, 10
answers of 512 tokens, on the charger, room temperature), the GPU sensors average 75 °C
and peak at 84 °C, the hottest CPU sensor at 83 °C, the memory at 80 °C. The GPU
throttled one step (587 to 525 MHz) for about 2 minutes in all; generation stayed at
3.5 tokens/s from the first answer to the last. The battery sensor reads a constant
26 °C, so it is probably not a real reading.

**Answers** (12 short questions with one right answer, greedy decoding, thinking
off): MNN CPU 11, MNN GPU 10, llama.cpp Q4_0 9. All three wrote working `is_prime`
and `fib` functions. The GPU computes in fp16, so its greedy answers can differ from
the CPU's.

Both CPU engines need pinning to the big cores (4-7); otherwise the scheduler often
leaves their threads on the slow ones. Unpinned, MNN ran Ornith-9B at 5.8 tokens/s for
the prompt and 1.8 for generation, about a third of the table. `llm-chat.sh -c` pins
MNN itself; run llama.cpp with `taskset -c 4-7` (or `docker run --cpuset-cpus 4-7`).
The GPU numbers do not depend on it.

**Limits:**

- **Memory speed.** Every generated token reads the whole model from RAM once. The
  memory delivers about 20 GB/s to the CPU and about 15 GB/s to the GPU in practice, so
  an 8B model cannot go much past 5 tokens/s with any engine.
- **RAM.** On the 8 GB phone, models up to about 5–6 GB fit (8B at 4 bits). 14B does not.
- **Drivers.** Only Mesa's open-source drivers run on mainline Linux. llama.cpp's OpenCL
  backend refuses this GPU (it is written for Qualcomm's Android driver and newer
  Adrenos). Its Vulkan backend runs, but at under 1 token/s: its matrix kernels are slow
  on turnip. MNN's Vulkan backend crashes or gives wrong output.
- **NPU and DSP.** Mainline Linux has no driver for the SM8250 NPU. The Hexagon 698
  compute DSP runs ([Compute DSP](#compute-dsp-hexagon-cdsp)), but it is older (v66) than
  what the existing LLM backends support.

### Crashes when memory runs out

The phone can freeze and restart by itself when its RAM is almost full **and** the disk is
busy at the same time. Loading a large model does exactly that: the 5 GB weights file is
read from disk while the loaded copy fills RAM. Light use is not affected: two hours of
nonstop generation with Ornith-9B on the GPU ran without a problem.

**What it looks like.** One CPU core stops in hardware and does not even answer an NMI.
The disk and the I2C bus stall at the same moment, so nothing reaches the journal. After
21 s the kernel's RCU watchdog notices the dead core and panics, and the phone restarts
10 s later (`/etc/sysctl.d/60-r8q-server.conf`). Only the screen shows the messages:
`rcu_preempt detected stalls on CPUs`, then `geni_i2c ... Timeout` and
`ufshcd ... timedout waiting for doorbell to clear`. Very rarely the phone stays
frozen; then hold Volume Down + Power.

**What triggers it** (each line tested on its own; "crash" means within 2 minutes):

| Test | Result |
|---|---|
| RAM nearly full, swap on the disk (a program filling 7.7 GB over and over) | crash, 9 of 9 runs |
| RAM nearly full, reading the 5 GB weights file through the page cache, swap in RAM (zram) | crash |
| RAM nearly full, swap in RAM (zram), no disk traffic | no crash, 7 min |
| RAM nearly full, no swap, little disk traffic | no crash, 5 min |
| Disk reads at full speed (1.7 GB/s, `O_DIRECT`) and heavy RAM traffic, RAM not full | no crash, 4 min |

Not the cause, each ruled out by its own test: a bad RAM page (every page read by the
CPU, and every movable 2 MB block written by the disk controller), UFS clock scaling and
clock gating, the CMA pools, Wi-Fi (driver unloaded), the GPU and system cache drivers
(not loaded), the CPU frequency governor, deep CPU idle, pseudo-NMI, and strict versus
lazy IOMMU invalidation. Kernel settings do not remove it either: transparent huge
pages, compaction, swap readahead, watermark boost, UFS power saving and transfer size,
only the little cores or only two cores online, a non-coherent IOMMU table walk, no
hardware page-table flag updates, no LSE atomics, and a UFS doorbell write that waits
for completion all still crash.

An NMI sampler (`tools/wedge/wedgesamp.ko`) caught the last moments of five frozen
cores; the crash record (ECC-protected, see [the patch](https://github.com/andpushkin/linux-s20fe5g/commit/ca5e3e8427f1bfaacc47f2efc7bc15e854a602ce)) now keeps
the whole trail. The core stops between two ordinary instructions, in kernel
memory-management code or in a user program, within a millisecond of its last sample,
and never answers an NMI again. Linux runs at EL1 under Qualcomm's hypervisor, and the
external debug registers that could show where the core is are locked by the firmware
(reading them resets the phone). The fault is below the kernel, in the SoC or its
firmware.

**Where it comes from.** The crash needs RAM truly exhausted (page reclaim running), not
just disk traffic: broadcast TLB invalidations, page migration, cache-line contention and
pages recycled through the page cache, each with heavy disk I/O, all ran 10 minutes
clean. What exhaustion changes is where pages come from: only then does the allocator
take RAM below 4 GB. Keeping it out of that RAM stopped the crash, and bisecting it
(`tools/wedge/rangehold.ko` holds a physical range away from the allocator) narrowed it
to `0xa0000000`-`0xbbafffff`: the RAM the UEFI firmware used before Linux (its DXE heap,
its allocations and the EFI runtime regions). With that range held, the swap storm that
otherwise crashes within 5-150 s ran 15 minutes, while leaving only that range usable
below 4 GB crashed it within about 3 minutes (smaller slices of it crashed or survived,
so it is not a single bad page). Nothing writes into it afterwards (a pattern fill stays intact under heavy disk
I/O, `tools/wedge/rangewatch.ko`), and no firmware call runs during the storms, so how
that RAM stops a core is still unknown.

**What the build does about it:**

- The device tree reserves that RAM ([patch](https://github.com/andpushkin/linux-s20fe5g/commit/33b749d10286c8c89538ee4c5edd236bd25be386)), so Linux
  never hands it out: about 430 MB less usable memory (`MemTotal` 7.19 GB instead of
  7.63 GB on the 8 GB phone).
- `/etc/sysctl.d/60-r8q-server.conf` keeps a 256 MB reserve of free memory and wakes the
  kernel's background reclaim earlier (`vm.min_free_kbytes = 262144`,
  `vm.watermark_scale_factor = 400`). With this, the swap test above ran 16 minutes
  (416 GB of swap writes) without a crash.
- `llm-chat.sh` keeps the model's files out of the page cache while the model loads
  (`posix_fadvise(DONTNEED)` every 0.25 s for 5 minutes). The data is already copied
  into MNN's buffers, so nothing is read twice.
- Swap goes to compressed RAM (zram, half the RAM, `s20fe-zram.service`), not to the
  disk: swap on the disk turns a full RAM into a crash within minutes (table above). A
  full RAM then ends with the OOM killer instead. Phones built with a swap file keep it
  until `SWAP_SIZE=0` in `/etc/s20fe/swap.conf` and a reboot (zram is used first either
  way).

Before the reservation, the sysctl and page-cache steps let repeated GPU loads of
Ornith-9B (llm_bench with `-load true`, several loads per run) go 37 minutes before a
crash, against about 3.5 minutes without them. With the reservation, and with the
sysctl step switched off, the same loads ran 45 minutes (8 loads) and the swap storm on
the disk 15 minutes without a crash; a 30-minute chat test with the shipped settings (5
model loads, 10 answers of 512 tokens) ran clean too. Since how that RAM stops a core is
not understood, the other steps stay, and these habits still help:

- Load a model once and keep the chat open; do not reload in a loop.
- Do not start other memory-hungry programs while a model is loading.
- A smaller model leaves more room: Qwen3-4B needs 2.3 GB instead of 4.5 GB.

The test tools (an NMI sampler that prints the last moments of a frozen core, a log
server that keeps working while RAM is full, RAM and DMA sweeps) are in `tools/wedge/`;
the stress runs above (swap storm, GPU loads, chat with a temperature log) are in
`tools/stress/`.

## Compute DSP (Hexagon cDSP)

The Snapdragon 865's compute DSP (Hexagon 698: v66 with four 128-byte HVX vector units)
runs your own code through FastRPC, the way Android apps offload work to it. The phone's
NPU block (NPU230) is a separate unit that mainline Linux has no driver for.

**What the build does** (`CDSP=yes` in `config.env`, the default):

- `s20fe-cdsp.service` (late in boot, after the GPU) copies the **Samsung-signed cDSP
  firmware** from the phone's `apnhlos` partition and the DSP-side FastRPC shells and
  libraries from its `dsp` partition (to `/usr/lib/firmware/qcom/sm8250/Samsung/r8q/` and
  `/usr/lib/dsp/cdsp/`), then loads `qrtr_smd`, `qcom_pd_mapper`, `fastrpc` and
  `qcom_q6v5_pas` in that order. `journalctl -u s20fe-cdsp` shows what it did.
- `/dev/fastrpc-cdsp` and `/dev/dma_heap/system` belong to the `render` group, like the GPU.
- To turn it off: `CDSP=no` in `/etc/s20fe/device.conf`. If a start of the DSP ever takes the
  phone down, the next boot skips it until `/var/lib/s20fe/cdsp-starting` is removed.

**Why it needed changes** ([device tree](https://github.com/andpushkin/linux-s20fe5g/commit/618277212ef8f73aa5713e919695df7aa691da18), [`fastrpc`](https://github.com/andpushkin/linux-s20fe5g/commit/974800e09e2e8dd71d381aa13182c7393d5f94c5)):

| Problem | Fix |
|---|---|
| TrustZone accepts Samsung's cDSP image but refuses to load it at upstream's `cdsp_mem` (`0x87800000`, inside RAM the UEFI firmware reserves): "error -22 setting up firmware" | the cDSP uses the 44 MiB `adsp_mem` carveout; the audio DSP, unused here, is off |
| the DSP never answers a request to create a process | `qrtr_smd` and the in-kernel PD mapper must run before it boots |
| Samsung's v66 firmware lacks the `INIT_MEM_MAP` method that Qualcomm's FastRPC library uses for every buffer a DSP process maps | `fastrpc` falls back to the legacy `INIT_MMAP` message |
| loading code on the DSP fails at random | the cDSP's FastRPC context banks are `dma-coherent` (the library does no cache maintenance) |

**Using it.** The `s20fe-cdsp` package has the CPU side: Qualcomm's FastRPC library
([qualcomm/fastrpc](https://github.com/qualcomm/fastrpc): `libcdsprpc`, headers in
`/usr/include/fastrpc`, `fastrpc-healthcheck`) and `cdsp-hello`, which runs a scalar and an
HVX computation on the DSP and checks them (`make cdsp` builds and installs it from the PC;
CI publishes it with the others). DSP code can be built with upstream LLVM, no Hexagon SDK:

```sh
clang --target=hexagon-unknown-none-elf -mv66 -mhvx -mhvx-length=128b -G0 -O2 -fPIC -c foo_skel.c
ld.lld -shared -soname libfoo_skel.so --hash-style=sysv --no-rosegment -z norelro \
  -z max-page-size=0x1000 -z separate-loadable-segments -z nognustack -o libfoo_skel.so foo_skel.o
truncate -s %8192 libfoo_skel.so   # the DSP loader maps whole pages of the file
```

- The skeleton exports `foo_skel_handle_invoke(uint64_t h, uint32_t sc, remote_arg *pra)`:
  method 0 opens (write a handle into the out-handle argument), method 1 closes, the rest
  are yours. The CPU side opens it with `remote_handle64_open("file:///libfoo_skel.so?foo_skel_handle_invoke&_modver=1.0&_dom=cdsp", &h)`
  after `remote_session_control(DSPRPC_CONTROL_UNSIGNED_MODULE, ...)` (an unsigned process
  needs no Qualcomm signature), and calls `remote_handle64_invoke`. The old
  `remote_handle_open` API does not work on this firmware.
- `DSP_LIBRARY_PATH` lists where the CPU side looks for `libfoo_skel.so`.
- HVX: `qurt_hvx_lock(1)` (128-byte mode) before vector code, `qurt_hvx_unlock()` after.
- Qualcomm's ready-made AI runtimes (QNN HTP, llama.cpp's Hexagon backend) need v68 or newer.

### Qwen on the DSP: `cdsp-qwen`

`cdsp-qwen` (in `s20fe-cdsp`) runs a standard Qwen chat model with **every matrix
multiplication on the DSP**. The GPU stays free (for Frigate's YOLO, for example), and the
CPU only does the light work: norms, RoPE and attention, on one or two of its big cores.

```sh
cdsp-qwen                          # download Qwen/Qwen3-1.7B from Hugging Face and convert it
cdsp-qwen get Qwen/Qwen3-4B        # another one (--keep keeps the downloaded original)
cdsp-qwen get Qwen/Qwen3.5-4B      # Qwen3.5 (and Ornith, its fine-tune) work too
cdsp-qwen chat                     # chat (-m Qwen3-4B, -t think first, -g greedy, -n max tokens)
cdsp-qwen chat 'Why is the sky blue?'
cdsp-qwen list                     # converted models in ~/models/*-cdsp
cdsp-qwen ppl -m Qwen3-1.7B        # perplexity over a short text: a quick correctness check
cdsp-qwen bench -m Qwen3-1.7B      # prompt and generation speed, with a breakdown (-n prompt tokens)
```

- **Models:** dense Qwen3.5 (`Qwen3_5ForConditionalGeneration`, text only: the Gated
  DeltaNet hybrid, also Ornith-1.5), Qwen3 and Qwen2.5 models (`Qwen3ForCausalLM`,
  `Qwen2ForCausalLM`). MoE models are not supported. Qwen3.5's recurrent state cannot be
  rewound, so the chat keeps one snapshot (after the prompt) instead of a cache to trim.
- **Docker:** the script builds the image `s20fe-cdsp-qwen` on first use. It has Python and
  Hugging Face's `transformers`/`tokenizers` (no torch), so each model's own tokenizer and
  chat template are used. The DSP library, the DSP devices and `~/models` come from the
  host. Your user must be in the `docker` group.
- **Converting:** the download goes to `~/models/.download` and is deleted after
  converting. When the weights do not fit on the disk (Ornith-1.5-9B is 19 GB), they are
  read from Hugging Face with HTTP range requests as they convert, and never stored
  (`--stream` forces this). The weights become 4-bit (blocks of 64, a 16-bit scale per block, the best of
  a few scales per block). Converting 1.7B takes about 3 minutes, 4B about 8.

| Model | File | Generation | Prompt | Perplexity (`ppl`) |
|---|---|---|---|---|
| Qwen3-0.6B | 0.30 GB | 46 tok/s | about 130 tok/s | 8.5 |
| Qwen3-1.7B | 0.85 GB | 19–20 tok/s | about 57 tok/s | 7.3 |
| Qwen3-4B | 2.00 GB | 8.5 tok/s | about 20 tok/s | 5.8 |
| Qwen3.5-4B | 2.10 GB | 7.5 tok/s | about 20 tok/s | 4.0 |
| Ornith-1.5-9B (Qwen3.5-9B, two DSP processes) | 4.46 GB | 3.8 tok/s | about 11 tok/s | 4.0 |

For comparison: Qwen3.5-2B on the GPU (MNN) generates 12 tok/s.

**How it works** (`tools/cdsp-llm`):

- The DSP is Hexagon v66, whose vector unit has **no floating point**. The kernel
  (`cdsp_llm_skel.c`) works on 4-bit weights times 8-bit activations, entirely in integers.
  The activations are quantized per block of 64 values with a 13-bit relative scale, and
  the result is the same, bit for bit, as the C version of the same math
  (`CDSP_LLM_CPU=1` runs that one; `cdsp-llm-selftest` compares them).
- The weights are loaded once into memory that the CPU and the DSP share (`rpcmem`,
  mapped with `remote_mmap64`). Generating a token reads every weight once: with
  `l2fetch` prefetching, two DSP threads read about 20 GB/s.
- A FastRPC call costs about 0.3 ms, and a 1.7B model needs over 100 products per token.
  Instead, each DSP thread stays inside one long call and waits on a small mailbox in the
  shared memory, so a product costs a few microseconds of overhead. The DSP's caches are
  not coherent with the CPU's, so the kernel invalidates and flushes what it shares
  (`qurt_mem_cache_clean`). After 200 ms without work, the DSP threads return.
- The CPU waits by spinning on the mailbox: when it sleeps, the governor lowers that core's
  clock and attention becomes four times slower. The container runs on the big cores
  (`CDSP_QWEN_CPUS`, default `4-7`).
- Four DSP threads read the prompt (compute-bound: 100–130 GMAC/s); two generate
  (bandwidth-bound). The prompt goes 32 tokens per product. The kernel reads the
  activations with scalar loads, which go through the small L1 cache. Once the activations
  of 32 tokens no longer fit (K of 4096 and more: every 9B matrix), the plain loop order fell
  to 25–60 GMAC/s. For several tokens with a long K, the kernel therefore takes groups of
  4 tokens, and each tile's K in pieces of 1024. It prefetches the next piece's activations
  with its weights (`l2fetch`), and keeps the partial sums in the output. The order of the
  additions is the same, so the results are too. This doubled the prompt speed of the 4B and
  9B models (`CDSP_LLM_SEG` and `CDSP_LLM_MG` change the piece and group sizes; 0 turns it
  off).

**Limits:**

- The DSP is 32-bit: one FastRPC session maps at most about 3 GB. Models bigger than that
  (9B: 4.3 GB converted) run in **two DSP processes**: `cdsp-qwen` forks a helper with
  its own DSP session, and each process holds half of every matrix's rows. The mailboxes
  and activations are one dma-buf mapped into both sessions. A second session inside one
  process crashes this firmware's DSP, so it has to be a second process. The split costs
  about 5 % (`CDSP_LLM_PROCS=2` forces it for a smaller model). An untied embedding
  stays on the CPU: it is read one row per token, straight from the file.
- A FastRPC program that is killed while a DSP call hangs leaves its mappings behind until
  the DSP restarts. If a model that loaded before now fails with "cannot map ... into the
  DSP", restart the DSP (no FastRPC program may be running):

  ```sh
  for r in /sys/class/remoteproc/*; do [ "$(cat $r/name)" = cdsp ] && echo stop | sudo tee $r/state && echo start | sudo tee $r/state; done
  ```

### DSP vs GPU vs CPU: `llm-compare`

`tools/llm-compare/llm-compare` runs **the same model** (Qwen3-1.7B by default) on the DSP
(`cdsp-qwen`), the GPU (MNN OpenCL) and the 4 big CPU cores (MNN), and compares speed,
quality and resources. It downloads missing models (`cdsp-qwen get`, and
`taobao-mnn/<model>-MNN`, the same base model in MNN's 4-bit format).

```sh
tools/llm-compare/llm-compare                   # all three, about 25 minutes
tools/llm-compare/llm-compare --quick -b cdsp,cpu
tools/llm-compare/llm-compare -m Qwen3-4B -b cdsp,opencl
```

The tests: 32 quiz questions with one right answer, 3 long answers (generation speed), and
a question about a long text of about 600 and 1800 tokens (prompt speed and recall). All
greedy, thinking off. While it runs it samples CPU load, the GPU clock, temperatures, free
memory and battery power. The results go to `~/llm-compare/<time>/`: `report.md`,
`answers.md` (every answer side by side) and `results.json`.

Qwen3-1.7B, on the charger (full results, with every answer:
[`tools/llm-compare/results/qwen3-1.7b`](tools/llm-compare/results/qwen3-1.7b/answers.md)):

| Qwen3-1.7B | DSP (cdsp-qwen) | GPU (MNN OpenCL) | CPU (MNN, 4 big cores) |
|---|---|---|---|
| load time | 2.3 s | 9.1 s | 5.5 s |
| quiz: right answers | 30 / 32 | 29 / 32 | 27 / 32 |
| question about a long text (573 and 1638 tokens) | right | right | right |
| prompt speed, short / 573 / 1638 tokens (tok/s) | 47 / 36 / 27 | 37 / 51 / 53 | 73 / 74 / 73 |
| generation speed (tok/s) | 20.1 | 11.9 | 19.1 |
| CPU: busy cores, average (of 8) | 1.1 | 0.8 | 3.9 |
| GPU busy | no | 94 % of the time | no |
| hottest CPU / GPU / DSP sensor | 79 / 56 / 63 °C | 58 / 65 / 55 °C | 87 / 67 / 68 °C |

- The DSP generates as fast as four big CPU cores while using about one, and the phone stays
  cooler. The GPU is the slowest at generating but leaves the CPU almost free.
- The CPU reads prompts fastest. The DSP slows down on long prompts, because attention
  runs on the CPU in one thread.
- The two 4-bit conversions differ (cdsp-qwen's own vs MNN's HQQ), so the answers are not
  the same word for word (7 of 32 identical), but the quality is about equal.

Ornith-1.5-9B, the biggest model that fits ([full results](tools/llm-compare/results/ornith-1.5-9b/answers.md)):

| Ornith-1.5-9B | DSP (cdsp-qwen) | GPU (MNN OpenCL) | CPU (MNN, 4 big cores) |
|---|---|---|---|
| load time | 7.5 s | 45 s | 34 s |
| quiz: right answers | 29 / 32 | 29 / 32 | 30 / 32 |
| question about a long text (584 and 1670 tokens) | right, right | right, wrong | right, right |
| prompt speed, short / 584 / 1670 tokens (tok/s) | 11 / 11 / 10.5 | 7.6 / 17 / 21 | 14 / 14 / 14 |
| generation speed (tok/s) | 3.8 | 3.7 | 4.7 |
| CPU: busy cores, average (of 8) | 1.0 | 0.7 | 3.7 |
| lowest available memory | 630 MB | 0 (swapping) | 0 (swapping) |

- On the DSP the 9B generates as fast as on the GPU, leaves the GPU and three quarters of the
  CPU free, and needs less memory than MNN (the converted model is locked in RAM, 4.46 GB).
- Reading prompts is the DSP's weak side: about 11 tok/s, against 14 on the CPU and up to 21
  on the GPU (it was 5 before the kernel kept long rows of activations in its cache; see
  "How it works").

## Home automation: Frigate with YOLO on the GPU

[home-automation/frigate](home-automation/frigate/) runs the [Frigate](https://frigate.video)
camera recorder in Docker, with YOLO11 object detection on the Adreno 650 through
LiteRT and Vulkan (about 18 ms per frame for yolo11n). `./run.sh` builds the image
and starts it; the folder's README has the setup and the speed comparisons.
`./qwen.sh` sets up Qwen3.5-2B on the GPU (OpenCL) as an LLM that fits in RAM next to
Frigate; Ornith-9B does not.

## Configuration (`config.env`)

| Variable | Meaning |
|---|---|
| `PHONE_HOSTNAME` | host name (also `<name>.local` via mDNS) |
| `PHONE_USER`, `PHONE_PASSWORD` | admin user, default `ubuntu` / `ubuntu` |
| `TIMEZONE`, `LOCALE` | system time zone and locale |
| `ZRAM_SIZE` | swap in compressed RAM (zram): a share of RAM or a size, default `50%`; `0` = none |
| `SWAP_SIZE` | swap file `/swapfile` on the disk, e.g. `2G`; default `0` = none (it makes the [memory crash](#crashes-when-memory-runs-out) more likely) |
| `ROOT_FS` | filesystem of a new installation: `ext4` (default) or [`btrfs`](#compressed-root-filesystem-btrfs) with compression; updates keep what the phone has |
| `CHARGE_LIMIT`, `CHARGE_RESUME` | battery charge limit, default 80 % / 75 %; `100` = no limit |
| `FAST_CHARGE` | `yes` (default): ask wall chargers for 9 V ([fast charging](#fast-charging-and-battery-temperature)); `no`: always 5 V |
| `CHARGE_CURRENT` | highest battery charge current in mA, default `3150` (stock); e.g. `1000` is slower and gentler on the battery |
| `WIFI_SSID`, `WIFI_PASSWORD`, `WIFI_COUNTRY` | network the server joins |
| `WIFI_MAC` | fixed Wi-Fi MAC (generated), so the DHCP address stays the same |
| `SSH_AUTHORIZED_KEYS_FILE` | extra public key(s) to authorize |
| `SSH_PASSWORD_AUTH` | allow password logins over SSH |
| `SCREEN_OFF_MINUTES` | screen turns off after this many idle minutes, default `1`; `0` = never. While it is off, kernel messages are not printed on it (only a panic is), so a flood of errors cannot keep it lit; `dmesg` still has them |
| `SCREEN_ROTATE`, `CONSOLE_FONT`, `CONSOLE_FONT_DOUBLE` | console orientation (default landscape) and font (default Terminus 12×24 drawn at double size: 100×22 characters) |
| `DTB_VARIANT` | `simpledrm` (text console, recommended) or `msm` |
| `GPU` | `yes` (default): load the GPU driver at boot for OpenCL/Vulkan compute; `no`: GPU off |

`config.env` holds secrets and is git-ignored. The kernel version is that of the
`linux-s20fe5g/` submodule; upstream projects and Ubuntu are pinned in `versions.env`.

## All make targets

```
make help           list targets
make config         create config.env with defaults and an SSH key
make build          docker image + kernel + UEFI + vbmeta + rootfs + images
make usb            Windows/WSL: forward the phone's USB into WSL
make info           check the model and bootloader state over adb
make download       reboot Android into download mode
make flash          write vbmeta + UEFI            (download mode)
make flash-os       write ESP + Ubuntu, erasing userdata (download mode)
make net            PC side of the USB network     (make tether adds NAT)
make ssh            log in (CMD='...' runs one command)
make wifi-ip        save the phone's Wi-Fi IP for make ssh
make update         replace the running system with the new build
make deploy-kernel  push only a new kernel
make kernel-update  merge the newest 7.3.x release into linux-s20fe5g/ (ARGS=--check only looks)
make rescue-kernel  put a working kernel back on a phone that does not start (download mode)
make debs           build the phone's packages (s20fe-addons, s20fe-kernel, s20fe-llm)
make install-debs   install them on the running phone over ssh
make mnn            build the GPU LLM engine (MNN) and the converter, install s20fe-llm
make llm-convert    convert a Hugging Face LLM (MODEL=...) and install it on the phone
make chat           chat with an LLM on the phone's GPU (ARGS='...')
make shell          shell in the build container
make clean          remove build outputs
```

## Troubleshooting

- **"Custom Binary (vbmeta) Blocked By OEM Lock"**: the bootloader is still locked. Go back to step 2.
- **The PC doesn't see the phone after a reboot**: unplug and replug the cable. On WSL,
  check that the `make usb` window is still running.
- **"Failed to Find an Operating System" boot loop**: the UEFI is installed but Ubuntu isn't. Run step 4.
- **Wi-Fi doesn't connect**: check `WIFI_*` in `config.env`, then `make build update` over USB.
  On the phone, run `networkctl status wlan0` and `journalctl -u systemd-networkd`.
- **Boot logs**: the initramfs writes its logs to `logs/` on the ESP (`/boot/efi/logs`).

## Repository layout

```
Dockerfile            build environment (cross compilers, heimdall, mmdebstrap, edk2 tools, ...)
Makefile              entry point
versions.env          pinned upstream versions
linux-s20fe5g/        the kernel source, a submodule: Linux 7.3.x with the phone's patches
config/server.config  kernel config additions for a server (containers, netfilter, wireguard)
initramfs/            hooks added to the r8q-arch initramfs: root on ext4 or btrfs, RAM system, updates, kernel trial
overlay/              files the s20fe-addons package installs on the phone
packaging/            package metadata and install scripts (s20fe-addons, s20fe-kernel, s20fe-llm)
keys/                 public keys phones trust: releases (cloudupdate) and the apt repository
scripts/              build, flash, install and update steps; packages and the apt repository
                      (build-debs, build-apt-repo, install-debs); LLM on the GPU (mnn-build, llm-convert, llm-chat)
tools/wedge/          tools used to study the crashes when memory runs out
tools/stress/         stress and heat test runs on the phone, started from the host
tools/cdsp-llm/       Qwen on the compute DSP: DSP kernel, CPU library, cdsp-qwen
tools/llm-compare/    the same LLM on the DSP, GPU and CPU: speed, quality, resources
home-automation/      services that run on the phone in Docker (frigate: cameras + YOLO on the GPU)
windows/              USB bridge helper for WSL
```

## Credits

- [sitsirK/r8q-arch](https://github.com/sitsirK/r8q-arch): mainline kernel patches, device
  tree, initramfs and device services for the r8q. Most of the hardware support comes from this project.
- [sitsirK/Mu-Silicium](https://github.com/sitsirK/Mu-Silicium): UEFI firmware for the phone.
- [Heimdall](https://git.sr.ht/~grimler/Heimdall): Samsung download-mode flashing.
- Ubuntu, the Linux kernel and linux-firmware.

## License

[MIT](LICENSE), except `overlay/etc/systemd/system/r8q-battery.service`, which is adapted
from r8q-arch and stays GPL-3.0, and the kernel in `linux-s20fe5g/`, which is GPL-2.0. Downloaded
components keep their own licenses.
