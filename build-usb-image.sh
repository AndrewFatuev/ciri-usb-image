#!/usr/bin/env bash
# Build a bootable USB disk image for Google Ciri / Lenovo Chromebook Duet Gen 9
# (MediaTek MT8188, arm64) running Debian trixie with minimal GNOME (gnome-core),
# targeting stock ChromeOS firmware in Developer Mode (Depthcharge USB boot).
#
# Intended to run on an amd64 Fedora host.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

BUILD_TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
OUTPUT_EXPLICIT=0
if [[ -n "${OUTPUT:-}" ]]; then
	OUTPUT_EXPLICIT=1
fi
DEFAULT_OUTPUT="$SCRIPT_DIR/dist/ciri-debian-trixie-gnome-${BUILD_TIMESTAMP}.img"
OUTPUT="${OUTPUT:-$DEFAULT_OUTPUT}"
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
LUKS=0
LUKS_PASSWORD="${LUKS_PASSWORD:-}"
LUKS_PASSWORD_CLI=0
LUKS_PASSWORD_FILE=""
LUKS_MAPPER="cryptroot"
LUKS_UUID=""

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
	cryptsetup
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
LUKS_HOST_MAPPER=""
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
  --luks                  Encrypt the root partition with LUKS2
  --luks-password PASS    LUKS2 passphrase (implies --luks; env: LUKS_PASSWORD)
  --luks-password-file P  Read LUKS2 passphrase from first line of file P (implies --luks)
  --jobs N                Parallel build jobs for kernel compile (default: $JOBS)
  --install-deps          Install missing Fedora host dependencies via dnf
  -h, --help              Show this help message and exit

