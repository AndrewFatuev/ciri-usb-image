#!/usr/bin/env bash
# Build a bootable USB disk image for Google Ciri / Lenovo Chromebook Duet Gen 9
# (MediaTek MT8188, arm64) running Debian trixie with minimal GNOME (gnome-core),
# targeting stock ChromeOS firmware in Developer Mode (Depthcharge USB boot).
#
# Intended to run on an amd64 Fedora host.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

BUILD_TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
OUTPUT="${OUTPUT:-$SCRIPT_DIR/dist/ciri-debian-trixie-gnome-${BUILD_TIMESTAMP}.img}"
IMG_SIZE="8G"
SUITE="trixie"
MIRROR="https://deb.debian.org/debian"
MAINLINE_REPO="${MAINLINE_REPO:-https://github.com/mkopec/ciri-mainline.git}"
MAINLINE_BRANCH="${MAINLINE_BRANCH:-main}"
MAINLINE_DIR="${MAINLINE_DIR:-}"
KERNEL_REPO="${KERNEL_REPO:-https://github.com/mkopec/linux.git}"
KERNEL_BRANCH="${KERNEL_BRANCH:-ciri-full}"
LIBCAMERA_REPO="${LIBCAMERA_REPO:-https://github.com/libcamera-org/libcamera.git}"
LIBCAMERA_TAG="${LIBCAMERA_TAG:-v0.4.0}"
WORKDIR="${WORKDIR:-$SCRIPT_DIR/dist/work}"
RECOVERY_ZIP=""
SKIP_KERNEL_BUILD=0
SKIP_LIBCAMERA_BUILD=0
FORCE_FIRMWARE=0
HOSTNAME="ciri"
USERNAME="ciri"
PASSWORD="ciri"
JOBS="$(nproc)"
INSTALL_DEPS=0

# Depthcharge partition geometry (512-byte sectors)
SECTOR_SIZE=512
KERN_START=8192        # 4 MiB offset
KERN_SECTORS=262144    # 128 MiB (within MT8188 Depthcharge 512 MiB limit)
ROOT_START=270336      # Immediately after KERN-A
GPT_TAIL_SECTORS=34

VBOOT_KEYBLOCK="/usr/share/vboot/devkeys/kernel.keyblock"
VBOOT_SIGNPRIVATE="/usr/share/vboot/devkeys/kernel_data_key.vbprivk"

FEDORA_DEPS=(
	debootstrap
	dpkg
	gcc-aarch64-linux-gnu
	binutils-aarch64-linux-gnu
	qemu-user-static-aarch64
	uboot-tools
	dtc
	vboot-utils
	e2fsprogs
	util-linux
	lz4
	git
	make
	bc
	bison
	flex
	openssl-devel
	unzip
	python3
	rsync
)

FW_FILES=(
	"himax_i2chid_1002.bin"
	"himax_i2chid_1003.bin"
	"himax_i2chid_1004.bin"
	"mediatek/mt8188/scp-dual.img"
	"mediatek/mt8188/scp_c0.img"
	"dsm_param.bin"
)

# ChromeOS Waves MaxxAudio SOF DSP firmware, Ciri topology, and parameter blobs
# (extracted alongside FW_FILES in Phase 1, installed to custom/overridden paths)
WAVES_FILES=(
	"mediatek/sof/ciri/sof-mt8188.ri"
	"mediatek/sof-tplg/ciri/sof-mt8188.tplg"
	"opt/waves/ciri.rt5682/waves_params_max98390_speaker.bin"
	"opt/waves/ciri.rt5682/waves_params_headphone.bin"
)

# Runtime state for cleanup trap
TMP_IMG=""
LOOP_DEV=""
MNT=""
COPIED_QEMU=0

log() {
	printf '\n==> %s\n' "$*"
}

warn() {
	printf 'WARNING: %s\n' "$*" >&2
}

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<EOF
Usage: sudo $0 [OPTIONS]

Build a bootable USB disk image for Google Ciri (Lenovo Chromebook Duet Gen 9,
MediaTek MT8188 arm64) with Debian minimal GNOME and the ciri-full kernel,
signed for stock ChromeOS Depthcharge in Developer Mode.

Options:
  --output PATH           Output raw disk image path
                          (default: $OUTPUT)
  --size SIZE             Disk image size with M or G suffix (default: $IMG_SIZE)
  --suite SUITE           Debian suite (default: $SUITE)
  --mirror URL            Debian APT mirror (default: $MIRROR)
  --mainline-repo URL|DIR ciri-mainline git URL or local checkout
                          (default: $MAINLINE_REPO; env: MAINLINE_REPO)
  --mainline-branch NAME  ciri-mainline git branch
                          (default: $MAINLINE_BRANCH; env: MAINLINE_BRANCH)
  --mainline-dir PATH     Use an existing local ciri-mainline checkout directly
                          (env: MAINLINE_DIR)
  --kernel-repo URL       Kernel git repository
                          (default: $KERNEL_REPO; env: KERNEL_REPO)
  --kernel-branch NAME    Kernel git branch
                          (default: $KERNEL_BRANCH; env: KERNEL_BRANCH)
  --libcamera-repo URL    libcamera git repository
                          (default: $LIBCAMERA_REPO; env: LIBCAMERA_REPO)
  --libcamera-tag TAG     libcamera git tag/branch
                          (default: $LIBCAMERA_TAG; env: LIBCAMERA_TAG)
  --workdir DIR           Cache/build directory (default: $WORKDIR)
  --recovery-zip PATH     Use a pre-downloaded ChromeOS Ciri recovery zip
  --skip-kernel-build     Reuse existing kernel build in WORKDIR/kernel-out
  --skip-libcamera-build  Reuse existing libcamera build in WORKDIR/libcamera-out
  --force-firmware        Re-extract ChromeOS firmware even if cached
  --hostname NAME         System hostname (default: $HOSTNAME)
  --username USER         Default sudo user (default: $USERNAME)
  --password PASS         Default user password (default: $PASSWORD)
  --jobs N                Parallel build jobs for kernel compile (default: $JOBS)
  --install-deps          Install missing Fedora host dependencies via dnf
  -h, --help              Show this help message and exit

Example:
  sudo $0 --install-deps
  sudo MAINLINE_REPO=/path/to/ciri-mainline $0

Flashing & booting on Ciri (ChromeOS Developer Mode):
  1. Write the image to a USB drive (replace /dev/sdX carefully!):
       sudo dd if=$OUTPUT of=/dev/sdX bs=4M status=progress oflag=sync
  2. Enter ChromeOS Developer Mode & boot from USB:
       a. Hold Power + Vol+ + Vol- for several seconds, then release after the ChromeOS welcome screen flashes and the screen goes black.
       b. In recovery, select "Enable Developer Mode".
       c. Select "Boot from internal disk".
       d. Wait ~5 minutes for Developer Mode preparation to complete.
       e. Select "Boot from internal disk" again.
       f. On the ChromeOS welcome screen, select "Enable debugging features" and choose "Proceed".
       g. Select "Boot from internal disk" again, set a root password or leave it empty, and press "Enable".
       h. Reboot with the flashed USB drive inserted and select "Boot from external disk".
EOF
}

