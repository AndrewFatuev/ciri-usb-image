# ciri-usb-image

Standalone builder for a bootable USB disk image for **Google Ciri / Lenovo Chromebook Duet Gen 9** (MediaTek Kompanio 838 / MT8188, `arm64`) running **Debian `trixie`** with minimal GNOME (`gnome-core`), signed for stock ChromeOS **Developer Mode (Depthcharge)** USB boot.

Runs on an **amd64 Fedora** host.

## What It Includes
- Latest `mkopec/linux` (`ciri-full`) kernel cross-compiled with [`ciri.config`](ciri.config) (built-in USB boot, Himax touchscreen/panel, Panfrost/MTK DRM, SOF audio, video decode, MT7921 Wi-Fi/BT, ISP 7.1 camsys + camera sensors, DMA-BUF heaps/`udmabuf` for Software ISP, Cuttlefish/Ika virtualization support with KVM, `vsock`/`vhost-vsock`, `vhost-net`, `vhci-hcd`, and `nftables` NAT, built-in MT6397 PMIC RTC)
- Multi-SKU Depthcharge FIT image (`mt8188-geralt-ciri-sku0` through `sku7`), LZ4-compressed and signed with vboot devkeys
- ChromeOS-only firmware extracted from Google's recovery image via `ciri-mainline`'s `ciri-firmware-update` (`himax_i2chid_1002/1003/1004.bin`, `mediatek/mt8188/scp-dual.img`, `mediatek/mt8188/scp.img` → `scp_c0.img` for SCP core 0, and `dsm_param.bin` for MAX98390 hardware DSM speaker tuning)
- ChromeOS Waves MaxxAudio SOF DSP audio stack (`ciri/sof-mt8188.ri`, `ciri/sof-mt8188.tplg`, `/opt/waves/ciri.rt5682/*.bin`, UCM2 `cset-tlv` loading in `HiFi.conf`) plus a system-wide PipeWire Smart Filter (`/usr/share/pipewire/pipewire.conf.d/60-ciri-speaker-ceiling.conf`) applying ChromeOS's `-9.8 dB` pre-Waves speaker ceiling
- Patched `libcamera` `v0.4.0` ([`patches/libcamera-mtk-cam-ciri.patch`](patches/libcamera-mtk-cam-ciri.patch)) enabling the `simple` pipeline handler + Software ISP for `mtk-cam`, Bayer bit-depth filtering, and `gc05a2`/`gc08a3` gain model fixes, installed under `/usr/local` with `ldconfig` precedence
- `ciri-support` configuration package built from `MAINLINE_REPO`
- Debian `trixie` (`arm64`) with `gnome-core`, `gdm3`, `systemd-timesyncd`, `NetworkManager`, PipeWire/WirePlumber, `libspa-0.2-libcamera`, `gstreamer1.0-libcamera`, `libcamera-tools`, DMA-BUF heap module loading/udev rules, Mesa/Vulkan, `firmware-mediatek`, `v4l-utils`, optional LUKS2 root encryption (`--luks`), first-boot root auto-grow (`ciri-grow-rootfs.service`), `/usr/local/sbin/ciri-install-emmc`, `/usr/local/sbin/ciri-update-emmc`, and `/usr/local/sbin/ciri-update-kpart`

## Usage

```sh
sudo ./build-usb-image.sh --install-deps
```

### Selecting `ciri-mainline` (`MAINLINE_REPO`)

By default, the script clones `https://github.com/mkopec/ciri-mainline.git` (`main`) into `$WORKDIR/ciri-mainline`. You can override it via environment variables or CLI flags:

```sh
# Remote fork / branch
sudo MAINLINE_REPO=https://github.com/you/ciri-mainline.git MAINLINE_BRANCH=my-branch ./build-usb-image.sh

# Local checkout (via MAINLINE_REPO or --mainline-dir)
sudo MAINLINE_REPO=/path/to/ciri-mainline ./build-usb-image.sh
sudo ./build-usb-image.sh --mainline-dir /path/to/ciri-mainline

# Reuse an existing cached workdir (e.g. kernel/firmware built earlier)
sudo ./build-usb-image.sh --workdir /home/coolhacker/ciri-mainline/ciri-mainline/dist/work --skip-kernel-build
```

Run `./build-usb-image.sh --help` for all options (`--output`, `--size`, `--suite`, `--mirror`, `--kernel-repo`, `--kernel-branch`, `--libcamera-repo`, `--libcamera-tag`, `--skip-libcamera-build`, `--recovery-zip`, `--force-firmware`, `--hostname`, `--username`, `--password`, `--luks`, `--luks-password`, `--luks-password-file`, `--jobs`).

### Optional LUKS2 Root Encryption

Encrypt `ROOT-A` with LUKS2 (`aes-xts-plain64`, 512-bit key, `argon2id`):

```sh
# Prompt interactively for the passphrase
sudo ./build-usb-image.sh --luks

# Non-interactive passphrase options
sudo ./build-usb-image.sh --luks-password 'your-passphrase'
sudo ./build-usb-image.sh --luks-password-file /path/to/passphrase.txt
```

Notes:
- The first `--luks` build requires compiling the kernel with the updated [`ciri.config`](ciri.config) (do not pass `--skip-kernel-build` against an older pre-LUKS cached kernel).
- At boot, the unlock prompt renders upright on the internal screen (`tty1`) and accepts either the detachable keyboard or a USB keyboard.
- First-boot root auto-grow supports LUKS: if live `dm-crypt` resize is not permitted by the initramfs keyring, the partition grows on the first boot and `ext4` finishes expanding automatically on the second boot.