Example:
  sudo $0 --install-deps
  sudo $0 --luks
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
	if [[ -n "$LUKS_HOST_MAPPER" && -e "/dev/mapper/$LUKS_HOST_MAPPER" ]]; then
		udevadm settle 2>/dev/null || true
		cryptsetup close "$LUKS_HOST_MAPPER" 2>/dev/null || true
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
	if [[ "$LUKS" -eq 1 ]] && ! command -v cryptsetup >/dev/null 2>&1; then
		missing_tools+=("cryptsetup")
	fi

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
	if [[ "$LUKS" -eq 1 ]]; then
		command -v cryptsetup >/dev/null 2>&1 || die "Required tool 'cryptsetup' is still missing."
	fi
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
			OUTPUT="$2"; OUTPUT_EXPLICIT=1; shift 2 ;;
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
		--luks)
			LUKS=1; shift ;;
		--luks-password)
			[[ $# -ge 2 ]] || die "--luks-password requires a value"
			LUKS=1; LUKS_PASSWORD="$2"; LUKS_PASSWORD_CLI=1; shift 2 ;;
		--luks-password-file)
			[[ $# -ge 2 ]] || die "--luks-password-file requires a path"
			LUKS=1; LUKS_PASSWORD_FILE="$2"; shift 2 ;;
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

if [[ "$LUKS_PASSWORD_CLI" -eq 1 && -n "$LUKS_PASSWORD_FILE" ]]; then
	die "Specify only one of --luks-password or --luks-password-file."
fi

if [[ "$OUTPUT_EXPLICIT" -eq 0 ]]; then
	if [[ "$LUKS" -eq 1 ]]; then
		OUTPUT="$SCRIPT_DIR/dist/ciri-debian-trixie-gnome-luks-${BUILD_TIMESTAMP}.img"
	else
		OUTPUT="$DEFAULT_OUTPUT"
	fi
fi

if [[ "$LUKS" -eq 1 ]]; then
	if [[ -n "$LUKS_PASSWORD_FILE" ]]; then
		[[ -r "$LUKS_PASSWORD_FILE" ]] || die "LUKS password file not readable: $LUKS_PASSWORD_FILE"
		IFS= read -r LUKS_PASSWORD < "$LUKS_PASSWORD_FILE" || [[ -n "$LUKS_PASSWORD" ]]
	elif [[ -z "$LUKS_PASSWORD" ]]; then
		if [[ -t 0 ]]; then
			read -r -s -p "Enter LUKS2 passphrase for root partition: " LUKS_PASSWORD
			printf '\n'
			read -r -s -p "Verify LUKS2 passphrase: " luks_password_confirm
			printf '\n'
			if [[ "$LUKS_PASSWORD" != "$luks_password_confirm" ]]; then
				unset luks_password_confirm
				die "LUKS2 passphrases do not match."
			fi
			unset luks_password_confirm
		else
			die "LUKS2 enabled (--luks) without a passphrase and stdin is not a TTY. Use --luks-password, --luks-password-file, or set LUKS_PASSWORD."
		fi
	fi
	[[ -n "$LUKS_PASSWORD" ]] || die "LUKS2 passphrase must not be empty."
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

if [[ "$LUKS" -eq 1 ]]; then
	[[ -r "$KOUT/config" ]] || die "Kernel config missing at $KOUT/config; cannot verify LUKS/dm-crypt support."
	missing_kcfg=()
	for opt in CONFIG_BLK_DEV_DM CONFIG_DM_CRYPT CONFIG_CRYPTO_XTS; do
		if ! grep -qE "^${opt}=[ym]$" "$KOUT/config"; then
			missing_kcfg+=("$opt")
		fi
	done
	if [[ "${#missing_kcfg[@]}" -gt 0 ]]; then
		die "Cached kernel at $KOUT lacks required LUKS options (${missing_kcfg[*]}). Rebuild the kernel without --skip-kernel-build."
	fi
fi

if [[ "$SKIP_KERNEL_BUILD" -eq 1 && -r "$KOUT/config" ]]; then
	missing_cf_kcfg=()
	for opt in CONFIG_VSOCKETS CONFIG_VHOST_VSOCK CONFIG_VHOST_NET CONFIG_NF_TABLES CONFIG_NFT_NAT CONFIG_NFT_MASQ CONFIG_UCLAMP_TASK CONFIG_UCLAMP_TASK_GROUP; do
		if ! grep -qE "^${opt}=[ym]$" "$KOUT/config"; then
			missing_cf_kcfg+=("$opt")
		fi
	done
	if [[ "${#missing_cf_kcfg[@]}" -gt 0 ]]; then
		warn "Cached kernel at $KOUT lacks Cuttlefish/Ika options (${missing_cf_kcfg[*]}). Rebuild without --skip-kernel-build to enable Cuttlefish/Ika support."
	fi
fi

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
if [[ "$LUKS" -eq 1 ]]; then
	LUKS_UUID=$(uuidgen)
	LUKS_HOST_MAPPER="ciri-crypt-$$"
	log "Formatting ${LOOP_DEV}p2 as LUKS2 (UUID=$LUKS_UUID)"
	printf '%s' "$LUKS_PASSWORD" | cryptsetup luksFormat \
		--type luks2 \
		--uuid "$LUKS_UUID" \
		--label ciri-luks \
		--cipher aes-xts-plain64 \
		--key-size 512 \
		--hash sha256 \
		--pbkdf argon2id \
		--pbkdf-memory 262144 \
		--pbkdf-parallel 4 \
		--pbkdf-force-iterations 4 \
		--batch-mode \
		--key-file - \
		"${LOOP_DEV}p2"
	printf '%s' "$LUKS_PASSWORD" | cryptsetup open \
		--type luks2 \
		--key-file - \
		"${LOOP_DEV}p2" \
		"$LUKS_HOST_MAPPER"
	LUKS_PASSWORD=""
	ROOT_DEV="/dev/mapper/$LUKS_HOST_MAPPER"
else
	ROOT_DEV="${LOOP_DEV}p2"
fi

mkfs.ext4 -F -L ciri-root -U "$ROOT_UUID" "$ROOT_DEV"

MNT=$(mktemp -d -p "$WORKDIR/tmp" ciri-rootfs.XXXXXX)
mount "$ROOT_DEV" "$MNT"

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

if [[ "$LUKS" -eq 1 ]]; then
	cat > "$MNT/etc/fstab" <<EOF
# <file system>                         <mount point> <type> <options>          <dump> <pass>
/dev/mapper/$LUKS_MAPPER                /             ext4   defaults,noatime   0      1
EOF
else
	cat > "$MNT/etc/fstab" <<EOF
# <file system>                         <mount point> <type> <options>          <dump> <pass>
UUID=$ROOT_UUID                         /             ext4   defaults,noatime   0      1
EOF
fi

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
	cryptsetup \
	cryptsetup-initramfs \
	dmsetup \
	clevis \
	clevis-luks \
	clevis-tpm2 \
	clevis-initramfs \
	tpm2-tools \
	zstd \
	lz4 \
	kmod \
	udev \
	parted \
	e2fsprogs \
	cloud-guest-utils \
	util-linux \
	rsync \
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

# depthcharge-tools is intentionally omitted: Debian trixie lacks a board
# profile for google,ciri / mt8188-geralt, and its post-update.d hook fails
# on every update-initramfs run. Use /usr/local/sbin/ciri-update-kpart instead.

if [[ "$LUKS" -eq 1 ]]; then
	log "Configuring /etc/crypttab and cryptsetup-initramfs"
	cat > "$MNT/etc/crypttab" <<EOF
# <target name> <source device>                         <key file> <options>
$LUKS_MAPPER    UUID=$LUKS_UUID                         none       luks,discard,initramfs
EOF
	mkdir -p "$MNT/etc/cryptsetup-initramfs"
	conf_hook="$MNT/etc/cryptsetup-initramfs/conf-hook"
	if [[ -f "$conf_hook" ]] && grep -qE '^#?CRYPTSETUP=' "$conf_hook"; then
		sed -i -E 's/^#?CRYPTSETUP=.*/CRYPTSETUP=y/' "$conf_hook"
	else
		printf '\nCRYPTSETUP=y\n' >> "$conf_hook"
	fi
fi

# Always install Clevis TPM2 helpers and hooks so an unencrypted USB image
# can still migrate directly to a LUKS2-encrypted eMMC via ciri-install-emmc --luks.
log "Installing Clevis TPM2 helpers and initramfs hooks"
mkdir -p "$MNT/etc/initramfs-tools/conf.d" "$MNT/etc/initramfs-tools/hooks"
cat > "$MNT/etc/initramfs-tools/conf.d/clevis-no-net.conf" <<'EOF'
# Offline TPM2 unlock only; prevent clevis-initramfs from waiting on DHCP/networking.
IP=off
EOF

mkdir -p "$MNT/usr/local/bin"
cat > "$MNT/usr/local/bin/clevis-pin-tpm2" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# Custom Clevis TPM2 pin wrapper supporting ChromeOS Cr50/Ti50 persistent SRK
# handles (e.g. 0x81000000) when ChromeOS owns the TPM owner hierarchy, while
# falling back cleanly to the standard owner hierarchy on unowned TPMs.

TMP=""
cleanup() {
	local rc=$?
	set +e
	if command -v tpm2_flushcontext >/dev/null 2>&1; then
		tpm2_flushcontext -t >/dev/null 2>&1 || true
	fi
	if [[ -n "$TMP" && -d "$TMP" ]]; then
		rm -rf "$TMP"
	fi
	exit "$rc"
}
trap cleanup EXIT

ensure_tcti() {
	if [[ -n "${TPM2TOOLS_TCTI:-}" ]]; then
		return 0
	fi
	local dev
	for dev in /dev/tpmrm?; do
		if [[ -e "$dev" ]]; then
			if [[ ! -r "$dev" || ! -w "$dev" ]]; then
				echo "The $dev device must be readable and writable!" >&2
				exit 1
			fi
			export TPM2TOOLS_TCTI="device:$dev"
			return 0
		fi
	done
	echo "A TPM2 device with the in-kernel resource manager (/dev/tpmrm*) is needed!" >&2
	exit 1
}

validate_safe_token() {
	local name="$1" val="$2"
	if [[ ! "$val" =~ ^[a-zA-Z0-9_,:-]+$ ]]; then
		echo "Invalid TPM2 config value for '$name': $val" >&2
		exit 1
	fi
}

validate_handle() {
	local val="$1"
	if [[ ! "$val" =~ ^0x[0-9a-fA-F]+$ ]]; then
		echo "Invalid TPM2 persistent handle: $val" >&2
		exit 1
	fi
}

cmd_encrypt() {
	if [[ $# -eq 1 && "$1" == "--summary" ]]; then
		echo "Encrypts using a TPM2.0 chip (supports persistent SRK handles)"
		exit 0
	fi
	if [[ -t 0 ]]; then
		echo "Usage: clevis encrypt tpm2 CONFIG < PLAINTEXT > JWE" >&2
		exit 2
	fi

	local cfg="${*:-}"
	[[ -n "$cfg" ]] || cfg='{}'
	ensure_tcti

	local hash key pcr_bank pcr_ids srk_handle
	hash=$(jose fmt -j- -Og hash -Su- <<< "$cfg" 2>/dev/null || printf 'sha256')
	key=$(jose fmt -j- -Og key -Su- <<< "$cfg" 2>/dev/null || printf 'ecc')
	pcr_bank=$(jose fmt -j- -Og pcr_bank -Su- <<< "$cfg" 2>/dev/null || printf 'sha256')
	pcr_ids=$(jose fmt -j- -Og pcr_ids -Su- <<< "$cfg" 2>/dev/null || true)
	srk_handle=$(jose fmt -j- -Og srk_handle -Su- <<< "$cfg" 2>/dev/null || true)

	validate_safe_token hash "$hash"
	validate_safe_token key "$key"
	validate_safe_token pcr_bank "$pcr_bank"
	[[ -z "$pcr_ids" ]] || validate_safe_token pcr_ids "$pcr_ids"
	[[ -z "$srk_handle" ]] || validate_handle "$srk_handle"

	TMP=$(mktemp -d "${TMPDIR:-/tmp}/clevis-tpm2.XXXXXX")

	local jwk
	jwk=$(jose jwk gen -i '{"alg":"A256GCM"}')
	printf '%s' "$jwk" > "$TMP/jwk.json"

	local -a create_args
	if [[ -n "$pcr_ids" ]]; then
		tpm2_createpolicy -Q --policy-pcr -l "${pcr_bank}:${pcr_ids}" -L "$TMP/jwk.policy"
		create_args=(-L "$TMP/jwk.policy" -a "fixedtpm|fixedparent|adminwithpolicy")
	else
		create_args=(-a "fixedtpm|fixedparent|userwithauth")
	fi

	local sealed=0
	if [[ -n "$srk_handle" ]]; then
		if printf '%s' "$jwk" | tpm2_create -Q -C "$srk_handle" "${create_args[@]}" -i - -u "$TMP/jwk.pub" -r "$TMP/jwk.priv"; then
			sealed=1
		else
			echo "ERROR: Failed to seal key under persistent SRK handle $srk_handle." >&2
			exit 1
		fi
		tpm2_flushcontext -t >/dev/null 2>&1 || true
	else
		if tpm2_createprimary -Q -C o -g "$hash" -G "$key" -c "$TMP/primary.context" 2>/dev/null; then
			tpm2_flushcontext -t >/dev/null 2>&1 || true
			if printf '%s' "$jwk" | tpm2_create -Q -C "$TMP/primary.context" "${create_args[@]}" -i - -u "$TMP/jwk.pub" -r "$TMP/jwk.priv"; then
				sealed=1
			fi
			tpm2_flushcontext -t >/dev/null 2>&1 || true
		fi

		if [[ "$sealed" -eq 0 ]]; then
			local -a raw_handles candidates
			mapfile -t raw_handles < <(
				tpm2_getcap handles-persistent 2>/dev/null | \
					awk '{for (i = 1; i <= NF; i++) if ($i ~ /^0x[0-9a-fA-F]+$/) print $i}'
			)
			candidates=()
			local pref h seen existing
			for pref in 0x81000000 0x81000001; do
				for h in "${raw_handles[@]:-}"; do
					if [[ "${h,,}" == "${pref,,}" ]]; then
						candidates+=("$h")
						break
					fi
				done
			done
			for h in "${raw_handles[@]:-}"; do
				[[ -n "$h" ]] || continue
				seen=0
				for existing in "${candidates[@]:-}"; do
					if [[ "${existing,,}" == "${h,,}" ]]; then
						seen=1
						break
					fi
				done
				[[ "$seen" -eq 0 ]] && candidates+=("$h")
			done

			for h in "${candidates[@]:-}"; do
				[[ -n "$h" ]] || continue
				if printf '%s' "$jwk" | tpm2_create -Q -C "$h" "${create_args[@]}" -i - -u "$TMP/jwk.pub" -r "$TMP/jwk.priv" 2>/dev/null; then
					srk_handle="$h"
					sealed=1
					tpm2_flushcontext -t >/dev/null 2>&1 || true
					break
				fi
				tpm2_flushcontext -t >/dev/null 2>&1 || true
			done
		fi
	fi

	if [[ "$sealed" -eq 0 ]]; then
		echo "ERROR: Could not seal TPM2 key using owner hierarchy or any persistent SRK handle." >&2
		exit 1
	fi

	local jwk_pub jwk_priv tpm2_fields
	jwk_pub=$(jose b64 enc -I "$TMP/jwk.pub" | tr -d '\n')
	jwk_priv=$(jose b64 enc -I "$TMP/jwk.priv" | tr -d '\n')

	tpm2_fields="\"hash\":\"$hash\",\"key\":\"$key\",\"jwk_pub\":\"$jwk_pub\",\"jwk_priv\":\"$jwk_priv\""
	if [[ -n "$pcr_ids" ]]; then
		tpm2_fields+=",\"pcr_bank\":\"$pcr_bank\",\"pcr_ids\":\"$pcr_ids\""
	fi
	if [[ -n "$srk_handle" ]]; then
		tpm2_fields+=",\"srk_handle\":\"$srk_handle\""
	fi

	printf '{"protected":{"alg":"dir","enc":"A256GCM","clevis":{"pin":"tpm2","tpm2":{%s}}}}' "$tpm2_fields" > "$TMP/jwe.tmpl"
	jose jwe enc -i "$TMP/jwe.tmpl" -k "$TMP/jwk.json" -I- -c
}

cmd_decrypt() {
	if [[ $# -eq 1 && "$1" == "--summary" ]]; then
		exit 2
	fi
	if [[ -t 0 ]]; then
		echo "Usage: clevis decrypt tpm2 < JWE > PLAINTEXT" >&2
		exit 2
	fi

	ensure_tcti

	local hdr jhd hash key jwk_pub jwk_priv pcr_ids pcr_bank srk_handle pcr_spec
	IFS= read -r -d . hdr

	jhd=$(jose b64 dec -i- <<< "$hdr") || {
		echo "Error decoding JWE protected header!" >&2
		exit 1
	}

	if [[ "$(jose fmt -j- -Og clevis -g pin -u- <<< "$jhd")" != "tpm2" ]]; then
		echo "JWE pin mismatch!" >&2
		exit 1
	fi

	hash=$(jose fmt -j- -Og clevis -g tpm2 -g hash -Su- <<< "$jhd")
	key=$(jose fmt -j- -Og clevis -g tpm2 -g key -Su- <<< "$jhd")
	jwk_pub=$(jose fmt -j- -Og clevis -g tpm2 -g jwk_pub -Su- <<< "$jhd")
	jwk_priv=$(jose fmt -j- -Og clevis -g tpm2 -g jwk_priv -Su- <<< "$jhd")
	pcr_ids=$(jose fmt -j- -Og clevis -g tpm2 -g pcr_ids -Su- <<< "$jhd" 2>/dev/null || true)
	srk_handle=$(jose fmt -j- -Og clevis -g tpm2 -g srk_handle -Su- <<< "$jhd" 2>/dev/null || true)

	pcr_spec=""
	if [[ -n "$pcr_ids" ]]; then
		pcr_bank=$(jose fmt -j- -Og clevis -g tpm2 -g pcr_bank -Su- <<< "$jhd")
		pcr_spec="${pcr_bank}:${pcr_ids}"
	fi
	[[ -z "$srk_handle" ]] || validate_handle "$srk_handle"

	TMP=$(mktemp -d "${TMPDIR:-/tmp}/clevis-tpm2.XXXXXX")
	jose b64 dec -i- -O "$TMP/jwk.pub" <<< "$jwk_pub"
	jose b64 dec -i- -O "$TMP/jwk.priv" <<< "$jwk_priv"

	local parent
	if [[ -n "$srk_handle" ]]; then
		parent="$srk_handle"
	else
		tpm2_createprimary -Q -C o -g "$hash" -G "$key" -c "$TMP/primary.context"
		tpm2_flushcontext -t >/dev/null 2>&1 || true
		parent="$TMP/primary.context"
	fi

	tpm2_load -Q -C "$parent" -u "$TMP/jwk.pub" -r "$TMP/jwk.priv" -c "$TMP/load.context"
	tpm2_flushcontext -t >/dev/null 2>&1 || true

	local jwk
	if [[ -n "$pcr_spec" ]]; then
		jwk=$(tpm2_unseal -c "$TMP/load.context" -p "pcr:$pcr_spec")
	else
		jwk=$(tpm2_unseal -c "$TMP/load.context")
	fi
	tpm2_flushcontext -t >/dev/null 2>&1 || true

	(printf '%s%s.' "$jwk" "$hdr"; /bin/cat) | jose jwe dec -k- -i-
}

mode="${1:-}"
shift || true
case "$mode" in
	encrypt)
		cmd_encrypt "$@" ;;
	decrypt)
		cmd_decrypt "$@" ;;
	*)
		echo "Usage: clevis-pin-tpm2 {encrypt|decrypt} [ARGS...]" >&2
		exit 2 ;;
esac
EOF
chmod 755 "$MNT/usr/local/bin/clevis-pin-tpm2"

cat > "$MNT/etc/initramfs-tools/hooks/ciri-tpm2-tcti" <<'EOF'
#!/bin/sh
# Ensure the dlopen'd TPM2 device TCTI library and custom Clevis TPM2 pin
# wrapper (persistent SRK handle support) are included in initramfs.
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in prereqs) prereqs; exit 0;; esac

. /usr/share/initramfs-tools/hook-functions

for lib in /usr/lib/*/libtss2-tcti-device.so* /lib/*/libtss2-tcti-device.so*; do
	[ -e "$lib" ] && copy_exec "$lib"
done
if [ -x /usr/local/bin/clevis-pin-tpm2 ]; then
	copy_exec /usr/local/bin/clevis-pin-tpm2 /usr/bin/clevis-pin-tpm2
fi
exit 0
EOF
chmod 755 "$MNT/etc/initramfs-tools/hooks/ciri-tpm2-tcti"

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
for grp in kvm render; do
	if run_chroot getent group "$grp" >/dev/null 2>&1; then
		run_chroot usermod -aG "$grp" "$USERNAME"
	fi
done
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

if [[ "$LUKS" -eq 1 ]]; then
	cat >> "$MNT/etc/initramfs-tools/modules" <<'EOF'
pwm-mtk-disp
pwm_bl
phy-mtk-mipi-dsi-drv
panel-himax-hx83102
phy-mtk-dp
mtk_dp
mediatek-drm
dm_crypt
xts
aes_ce_blk
algif_skcipher
tpm_tis_i2c_cr50
EOF
fi

log "Generating initramfs for $KREL"
rm -f "$MNT/boot/initrd.img-$KREL"
run_chroot update-initramfs -c -k "$KREL"
initrd_list=$(run_chroot lsinitramfs "/boot/initrd.img-$KREL")
if ! grep -q 'himax_i2chid_1002.bin' <<< "$initrd_list"; then
	die "initramfs is missing himax_i2chid_1002.bin; check the ciri-himax-fw hook."
fi

if [[ "$LUKS" -eq 1 ]]; then
	for req in \
		'sbin/cryptsetup' \
		'mediatek-drm\.ko' \
		'panel-himax-hx83102\.ko' \
		'pwm-mtk-disp\.ko' \
		'pwm_bl\.ko' \
		'phy-mtk-mipi-dsi-drv\.ko' \
		'phy-mtk-dp\.ko' \
		'mtk_dp\.ko' \
		'clevis-decrypt-tpm2' \
		'clevis-pin-tpm2' \
		'tpm2_unseal' \
		'libtss2-tcti-device\.so'; do
		if ! grep -qE "$req" <<< "$initrd_list"; then
			die "initramfs is missing '$req' required for LUKS2/Clevis TPM2 unlock on Ciri."
		fi
	done

	rm -rf "$MNT/tmp/initrd-check"
	run_chroot unmkinitramfs "/boot/initrd.img-$KREL" /tmp/initrd-check
	crypttab_in_initrd=$(find "$MNT/tmp/initrd-check" -path '*/cryptroot/crypttab' -type f | head -n 1 || true)
	if [[ -z "$crypttab_in_initrd" ]]; then
		rm -rf "$MNT/tmp/initrd-check"
		die "initramfs is missing cryptroot/crypttab."
	fi
	if ! grep -q "$LUKS_MAPPER" "$crypttab_in_initrd" || ! grep -q "UUID=$LUKS_UUID" "$crypttab_in_initrd"; then
		cat "$crypttab_in_initrd" >&2
		rm -rf "$MNT/tmp/initrd-check"
		die "initramfs cryptroot/crypttab does not contain expected entry for $LUKS_MAPPER / UUID=$LUKS_UUID."
	fi
	rm -rf "$MNT/tmp/initrd-check"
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

crypt_name=""
dev_type=$(lsblk -no TYPE "$src" 2>/dev/null | head -n 1 || true)
if [ "$dev_type" = "crypt" ]; then
	crypt_name=$(basename "$src")
	part_dev=$(cryptsetup status "$crypt_name" | awk '$1 == "device:" {print $2; exit}')
	if [ -z "$part_dev" ] || [ ! -b "$part_dev" ]; then
		echo "ciri-grow-rootfs: could not resolve backing device for $src" >&2
		exit 1
	fi
else
	part_dev="$src"
fi

if echo "$part_dev" | grep -qE 'p[0-9]+$'; then
	disk=$(echo "$part_dev" | sed -E 's/p[0-9]+$//')
	part=$(echo "$part_dev" | sed -E 's/.*p([0-9]+)$/\1/')
else
	disk=$(echo "$part_dev" | sed -E 's/[0-9]+$//')
	part=$(echo "$part_dev" | sed -E 's/.*[^0-9]([0-9]+)$/\1/')
fi

echo "ciri-grow-rootfs: expanding partition $part on $disk ($part_dev)"
grow_rc=0
growpart "$disk" "$part" || grow_rc=$?
if [ "$grow_rc" -ge 2 ]; then
	exit "$grow_rc"
fi

if [ -n "$crypt_name" ]; then
	part_sectors=$(blockdev --getsz "$part_dev")
	dm_sectors=$(blockdev --getsz "$src")
	luks_offset=$(cryptsetup status "$crypt_name" | awk '$1 == "offset:" {print $2; exit}')
	if [ -z "$luks_offset" ]; then
		luks_offset=32768
	fi
	target_sectors=$((part_sectors - luks_offset))
	if [ "$dm_sectors" -lt "$target_sectors" ]; then
		echo "ciri-grow-rootfs: resizing LUKS mapping $crypt_name"
		cryptsetup resize --batch-mode "$crypt_name" </dev/null || true
		dm_sectors=$(blockdev --getsz "$src")
		if [ "$dm_sectors" -lt "$target_sectors" ]; then
			echo "ciri-grow-rootfs: partition expanded; LUKS/ext4 expansion will complete automatically on next boot."
			exit 0
		fi
	fi
	resize2fs "$src"
elif [ "$grow_rc" -eq 0 ]; then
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

ROOT_SRC=$(findmnt -n -o SOURCE /)
ROOT_TYPE=$(lsblk -no TYPE "$ROOT_SRC" 2>/dev/null | head -n 1 || true)
if [[ "$ROOT_TYPE" == "crypt" ]]; then
	ROOT_ARG="root=$ROOT_SRC"
	EXTRA_CMDLINE=" console=tty1"
else
	ROOT_UUID=$(findmnt -n -o UUID /)
	[[ -n "$ROOT_UUID" ]] || { echo "Could not determine root filesystem UUID." >&2; exit 1; }
	ROOT_ARG="root=UUID=$ROOT_UUID"
	EXTRA_CMDLINE=""
fi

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

printf 'kern_guid=%%U %s rootwait rw%s\n' "$ROOT_ARG" "$EXTRA_CMDLINE" > "$TMP/cmdline.txt"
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

# Install TPM2 Clevis enrollment helper on all images (used on LUKS2 roots)
cat > "$MNT/usr/local/sbin/ciri-enroll-tpm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

PCRS="0,1"
SRK_HANDLE=""
FORCE=0
MODE="enroll"

usage() {
	cat <<USAGE
Usage: sudo $0 [OPTIONS]

Enroll, inspect, or remove a Clevis TPM2 auto-unlock binding on the
LUKS2-encrypted root partition of this Ciri device.

Options:
  --pcrs LIST          Comma-separated SHA-256 PCR IDs to bind (default: 0,1)
  --no-pcrs            Do not bind to any PCRs
  --srk-handle HANDLE  Use a specific persistent SRK handle (e.g. 0x81000000)
                       instead of auto-detecting
  --force              Replace any existing tpm2 Clevis binding
  --status             Show TPM2 device, persistent handles, PCR 0/1 values,
                       and Clevis LUKS bindings
  --unbind             Remove all existing tpm2 Clevis bindings and update KERN-A
  -h, --help           Show this help message and exit
USAGE
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--pcrs)
			[[ $# -ge 2 ]] || { echo "--pcrs requires a comma-separated list" >&2; exit 1; }
			PCRS="$2"; shift 2 ;;
		--no-pcrs)
			PCRS=""; shift ;;
		--srk-handle)
			[[ $# -ge 2 ]] || { echo "--srk-handle requires a hex handle (e.g. 0x81000000)" >&2; exit 1; }
			SRK_HANDLE="$2"; shift 2 ;;
		--force)
			FORCE=1; shift ;;
		--status)
			MODE="status"; shift ;;
		--unbind)
			MODE="unbind"; shift ;;
		-h|--help)
			usage; exit 0 ;;
		*)
			echo "Unknown option: $1 (try --help)" >&2
			exit 1 ;;
	esac
