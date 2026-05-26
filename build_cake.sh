#!/usr/bin/env bash
# build_cake.sh — Build sch_cake kernel module for Jetson Nano (L4T 4.9.x-tegra)
# Handles the NVIDIA-specific kernel header packages that apt can't find directly.
set -euo pipefail

KERNEL_VER="$(uname -r)"
KDIR="/lib/modules/${KERNEL_VER}/build"

echo "=== Building sch_cake for kernel ${KERNEL_VER} ==="
echo ""

# ── Step 1: Ensure kernel headers/source are available ──────────────────

ensure_headers() {
    # Already have headers?
    if [ -f "${KDIR}/Makefile" ]; then
        echo "[1/6] Kernel headers already present at ${KDIR}"
        return 0
    fi

    echo "[1/6] Installing kernel headers for ${KERNEL_VER} ..."

    # Strategy A: NVIDIA L4T kernel headers package
    echo "  Trying nvidia-l4t-kernel-headers ..."
    if sudo apt-get install -y nvidia-l4t-kernel-headers 2>/dev/null; then
        if [ -f "${KDIR}/Makefile" ]; then
            echo "  OK: headers installed via nvidia-l4t-kernel-headers"
            return 0
        fi
    fi

    # Strategy B: NVIDIA L4T kernel source package (full source, needs modules_prepare)
    echo "  Trying nvidia-l4t-kernel-source ..."
    if sudo apt-get install -y nvidia-l4t-kernel-source 2>/dev/null; then
        local src_dir="/usr/src/kernel-4.9"
        if [ ! -d "${src_dir}" ]; then
            # Try finding the source
            src_dir="$(find /usr/src -maxdepth 1 -name 'kernel-*' -type d 2>/dev/null | head -1)"
        fi
        if [ -d "${src_dir}" ]; then
            echo "  Kernel source found at ${src_dir}, preparing ..."
            # Point KDIR to the source tree and prepare it
            ensure_kdir_symlink "${src_dir}"
            cd "${src_dir}"
            sudo make modules_prepare -j"$(nproc)" 2>&1 | tail -1
            if [ -f "${KDIR}/Makefile" ]; then
                echo "  OK: kernel source prepared"
                return 0
            fi
        fi
    fi

    # Strategy C: Search for any installed kernel source
    echo "  Searching for existing kernel source ..."
    local found_src
    found_src="$(find /usr/src -maxdepth 2 -name 'Makefile' -path '*/kernel*' 2>/dev/null | head -1)"
    if [ -n "${found_src}" ]; then
        local src_dir
        src_dir="$(dirname "${found_src}")"
        echo "  Found kernel source at ${src_dir}, preparing ..."
        ensure_kdir_symlink "${src_dir}"
        cd "${src_dir}"
        sudo make modules_prepare -j"$(nproc)" 2>&1 | tail -1
        if [ -f "${KDIR}/Makefile" ]; then
            echo "  OK: kernel source prepared"
            return 0
        fi
    fi

    # Strategy D: Download L4T kernel source from NVIDIA public archive
    echo "  Downloading L4T kernel source from NVIDIA ..."
    local l4t_url="https://developer.nvidia.com/embedded/l4t/r32.7.2/release/r32.7.2_t210_ref_source.tbz2"
    local tmpdir
    tmpdir="$(mktemp -d)"

    echo "  Downloading (this may take a while) ..."
    if curl -fSL -o "${tmpdir}/l4t_source.tbz2" "${l4t_url}" 2>/dev/null; then
        echo "  Extracting kernel source ..."
        sudo tar xf "${tmpdir}/l4t_source.tbz2" -C /usr/src/ --strip-components=1 \
            "Linux_for_Tegra/source/public/kernel/kernel-4.9/" 2>/dev/null || \
        sudo tar xf "${tmpdir}/l4t_source.tbz2" -C /usr/src/ 2>/dev/null

        rm -rf "${tmpdir}"

        # Find extracted source
        found_src="$(find /usr/src -maxdepth 2 -name 'Makefile' -path '*4.9*' 2>/dev/null | head -1)"
        if [ -n "${found_src}" ]; then
            src_dir="$(dirname "${found_src}")"
            echo "  Kernel source at ${src_dir}, preparing ..."
            ensure_kdir_symlink "${src_dir}"
            cd "${src_dir}"

            # Generate .config from running kernel
            sudo modprobe configs 2>/dev/null || true
            if [ -f /proc/config.gz ]; then
                zcat /proc/config.gz | sudo tee .config > /dev/null
            else
                echo "  Warning: /proc/config.gz not available, using defconfig"
                sudo make tegra_defconfig
            fi
            sudo make modules_prepare -j"$(nproc)" 2>&1 | tail -3
            if [ -f "${KDIR}/Makefile" ]; then
                echo "  OK: kernel source prepared from NVIDIA archive"
                return 0
            fi
        fi
    else
        rm -rf "${tmpdir}"
    fi

    echo ""
    echo "ERROR: Could not obtain kernel headers for ${KERNEL_VER}."
    echo ""
    echo "Manual steps:"
    echo "  1. Install JetPack SDK components:"
    echo "     sudo apt-get install nvidia-l4t-kernel-headers"
    echo "  2. Or download L4T source from:"
    echo "     https://developer.nvidia.com/embedded/linux-tegra-archive"
    echo "  3. Extract, then: cd kernel-4.9 && make modules_prepare"
    exit 1
}

