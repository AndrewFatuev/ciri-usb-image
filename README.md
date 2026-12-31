# ciri-usb-image

Standalone builder for a bootable USB disk image for **Google Ciri / Lenovo Chromebook Duet Gen 9** (MediaTek Kompanio 838 / MT8188, `arm64`) running **Debian `trixie`** with minimal GNOME (`gnome-core`), signed for stock ChromeOS **Developer Mode (Depthcharge)** USB boot.

Runs on an **amd64 Fedora** host.

## What It Includes
- Latest `mkopec/linux` (`ciri-full`) kernel cross-compiled with [`ciri.config`](ciri.config) (built-in USB boot, Himax touchscreen/panel, Panfrost/MTK DRM, SOF audio, video decode, MT7921 Wi-Fi/BT, ISP 7.1 camsys + camera sensors, DMA-BUF heaps/`udmabuf` for Software ISP, built-in MT6397 PMIC RTC)
- Multi-SKU Depthcharge FIT image (`mt8188-geralt-ciri-sku0` through `sku7`), LZ4-compressed and signed with vboot devkeys
- ChromeOS-only firmware extracted from Google's recovery image via `ciri-mainline`'s `ciri-firmware-update` (`himax_i2chid_1002/1003/1004.bin`, `mediatek/mt8188/scp-dual.img`, `mediatek/mt8188/scp.img` → `scp_c0.img` for SCP core 0, and `dsm_param.bin` for MAX98390 hardware DSM speaker tuning)
- ChromeOS Waves MaxxAudio SOF DSP audio stack (`ciri/sof-mt8188.ri`, `ciri/sof-mt8188.tplg`, `/opt/waves/ciri.rt5682/*.bin`, UCM2 `cset-tlv` loading in `HiFi.conf`) plus a system-wide PipeWire Smart Filter (`/usr/share/pipewire/pipewire.conf.d/60-ciri-speaker-ceiling.conf`) applying ChromeOS's `-9.8 dB` pre-Waves speaker ceiling
- Patched `libcamera` `v0.4.0` ([`patches/libcamera-mtk-cam-ciri.patch`](patches/libcamera-mtk-cam-ciri.patch)) enabling the `simple` pipeline handler + Software ISP for `mtk-cam`, Bayer bit-depth filtering, and `gc05a2`/`gc08a3` gain model fixes, installed under `/usr/local` with `ldconfig` precedence
- `ciri-support` configuration package built from `MAINLINE_REPO`
- Debian `trixie` (`arm64`) with `gnome-core`, `gdm3`, `systemd-timesyncd`, `NetworkManager`, PipeWire/WirePlumber, `libspa-0.2-libcamera`, `gstreamer1.0-libcamera`, `libcamera-tools`, DMA-BUF heap module loading/udev rules, Mesa/Vulkan, `firmware-mediatek`, `v4l-utils`, first-boot root auto-grow (`ciri-grow-rootfs.service`), and `/usr/local/sbin/ciri-update-kpart`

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

Run `./build-usb-image.sh --help` for all options (`--output`, `--size`, `--suite`, `--mirror`, `--kernel-repo`, `--kernel-branch`, `--libcamera-repo`, `--libcamera-tag`, `--skip-libcamera-build`, `--recovery-zip`, `--force-firmware`, `--hostname`, `--username`, `--password`, `--jobs`).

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

## License

MIT, see [`LICENSE`](LICENSE).