done

if [[ "${EUID}" -ne 0 ]]; then
	echo "This script must be run as root: sudo $0 $*" >&2
	exit 1
fi

ROOT_SRC=$(findmnt -n -o SOURCE /)
ROOT_TYPE=$(lsblk -no TYPE "$ROOT_SRC" 2>/dev/null | head -n 1 || true)
if [[ "$ROOT_TYPE" != "crypt" ]]; then
	echo "Root filesystem ($ROOT_SRC) is not a LUKS/dm-crypt device." >&2
	exit 1
fi

CRYPT_NAME=$(basename "$ROOT_SRC")
PART_DEV=$(cryptsetup status "$CRYPT_NAME" | awk '$1 == "device:" {print $2; exit}')
if [[ -z "$PART_DEV" || ! -b "$PART_DEV" ]]; then
	echo "Could not resolve backing block device for $ROOT_SRC." >&2
	exit 1
fi

if [[ ! -e /dev/tpmrm0 ]]; then
	modprobe tpm_tis_i2c_cr50 2>/dev/null || true
	sleep 0.5
fi
if [[ ! -e /dev/tpmrm0 ]]; then
	echo "TPM2 resource manager device /dev/tpmrm0 not found." >&2
	echo "Ensure tpm_tis_i2c_cr50 is built in or loaded for this kernel." >&2
	exit 1
fi

get_tpm2_slots() {
	clevis luks list -d "$PART_DEV" 2>/dev/null | awk '$2 == "tpm2" {sub(/:$/, "", $1); print $1}'
}

unbind_all_tpm2() {
	local slots slot
	slots=$(get_tpm2_slots || true)
	if [[ -z "$slots" ]]; then
		echo "No existing tpm2 Clevis bindings found on $PART_DEV."
		return 0
	fi
	for slot in $slots; do
		echo "Removing Clevis tpm2 binding in slot $slot on $PART_DEV..."
		clevis luks unbind -d "$PART_DEV" -s "$slot" -f
	done
}

refresh_boot_image() {
	local krel
	krel=$(uname -r)
	echo "Updating initramfs for $krel..."
	update-initramfs -u -k "$krel"
	echo "Repacking and flashing KERN-A via /usr/local/sbin/ciri-update-kpart..."
	/usr/local/sbin/ciri-update-kpart "$krel"
}

if [[ "$MODE" == "status" ]]; then
	echo "Root mapping: $ROOT_SRC -> $PART_DEV"
	ls -l /dev/tpmrm0
	if command -v tpm2_getcap >/dev/null 2>&1; then
		echo ""
		echo "Persistent TPM2 handles:"
		tpm2_getcap handles-persistent || true
	fi
	if command -v tpm2_pcrread >/dev/null 2>&1; then
		echo ""
		echo "Current SHA-256 PCR 0,1:"
		tpm2_pcrread sha256:0,1 || true
	fi
	echo ""
	echo "Clevis bindings on $PART_DEV:"
	clevis luks list -d "$PART_DEV" || echo "(none)"
	exit 0
fi

if [[ "$MODE" == "unbind" ]]; then
	unbind_all_tpm2
	refresh_boot_image
	echo "Done. Passphrase unlock remains active."
	exit 0
fi

existing_slots=$(get_tpm2_slots || true)
if [[ -n "$existing_slots" ]]; then
	if [[ "$FORCE" -eq 0 ]]; then
		echo "Existing Clevis tpm2 binding(s) found on $PART_DEV:" >&2
		clevis luks list -d "$PART_DEV" >&2
		echo "Run with --unbind to remove or --force to replace." >&2
		exit 1
	fi
	unbind_all_tpm2
fi

cfg_parts=()
if [[ -n "$PCRS" ]]; then
	if [[ ! "$PCRS" =~ ^[0-9]+(,[0-9]+)*$ ]]; then
		echo "Invalid --pcrs value '$PCRS'. Expected comma-separated integers (e.g. 0,1)." >&2
		exit 1
	fi
	cfg_parts+=("\"pcr_bank\":\"sha256\"" "\"pcr_ids\":\"$PCRS\"")
fi
if [[ -n "$SRK_HANDLE" ]]; then
	if [[ ! "$SRK_HANDLE" =~ ^0x[0-9a-fA-F]+$ ]]; then
		echo "Invalid --srk-handle value '$SRK_HANDLE'. Expected hex handle (e.g. 0x81000000)." >&2
		exit 1
	fi
	cfg_parts+=("\"srk_handle\":\"$SRK_HANDLE\"")
fi
if [[ "${#cfg_parts[@]}" -eq 0 ]]; then
	CFG='{}'
else
	IFS=, CFG="{${cfg_parts[*]}}"
	unset IFS
fi

echo "Binding $PART_DEV to TPM2 with config: $CFG"
if ! clevis luks bind -d "$PART_DEV" tpm2 "$CFG"; then
	cat >&2 <<'HINT'