ensure_kdir_symlink() {
    local src_dir="$1"
    sudo mkdir -p "$(dirname "${KDIR}")"
    if [ ! -e "${KDIR}" ]; then
        sudo ln -s "${src_dir}" "${KDIR}"
    elif [ -L "${KDIR}" ]; then
        sudo rm "${KDIR}"
        sudo ln -s "${src_dir}" "${KDIR}"
    fi
}

ensure_headers

# ── Step 2: Build dependencies ──────────────────────────────────────────

echo "[2/6] Installing build dependencies..."
sudo apt-get install -y build-essential kmod git

# ── Step 3: Download sch_cake source ─────────────────────────────────────

WORKDIR="$(mktemp -d)"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT

echo "[3/6] Downloading sch_cake source..."
cd "$WORKDIR"
if git clone https://github.com/dtaht/sch_cake.git 2>/dev/null; then
    cd sch_cake
else
    echo "  git clone failed, trying tarball ..."
    curl -sL https://github.com/dtaht/sch_cake/archive/refs/heads/master.tar.gz | tar xz
    cd sch_cake-master
fi

# ── Step 4: Patch Makefile if needed for out-of-tree build ───────────────

echo "[4/6] Preparing build ..."
if [ ! -f Makefile ] && [ -f Makefile.kernel ]; then
    # Some versions use Makefile.kernel for out-of-tree
    ln -s Makefile.kernel Makefile 2>/dev/null || true
fi

# Ensure the Makefile references KERNEL_DIR correctly
if grep -q 'KERNEL_DIR' Makefile 2>/dev/null; then
    export KERNEL_DIR="${KDIR}"
    echo "  KERNEL_DIR=${KDIR}"
else
    # Try passing KDIR directly
    export KDIR="${KDIR}"
    echo "  KDIR=${KDIR}"
fi

# ── Step 5: Compile ──────────────────────────────────────────────────────

echo "[5/6] Compiling sch_cake ..."
make -j"$(nproc)" 2>&1 || {
    echo ""
    echo "ERROR: Compilation failed."
    echo "This usually means kernel headers don't match your running kernel."
    echo "Ensure the headers at ${KDIR} match kernel ${KERNEL_VER}."
    echo "Try: cat ${KDIR}/Makefile | head -5"
    exit 1
}

if [ ! -f sch_cake.ko ]; then
    echo "ERROR: sch_cake.ko not found after build"
    exit 1
fi

# ── Step 6: Install and load ────────────────────────────────────────────

echo "[6/6] Installing sch_cake module ..."
sudo mkdir -p "/lib/modules/${KERNEL_VER}/extra"
sudo cp sch_cake.ko "/lib/modules/${KERNEL_VER}/extra/"
sudo depmod -a "${KERNEL_VER}"

# Remove any existing module from cache
sudo modprobe -r sch_cake 2>/dev/null || true
sudo modprobe sch_cake

if lsmod | grep -q sch_cake; then
    echo ""
    echo "========================================="
    echo "  SUCCESS: sch_cake loaded!"
    echo "  Kernel: ${KERNEL_VER}"
    echo "  Module: /lib/modules/${KERNEL_VER}/extra/sch_cake.ko"
    echo "========================================="
    echo ""
    echo "Verify: tc qdisc list | grep cake"
else
    echo ""
    echo "WARNING: Module installed but failed to load."
    echo "Check: dmesg | tail -20"
    exit 1
fi

echo "Enabling auto-load on boot ..."
echo "sch_cake" | sudo tee /etc/modules-load.d/sch_cake.conf
echo "Done. sch_cake will load automatically on next boot."