parse_size_sectors() {
	local raw="$1"
	local num unit bytes
	if [[ "$raw" =~ ^([0-9]+)([GgMm])$ ]]; then
		num="${BASH_REMATCH[1]}"
		unit="${BASH_REMATCH[2]}"
		case "$unit" in
			G|g) bytes=$((num * 1024 * 1024 * 1024)) ;;
			M|m) bytes=$((num * 1024 * 1024)) ;;
		esac
	else
		die "Invalid --size '$raw'. Use an integer followed by M or G (e.g. 8G, 6144M)."
	fi
	printf '%s\n' "$((bytes / SECTOR_SIZE))"
}

cleanup() {
	local rc=$?
	set +e
	if [[ -n "$MNT" && -d "$MNT" ]]; then
		if [[ "$COPIED_QEMU" -eq 1 && -e "$MNT/usr/bin/qemu-aarch64-static" ]]; then
			rm -f "$MNT/usr/bin/qemu-aarch64-static"
		fi
		rm -f "$MNT/usr/sbin/policy-rc.d"
		local sub
		for sub in run sys proc dev/pts dev; do
			if mountpoint -q "$MNT/$sub"; then
				umount "$MNT/$sub" || umount -l "$MNT/$sub"
			fi
		done
		if mountpoint -q "$MNT"; then
			sync
			umount "$MNT" || umount -l "$MNT"
		fi
		rmdir "$MNT" 2>/dev/null || true
	fi
	if [[ -n "$LOOP_DEV" ]]; then
		losetup -d "$LOOP_DEV" 2>/dev/null || true
	fi
	if [[ "$rc" -ne 0 && -n "$TMP_IMG" && -f "$TMP_IMG" ]]; then
		warn "Build failed; leaving partial image at $TMP_IMG (remove if unneeded)."
	fi
	exit "$rc"
}

check_host_deps() {
	local missing_tools=()
	local tool
	for tool in \
		aarch64-linux-gnu-gcc \
		make \
		bc \
		bison \
		flex \
		openssl \
		git \
		lz4 \
		mkimage \
		dtc \
		fdtget \
		fdtput \
		futility \
		cgpt \
		debootstrap \
		dpkg-deb \
		qemu-aarch64-static \
		losetup \
		mkfs.ext4 \
		e2fsck \
		debugfs \
		unzip \
		python3 \
		rsync \
		uuidgen; do
		if ! command -v "$tool" >/dev/null 2>&1; then
			missing_tools+=("$tool")
		fi
	done

	local missing_keys=0
	if [[ ! -r "$VBOOT_KEYBLOCK" || ! -r "$VBOOT_SIGNPRIVATE" ]]; then
		missing_keys=1
	fi

	if [[ "${#missing_tools[@]}" -gt 0 || "$missing_keys" -eq 1 ]]; then
		if [[ "$INSTALL_DEPS" -eq 1 ]]; then
			log "Installing missing Fedora dependencies via dnf"
			dnf install -y "${FEDORA_DEPS[@]}"
			systemctl restart systemd-binfmt 2>/dev/null || true
		else
			printf 'ERROR: Missing required host dependencies.\n' >&2
			if [[ "${#missing_tools[@]}" -gt 0 ]]; then
				printf '  Missing tools: %s\n' "${missing_tools[*]}" >&2
			fi
			if [[ "$missing_keys" -eq 1 ]]; then
				printf '  Missing vboot devkeys: %s / %s\n' "$VBOOT_KEYBLOCK" "$VBOOT_SIGNPRIVATE" >&2
			fi
			printf 'Install them with:\n  sudo dnf install -y %s\n' "${FEDORA_DEPS[*]}" >&2
			printf 'Or re-run this script with --install-deps.\n' >&2
			exit 1
		fi
	fi

	# Re-verify after optional dnf install
	for tool in aarch64-linux-gnu-gcc debootstrap dpkg-deb futility cgpt mkimage fdtget fdtput qemu-aarch64-static; do
		command -v "$tool" >/dev/null 2>&1 || die "Required tool '$tool' is still missing."
	done
	[[ -r "$VBOOT_KEYBLOCK" && -r "$VBOOT_SIGNPRIVATE" ]] || \
		die "Missing vboot devkeys in /usr/share/vboot/devkeys/."
}

check_binfmt() {
	local entry="/proc/sys/fs/binfmt_misc/qemu-aarch64"
	if [[ ! -r "$entry" ]]; then
		systemctl restart systemd-binfmt 2>/dev/null || true
	fi
	if [[ ! -r "$entry" ]] || ! grep -qx 'enabled' "$entry"; then
		die "binfmt_misc entry $entry is missing or disabled. Ensure qemu-user-static-aarch64 is installed and systemd-binfmt is running."
	fi
	if grep -q '^flags:.*F' "$entry"; then
		BINFMT_HAS_F=1
	else
		BINFMT_HAS_F=0
		warn "qemu-aarch64 binfmt lacks 'F' (fix-binary) flag; will copy qemu-aarch64-static into chroot temporarily."
	fi
}

firmware_cached() {
	local dir="$1"
	local f
	for f in "${FW_FILES[@]}" "${WAVES_FILES[@]}"; do
		[[ -s "$dir/$f" ]] || return 1
	done
	return 0
}

run_chroot() {
	chroot "$MNT" /usr/bin/env -i \
		HOME=/root \
		TERM="${TERM:-xterm}" \
		PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		DEBIAN_FRONTEND=noninteractive \
		LC_ALL=C.UTF-8 \
		"$@"
}