ERROR: Failed to bind LUKS root to TPM2.
The /usr/local/bin/clevis-pin-tpm2 wrapper tried the owner hierarchy and any
persistent SRK handles reported by the TPM. Run 'sudo ciri-enroll-tpm --status'
to inspect /dev/tpmrm0 and persistent handles, or pass '--srk-handle 0x...'
explicitly if needed.
HINT
	exit 1
fi

if [[ -z "$(get_tpm2_slots || true)" ]]; then
	echo "ERROR: clevis luks bind exited cleanly, but no tpm2 binding appears in clevis luks list." >&2
	exit 1
fi

refresh_boot_image
echo "Done. TPM2 auto-unlock is enrolled on $PART_DEV; your recovery passphrase remains active as a fallback."
EOF
chmod 755 "$MNT/usr/local/sbin/ciri-enroll-tpm"

# Install live USB -> internal eMMC migration helper
cat > "$MNT/usr/local/sbin/ciri-install-emmc" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

TARGET="/dev/mmcblk0"
USE_LUKS=""
LUKS_PASSWORD=""
LUKS_PASSWORD_CLI=0
LUKS_PASSWORD_FILE=""
LUKS_MAPPER="cryptroot"
ASSUME_YES=0

# Depthcharge partition geometry (512-byte sectors)
SECTOR_SIZE=512
KERN_START=8192        # 4 MiB offset
KERN_SECTORS=262144    # 128 MiB (within MT8188 Depthcharge 512 MiB limit)
ROOT_START=270336      # Immediately after KERN-A
GPT_TAIL_SECTORS=34

KEYBLOCK="/usr/share/vboot/devkeys/kernel.keyblock"
SIGNPRIV="/usr/share/vboot/devkeys/kernel_data_key.vbprivk"

# Runtime state for cleanup trap
MNT=""
TMP_FIT=""
TARGET_MAPPER=""

log() {
	printf '\n==> %s\n' "$*"
}

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

cleanup() {
	local rc=$?
	set +e
	if [[ -n "$MNT" && -d "$MNT" ]]; then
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
	if [[ -n "$TARGET_MAPPER" && -e "/dev/mapper/$TARGET_MAPPER" ]]; then
		udevadm settle 2>/dev/null || true
		cryptsetup close "$TARGET_MAPPER" 2>/dev/null || true
	fi
	if [[ -n "$TMP_FIT" && -d "$TMP_FIT" ]]; then
		rm -rf "$TMP_FIT"
	fi
	exit "$rc"
}
trap cleanup EXIT

usage() {
	cat <<USAGE
Usage: sudo $0 [OPTIONS]

Migrate the currently running Ciri Debian system from USB to the internal
eMMC (or another target disk) with a fresh ChromeOS Depthcharge GPT layout,
fresh UUIDs, and a newly packed/signed KERN-A partition.

WARNING: Permanently erases ALL data (including ChromeOS) on the target disk!

Options:
  --target DEV              Target whole disk device (default: $TARGET)
  --luks                    Encrypt ROOT-A with LUKS2 (default: match current /)
  --no-luks                 Do not encrypt ROOT-A (default: match current /)
  --luks-password PASS      LUKS2 passphrase (implies --luks)
  --luks-password-file PATH Read LUKS2 passphrase from first line of file (implies --luks)
  --yes                     Skip interactive confirmation prompt
  -h, --help                Show this help message and exit
USAGE
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--target)
			[[ $# -ge 2 ]] || die "--target requires a block device path"
			TARGET="$2"; shift 2 ;;
		--luks)
			[[ "$USE_LUKS" != "0" ]] || die "Specify only one of --luks or --no-luks."
			USE_LUKS=1; shift ;;
		--no-luks)
			[[ "$USE_LUKS" != "1" ]] || die "Specify only one of --luks or --no-luks."
			USE_LUKS=0; shift ;;
		--luks-password)
			[[ $# -ge 2 ]] || die "--luks-password requires a value"
			[[ "$USE_LUKS" != "0" ]] || die "Cannot combine --no-luks with --luks-password."
			USE_LUKS=1; LUKS_PASSWORD="$2"; LUKS_PASSWORD_CLI=1; shift 2 ;;
		--luks-password-file)
			[[ $# -ge 2 ]] || die "--luks-password-file requires a path"
			[[ "$USE_LUKS" != "0" ]] || die "Cannot combine --no-luks with --luks-password-file."
			USE_LUKS=1; LUKS_PASSWORD_FILE="$2"; shift 2 ;;
		--yes)
			ASSUME_YES=1; shift ;;
		-h|--help)
			usage; exit 0 ;;
		*)
			die "Unknown option: $1 (try --help)" ;;
	esac
done

if [[ "${EUID}" -ne 0 ]]; then
	die "This script must run as root: sudo $0 $*"
fi

if [[ "$LUKS_PASSWORD_CLI" -eq 1 && -n "$LUKS_PASSWORD_FILE" ]]; then
	die "Specify only one of --luks-password or --luks-password-file."
fi

[[ -b "$TARGET" ]] || die "Target device does not exist or is not a block device: $TARGET"
TARGET_REAL=$(realpath "$TARGET")
[[ "$(lsblk -ndo TYPE "$TARGET_REAL" 2>/dev/null || true)" == "disk" ]] || \
	die "Target must be a whole disk device (not a partition): $TARGET_REAL"

# Auto-detect LUKS setting from currently booted root filesystem
ROOT_SRC=$(findmnt -n -o SOURCE /)
ROOT_TYPE=$(lsblk -no TYPE "$ROOT_SRC" 2>/dev/null | head -n 1 || true)
if [[ -z "$USE_LUKS" ]]; then
	if [[ "$ROOT_TYPE" == "crypt" ]]; then
		USE_LUKS=1
	else
		USE_LUKS=0
	fi
fi

# Resolve currently booted root disk and kernel partition disk to prevent self-wipe
if [[ "$ROOT_TYPE" == "crypt" ]]; then
	CUR_CRYPT_NAME=$(basename "$ROOT_SRC")
	CUR_ROOT_PART=$(cryptsetup status "$CUR_CRYPT_NAME" | awk '$1 == "device:" {print $2; exit}')
else
	CUR_ROOT_PART="$ROOT_SRC"
fi
CUR_ROOT_PK=$(lsblk -ndo PKNAME "$CUR_ROOT_PART" 2>/dev/null || true)
if [[ -n "$CUR_ROOT_PK" ]]; then
	CUR_ROOT_DISK=$(realpath "/dev/$CUR_ROOT_PK")
	if [[ "$TARGET_REAL" == "$CUR_ROOT_DISK" ]]; then
		die "Refusing to overwrite currently booted root disk: $TARGET_REAL"
	fi
fi

KERN_GUID=$(tr ' ' '\n' < /proc/cmdline | sed -n 's/^kern_guid=//p' | head -n 1 || true)
if [[ -n "$KERN_GUID" ]]; then
	CUR_KERN_PART=$(blkid -t PARTUUID="$KERN_GUID" -o device 2>/dev/null | head -n 1 || true)
	if [[ -n "$CUR_KERN_PART" ]]; then
		CUR_KERN_PK=$(lsblk -ndo PKNAME "$CUR_KERN_PART" 2>/dev/null || true)
		if [[ -n "$CUR_KERN_PK" && "$TARGET_REAL" == "$(realpath "/dev/$CUR_KERN_PK")" ]]; then
			die "Refusing to overwrite currently booted kernel disk: $TARGET_REAL"
		fi
	fi
fi

# Refuse if any partition on the target disk is currently mounted
if lsblk -nr -o MOUNTPOINTS "$TARGET_REAL" 2>/dev/null | grep -q '[^[:space:]]'; then
	die "One or more partitions on $TARGET_REAL are currently mounted. Unmount them first."
fi

# Verify required host tools
REQ_TOOLS=(cgpt partprobe rsync mkfs.ext4 e2fsck mkimage fdtget fdtput lz4 futility update-initramfs unmkinitramfs)
if [[ "$USE_LUKS" -eq 1 ]]; then
	REQ_TOOLS+=(cryptsetup)
fi
missing_tools=()
for tool in "${REQ_TOOLS[@]}"; do
	command -v "$tool" >/dev/null 2>&1 || missing_tools+=("$tool")
done
if [[ "${#missing_tools[@]}" -gt 0 ]]; then
	die "Missing required tools: ${missing_tools[*]}"
fi

# Verify kernel, DTBs, and signing keys
KREL=$(uname -r)
VMLINUZ="/boot/vmlinuz-$KREL"
DTB_DIR="/usr/lib/linux-image-$KREL/mediatek"
[[ -f "$VMLINUZ" ]] || die "Missing kernel image: $VMLINUZ"
[[ -r "$KEYBLOCK" && -r "$SIGNPRIV" ]] || die "Missing vboot devkeys in /usr/share/vboot/devkeys/"
if [[ "$USE_LUKS" -eq 1 ]]; then
	[[ -x /usr/share/initramfs-tools/hooks/cryptroot ]] || \
		die "Missing cryptsetup-initramfs hook (/usr/share/initramfs-tools/hooks/cryptroot)."
	if [[ -r "/boot/config-$KREL" ]]; then
		missing_kcfg=()
		for opt in CONFIG_BLK_DEV_DM CONFIG_DM_CRYPT CONFIG_CRYPTO_XTS; do
			if ! grep -qE "^${opt}=[ym]$" "/boot/config-$KREL"; then
				missing_kcfg+=("$opt")
			fi
		done
		if [[ "${#missing_kcfg[@]}" -gt 0 ]]; then
			die "Running kernel ($KREL) lacks required LUKS options (${missing_kcfg[*]})."
		fi
	fi
fi
shopt -s nullglob
DTBS=("$DTB_DIR"/mt8188-geralt-ciri-sku*.dtb)
shopt -u nullglob
[[ "${#DTBS[@]}" -gt 0 ]] || die "No Ciri DTBs found in $DTB_DIR"

# Validate target disk capacity
TOTAL_SECTORS=$(blockdev --getsz "$TARGET_REAL")
MIN_SECTORS=$((8 * 1024 * 1024 * 1024 / SECTOR_SIZE))
if [[ "$TOTAL_SECTORS" -lt "$MIN_SECTORS" ]]; then
	die "Target disk $TARGET_REAL is too small ($((TOTAL_SECTORS * SECTOR_SIZE / 1024 / 1024)) MiB; need at least 8192 MiB)."
fi
ROOT_SECTORS=$((TOTAL_SECTORS - ROOT_START - GPT_TAIL_SECTORS))
if [[ "$ROOT_SECTORS" -lt $((4 * 1024 * 1024 * 1024 / SECTOR_SIZE)) ]]; then
	die "Computed ROOT-A size is too small on $TARGET_REAL."
fi

# Resolve LUKS passphrase before destructive actions
if [[ "$USE_LUKS" -eq 1 ]]; then
	if [[ -n "$LUKS_PASSWORD_FILE" ]]; then
		[[ -r "$LUKS_PASSWORD_FILE" ]] || die "LUKS password file not readable: $LUKS_PASSWORD_FILE"
		IFS= read -r LUKS_PASSWORD < "$LUKS_PASSWORD_FILE" || [[ -n "$LUKS_PASSWORD" ]]
	elif [[ -z "$LUKS_PASSWORD" ]]; then
		if [[ -t 0 ]]; then
			read -r -s -p "Enter new LUKS2 passphrase for $TARGET_REAL: " LUKS_PASSWORD
			printf '\n'
			read -r -s -p "Verify new LUKS2 passphrase: " luks_confirm
			printf '\n'
			if [[ "$LUKS_PASSWORD" != "$luks_confirm" ]]; then
				unset luks_confirm
				die "LUKS2 passphrases do not match."
			fi
			unset luks_confirm
		else
			die "LUKS2 enabled without a passphrase and stdin is not a TTY. Use --luks-password or --luks-password-file."
		fi
	fi
	[[ -n "$LUKS_PASSWORD" ]] || die "LUKS2 passphrase must not be empty."