#### Optional TPM2 Auto-Unlock (Clevis)

`--luks` images include `clevis` (`clevis-luks`, `clevis-tpm2`, `clevis-initramfs`, `tpm2-tools`), a custom `/usr/local/bin/clevis-pin-tpm2` wrapper, and `/usr/local/sbin/ciri-enroll-tpm`. After booting on Ciri, enroll the device's Ti50/Cr50 TPM2 chip (your recovery passphrase remains active as a fallback):

```sh
# Bind to SHA-256 PCRs 0,1 (default), update initramfs, and repack KERN-A
sudo ciri-enroll-tpm

# Override SRK handle, bind without PCRs, inspect status, or remove bindings
sudo ciri-enroll-tpm --srk-handle 0x81000000
sudo ciri-enroll-tpm --no-pcrs
sudo ciri-enroll-tpm --status
sudo ciri-enroll-tpm --unbind
```

Caveats on Ciri / ChromeOS:
- **Enroll on-device:** keys are sealed to that Ciri's TPM2 chip and cannot be enrolled on the build host.
- **ChromeOS TPM ownership:** ChromeOS's `tpm_managerd` sets a random TPM owner hierarchy password, which makes stock `clevis` fail with `0x9A2`. `/usr/local/bin/clevis-pin-tpm2` automatically falls back to ChromeOS's persistent SRK handle (e.g. `0x81000000`), so enrollment works alongside ChromeOS without clearing the TPM.
- **Depthcharge PCR scope:** stock Developer Mode Depthcharge only extends PCR 0 (boot mode) and PCR 1 (HWID), not the USB kernel or initramfs. This protects the USB drive if lost on its own, not against someone with physical access to both the Chromebook and the USB drive.

## Flashing & Booting on Ciri (ChromeOS Developer Mode)

### 1. Flash the USB Drive

Write the generated image to a USB drive (**double-check `/dev/sdX`!**):

```sh
sudo dd if=dist/ciri-debian-trixie-gnome-YYYYMMDD_HHMMSS.img of=/dev/sdX bs=4M status=progress oflag=sync
```

### 2. Enter ChromeOS Developer Mode & Boot from USB

1. Hold **Power + Vol+ + Vol-** for several seconds, then release after the ChromeOS welcome screen flashes and the screen goes black.
2. In recovery, select **Enable Developer Mode**.
3. Select **Boot from internal disk**.
4. Wait ~5 minutes for Developer Mode preparation to complete.
5. Select **Boot from internal disk** again.
6. On the ChromeOS welcome screen, select **Enable debugging features** and choose **Proceed**.
7. Select **Boot from internal disk** again, set a root password or leave it empty, and press **Enable**.
8. Reboot with the flashed USB drive inserted and select **Boot from external disk**.

Default login credentials: `ciri` / `ciri` (root account is locked; use `sudo`). The root partition auto-expands to fill the USB drive on first boot.

### Installing to Internal eMMC

Once booted from USB, you can migrate your live system (with fresh UUIDs, so the USB drive stays usable as a rescue disk) to the internal eMMC (`/dev/mmcblk0`):

```sh
sudo ciri-install-emmc
```

This permanently erases ChromeOS on `/dev/mmcblk0`, creates a ChromeOS Depthcharge GPT layout (`KERN-A` + `ROOT-A` filling the eMMC), matches the current `/` encryption setting (override with `--luks` or `--no-luks`), copies `/` via `rsync`, regenerates the initramfs, and flashes the signed kernel to `/dev/mmcblk0p1`. All images include the LUKS2 and Clevis TPM2 packages/helpers, so even an unencrypted USB can install directly to an encrypted eMMC with `sudo ciri-install-emmc --luks` (and an encrypted USB can install unencrypted with `--no-luks`).

After completion:
1. Run `sudo poweroff`, power on in Developer Mode, and select **Boot from internal disk**.
2. Stay in Developer Mode (switching back to Secure Mode refuses devkey-signed kernels and clears the TPM).
3. If using LUKS2, run `sudo ciri-enroll-tpm` after booting from eMMC to enroll TPM2 auto-unlock for the new eMMC container.

### Updating an Existing eMMC Install from USB

When booted from a newer USB image, update an existing internal eMMC install (`/dev/mmcblk0`) in place—without wiping `/home`, installed packages, `/etc/fstab`, `/etc/crypttab`, UUIDs, or LUKS/TPM2 bindings—using:

```sh
sudo ciri-update-emmc
```

This syncs the running USB system's kernel, DTBs, modules, ChromeOS/Waves firmware, patched `libcamera`, and Ciri helpers/hooks/configs onto the eMMC rootfs, regenerates the initramfs, and flashes the newly signed FIT kernel to `/dev/mmcblk0p1`. Useful flags:

- `--kernel-only` — update only the kernel, DTBs, modules, initramfs, and `KERN-A`
- `--prune-old-kernels` — remove older `/boot`, `/lib/modules`, and `/usr/lib/linux-image-*` entries not matching the running kernel

Works for both unencrypted and LUKS2-encrypted eMMC installs (automatically attempts Clevis TPM2 unlock when enrolled, or accepts `--luks-password` / `--luks-password-file` / interactive prompt).

## License

MIT, see [`LICENSE`](LICENSE).