# Parse command-line arguments
while [[ $# -gt 0 ]]; do
	case "$1" in
		--output)
			[[ $# -ge 2 ]] || die "--output requires a path"
			OUTPUT="$2"; shift 2 ;;
		--size)
			[[ $# -ge 2 ]] || die "--size requires a value (e.g. 8G)"
			IMG_SIZE="$2"; shift 2 ;;
		--suite)
			[[ $# -ge 2 ]] || die "--suite requires a Debian suite name"
			SUITE="$2"; shift 2 ;;
		--mirror)
			[[ $# -ge 2 ]] || die "--mirror requires a URL"
			MIRROR="$2"; shift 2 ;;
		--mainline-repo)
			[[ $# -ge 2 ]] || die "--mainline-repo requires a URL or local path"
			MAINLINE_REPO="$2"; shift 2 ;;
		--mainline-branch)
			[[ $# -ge 2 ]] || die "--mainline-branch requires a branch name"
			MAINLINE_BRANCH="$2"; shift 2 ;;
		--mainline-dir)
			[[ $# -ge 2 ]] || die "--mainline-dir requires a path"
			MAINLINE_DIR="$2"; shift 2 ;;
		--kernel-repo)
			[[ $# -ge 2 ]] || die "--kernel-repo requires a URL"
			KERNEL_REPO="$2"; shift 2 ;;
		--kernel-branch)
			[[ $# -ge 2 ]] || die "--kernel-branch requires a branch name"
			KERNEL_BRANCH="$2"; shift 2 ;;
		--libcamera-repo)
			[[ $# -ge 2 ]] || die "--libcamera-repo requires a URL"
			LIBCAMERA_REPO="$2"; shift 2 ;;
		--libcamera-tag)
			[[ $# -ge 2 ]] || die "--libcamera-tag requires a tag or branch name"
			LIBCAMERA_TAG="$2"; shift 2 ;;
		--workdir)
			[[ $# -ge 2 ]] || die "--workdir requires a directory"
			WORKDIR="$2"; shift 2 ;;
		--recovery-zip)
			[[ $# -ge 2 ]] || die "--recovery-zip requires a path"
			RECOVERY_ZIP="$2"; shift 2 ;;
		--skip-kernel-build)
			SKIP_KERNEL_BUILD=1; shift ;;
		--skip-libcamera-build)
			SKIP_LIBCAMERA_BUILD=1; shift ;;
		--force-firmware)
			FORCE_FIRMWARE=1; shift ;;
		--hostname)
			[[ $# -ge 2 ]] || die "--hostname requires a value"
			HOSTNAME="$2"; shift 2 ;;
		--username)
			[[ $# -ge 2 ]] || die "--username requires a value"
			USERNAME="$2"; shift 2 ;;
		--password)
			[[ $# -ge 2 ]] || die "--password requires a value"
			PASSWORD="$2"; shift 2 ;;
		--jobs)
			[[ $# -ge 2 ]] || die "--jobs requires an integer"
			JOBS="$2"; shift 2 ;;
		--install-deps)
			INSTALL_DEPS=1; shift ;;
		-h|--help)
			usage; exit 0 ;;
		*)
			die "Unknown option: $1 (try --help)" ;;
	esac
done

# Validate privileges and architecture
if [[ "$(uname -m)" != "x86_64" ]]; then
	warn "Expected an x86_64 (amd64) host, detected $(uname -m). Proceeding anyway."
fi
if [[ "${EUID}" -ne 0 ]]; then
	die "This script must run as root (for debootstrap, loop mounts, and chroot). Run with: sudo $0 $*"
fi

TOTAL_SECTORS=$(parse_size_sectors "$IMG_SIZE")
ROOT_SECTORS=$((TOTAL_SECTORS - ROOT_START - GPT_TAIL_SECTORS))
if [[ "$ROOT_SECTORS" -lt $((4 * 1024 * 1024 * 1024 / SECTOR_SIZE)) ]]; then
	die "Image size $IMG_SIZE is too small for Debian GNOME (use at least 6G; 8G recommended)."
fi

if [[ -n "$RECOVERY_ZIP" && ! -r "$RECOVERY_ZIP" ]]; then
	die "Recovery zip not readable: $RECOVERY_ZIP"
fi

KERNEL_CONFIG="$SCRIPT_DIR/ciri.config"
[[ -r "$KERNEL_CONFIG" ]] || die "Kernel config fragment not found: $KERNEL_CONFIG"

LIBCAMERA_PATCH="$SCRIPT_DIR/patches/libcamera-mtk-cam-ciri.patch"
[[ -r "$LIBCAMERA_PATCH" ]] || die "libcamera patch not found: $LIBCAMERA_PATCH"

check_host_deps
check_binfmt

# Normalize paths
OUTPUT=$(realpath -m "$OUTPUT")
WORKDIR=$(realpath -m "$WORKDIR")
mkdir -p "$(dirname "$OUTPUT")" "$WORKDIR" "$WORKDIR/tmp" "$WORKDIR/pkg" "$WORKDIR/chromeos-firmware"

trap cleanup EXIT

FW_CACHE="$WORKDIR/chromeos-firmware"
PKG_DIR="$WORKDIR/pkg"
KSRC="$WORKDIR/linux"
KBUILD="$WORKDIR/kbuild"
KOUT="$WORKDIR/kernel-out"
LIBCAM_SRC="$WORKDIR/libcamera"
LIBCAM_OUT="$WORKDIR/libcamera-out"
TMP_IMG="${OUTPUT}.part"

# ---------------------------------------------------------------------------
# Phase 0: Resolve or fetch ciri-mainline repository
# ---------------------------------------------------------------------------
if [[ -n "$MAINLINE_DIR" ]]; then
	MAINLINE_SRC=$(realpath "$MAINLINE_DIR")
	log "Phase 0: Using local ciri-mainline directory: $MAINLINE_SRC"
elif [[ -d "$MAINLINE_REPO" ]]; then
	MAINLINE_SRC=$(realpath "$MAINLINE_REPO")
	log "Phase 0: Using local ciri-mainline repository: $MAINLINE_SRC"
else
	MAINLINE_SRC="$WORKDIR/ciri-mainline"
	log "Phase 0: Fetching $MAINLINE_REPO ($MAINLINE_BRANCH)"
	if [[ -d "$MAINLINE_SRC/.git" ]]; then
		git -C "$MAINLINE_SRC" fetch --depth=1 origin "$MAINLINE_BRANCH"
		git -C "$MAINLINE_SRC" checkout -B "$MAINLINE_BRANCH" FETCH_HEAD
	else
		git clone --depth=1 --branch "$MAINLINE_BRANCH" "$MAINLINE_REPO" "$MAINLINE_SRC"
	fi
fi

[[ -f "$MAINLINE_SRC/package/build.sh" && -f "$MAINLINE_SRC/package/ciri-firmware-update" ]] || \
	die "Invalid ciri-mainline checkout at $MAINLINE_SRC (missing package/build.sh or package/ciri-firmware-update)."

# ---------------------------------------------------------------------------
# Phase 1: ChromeOS firmware extraction (cached)
# ---------------------------------------------------------------------------
if [[ "$FORCE_FIRMWARE" -eq 1 ]] || ! firmware_cached "$FW_CACHE"; then
	log "Phase 1: Extracting ChromeOS-only firmware for Ciri"
	fw_args=(
		--dest "$FW_CACHE"
		--workdir "$WORKDIR/tmp"
		--no-state
	)
	if [[ -n "$RECOVERY_ZIP" ]]; then
		fw_args+=(--zip "$RECOVERY_ZIP")
	fi
	python3 -B - "$MAINLINE_SRC/package/ciri-firmware-update" "${fw_args[@]}" <<'PY'
import importlib.machinery, importlib.util, sys
script = sys.argv[1]
sys.argv = [script, *sys.argv[2:]]
loader = importlib.machinery.SourceFileLoader("ciri_firmware_update", script)
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
mod.FIRMWARE.update({
    "/lib/firmware/dsm_param.bin": "dsm_param.bin",
    "/lib/firmware/mediatek/mt8188/scp.img": "mediatek/mt8188/scp_c0.img",
    "/lib/firmware/mediatek/sof/ciri/sof-mt8188.ri": "mediatek/sof/ciri/sof-mt8188.ri",
    "/lib/firmware/mediatek/sof-tplg/ciri/sof-mt8188.tplg": "mediatek/sof-tplg/ciri/sof-mt8188.tplg",
    "/opt/waves/ciri.rt5682/waves_params_max98390_speaker.bin": "opt/waves/ciri.rt5682/waves_params_max98390_speaker.bin",
    "/opt/waves/ciri.rt5682/waves_params_headphone.bin": "opt/waves/ciri.rt5682/waves_params_headphone.bin",
})
mod.main()
PY
	firmware_cached "$FW_CACHE" || die "Expected firmware files missing after extraction in $FW_CACHE"
else
	log "Phase 1: Using cached ChromeOS firmware in $FW_CACHE"
fi

# ---------------------------------------------------------------------------
# Phase 2: Build ciri-support .deb package
# ---------------------------------------------------------------------------
log "Phase 2: Building ciri-support Debian package"
git_date=$(git -c safe.directory="$MAINLINE_SRC" -C "$MAINLINE_SRC" log -1 --format=%cd --date=format:%Y%m%d 2>/dev/null || date +%Y%m%d)
git_sha=$(git -c safe.directory="$MAINLINE_SRC" -C "$MAINLINE_SRC" rev-parse --short HEAD 2>/dev/null || echo "local")
PKG_VERSION="0~git${git_date}.${git_sha}"
rm -f "$PKG_DIR"/ciri-support_*.deb
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="*" \
	"$MAINLINE_SRC/package/build.sh" "$PKG_VERSION" "$PKG_DIR"
CIRI_DEB=$(ls -1 "$PKG_DIR"/ciri-support_*.deb | head -n 1)
[[ -f "$CIRI_DEB" ]] || die "Failed to build ciri-support package."

# ---------------------------------------------------------------------------
# Phase 3: Fetch & cross-compile latest mkopec/linux (ciri-full)
# ---------------------------------------------------------------------------
if [[ "$SKIP_KERNEL_BUILD" -eq 0 ]]; then
	log "Phase 3: Fetching and cross-compiling $KERNEL_REPO ($KERNEL_BRANCH)"
	if [[ -d "$KSRC/.git" ]]; then
		git -C "$KSRC" fetch --depth=1 origin "$KERNEL_BRANCH"
		git -C "$KSRC" checkout -B "$KERNEL_BRANCH" FETCH_HEAD
	else
		git clone --depth=1 --branch "$KERNEL_BRANCH" "$KERNEL_REPO" "$KSRC"
	fi

	mkdir -p "$KBUILD"
	make -C "$KSRC" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- O="$KBUILD" defconfig
	"$KSRC/scripts/kconfig/merge_config.sh" -m -O "$KBUILD" "$KBUILD/.config" "$KERNEL_CONFIG"
	make -C "$KSRC" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- O="$KBUILD" olddefconfig
	make -C "$KSRC" -j"$JOBS" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- O="$KBUILD" Image modules dtbs

	KREL=$(make -s -C "$KSRC" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- O="$KBUILD" kernelrelease)
	log "Staging kernel $KREL"
	rm -rf "$KOUT"
	mkdir -p "$KOUT/dtbs" "$KOUT/modules"
	cp "$KBUILD/arch/arm64/boot/Image" "$KOUT/Image"
	cp "$KBUILD/.config" "$KOUT/config"
	cp "$KBUILD/System.map" "$KOUT/System.map"
	printf '%s\n' "$KREL" > "$KOUT/krel"
	cp "$KBUILD/arch/arm64/boot/dts/mediatek/"mt8188-geralt-ciri-sku*.dtb "$KOUT/dtbs/"
	make -C "$KSRC" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- O="$KBUILD" \
		INSTALL_MOD_PATH="$KOUT/modules" INSTALL_MOD_STRIP=1 modules_install
else
	log "Phase 3: Reusing existing kernel build in $KOUT"
fi

[[ -f "$KOUT/Image" && -f "$KOUT/krel" ]] || die "Kernel build artifacts missing in $KOUT"
KREL=$(cat "$KOUT/krel")
shopt -s nullglob
DTB_LIST=("$KOUT/dtbs/"mt8188-geralt-ciri-sku*.dtb)
shopt -u nullglob
[[ "${#DTB_LIST[@]}" -gt 0 ]] || die "No mt8188-geralt-ciri-sku*.dtb files found in $KOUT/dtbs/"
log "Kernel ready: $KREL (${#DTB_LIST[@]} Ciri SKU DTBs)"

# ---------------------------------------------------------------------------
# Phase 4: Create GPT disk image with ChromeOS Depthcharge layout
# ---------------------------------------------------------------------------
log "Phase 4: Creating GPT disk image ($IMG_SIZE) at $TMP_IMG"
rm -f "$TMP_IMG"
truncate -s "$((TOTAL_SECTORS * SECTOR_SIZE))" "$TMP_IMG"

cgpt create "$TMP_IMG"
cgpt boot -p "$TMP_IMG"
cgpt add -i 1 -t kernel -b "$KERN_START" -s "$KERN_SECTORS" -l KERN-A -S 1 -T 5 -P 10 "$TMP_IMG"
cgpt add -i 2 -t data -b "$ROOT_START" -s "$ROOT_SECTORS" -l ROOT-A "$TMP_IMG"

LOOP_DEV=$(losetup --find --show --partscan "$TMP_IMG")
udevadm settle 2>/dev/null || true
partprobe "$LOOP_DEV" 2>/dev/null || true
for _ in $(seq 1 20); do
	[[ -b "${LOOP_DEV}p1" && -b "${LOOP_DEV}p2" ]] && break
	sleep 0.2
done
[[ -b "${LOOP_DEV}p1" && -b "${LOOP_DEV}p2" ]] || die "Loop partition devices did not appear for $LOOP_DEV"

ROOT_UUID=$(uuidgen)
mkfs.ext4 -F -L ciri-root -U "$ROOT_UUID" "${LOOP_DEV}p2"

MNT=$(mktemp -d -p "$WORKDIR/tmp" ciri-rootfs.XXXXXX)
mount "${LOOP_DEV}p2" "$MNT"

# ---------------------------------------------------------------------------
# Phase 5: Bootstrap Debian arm64 + minimal GNOME + kernel/firmware/config
# ---------------------------------------------------------------------------
log "Phase 5: Bootstrapping Debian $SUITE (arm64)"
if [[ "$BINFMT_HAS_F" -eq 1 ]]; then
	debootstrap --arch=arm64 --variant=minbase "$SUITE" "$MNT" "$MIRROR"
else
	debootstrap --arch=arm64 --variant=minbase --foreign "$SUITE" "$MNT" "$MIRROR"
	cp /usr/bin/qemu-aarch64-static "$MNT/usr/bin/qemu-aarch64-static"
	COPIED_QEMU=1
	run_chroot /debootstrap/debootstrap --second-stage
fi

# Configure APT with non-free-firmware for firmware-mediatek
cat > "$MNT/etc/apt/sources.list" <<EOF
deb $MIRROR $SUITE main contrib non-free non-free-firmware
deb $MIRROR ${SUITE}-updates main contrib non-free non-free-firmware
deb https://security.debian.org/debian-security ${SUITE}-security main contrib non-free non-free-firmware
EOF

cat > "$MNT/etc/fstab" <<EOF
# <file system>                         <mount point> <type> <options>          <dump> <pass>
UUID=$ROOT_UUID                         /             ext4   defaults,noatime   0      1
EOF

printf '%s\n' "$HOSTNAME" > "$MNT/etc/hostname"
cat > "$MNT/etc/hosts" <<EOF
127.0.0.1	localhost
127.0.1.1	$HOSTNAME
::1		localhost ip6-localhost ip6-loopback
ff02::1		ip6-allnodes
ff02::2		ip6-allrouters
EOF

# Keep host resolv.conf during chroot package installation
if [[ -L "$MNT/etc/resolv.conf" ]]; then
	rm -f "$MNT/etc/resolv.conf"
fi
cp /etc/resolv.conf "$MNT/etc/resolv.conf"

# Prevent services from starting inside the chroot
cat > "$MNT/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod 755 "$MNT/usr/sbin/policy-rc.d"

# Bind-mount virtual filesystems
mount --bind /dev "$MNT/dev"
mount --bind /dev/pts "$MNT/dev/pts"
mount --bind /proc "$MNT/proc"
mount --bind /sys "$MNT/sys"
mount --bind /run "$MNT/run"

log "Installing Debian packages (minimal GNOME + firmware + tools)"
run_chroot apt-get update
run_chroot apt-get install -y --no-install-recommends \
	systemd-sysv \
	systemd-timesyncd \
	dbus \
	sudo \
	locales \
	tzdata \
	ca-certificates \
	curl \
	gnupg \
	initramfs-tools \
	zstd \
	lz4 \
	kmod \
	udev \
	parted \
	e2fsprogs \
	cloud-guest-utils \
	util-linux \
	cgpt \
	vboot-kernel-utils \
	u-boot-tools \
	device-tree-compiler \
	firmware-mediatek \
	firmware-misc-nonfree \
	network-manager \
	wpasupplicant \
	bluez \
	rfkill \
	pipewire \
	pipewire-audio \
	pipewire-alsa \
	pipewire-pulse \
	wireplumber \
	alsa-utils \
	alsa-ucm-conf \
	mesa-vulkan-drivers \
	libgl1-mesa-dri \
	libegl-mesa0 \
	libva-drm2 \
	gstreamer1.0-plugins-good \
	gstreamer1.0-plugins-bad \
	gstreamer1.0-libcamera \
	libspa-0.2-libcamera \
	libcamera-tools \
	v4l-utils \
	gnome-core \
	gdm3 \
	iio-sensor-proxy \
	libwacom-common \
	xwayland \
	fonts-noto-core

# Optional convenience package (available in trixie)
run_chroot apt-get install -y --no-install-recommends depthcharge-tools || \
	warn "depthcharge-tools could not be installed; using built-in /usr/local/sbin/ciri-update-kpart."

# Configure locale
sed -i 's/^# *\(en_US.UTF-8 UTF-8\)/\1/' "$MNT/etc/locale.gen"
run_chroot locale-gen
run_chroot update-ca-certificates --fresh
cat > "$MNT/etc/default/locale" <<'EOF'
LANG=en_US.UTF-8
EOF

# Create default sudo user
if ! run_chroot id "$USERNAME" >/dev/null 2>&1; then
	run_chroot useradd -m -s /bin/bash -G sudo,audio,video,input,plugdev,netdev "$USERNAME"
fi
printf '%s:%s\n' "$USERNAME" "$PASSWORD" | run_chroot chpasswd
run_chroot passwd -l root

# Enable core desktop & networking services
run_chroot systemctl enable NetworkManager.service systemd-timesyncd.service gdm3.service

# Install compiled kernel, DTBs, and modules
log "Installing kernel $KREL, DTBs, and modules into rootfs"
install -m 644 "$KOUT/Image" "$MNT/boot/vmlinuz-$KREL"
install -m 644 "$KOUT/System.map" "$MNT/boot/System.map-$KREL"
install -m 644 "$KOUT/config" "$MNT/boot/config-$KREL"
mkdir -p "$MNT/usr/lib/linux-image-$KREL/mediatek"
install -m 644 "${DTB_LIST[@]}" "$MNT/usr/lib/linux-image-$KREL/mediatek/"
mkdir -p "$MNT/lib/modules"
rsync -a "$KOUT/modules/lib/modules/$KREL" "$MNT/lib/modules/"
run_chroot depmod -a "$KREL"

# Install cached ChromeOS firmware and record state for ciri-support
log "Installing ChromeOS-only firmware into rootfs"
mkdir -p "$MNT/var/lib/ciri-support"
: > "$MNT/var/lib/ciri-support/firmware.list"
for rel in "${FW_FILES[@]}"; do
	dst="$MNT/lib/firmware/$rel"
	mkdir -p "$(dirname "$dst")"
	install -m 644 "$FW_CACHE/$rel" "$dst"
	printf '/lib/firmware/%s\n' "$rel" >> "$MNT/var/lib/ciri-support/firmware.list"
done

# Debian trixie firmware-mediatek ships mediatek/mt8188/scp.img, whereas
# Linux 7.3's mt8188-scp-dual requests mediatek/mt8188/scp_c0.img for core 0.
if [[ -f "$MNT/lib/firmware/mediatek/mt8188/scp.img" && ! -e "$MNT/lib/firmware/mediatek/mt8188/scp_c0.img" ]]; then
	ln -s scp.img "$MNT/lib/firmware/mediatek/mt8188/scp_c0.img"
fi

log "Installing ChromeOS Waves MaxxAudio SOF firmware, topology, and parameter blobs"
if [[ -f "$MNT/lib/firmware/mediatek/sof/sof-mt8188.ri" && ! -e "$MNT/lib/firmware/mediatek/sof/sof-mt8188.ri.debian" ]]; then
	cp "$MNT/lib/firmware/mediatek/sof/sof-mt8188.ri" "$MNT/lib/firmware/mediatek/sof/sof-mt8188.ri.debian"
fi
if [[ -f "$MNT/lib/firmware/mediatek/sof-tplg/sof-mt8188.tplg" && ! -e "$MNT/lib/firmware/mediatek/sof-tplg/sof-mt8188.tplg.debian" ]]; then
	cp "$MNT/lib/firmware/mediatek/sof-tplg/sof-mt8188.tplg" "$MNT/lib/firmware/mediatek/sof-tplg/sof-mt8188.tplg.debian"
fi
install -D -m 644 "$FW_CACHE/mediatek/sof/ciri/sof-mt8188.ri" \
	"$MNT/lib/firmware/mediatek/sof/sof-mt8188.ri"
install -D -m 644 "$FW_CACHE/mediatek/sof-tplg/ciri/sof-mt8188.tplg" \
	"$MNT/lib/firmware/mediatek/sof-tplg/sof-mt8188.tplg"
install -D -m 644 "$FW_CACHE/opt/waves/ciri.rt5682/waves_params_max98390_speaker.bin" \
	"$MNT/opt/waves/ciri.rt5682/waves_params_max98390_speaker.bin"
install -D -m 644 "$FW_CACHE/opt/waves/ciri.rt5682/waves_params_headphone.bin" \
	"$MNT/opt/waves/ciri.rt5682/waves_params_headphone.bin"

# Ensure DMA-BUF heap modules load and are accessible to PipeWire / GNOME Camera
mkdir -p "$MNT/etc/modules-load.d" "$MNT/etc/udev/rules.d"
cat > "$MNT/etc/modules-load.d/ciri-camera.conf" <<'EOF'
# Load DMA-BUF system heap for libcamera Software ISP (needed when built as a
# module, e.g. when reusing a cached kernel via --skip-kernel-build).
system_heap
EOF

cat > "$MNT/etc/udev/rules.d/60-ciri-dma-heap.rules" <<'EOF'
# Allow PipeWire / GNOME Camera (video group & active session) to allocate
# DMA-BUF buffers for libcamera Software ISP.
SUBSYSTEM=="dma_heap", KERNEL=="system", GROUP="video", MODE="0660", TAG+="uaccess"
KERNEL=="udmabuf", GROUP="video", MODE="0660", TAG+="uaccess"
EOF

# Build (cached) and install patched libcamera into /usr/local for mtk-cam
libcam_patch_hash=$(sha256sum "$LIBCAMERA_PATCH" | awk '{print $1}')
libcam_build_id="${LIBCAMERA_TAG}:${libcam_patch_hash}"
libcam_cached=0
if [[ "$SKIP_LIBCAMERA_BUILD" -eq 1 ]]; then
	[[ -s "$LIBCAM_OUT/usr/local/lib/aarch64-linux-gnu/libcamera.so.0.4.0" && \
	   -s "$LIBCAM_OUT/usr/local/lib/aarch64-linux-gnu/libcamera/ipa_soft_simple.so.sign" ]] || \
		die "--skip-libcamera-build specified, but cached build is missing in $LIBCAM_OUT"
	libcam_cached=1
elif [[ -s "$LIBCAM_OUT/usr/local/lib/aarch64-linux-gnu/libcamera.so.0.4.0" && \
	-s "$LIBCAM_OUT/usr/local/lib/aarch64-linux-gnu/libcamera/ipa_soft_simple.so.sign" && \
	-f "$LIBCAM_OUT/.build-id" && \
	"$(cat "$LIBCAM_OUT/.build-id")" == "$libcam_build_id" ]]; then
	libcam_cached=1
fi

if [[ "$libcam_cached" -eq 1 ]]; then
	log "Using cached patched libcamera build in $LIBCAM_OUT"
else
	log "Fetching and building patched libcamera ($LIBCAMERA_TAG) for mtk-cam"
	if [[ -d "$LIBCAM_SRC/.git" ]]; then
		git -C "$LIBCAM_SRC" fetch --depth=1 origin "refs/tags/$LIBCAMERA_TAG:refs/tags/$LIBCAMERA_TAG"
		git -C "$LIBCAM_SRC" checkout -f "$LIBCAMERA_TAG"
	else
		git clone --depth=1 --branch "$LIBCAMERA_TAG" "$LIBCAMERA_REPO" "$LIBCAM_SRC"
	fi

	rm -rf "$MNT/tmp/libcamera-src" "$MNT/tmp/libcamera-build" "$MNT/tmp/libcamera-stage"
	mkdir -p "$MNT/tmp/libcamera-src"
	rsync -a --exclude='.git' "$LIBCAM_SRC/" "$MNT/tmp/libcamera-src/"
	printf '%s\n' "${LIBCAMERA_TAG#v}" > "$MNT/tmp/libcamera-src/.tarball-version"
	(cd "$MNT/tmp/libcamera-src" && git apply "$LIBCAMERA_PATCH")

	libcam_build_pkgs=(
		g++
		meson
		ninja-build
		pkgconf
		python3-yaml
		python3-jinja2
		python3-ply
		libyaml-dev
		libudev-dev
		libgnutls28-dev
		openssl
	)
	libcam_to_purge=()
	for pkg in "${libcam_build_pkgs[@]}"; do
		status=$(run_chroot dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)
		if [[ "$status" != "install ok installed" ]]; then
			libcam_to_purge+=("$pkg")
		fi
	done

	if [[ "${#libcam_to_purge[@]}" -gt 0 ]]; then
		run_chroot apt-get install -y --no-install-recommends "${libcam_to_purge[@]}"
	fi

	run_chroot meson setup /tmp/libcamera-build /tmp/libcamera-src \
		--prefix=/usr/local \
		--libdir=lib/aarch64-linux-gnu \
		--libexecdir=libexec/aarch64-linux-gnu \
		--buildtype=release \
		-Dpipelines=simple,uvcvideo \
		-Dipas=simple \
		-Dgstreamer=disabled \
		-Dpycamera=disabled \
		-Dqcam=disabled \
		-Dcam=disabled \
		-Dlc-compliance=disabled \
		-Ddocumentation=disabled \
		-Dv4l2=false \
		-Dtest=false \
		-Dtracing=disabled \
		-Dudev=enabled \
		-Dwerror=false
	run_chroot ninja -C /tmp/libcamera-build -j"$JOBS"
	run_chroot env DESTDIR=/tmp/libcamera-stage ninja -C /tmp/libcamera-build install

	# Verify IPA signature after install (do not strip afterwards, which invalidates .sign)
	run_chroot /tmp/libcamera-build/src/apps/ipa-verify/ipa_verify \
		/tmp/libcamera-stage/usr/local/lib/aarch64-linux-gnu/libcamera/ipa_soft_simple.so || \
		die "IPA signature verification failed for ipa_soft_simple.so"

	rm -rf "$LIBCAM_OUT"
	mkdir -p "$LIBCAM_OUT/usr/local"
	rsync -a "$MNT/tmp/libcamera-stage/usr/local/" "$LIBCAM_OUT/usr/local/"
	printf '%s\n' "$libcam_build_id" > "$LIBCAM_OUT/.build-id"

	rm -rf "$MNT/tmp/libcamera-src" "$MNT/tmp/libcamera-build" "$MNT/tmp/libcamera-stage"
	if [[ "${#libcam_to_purge[@]}" -gt 0 ]]; then
		run_chroot apt-get purge -y "${libcam_to_purge[@]}"
		run_chroot apt-get autoremove --purge -y
	fi
fi

log "Installing patched libcamera into /usr/local"
rsync -a "$LIBCAM_OUT/usr/local/" "$MNT/usr/local/"
printf '/usr/local/lib/aarch64-linux-gnu\n' > "$MNT/etc/ld.so.conf.d/00-ciri-libcamera.conf"
run_chroot ldconfig

for bin in /usr/bin/cam /usr/lib/aarch64-linux-gnu/spa-0.2/libcamera/libspa-libcamera.so; do
	resolved=$(run_chroot ldd "$bin")
	if ! grep -q 'libcamera\.so\.0\.4 => /usr/local/lib/aarch64-linux-gnu/libcamera\.so\.0\.4' <<< "$resolved"; then
		printf '%s\n' "$resolved" >&2
		die "$bin did not resolve libcamera.so.0.4 to /usr/local/lib/aarch64-linux-gnu/libcamera.so.0.4"
	fi
done

# Install ciri-support package (firmware is already staged above)
log "Installing $(basename "$CIRI_DEB")"
cp "$CIRI_DEB" "$MNT/tmp/ciri-support.deb"
run_chroot env CIRI_SUPPORT_SKIP_FIRMWARE=1 apt-get install -y /tmp/ciri-support.deb
rm -f "$MNT/tmp/ciri-support.deb"

log "Configuring ALSA UCM2 Waves MaxxAudio TLV blobs and PipeWire -9.8 dB speaker ceiling"
UCM_HIFI="$MNT/usr/share/alsa/ucm2/conf.d/sof-mt8188_m983/HiFi.conf"
[[ -f "$UCM_HIFI" ]] || die "Expected UCM2 file not found after ciri-support install: $UCM_HIFI"
if ! grep -q 'CODEC_ADAPTER1.0 Waves Speakers Setup 1' "$UCM_HIFI"; then
	sed -i '/STO1 ADC Capture Volume/a\\t\tcset-tlv "name='\''CODEC_ADAPTER1.0 Waves Speakers Setup 1'\'' /opt/waves/ciri.rt5682/waves_params_max98390_speaker.bin"\n\t\tcset-tlv "name='\''CODEC_ADAPTER2.0 Waves Headphones Setup 2'\'' /opt/waves/ciri.rt5682/waves_params_headphone.bin"' \
		"$UCM_HIFI"
fi
grep -q 'CODEC_ADAPTER1.0 Waves Speakers Setup 1' "$UCM_HIFI" || \
	die "Failed to insert Waves cset-tlv lines into $UCM_HIFI"

mkdir -p "$MNT/usr/share/pipewire/pipewire.conf.d"
cat > "$MNT/usr/share/pipewire/pipewire.conf.d/60-ciri-speaker-ceiling.conf" <<'EOF'
# Match ChromeOS's -9.8 dB speaker ceiling (db_at_100 = -980 in
# sof-mt8188_m98390_5682.card_settings) before Waves MaxxAudio in SOF,
# so 100% GNOME volume does not overdrive Waves' dynamic limiter/compressor.
context.modules = [
  {
    name = libpipewire-module-filter-chain
    args = {
      node.description = "Ciri Speaker Ceiling (-9.8 dB)"
      media.name       = "Ciri Speaker Ceiling (-9.8 dB)"
      filter.graph = {
        nodes = [
          {
            type    = builtin
            name    = gain_l
            label   = mixer
            control = { "Gain 1" = 0.3236 }
          }
          {
            type    = builtin
            name    = gain_r
            label   = mixer
            control = { "Gain 1" = 0.3236 }
          }
        ]
        inputs  = [ "gain_l:In 1" "gain_r:In 1" ]
        outputs = [ "gain_l:Out"  "gain_r:Out"  ]
      }
      audio.channels = 2
      audio.position = [ FL FR ]
      capture.props = {
        node.name           = "effect_input.ciri_speaker_ceiling"
        media.class         = Audio/Sink
        filter.smart        = true
        filter.smart.name   = "ciri_speaker_ceiling"
        filter.smart.target = {
          node.name = "alsa_output.platform-sound.HiFi__Speaker__sink"
        }
      }
      playback.props = {
        node.name    = "effect_output.ciri_speaker_ceiling"
        node.passive = true
      }
    }
  }
]
EOF
chmod 644 "$MNT/usr/share/pipewire/pipewire.conf.d/60-ciri-speaker-ceiling.conf"

# Ensure USB boot and touchscreen modules are included in initramfs
cat >> "$MNT/etc/initramfs-tools/modules" <<'EOF'
xhci_mtk
mtu3
phy_mtk_tphy
usb_storage
uas
sd_mod
ext4
hid_himax
EOF

log "Generating initramfs for $KREL"
rm -f "$MNT/boot/initrd.img-$KREL"
run_chroot update-initramfs -c -k "$KREL"
initrd_list=$(run_chroot lsinitramfs "/boot/initrd.img-$KREL")
if ! grep -q 'himax_i2chid_1002.bin' <<< "$initrd_list"; then
	die "initramfs is missing himax_i2chid_1002.bin; check the ciri-himax-fw hook."
fi

# Install first-boot rootfs auto-grow script and systemd unit
cat > "$MNT/usr/local/sbin/ciri-grow-rootfs" <<'EOF'
#!/bin/sh
set -eu

src=$(findmnt -n -o SOURCE /)
case "$src" in
	/dev/*) ;;
	*) exit 0 ;;
esac

if echo "$src" | grep -qE 'p[0-9]+$'; then
	disk=$(echo "$src" | sed -E 's/p[0-9]+$//')
	part=$(echo "$src" | sed -E 's/.*p([0-9]+)$/\1/')
else
	disk=$(echo "$src" | sed -E 's/[0-9]+$//')
	part=$(echo "$src" | sed -E 's/.*[^0-9]([0-9]+)$/\1/')
fi

echo "ciri-grow-rootfs: expanding partition $part on $disk ($src)"
if growpart "$disk" "$part"; then
	resize2fs "$src"
fi
systemctl disable ciri-grow-rootfs.service || true
EOF
chmod 755 "$MNT/usr/local/sbin/ciri-grow-rootfs"

cat > "$MNT/etc/systemd/system/ciri-grow-rootfs.service" <<'EOF'
[Unit]
Description=Grow Ciri root filesystem to fill USB drive on first boot
DefaultDependencies=no
After=local-fs.target
Before=shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ciri-grow-rootfs

[Install]
WantedBy=multi-user.target
EOF
run_chroot systemctl enable ciri-grow-rootfs.service

# Install on-device kernel repack helper for future initramfs/kernel updates
cat > "$MNT/usr/local/sbin/ciri-update-kpart" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

KREL="${1:-$(uname -r)}"
VMLINUZ="/boot/vmlinuz-$KREL"
INITRD="/boot/initrd.img-$KREL"
DTB_DIR="/usr/lib/linux-image-$KREL/mediatek"
KEYBLOCK="/usr/share/vboot/devkeys/kernel.keyblock"
SIGNPRIV="/usr/share/vboot/devkeys/kernel_data_key.vbprivk"

[[ -f "$VMLINUZ" ]] || { echo "Missing $VMLINUZ" >&2; exit 1; }
[[ -f "$INITRD" ]] || { echo "Missing $INITRD" >&2; exit 1; }
shopt -s nullglob
DTBS=("$DTB_DIR"/mt8188-geralt-ciri-sku*.dtb)
shopt -u nullglob
[[ "${#DTBS[@]}" -gt 0 ]] || { echo "No Ciri DTBs found in $DTB_DIR" >&2; exit 1; }

KERN_GUID=$(tr ' ' '\n' < /proc/cmdline | sed -n 's/^kern_guid=//p' | head -n 1)
if [[ -z "$KERN_GUID" ]]; then
	echo "Could not determine kern_guid from /proc/cmdline; pass target partition as \$2." >&2
	exit 1
fi
TARGET="${2:-$(blkid -t PARTUUID="$KERN_GUID" -o device | head -n 1)}"
[[ -b "$TARGET" ]] || { echo "Kernel partition not found for PARTUUID=$KERN_GUID" >&2; exit 1; }

ROOT_UUID=$(findmnt -n -o UUID /)
[[ -n "$ROOT_UUID" ]] || { echo "Could not determine root filesystem UUID." >&2; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

lz4 -z -9 -f "$VMLINUZ" "$TMP/Image.lz4"
dtb_args=()
for dtb in "${DTBS[@]}"; do
	dtb_args+=(-b "$dtb")
done

mkimage -f auto -A arm64 -T kernel -O linux -C lz4 \
	-n "Debian Ciri ($KREL)" \
	-i "$INITRD" \
	"${dtb_args[@]}" \
	-d "$TMP/Image.lz4" \
	"$TMP/depthcharge.fit"

for node in $(fdtget -l "$TMP/depthcharge.fit" /images); do
	if [[ "$(fdtget "$TMP/depthcharge.fit" "/images/$node" type 2>/dev/null || true)" == "kernel" ]]; then
		fdtput -t s "$TMP/depthcharge.fit" "/images/$node" type kernel_noload
	fi
done
if [[ "${#DTBS[@]}" -gt 1 ]]; then
	fdtput -d "$TMP/depthcharge.fit" /configurations default
fi

printf 'kern_guid=%%U root=UUID=%s rootwait rw\n' "$ROOT_UUID" > "$TMP/cmdline.txt"
dd if=/dev/zero of="$TMP/empty.bin" bs=512 count=1 status=none

futility vbutil_kernel \
	--pack "$TMP/vmlinuz.kpart" \
	--version 1 \
	--arch aarch64 \
	--vmlinuz "$TMP/depthcharge.fit" \
	--config "$TMP/cmdline.txt" \
	--bootloader "$TMP/empty.bin" \
	--keyblock "$KEYBLOCK" \
	--signprivate "$SIGNPRIV"

futility vbutil_kernel --verify "$TMP/vmlinuz.kpart"
echo "Flashing $TMP/vmlinuz.kpart to $TARGET ..."
dd if="$TMP/vmlinuz.kpart" of="$TARGET" bs=4M conv=fsync
echo "Done. Reboot to use the updated kernel/initramfs."
EOF
chmod 755 "$MNT/usr/local/sbin/ciri-update-kpart"

# Clean APT cache and temporary chroot files
run_chroot apt-get clean
rm -rf "$MNT/var/lib/apt/lists/"*
rm -f "$MNT/usr/sbin/policy-rc.d"
rm -f "$MNT/etc/resolv.conf"
ln -s /run/NetworkManager/resolv.conf "$MNT/etc/resolv.conf"

# ---------------------------------------------------------------------------
# Phase 6: Pack multi-SKU Depthcharge FIT image & write to KERN-A
# ---------------------------------------------------------------------------
log "Phase 6: Packing multi-SKU Depthcharge FIT image and signing for ChromeOS"
FIT_DIR="$WORKDIR/fit"
rm -rf "$FIT_DIR"
mkdir -p "$FIT_DIR"

lz4 -z -9 -f "$KOUT/Image" "$FIT_DIR/Image.lz4"
dtb_args=()
for dtb in "${DTB_LIST[@]}"; do
	dtb_args+=(-b "$dtb")
done

mkimage -f auto -A arm64 -T kernel -O linux -C lz4 \
	-n "Debian $SUITE Ciri ($KREL)" \
	-i "$MNT/boot/initrd.img-$KREL" \
	"${dtb_args[@]}" \
	-d "$FIT_DIR/Image.lz4" \
	"$FIT_DIR/depthcharge.fit"

# Depthcharge expects type = "kernel_noload" on arm64 FIT kernel subimages
for node in $(fdtget -l "$FIT_DIR/depthcharge.fit" /images); do
	if [[ "$(fdtget "$FIT_DIR/depthcharge.fit" "/images/$node" type 2>/dev/null || true)" == "kernel" ]]; then
		fdtput -t s "$FIT_DIR/depthcharge.fit" "/images/$node" type kernel_noload
	fi
done

# Delete default configuration when bundling multiple SKUs so Depthcharge
# strictly selects the configuration matching the board's compatible string
if [[ "${#DTB_LIST[@]}" -gt 1 ]]; then
	fdtput -d "$FIT_DIR/depthcharge.fit" /configurations default
fi

# Use root=UUID=... (not PARTUUID=%U/PARTNROFF=1, which initramfs-tools blkid cannot parse)
printf 'kern_guid=%%U root=UUID=%s rootwait rw\n' "$ROOT_UUID" > "$FIT_DIR/cmdline.txt"
dd if=/dev/zero of="$FIT_DIR/empty.bin" bs=512 count=1 status=none

futility vbutil_kernel \
	--pack "$FIT_DIR/vmlinuz.kpart" \
	--version 1 \
	--arch aarch64 \
	--vmlinuz "$FIT_DIR/depthcharge.fit" \
	--config "$FIT_DIR/cmdline.txt" \
	--bootloader "$FIT_DIR/empty.bin" \
	--keyblock "$VBOOT_KEYBLOCK" \
	--signprivate "$VBOOT_SIGNPRIVATE"

futility vbutil_kernel --verify "$FIT_DIR/vmlinuz.kpart"

kpart_bytes=$(stat -c %s "$FIT_DIR/vmlinuz.kpart")
kern_max_bytes=$((KERN_SECTORS * SECTOR_SIZE))
if [[ "$kpart_bytes" -gt "$kern_max_bytes" ]]; then
	die "Signed kernel image ($kpart_bytes bytes) exceeds KERN-A partition size ($kern_max_bytes bytes)."
fi
log "Signed vmlinuz.kpart size: $((kpart_bytes / 1024 / 1024)) MiB / $((kern_max_bytes / 1024 / 1024)) MiB"

dd if="$FIT_DIR/vmlinuz.kpart" of="${LOOP_DEV}p1" bs=4M conv=fsync

# Cleanly unmount before running final filesystem and GPT checks
if [[ "$COPIED_QEMU" -eq 1 && -e "$MNT/usr/bin/qemu-aarch64-static" ]]; then
	rm -f "$MNT/usr/bin/qemu-aarch64-static"
	COPIED_QEMU=0
fi
for sub in run sys proc dev/pts dev; do
	mountpoint -q "$MNT/$sub" && umount "$MNT/$sub"
done
sync
umount "$MNT"
rmdir "$MNT"
MNT=""

e2fsck -f -p "${LOOP_DEV}p2" || true
losetup -d "$LOOP_DEV"
LOOP_DEV=""

cgpt show "$TMP_IMG"
mv "$TMP_IMG" "$OUTPUT"
TMP_IMG=""

log "Image created successfully: $OUTPUT"
cat <<EOF

Next steps to boot on Ciri (ChromeOS Developer Mode):
  1. Write the image to a USB drive (DOUBLE-CHECK the target device!):
       sudo dd if='$OUTPUT' of=/dev/sdX bs=4M status=progress oflag=sync
  2. Enter ChromeOS Developer Mode & boot from USB:
       a. Hold Power + Vol+ + Vol- for several seconds, then release after the ChromeOS welcome screen flashes and the screen goes black.
       b. In recovery, select "Enable Developer Mode".
       c. Select "Boot from internal disk".
       d. Wait ~5 minutes for Developer Mode preparation to complete.
       e. Select "Boot from internal disk" again.
       f. On the ChromeOS welcome screen, select "Enable debugging features" and choose "Proceed".
       g. Select "Boot from internal disk" again, set a root password or leave it empty, and press "Enable".
       h. Reboot with the flashed USB drive inserted and select "Boot from external disk".

Default login credentials:
  Username: $USERNAME
  Password: $PASSWORD
  (Root account is locked; use sudo. Root partition auto-expands on first boot.)
EOF