fi

TARGET_DESC=$(lsblk -ndo SIZE,MODEL "$TARGET_REAL" 2>/dev/null || true)
MODE_DESC="unencrypted ext4"
[[ "$USE_LUKS" -eq 1 ]] && MODE_DESC="LUKS2-encrypted ext4"

if [[ "$ASSUME_YES" -eq 0 ]]; then
	printf '\nAbout to install Debian Ciri (%s) onto:\n' "$MODE_DESC"
	printf '  Target disk: %s (%s)\n' "$TARGET_REAL" "${TARGET_DESC:-unknown}"
	printf '  Kernel:      %s (%d Ciri SKU DTBs)\n' "$KREL" "${#DTBS[@]}"
	printf '\nWARNING: ALL DATA ON %s (including ChromeOS) WILL BE PERMANENTLY ERASED!\n' "$TARGET_REAL"
	read -r -p "Type YES to continue: " confirm
	if [[ "$confirm" != "YES" ]]; then
		die "Aborted by user."
	fi
fi

# Partition target disk with ChromeOS Depthcharge GPT layout
log "Partitioning $TARGET_REAL with Depthcharge GPT layout"
wipefs -a "$TARGET_REAL" >/dev/null 2>&1 || true
cgpt create "$TARGET_REAL"
cgpt boot -p "$TARGET_REAL"
cgpt add -i 1 -t kernel -b "$KERN_START" -s "$KERN_SECTORS" -l KERN-A -S 1 -T 5 -P 10 "$TARGET_REAL"
cgpt add -i 2 -t data -b "$ROOT_START" -s "$ROOT_SECTORS" -l ROOT-A "$TARGET_REAL"
partprobe "$TARGET_REAL" 2>/dev/null || true
udevadm settle 2>/dev/null || true

if [[ "$TARGET_REAL" =~ [0-9]$ ]]; then
	PART_KERN="${TARGET_REAL}p1"
	PART_ROOT="${TARGET_REAL}p2"
else
	PART_KERN="${TARGET_REAL}1"
	PART_ROOT="${TARGET_REAL}2"
fi

for _ in $(seq 1 25); do
	[[ -b "$PART_KERN" && -b "$PART_ROOT" ]] && break
	sleep 0.2
done
[[ -b "$PART_KERN" && -b "$PART_ROOT" ]] || die "Partition devices $PART_KERN / $PART_ROOT did not appear."

# Format ROOT-A with fresh UUIDs so USB remains usable without UUID conflicts
ROOT_UUID=$(cat /proc/sys/kernel/random/uuid)
LUKS_UUID=""
if [[ "$USE_LUKS" -eq 1 ]]; then
	LUKS_UUID=$(cat /proc/sys/kernel/random/uuid)
	TARGET_MAPPER="ciri-emmc-crypt-$$"
	log "Formatting $PART_ROOT as LUKS2 (UUID=$LUKS_UUID)"
	printf '%s' "$LUKS_PASSWORD" | cryptsetup luksFormat \
		--type luks2 \
		--uuid "$LUKS_UUID" \
		--label ciri-luks \
		--cipher aes-xts-plain64 \
		--key-size 512 \
		--hash sha256 \
		--pbkdf argon2id \
		--pbkdf-memory 262144 \
		--pbkdf-parallel 4 \
		--pbkdf-force-iterations 4 \
		--batch-mode \
		--key-file - \
		"$PART_ROOT"
	printf '%s' "$LUKS_PASSWORD" | cryptsetup open \
		--type luks2 \
		--key-file - \
		"$PART_ROOT" \
		"$TARGET_MAPPER"
	LUKS_PASSWORD=""
	ROOT_DEV="/dev/mapper/$TARGET_MAPPER"
else
	ROOT_DEV="$PART_ROOT"
fi

log "Creating ext4 filesystem on $ROOT_DEV (UUID=$ROOT_UUID)"
mkfs.ext4 -F -L ciri-root -U "$ROOT_UUID" "$ROOT_DEV"

MNT=$(mktemp -d /tmp/ciri-emmc-root.XXXXXX)
mount "$ROOT_DEV" "$MNT"

log "Copying live system to $TARGET_REAL (this may take a few minutes)"
rsync -aAXH --info=progress2 --one-file-system \
	--exclude='/dev/*' \
	--exclude='/proc/*' \
	--exclude='/sys/*' \
	--exclude='/tmp/*' \
	--exclude='/run/*' \
	--exclude='/mnt/*' \
	--exclude='/media/*' \
	--exclude='/lost+found' \
	/ "$MNT/"

mkdir -p "$MNT"/{dev,proc,sys,tmp,run,mnt,media}
chmod 1777 "$MNT/tmp"

# Update /etc/fstab root entry
if [[ "$USE_LUKS" -eq 1 ]]; then
	NEW_ROOT_SPEC="/dev/mapper/$LUKS_MAPPER"
else
	NEW_ROOT_SPEC="UUID=$ROOT_UUID"
fi
awk -v spec="$NEW_ROOT_SPEC" '
	/^[[:space:]]*#/ || NF < 2 { print; next }
	$2 == "/" { $1 = spec; found = 1; print; next }
	{ print }
	END { if (!found) print spec " / ext4 defaults,noatime 0 1" }
' "$MNT/etc/fstab" > "$MNT/etc/fstab.new"
mv "$MNT/etc/fstab.new" "$MNT/etc/fstab"

if [[ "$USE_LUKS" -eq 1 ]]; then
	log "Updating /etc/crypttab and initramfs modules on target rootfs"
	cat > "$MNT/etc/crypttab" <<CRYPTTAB
# <target name> <source device>                         <key file> <options>
$LUKS_MAPPER    UUID=$LUKS_UUID                         none       luks,discard,initramfs
CRYPTTAB
	mkdir -p "$MNT/etc/cryptsetup-initramfs"
	conf_hook="$MNT/etc/cryptsetup-initramfs/conf-hook"
	if [[ -f "$conf_hook" ]] && grep -qE '^#?CRYPTSETUP=' "$conf_hook"; then
		sed -i -E 's/^#?CRYPTSETUP=.*/CRYPTSETUP=y/' "$conf_hook"
	else
		printf '\nCRYPTSETUP=y\n' >> "$conf_hook"
	fi
	mkdir -p "$MNT/etc/initramfs-tools"
	touch "$MNT/etc/initramfs-tools/modules"
	for mod in \
		pwm-mtk-disp \
		pwm_bl \
		phy-mtk-mipi-dsi-drv \
		panel-himax-hx83102 \
		phy-mtk-dp \
		mtk_dp \
		mediatek-drm \
		dm_crypt \
		xts \
		aes_ce_blk \
		algif_skcipher \
		tpm_tis_i2c_cr50; do
		if ! grep -qxF "$mod" "$MNT/etc/initramfs-tools/modules"; then
			printf '%s\n' "$mod" >> "$MNT/etc/initramfs-tools/modules"
		fi
	done
else
	if [[ -f "$MNT/etc/crypttab" ]]; then
		sed -i -E "/^[[:space:]]*${LUKS_MAPPER}[[:space:]]/d" "$MNT/etc/crypttab"
	fi
	conf_hook="$MNT/etc/cryptsetup-initramfs/conf-hook"
	if [[ -f "$conf_hook" ]] && grep -qE '^#?CRYPTSETUP=' "$conf_hook"; then
		sed -i -E 's/^#?CRYPTSETUP=.*/CRYPTSETUP=n/' "$conf_hook"
	fi
fi

# ROOT-A already spans the full target disk; disable first-boot grow unit
rm -f "$MNT/etc/systemd/system/multi-user.target.wants/ciri-grow-rootfs.service"

# Rebuild initramfs inside target chroot
log "Updating initramfs for $KREL on target"
mount --bind /dev "$MNT/dev"
mount --bind /dev/pts "$MNT/dev/pts"
mount --bind /proc "$MNT/proc"
mount --bind /sys "$MNT/sys"
mount --bind /run "$MNT/run"

chroot "$MNT" /usr/bin/env -i \
	HOME=/root \
	PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
	LC_ALL=C.UTF-8 \
	update-initramfs -u -k "$KREL"

if [[ "$USE_LUKS" -eq 1 ]]; then
	initrd_list=$(chroot "$MNT" /usr/bin/env -i \
		PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		lsinitramfs "/boot/initrd.img-$KREL")
	for req in \
		'sbin/cryptsetup' \
		'mediatek-drm\.ko' \
		'panel-himax-hx83102\.ko' \
		'pwm-mtk-disp\.ko' \
		'pwm_bl\.ko' \
		'phy-mtk-mipi-dsi-drv\.ko' \
		'phy-mtk-dp\.ko' \
		'mtk_dp\.ko' \
		'clevis-decrypt-tpm2' \
		'clevis-pin-tpm2' \
		'tpm2_unseal' \
		'libtss2-tcti-device\.so'; do
		if ! grep -qE "$req" <<< "$initrd_list"; then
			die "Target initramfs is missing '$req' required for LUKS2/Clevis TPM2 unlock on Ciri."
		fi
	done

	rm -rf "$MNT/tmp/initrd-check"
	chroot "$MNT" /usr/bin/env -i \
		PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		unmkinitramfs "/boot/initrd.img-$KREL" /tmp/initrd-check
	crypttab_in_initrd=$(find "$MNT/tmp/initrd-check" -path '*/cryptroot/crypttab' -type f | head -n 1 || true)
	if [[ -z "$crypttab_in_initrd" ]] || ! grep -q "UUID=$LUKS_UUID" "$crypttab_in_initrd"; then
		rm -rf "$MNT/tmp/initrd-check"
		die "Target initramfs cryptroot/crypttab does not contain UUID=$LUKS_UUID."
	fi
	rm -rf "$MNT/tmp/initrd-check"
fi

# Pack and sign Depthcharge FIT kernel image and flash to KERN-A
log "Packing and signing Depthcharge FIT image for $PART_KERN"
TMP_FIT=$(mktemp -d /tmp/ciri-emmc-fit.XXXXXX)
lz4 -z -9 -f "$VMLINUZ" "$TMP_FIT/Image.lz4"
dtb_args=()
for dtb in "${DTBS[@]}"; do
	dtb_args+=(-b "$dtb")
done

mkimage -f auto -A arm64 -T kernel -O linux -C lz4 \
	-n "Debian Ciri ($KREL)" \
	-i "$MNT/boot/initrd.img-$KREL" \
	"${dtb_args[@]}" \
	-d "$TMP_FIT/Image.lz4" \
	"$TMP_FIT/depthcharge.fit"

for node in $(fdtget -l "$TMP_FIT/depthcharge.fit" /images); do
	if [[ "$(fdtget "$TMP_FIT/depthcharge.fit" "/images/$node" type 2>/dev/null || true)" == "kernel" ]]; then
		fdtput -t s "$TMP_FIT/depthcharge.fit" "/images/$node" type kernel_noload
	fi
done
if [[ "${#DTBS[@]}" -gt 1 ]]; then
	fdtput -d "$TMP_FIT/depthcharge.fit" /configurations default
fi

if [[ "$USE_LUKS" -eq 1 ]]; then
	printf 'kern_guid=%%U root=/dev/mapper/%s rootwait rw console=tty1\n' "$LUKS_MAPPER" > "$TMP_FIT/cmdline.txt"
else
	printf 'kern_guid=%%U root=UUID=%s rootwait rw\n' "$ROOT_UUID" > "$TMP_FIT/cmdline.txt"
fi
dd if=/dev/zero of="$TMP_FIT/empty.bin" bs=512 count=1 status=none

futility vbutil_kernel \
	--pack "$TMP_FIT/vmlinuz.kpart" \
	--version 1 \
	--arch aarch64 \
	--vmlinuz "$TMP_FIT/depthcharge.fit" \
	--config "$TMP_FIT/cmdline.txt" \
	--bootloader "$TMP_FIT/empty.bin" \
	--keyblock "$KEYBLOCK" \
	--signprivate "$SIGNPRIV"

futility vbutil_kernel --verify "$TMP_FIT/vmlinuz.kpart"

kpart_bytes=$(stat -c %s "$TMP_FIT/vmlinuz.kpart")
kern_max_bytes=$((KERN_SECTORS * SECTOR_SIZE))
if [[ "$kpart_bytes" -gt "$kern_max_bytes" ]]; then
	die "Signed kernel image ($kpart_bytes bytes) exceeds KERN-A size ($kern_max_bytes bytes)."
fi

log "Flashing signed kernel image to $PART_KERN"
dd if="$TMP_FIT/vmlinuz.kpart" of="$PART_KERN" bs=4M conv=fsync

# Unmount, fsck, and close target mapping cleanly
for sub in run sys proc dev/pts dev; do
	mountpoint -q "$MNT/$sub" && umount "$MNT/$sub"
done
sync
umount "$MNT"
rmdir "$MNT"
MNT=""

e2fsck -f -p "$ROOT_DEV" || true
if [[ "$USE_LUKS" -eq 1 ]]; then
	udevadm settle 2>/dev/null || true
	cryptsetup close "$TARGET_MAPPER"
	TARGET_MAPPER=""
fi
sync

log "Installation to $TARGET_REAL complete!"
cat <<DONE

Next steps:
  1. Shut down: sudo poweroff
  2. (Optional) Unplug the USB drive (safe to keep as a rescue disk — fresh UUIDs were generated).
  3. Power on in Developer Mode and select "Boot from internal disk".
  4. Do NOT switch back to Secure Mode (it refuses devkey-signed kernels and clears the TPM).
DONE
if [[ "$USE_LUKS" -eq 1 ]]; then
	cat <<DONE_LUKS
  5. After booting from internal eMMC, run 'sudo ciri-enroll-tpm' to enroll TPM2 auto-unlock
     for the new eMMC LUKS2 container.
DONE_LUKS
fi
EOF
chmod 755 "$MNT/usr/local/sbin/ciri-install-emmc"

# Install in-place USB -> internal eMMC update helper
cat > "$MNT/usr/local/sbin/ciri-update-emmc" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

TARGET="/dev/mmcblk0"
KERNEL_ONLY=0
PRUNE_OLD_KERNELS=0
NO_TPM_UNLOCK=0
LUKS_PASSWORD=""
LUKS_PASSWORD_CLI=0
LUKS_PASSWORD_FILE=""
ASSUME_YES=0

KEYBLOCK="/usr/share/vboot/devkeys/kernel.keyblock"
SIGNPRIV="/usr/share/vboot/devkeys/kernel_data_key.vbprivk"

# Runtime state for cleanup trap
MNT=""
TMP_FIT=""
TARGET_MAPPER=""

log() {
	printf '\n==> %s\n' "$*"
}

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

cleanup() {
	local rc=$?
	set +e
	if [[ -n "$MNT" && -d "$MNT" ]]; then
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
	if [[ -n "$TARGET_MAPPER" && -e "/dev/mapper/$TARGET_MAPPER" ]]; then
		udevadm settle 2>/dev/null || true
		cryptsetup close "$TARGET_MAPPER" 2>/dev/null || true
	fi
	if [[ -n "$TMP_FIT" && -d "$TMP_FIT" ]]; then
		rm -rf "$TMP_FIT"
	fi
	exit "$rc"
}
trap cleanup EXIT

usage() {
	cat <<USAGE
Usage: sudo $0 [OPTIONS]

Update the kernel, DTBs, modules, Ciri firmware/configs/helpers, initramfs,
and signed KERN-A partition on an existing internal eMMC Debian install from
a live USB-booted Ciri system.

Updates in place without modifying /home, installed packages, /etc/fstab,
/etc/crypttab, UUIDs, or LUKS/TPM2 keys.

Options:
  --target DEV              Target whole disk device (default: $TARGET)
  --kernel-only             Update only kernel, DTBs, modules, initramfs, and KERN-A
  --luks-password PASS      LUKS2 passphrase for an encrypted eMMC root
  --luks-password-file PATH Read LUKS2 passphrase from first line of file
  --no-tpm-unlock           Skip automatic Clevis TPM2 unlock attempt for LUKS2
  --prune-old-kernels       Remove older kernel/module/initrd/linux-image entries
                            on the target that do not match the running kernel
  --yes                     Skip interactive confirmation prompt
  -h, --help                Show this help message and exit
USAGE
}

sync_file() {
	local src="$1" mode="$2"
	if [[ -f "$src" ]]; then
		mkdir -p "$MNT$(dirname "$src")"
		install -m "$mode" "$src" "$MNT$src"
	fi
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--target)
			[[ $# -ge 2 ]] || die "--target requires a block device path"
			TARGET="$2"; shift 2 ;;
		--kernel-only)
			KERNEL_ONLY=1; shift ;;
		--luks-password)
			[[ $# -ge 2 ]] || die "--luks-password requires a value"
			LUKS_PASSWORD="$2"; LUKS_PASSWORD_CLI=1; shift 2 ;;
		--luks-password-file)
			[[ $# -ge 2 ]] || die "--luks-password-file requires a path"
			LUKS_PASSWORD_FILE="$2"; shift 2 ;;
		--no-tpm-unlock)
			NO_TPM_UNLOCK=1; shift ;;
		--prune-old-kernels)
			PRUNE_OLD_KERNELS=1; shift ;;
		--yes)
			ASSUME_YES=1; shift ;;
		-h|--help)
			usage; exit 0 ;;
		*)
			die "Unknown option: $1 (try --help)" ;;
	esac
done

if [[ "${EUID}" -ne 0 ]]; then
	die "This script must run as root: sudo $0 $*"
fi

if [[ "$LUKS_PASSWORD_CLI" -eq 1 && -n "$LUKS_PASSWORD_FILE" ]]; then
	die "Specify only one of --luks-password or --luks-password-file."
fi

[[ -b "$TARGET" ]] || die "Target device does not exist or is not a block device: $TARGET"
TARGET_REAL=$(realpath "$TARGET")
[[ "$(lsblk -ndo TYPE "$TARGET_REAL" 2>/dev/null || true)" == "disk" ]] || \
	die "Target must be a whole disk device (not a partition): $TARGET_REAL"

# Resolve currently booted root disk and kernel partition disk to prevent self-update
ROOT_SRC=$(findmnt -n -o SOURCE /)
ROOT_TYPE=$(lsblk -no TYPE "$ROOT_SRC" 2>/dev/null | head -n 1 || true)
if [[ "$ROOT_TYPE" == "crypt" ]]; then
	CUR_CRYPT_NAME=$(basename "$ROOT_SRC")
	CUR_ROOT_PART=$(cryptsetup status "$CUR_CRYPT_NAME" | awk '$1 == "device:" {print $2; exit}')
else
	CUR_ROOT_PART="$ROOT_SRC"
fi
CUR_ROOT_PK=$(lsblk -ndo PKNAME "$CUR_ROOT_PART" 2>/dev/null || true)
if [[ -n "$CUR_ROOT_PK" ]]; then
	CUR_ROOT_DISK=$(realpath "/dev/$CUR_ROOT_PK")
	if [[ "$TARGET_REAL" == "$CUR_ROOT_DISK" ]]; then
		die "Refusing to update currently booted root disk ($TARGET_REAL). When booted from eMMC, run 'sudo ciri-update-kpart' instead."
	fi
fi

KERN_GUID=$(tr ' ' '\n' < /proc/cmdline | sed -n 's/^kern_guid=//p' | head -n 1 || true)
if [[ -n "$KERN_GUID" ]]; then
	CUR_KERN_PART=$(blkid -t PARTUUID="$KERN_GUID" -o device 2>/dev/null | head -n 1 || true)
	if [[ -n "$CUR_KERN_PART" ]]; then
		CUR_KERN_PK=$(lsblk -ndo PKNAME "$CUR_KERN_PART" 2>/dev/null || true)
		if [[ -n "$CUR_KERN_PK" && "$TARGET_REAL" == "$(realpath "/dev/$CUR_KERN_PK")" ]]; then
			die "Refusing to update currently booted kernel disk ($TARGET_REAL). When booted from eMMC, run 'sudo ciri-update-kpart' instead."
		fi
	fi
fi

if [[ "$TARGET_REAL" =~ [0-9]$ ]]; then
	PART_KERN="${TARGET_REAL}p1"
	PART_ROOT="${TARGET_REAL}p2"
else
	PART_KERN="${TARGET_REAL}1"
	PART_ROOT="${TARGET_REAL}2"
fi
[[ -b "$PART_KERN" && -b "$PART_ROOT" ]] || \
	die "Expected partitions $PART_KERN and $PART_ROOT not found on $TARGET_REAL. Use 'sudo ciri-install-emmc' for a fresh install."

# Refuse if any partition/child on the target disk is currently mounted
if lsblk -nr -o MOUNTPOINTS "$TARGET_REAL" 2>/dev/null | grep -q '[^[:space:]]'; then
	die "One or more partitions on $TARGET_REAL are currently mounted. Unmount them first."
fi

# Verify required tools on the running USB system
REQ_TOOLS=(rsync mkimage fdtget fdtput lz4 futility blkid lsblk findmnt blockdev chroot)
missing_tools=()
for tool in "${REQ_TOOLS[@]}"; do
	command -v "$tool" >/dev/null 2>&1 || missing_tools+=("$tool")
done
if [[ "${#missing_tools[@]}" -gt 0 ]]; then
	die "Missing required tools: ${missing_tools[*]}"
fi

# Verify source kernel artifacts on the running USB system
KREL=$(uname -r)
VMLINUZ="/boot/vmlinuz-$KREL"
SYSMAP="/boot/System.map-$KREL"
KCONFIG="/boot/config-$KREL"
DTB_DIR="/usr/lib/linux-image-$KREL/mediatek"
MOD_DIR="/lib/modules/$KREL"

[[ -f "$VMLINUZ" ]] || die "Missing kernel image: $VMLINUZ"
[[ -f "$SYSMAP" ]] || die "Missing System.map: $SYSMAP"
[[ -f "$KCONFIG" ]] || die "Missing kernel config: $KCONFIG"
[[ -d "$MOD_DIR" ]] || die "Missing modules directory: $MOD_DIR"
[[ -r "$KEYBLOCK" && -r "$SIGNPRIV" ]] || die "Missing vboot devkeys in /usr/share/vboot/devkeys/"

shopt -s nullglob
SRC_DTBS=("$DTB_DIR"/mt8188-geralt-ciri-sku*.dtb)
shopt -u nullglob
[[ "${#SRC_DTBS[@]}" -gt 0 ]] || die "No Ciri DTBs found in $DTB_DIR"

# Detect target ROOT-A filesystem type
ROOT_FS_TYPE=$(blkid -s TYPE -o value "$PART_ROOT" 2>/dev/null || true)
TARGET_LUKS=0
LUKS_UUID=""
if [[ "$ROOT_FS_TYPE" == "crypto_LUKS" ]]; then
	TARGET_LUKS=1
	command -v cryptsetup >/dev/null 2>&1 || die "cryptsetup is required to update LUKS2 target $PART_ROOT."
	LUKS_UUID=$(cryptsetup luksUUID "$PART_ROOT")
	[[ -n "$LUKS_UUID" ]] || die "Could not read LUKS UUID from $PART_ROOT."
	missing_kcfg=()
	for opt in CONFIG_BLK_DEV_DM CONFIG_DM_CRYPT CONFIG_CRYPTO_XTS; do
		if ! grep -qE "^${opt}=[ym]$" "$KCONFIG"; then
			missing_kcfg+=("$opt")
		fi
	done
	if [[ "${#missing_kcfg[@]}" -gt 0 ]]; then
		die "Running kernel ($KREL) lacks required LUKS options (${missing_kcfg[*]}) for encrypted target $PART_ROOT."
	fi
elif [[ "$ROOT_FS_TYPE" == "ext4" ]]; then
	TARGET_LUKS=0
else
	die "Target partition $PART_ROOT has unsupported or missing filesystem type ('${ROOT_FS_TYPE:-none}'). Expected ext4 or crypto_LUKS (use 'sudo ciri-install-emmc' for a fresh install)."
fi

TARGET_DESC=$(lsblk -ndo SIZE,MODEL "$TARGET_REAL" 2>/dev/null || true)
MODE_DESC="unencrypted ext4"
[[ "$TARGET_LUKS" -eq 1 ]] && MODE_DESC="LUKS2-encrypted ext4"
SCOPE_DESC="kernel, DTBs, modules, Ciri firmware/configs/helpers, initramfs, KERN-A"
[[ "$KERNEL_ONLY" -eq 1 ]] && SCOPE_DESC="kernel, DTBs, modules, initramfs, KERN-A (--kernel-only)"
PRUNE_DESC="no"
[[ "$PRUNE_OLD_KERNELS" -eq 1 ]] && PRUNE_DESC="yes"

if [[ "$ASSUME_YES" -eq 0 ]]; then
	printf '\nAbout to update existing Ciri installation in place:\n'
	printf '  Target disk:       %s (%s)\n' "$TARGET_REAL" "${TARGET_DESC:-unknown}"
	printf '  Partitions:        KERN-A=%s, ROOT-A=%s\n' "$PART_KERN" "$PART_ROOT"
	printf '  Target mode:       %s\n' "$MODE_DESC"
	printf '  Kernel version:    %s (%d Ciri SKU DTBs)\n' "$KREL" "${#SRC_DTBS[@]}"
	printf '  Update scope:      %s\n' "$SCOPE_DESC"
	printf '  Prune old kernels: %s\n' "$PRUNE_DESC"
	printf '\nUser data, /home, installed packages, /etc/fstab, /etc/crypttab, UUIDs, and LUKS/TPM2 keys will be preserved.\n'
	read -r -p "Type YES to continue: " confirm
	if [[ "$confirm" != "YES" ]]; then
		die "Aborted by user."
	fi
fi

# Unlock LUKS2 target if needed
if [[ "$TARGET_LUKS" -eq 1 ]]; then
	TARGET_MAPPER="ciri-emmc-update-$$"
	if [[ -n "$LUKS_PASSWORD_FILE" ]]; then
		[[ -r "$LUKS_PASSWORD_FILE" ]] || die "LUKS password file not readable: $LUKS_PASSWORD_FILE"
		IFS= read -r LUKS_PASSWORD < "$LUKS_PASSWORD_FILE" || [[ -n "$LUKS_PASSWORD" ]]
		[[ -n "$LUKS_PASSWORD" ]] || die "LUKS2 passphrase file is empty."
	fi

	unlocked=0
	if [[ -n "$LUKS_PASSWORD" ]]; then
		log "Unlocking $PART_ROOT with provided passphrase"
		printf '%s' "$LUKS_PASSWORD" | cryptsetup open --type luks2 --key-file - "$PART_ROOT" "$TARGET_MAPPER"
		LUKS_PASSWORD=""
		unlocked=1
	elif [[ "$NO_TPM_UNLOCK" -eq 0 ]] && command -v clevis >/dev/null 2>&1; then
		modprobe tpm_tis_i2c_cr50 2>/dev/null || true
		if [[ -e /dev/tpmrm0 ]] && clevis luks list -d "$PART_ROOT" 2>/dev/null | grep -qw tpm2; then
			log "Attempting automatic TPM2 unlock of $PART_ROOT via Clevis"
			if clevis luks unlock -d "$PART_ROOT" -n "$TARGET_MAPPER"; then
				unlocked=1
			else
				echo "WARNING: Automatic TPM2 unlock failed; falling back to passphrase prompt." >&2
			fi
		fi
	fi

	if [[ "$unlocked" -eq 0 ]]; then
		if [[ -t 0 ]]; then
			log "Unlocking LUKS2 target $PART_ROOT"
			cryptsetup open --type luks2 "$PART_ROOT" "$TARGET_MAPPER"
		else
			die "Could not unlock $PART_ROOT non-interactively. Use --luks-password or --luks-password-file."
		fi
	fi
	ROOT_DEV="/dev/mapper/$TARGET_MAPPER"
else
	ROOT_DEV="$PART_ROOT"
fi

# Mount and validate target rootfs
MNT=$(mktemp -d /tmp/ciri-emmc-update.XXXXXX)
mount "$ROOT_DEV" "$MNT"

if [[ ! -f "$MNT/etc/debian_version" || ! -f "$MNT/etc/fstab" || ! -d "$MNT/boot" ]]; then
	die "Target $ROOT_DEV does not look like an existing Debian rootfs (missing /etc/debian_version, /etc/fstab, or /boot)."
fi

# Resolve boot cmdline from target without modifying /etc/fstab or /etc/crypttab
if [[ "$TARGET_LUKS" -eq 1 ]]; then
	LUKS_MAPPER=""
	if [[ -f "$MNT/etc/crypttab" ]]; then
		LUKS_MAPPER=$(awk -v u="UUID=$LUKS_UUID" '
			/^[[:space:]]*#/ || NF < 2 { next }
			$2 == u { print $1; exit }
		' "$MNT/etc/crypttab")
		if [[ -z "$LUKS_MAPPER" ]]; then
			LUKS_MAPPER=$(awk '
				/^[[:space:]]*#/ || NF < 2 { next }
				{ print $1; exit }
			' "$MNT/etc/crypttab")
		fi
	fi
	[[ -n "$LUKS_MAPPER" ]] || LUKS_MAPPER="cryptroot"

	FSTAB_ROOT=$(awk '
		/^[[:space:]]*#/ || NF < 2 { next }
		$2 == "/" { print $1; exit }
	' "$MNT/etc/fstab")
	if [[ "$FSTAB_ROOT" == /dev/mapper/* && "$FSTAB_ROOT" != "/dev/mapper/$LUKS_MAPPER" ]]; then
		die "Target /etc/fstab root ($FSTAB_ROOT) disagrees with /etc/crypttab mapper (/dev/mapper/$LUKS_MAPPER)."
	fi
	CMDLINE="kern_guid=%U root=/dev/mapper/$LUKS_MAPPER rootwait rw console=tty1"
else
	ROOT_UUID=$(blkid -s UUID -o value "$ROOT_DEV" 2>/dev/null || true)
	[[ -n "$ROOT_UUID" ]] || die "Could not determine ext4 UUID of $ROOT_DEV."
	CMDLINE="kern_guid=%U root=UUID=$ROOT_UUID rootwait rw"
fi

# 1. Sync kernel, DTBs, and modules
log "Syncing kernel $KREL, DTBs, and modules to $TARGET_REAL"
install -m 644 "$VMLINUZ" "$MNT/boot/vmlinuz-$KREL"
install -m 644 "$SYSMAP" "$MNT/boot/System.map-$KREL"
install -m 644 "$KCONFIG" "$MNT/boot/config-$KREL"
mkdir -p "$MNT/usr/lib/linux-image-$KREL/mediatek"
install -m 644 "${SRC_DTBS[@]}" "$MNT/usr/lib/linux-image-$KREL/mediatek/"
mkdir -p "$MNT/lib/modules/$KREL"
rsync -a --delete "$MOD_DIR/" "$MNT/lib/modules/$KREL/"

if [[ "$PRUNE_OLD_KERNELS" -eq 1 ]]; then
	log "Pruning old kernel entries not matching $KREL"
	shopt -s nullglob
	for prefix in vmlinuz System.map config initrd.img; do
		for f in "$MNT/boot/${prefix}-"*; do
			suffix="${f##*/${prefix}-}"
			if [[ "$suffix" != "$KREL" ]]; then
				echo "  removing $f"
				rm -f "$f"
			fi
		done
	done
	for d in "$MNT/lib/modules/"*; do
		if [[ -d "$d" && "$(basename "$d")" != "$KREL" ]]; then
			echo "  removing $d"
			rm -rf "$d"
		fi
	done
	for d in "$MNT/usr/lib/linux-image-"*; do
		if [[ -d "$d" && "$(basename "$d")" != "linux-image-$KREL" ]]; then
			echo "  removing $d"
			rm -rf "$d"
		fi
	done
	shopt -u nullglob
fi

# 2. Sync Ciri firmware, patched libcamera, helpers, and configs (unless --kernel-only)
if [[ "$KERNEL_ONLY" -eq 0 ]]; then
	log "Syncing ChromeOS & Waves MaxxAudio firmware"
	if [[ -f /var/lib/ciri-support/firmware.list ]]; then
		mkdir -p "$MNT/var/lib/ciri-support"
		install -m 644 /var/lib/ciri-support/firmware.list "$MNT/var/lib/ciri-support/firmware.list"
		while IFS= read -r fw_path || [[ -n "$fw_path" ]]; do
			[[ -n "$fw_path" && "$fw_path" != \#* ]] || continue
			if [[ -f "$fw_path" ]]; then
				mkdir -p "$MNT$(dirname "$fw_path")"
				install -m 644 "$fw_path" "$MNT$fw_path"
			fi
		done < /var/lib/ciri-support/firmware.list
	fi

	if [[ -f "$MNT/lib/firmware/mediatek/mt8188/scp.img" && ! -e "$MNT/lib/firmware/mediatek/mt8188/scp_c0.img" ]]; then
		ln -s scp.img "$MNT/lib/firmware/mediatek/mt8188/scp_c0.img"
	fi

	for sof_blob in \
		/lib/firmware/mediatek/sof/sof-mt8188.ri \
		/lib/firmware/mediatek/sof-tplg/sof-mt8188.tplg; do
		if [[ -f "$sof_blob" ]]; then
			if [[ -f "$MNT$sof_blob" && ! -e "$MNT${sof_blob}.debian" ]]; then
				cp "$MNT$sof_blob" "$MNT${sof_blob}.debian"
			fi
			mkdir -p "$MNT$(dirname "$sof_blob")"
			install -m 644 "$sof_blob" "$MNT$sof_blob"
		fi
	done

	if [[ -d /opt/waves/ciri.rt5682 ]]; then
		mkdir -p "$MNT/opt/waves/ciri.rt5682"
		rsync -a /opt/waves/ciri.rt5682/ "$MNT/opt/waves/ciri.rt5682/"
	fi

	log "Syncing patched libcamera under /usr/local"
	shopt -s nullglob
	libcam_libs=(/usr/local/lib/aarch64-linux-gnu/libcamera*.so*)
	shopt -u nullglob
	if [[ "${#libcam_libs[@]}" -gt 0 ]]; then
		mkdir -p "$MNT/usr/local/lib/aarch64-linux-gnu"
		rsync -a "${libcam_libs[@]}" "$MNT/usr/local/lib/aarch64-linux-gnu/"
	fi
	for libcam_dir in \
		/usr/local/lib/aarch64-linux-gnu/libcamera \
		/usr/local/libexec/aarch64-linux-gnu/libcamera \
		/usr/local/include/libcamera \
		/usr/local/share/libcamera; do
		if [[ -d "$libcam_dir" ]]; then
			mkdir -p "$MNT$libcam_dir"
			rsync -a --delete "$libcam_dir/" "$MNT$libcam_dir/"
		fi
	done
	sync_file /etc/ld.so.conf.d/00-ciri-libcamera.conf 644

	log "Syncing Ciri helper scripts, hooks, and configs"
	for helper in \
		/usr/local/bin/clevis-pin-tpm2 \
		/usr/local/sbin/ciri-update-kpart \
		/usr/local/sbin/ciri-enroll-tpm \
		/usr/local/sbin/ciri-install-emmc \
		/usr/local/sbin/ciri-update-emmc \
		/usr/local/sbin/ciri-grow-rootfs \
		/etc/initramfs-tools/hooks/ciri-tpm2-tcti \
		/usr/share/initramfs-tools/hooks/ciri-himax-fw \
		/usr/libexec/ciri-speaker-calibration \
		/usr/sbin/ciri-firmware-update; do
		sync_file "$helper" 755
	done

	for cfg in \
		/etc/initramfs-tools/conf.d/clevis-no-net.conf \
		/etc/modules-load.d/ciri-camera.conf \
		/etc/udev/rules.d/60-ciri-dma-heap.rules \
		/usr/share/pipewire/pipewire.conf.d/60-ciri-speaker-ceiling.conf \
		/usr/lib/udev/hwdb.d/61-ciri-accel.hwdb \
		/usr/lib/udev/rules.d/60-cpu-thermal-power-allocator.rules \
		/usr/lib/udev/rules.d/90-ciri-stylus-rotation.rules \
		/usr/share/libwacom/google-ciri-hxtp.tablet \
		/usr/lib/systemd/system/ciri-speaker-calibration.service \
		/usr/lib/NetworkManager/conf.d/99-ciri-wifi-no-powersave.conf \
		/usr/share/wireplumber/wireplumber.conf.d/51-ciri-disable-pro-audio.conf \
		/etc/chromium.d/ciri-v4l2; do
		sync_file "$cfg" 644
	done

	if [[ -d /usr/share/alsa/ucm2/conf.d/sof-mt8188_m983 ]]; then
		mkdir -p "$MNT/usr/share/alsa/ucm2/conf.d/sof-mt8188_m983"
		rsync -a /usr/share/alsa/ucm2/conf.d/sof-mt8188_m983/ "$MNT/usr/share/alsa/ucm2/conf.d/sof-mt8188_m983/"
	fi

	# Idempotently ensure required initramfs modules are listed
	mkdir -p "$MNT/etc/initramfs-tools"
	touch "$MNT/etc/initramfs-tools/modules"
	base_mods=(xhci_mtk mtu3 phy_mtk_tphy usb_storage uas sd_mod ext4 hid_himax)
	luks_mods=(
		pwm-mtk-disp
		pwm_bl
		phy-mtk-mipi-dsi-drv
		panel-himax-hx83102
		phy-mtk-dp
		mtk_dp
		mediatek-drm
		dm_crypt
		xts
		aes_ce_blk
		algif_skcipher
		tpm_tis_i2c_cr50
	)
	for mod in "${base_mods[@]}"; do
		if ! grep -qxF "$mod" "$MNT/etc/initramfs-tools/modules"; then
			printf '%s\n' "$mod" >> "$MNT/etc/initramfs-tools/modules"
		fi
	done
	if [[ "$TARGET_LUKS" -eq 1 ]]; then
		for mod in "${luks_mods[@]}"; do
			if ! grep -qxF "$mod" "$MNT/etc/initramfs-tools/modules"; then
				printf '%s\n' "$mod" >> "$MNT/etc/initramfs-tools/modules"
			fi
		done
	fi
fi

# 3. Rebuild depmod, ldconfig, hwdb, and initramfs inside target chroot
log "Updating depmod and initramfs for $KREL on target"
mount --bind /dev "$MNT/dev"
mount --bind /dev/pts "$MNT/dev/pts"
mount --bind /proc "$MNT/proc"
mount --bind /sys "$MNT/sys"
mount --bind /run "$MNT/run"

chroot "$MNT" /usr/bin/env -i \
	HOME=/root \
	PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
	LC_ALL=C.UTF-8 \
	depmod -a "$KREL"

if [[ "$KERNEL_ONLY" -eq 0 ]]; then
	chroot "$MNT" /usr/bin/env -i \
		HOME=/root \
		PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		LC_ALL=C.UTF-8 \
		ldconfig
	chroot "$MNT" /usr/bin/env -i \
		HOME=/root \
		PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		LC_ALL=C.UTF-8 \
		sh -c 'command -v systemd-hwdb >/dev/null 2>&1 && systemd-hwdb update || true'
fi

rm -f "$MNT/boot/initrd.img-$KREL"
chroot "$MNT" /usr/bin/env -i \
	HOME=/root \
	PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
	LC_ALL=C.UTF-8 \
	update-initramfs -c -k "$KREL"

initrd_list=$(chroot "$MNT" /usr/bin/env -i \
	PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
	lsinitramfs "/boot/initrd.img-$KREL")
if ! grep -q 'himax_i2chid_1002.bin' <<< "$initrd_list"; then
	die "Target initramfs is missing himax_i2chid_1002.bin; check ciri-himax-fw hook."
fi

if [[ "$TARGET_LUKS" -eq 1 ]]; then
	for req in \
		'sbin/cryptsetup' \
		'mediatek-drm\.ko' \
		'panel-himax-hx83102\.ko' \
		'pwm-mtk-disp\.ko' \
		'pwm_bl\.ko' \
		'phy-mtk-mipi-dsi-drv\.ko' \
		'phy-mtk-dp\.ko' \
		'mtk_dp\.ko'; do
		if ! grep -qE "$req" <<< "$initrd_list"; then
			die "Target initramfs is missing '$req' required for LUKS2 unlock on Ciri."
		fi
	done

	if [[ -e "$MNT/usr/bin/clevis-decrypt-tpm2" ]]; then
		for req in \
			'clevis-decrypt-tpm2' \
			'clevis-pin-tpm2' \
			'tpm2_unseal' \
			'libtss2-tcti-device\.so'; do
			if ! grep -qE "$req" <<< "$initrd_list"; then
				die "Target initramfs is missing '$req' required for Clevis TPM2 unlock on Ciri."
			fi
		done
	fi

	rm -rf "$MNT/tmp/initrd-check"
	chroot "$MNT" /usr/bin/env -i \
		PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		unmkinitramfs "/boot/initrd.img-$KREL" /tmp/initrd-check
	crypttab_in_initrd=$(find "$MNT/tmp/initrd-check" -path '*/cryptroot/crypttab' -type f | head -n 1 || true)
	if [[ -z "$crypttab_in_initrd" ]] || ! grep -q "UUID=$LUKS_UUID" "$crypttab_in_initrd"; then
		rm -rf "$MNT/tmp/initrd-check"
		die "Target initramfs cryptroot/crypttab does not contain UUID=$LUKS_UUID."
	fi
	rm -rf "$MNT/tmp/initrd-check"
fi

# 4. Pack, sign, verify, and flash Depthcharge FIT image to KERN-A
log "Packing and signing Depthcharge FIT image for $PART_KERN"
TMP_FIT=$(mktemp -d /tmp/ciri-emmc-update-fit.XXXXXX)
lz4 -z -9 -f "$MNT/boot/vmlinuz-$KREL" "$TMP_FIT/Image.lz4"

shopt -s nullglob
TGT_DTBS=("$MNT/usr/lib/linux-image-$KREL/mediatek"/mt8188-geralt-ciri-sku*.dtb)
shopt -u nullglob
[[ "${#TGT_DTBS[@]}" -gt 0 ]] || die "No Ciri DTBs found in target $MNT/usr/lib/linux-image-$KREL/mediatek"

dtb_args=()
for dtb in "${TGT_DTBS[@]}"; do
	dtb_args+=(-b "$dtb")
done

mkimage -f auto -A arm64 -T kernel -O linux -C lz4 \
	-n "Debian Ciri ($KREL)" \
	-i "$MNT/boot/initrd.img-$KREL" \
	"${dtb_args[@]}" \
	-d "$TMP_FIT/Image.lz4" \
	"$TMP_FIT/depthcharge.fit"

for node in $(fdtget -l "$TMP_FIT/depthcharge.fit" /images); do
	if [[ "$(fdtget "$TMP_FIT/depthcharge.fit" "/images/$node" type 2>/dev/null || true)" == "kernel" ]]; then
		fdtput -t s "$TMP_FIT/depthcharge.fit" "/images/$node" type kernel_noload
	fi
done
if [[ "${#TGT_DTBS[@]}" -gt 1 ]]; then
	fdtput -d "$TMP_FIT/depthcharge.fit" /configurations default
fi

printf '%s\n' "$CMDLINE" > "$TMP_FIT/cmdline.txt"
dd if=/dev/zero of="$TMP_FIT/empty.bin" bs=512 count=1 status=none

futility vbutil_kernel \
	--pack "$TMP_FIT/vmlinuz.kpart" \
	--version 1 \
	--arch aarch64 \
	--vmlinuz "$TMP_FIT/depthcharge.fit" \
	--config "$TMP_FIT/cmdline.txt" \
	--bootloader "$TMP_FIT/empty.bin" \
	--keyblock "$KEYBLOCK" \
	--signprivate "$SIGNPRIV"

futility vbutil_kernel --verify "$TMP_FIT/vmlinuz.kpart"

kpart_bytes=$(stat -c %s "$TMP_FIT/vmlinuz.kpart")
kern_max_bytes=$(blockdev --getsize64 "$PART_KERN")
if [[ "$kpart_bytes" -gt "$kern_max_bytes" ]]; then
	die "Signed kernel image ($kpart_bytes bytes) exceeds $PART_KERN size ($kern_max_bytes bytes)."
fi

log "Flashing signed kernel image ($((kpart_bytes / 1024 / 1024)) MiB) to $PART_KERN"
dd if="$TMP_FIT/vmlinuz.kpart" of="$PART_KERN" bs=4M conv=fsync

# Cleanly unmount and close target mapping
for sub in run sys proc dev/pts dev; do
	mountpoint -q "$MNT/$sub" && umount "$MNT/$sub"
done
sync
umount "$MNT"
rmdir "$MNT"
MNT=""

if [[ "$TARGET_LUKS" -eq 1 ]]; then
	udevadm settle 2>/dev/null || true
	cryptsetup close "$TARGET_MAPPER"
	TARGET_MAPPER=""
fi
sync

log "Update of $TARGET_REAL complete!"
cat <<DONE

Next steps:
  1. Shut down: sudo poweroff
  2. Unplug the USB drive.
  3. Power on in Developer Mode and select "Boot from internal disk".
  4. Verify the updated kernel is active with: uname -r
DONE
EOF
chmod 755 "$MNT/usr/local/sbin/ciri-update-emmc"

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

# Use root=/dev/mapper/<name> for LUKS, or root=UUID=... (not PARTUUID=%U/PARTNROFF=1,
# which initramfs-tools blkid cannot parse)
if [[ "$LUKS" -eq 1 ]]; then
	printf 'kern_guid=%%U root=/dev/mapper/%s rootwait rw console=tty1\n' "$LUKS_MAPPER" > "$FIT_DIR/cmdline.txt"
else
	printf 'kern_guid=%%U root=UUID=%s rootwait rw\n' "$ROOT_UUID" > "$FIT_DIR/cmdline.txt"
fi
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

e2fsck -f -p "$ROOT_DEV" || true
if [[ "$LUKS" -eq 1 ]]; then
	udevadm settle 2>/dev/null || true
	cryptsetup close "$LUKS_HOST_MAPPER"
	LUKS_HOST_MAPPER=""
fi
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
if [[ "$LUKS" -eq 1 ]]; then
	cat <<EOF

LUKS2 root encryption:
  Enabled on ROOT-A (mapper: /dev/mapper/$LUKS_MAPPER, UUID: $LUKS_UUID).
  Enter your passphrase on the internal screen at boot (detachable or USB keyboard).
  After booting on Ciri, optionally run 'sudo ciri-enroll-tpm' to enable TPM2 auto-unlock via Clevis.
EOF
fi
