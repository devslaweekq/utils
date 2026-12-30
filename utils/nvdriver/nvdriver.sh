#!/usr/bin/env bash
# nvdriver (nvidia_rs.ko) install runbook — Ubuntu / Debian / Pop!_OS
# Based on: https://github.com/nvdriver/nvdriver/blob/master/docs/INSTALL.md
NVDRIVER_RAW="https://raw.githubusercontent.com/nvdriver/nvdriver/master"

# Step 1 — Install Build Prerequisites
sudo apt update
sudo apt install -y \
  build-essential git curl python3 binutils kmod zstd mokutil \
  linux-headers-"$(uname -r)"
# If your kernel was built with Clang/LLVM, also install: clang lld llvm

# Step 1b — Stock NVIDIA driver branch (nvdriver supports 580 / 615 / 620 / 621 only)
nv_userspace_version() {
  local lib
  lib="$(readlink -f /usr/lib/x86_64-linux-gnu/libcuda.so.1 2>/dev/null)" && [ -e "$lib" ] || lib=""
  printf '%s' "${lib##*.so.}"
}
NV_VER="$(nv_userspace_version)"
if ! [[ "$NV_VER" =~ ^(580|615|620|621)\. ]]; then
  echo "Stock NVIDIA userspace '${NV_VER:-not installed}' is not supported by nvdriver; switching to the 580 branch."
  # Package names are for Ubuntu 26.04. apt swaps the old stack by itself:
  # the 580 packages conflict with their 595 twins.
  # 580.196.07 ships its own GSP blob; 580.178.04 is the release the module looks for by default.
  if ! sudo apt install nvidia-driver-580-open nvidia-firmware-580-580.178.04; then
    echo "ERROR: apt could not install the 580 driver (see its output above)." >&2
    exit 1
  fi
  NV_VER="$(nv_userspace_version)"
  if ! [[ "$NV_VER" =~ ^(580|615|620|621)\. ]]; then
    echo "ERROR: stock NVIDIA userspace is still '${NV_VER:-not installed}' (was the apt change confirmed?)." >&2
    exit 1
  fi
  sudo apt autoremove
  echo "Stock NVIDIA userspace is now $NV_VER. Reboot, check 'nvidia-smi', then rerun this script."
  exit 0
fi
echo "Stock NVIDIA userspace: $NV_VER"

# Step 2 — Install Rust (rustup)
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
source "$HOME/.cargo/env"

# Everything below must run inside the repo dir
cd ~ || exit 1
# First run clones the repo; reruns fast-forward the existing clone
if [ -d nvdriver/.git ]; then
  git -C nvdriver pull --ff-only
else
  git clone https://github.com/nvdriver/nvdriver.git
fi
cd nvdriver || exit 1

# rustup downloads the pinned toolchain from rust-toolchain.toml automatically
rustc --version
# x86_64-unknown-none must be installed; add it if missing
rustup target list --installed | grep -q x86_64-unknown-none || rustup target add x86_64-unknown-none

# Steps 3–4 — Secure Boot check + Build & Install (if/else)
# IMPORTANT: ./install.sh relies on mokutil and treats a FAILED check as
# Secure Boot disabled — then the kernel rejects the unsigned modules.
SB_STATE="$(mokutil --sb-state 2>/dev/null)"
if [ -z "$SB_STATE" ]; then
  echo "ERROR: 'mokutil --sb-state' failed — install/fix mokutil first (INSTALL.md Step 3)" >&2
  exit 1
fi
echo "$SB_STATE"

# Read-only installation preflight (advisory only: no build, no GPU access, no changes)
python3 tools/install_preflight.py

# Pop!_OS / system76-power only: 'integrated' mode removes the dGPU from the PCI bus
# if command -v system76-power >/dev/null 2>&1 && [ "$(system76-power graphics)" = "integrated" ]; then
#   sudo system76-power graphics hybrid && sudo reboot   # mode change needs a reboot
#   # after reboot: lspci -nnk and rerun tools/install_preflight.py
# fi

# A bare `curl | bash` will not work here: install.sh builds the modules from the
# ~/nvdriver sources (Step 2), so run it from the repo checkout. With Secure Boot
# OFF there is nothing to enroll and install.sh skips signing by itself.
if echo "$SB_STATE" | grep -q "SecureBoot enabled"; then
  # --- Step 3, Secure Boot ON: make sure a MOK is enrolled (Ubuntu/Debian) ---
  # Decide by the message, not the exit code: upstream install.sh warns that
  # mokutil exits non-zero when the key IS already enrolled.
  MOK_TEST="$(sudo mokutil --test-key /var/lib/shim-signed/mok/MOK.der 2>&1 || true)"
  if grep -q "is already enrolled" <<<"$MOK_TEST"; then
    echo "MOK is already enrolled — skipping enrollment"
  else
    # First-time enrollment: create the key and queue it for MokManager
    sudo update-secureboot-policy --new-key
    sudo mokutil --import /var/lib/shim-signed/mok/MOK.der
    # Enrollment completes only after the reboot, in the blue MokManager screen
    echo "Reboot, choose 'Enroll MOK', then rerun this script to continue with the install."
    read -rp "Reboot now? [y/N] " answer
    [[ "$answer" == [yY]* ]] && sudo reboot
    exit 0
  fi
  # --- Step 4, Secure Boot ON: install.sh signs the modules with the enrolled MOK itself ---
fi

# Workaround for nvdriver/nvdriver#5093 (master since #5049, 2026-12-30): install.sh
# builds but does not install nvidia_rs_dma_retention.ko, while nvidia_rs.ko imports
# nvdriver_pci_{recover_claim,drain_dma,reap_claim_dma,release_claim} from it, so its
# own `modprobe nvidia_rs` fails with "Unknown symbol". Pre-install the module; the
# depmod inside install.sh then resolves the dependency and loads both. Harmless
# again once the issue is fixed upstream (the copy is skipped when the file exists).
DMA_RET_KO="/lib/modules/$(uname -r)/updates/nvdriver/nvidia_rs_dma_retention.ko"
if [ -f kernel-open/nvidia_rs_dma_retention.ko ] && [ ! -f "$DMA_RET_KO" ]; then
  if echo "$SB_STATE" | grep -q "SecureBoot enabled"; then
    sudo /lib/modules/"$(uname -r)"/build/scripts/sign-file sha256 \
      /var/lib/shim-signed/mok/MOK.priv /var/lib/shim-signed/mok/MOK.der \
      kernel-open/nvidia_rs_dma_retention.ko
  fi
  sudo install -d -m 0755 "$(dirname "$DMA_RET_KO")"
  sudo install -m 0644 kernel-open/nvidia_rs_dma_retention.ko "$DMA_RET_KO"
  echo "note: pre-installed nvidia_rs_dma_retention.ko (upstream install.sh misses it, nvdriver/nvdriver#5093)"
fi

# --- Step 4: build, install and reload (install.sh signs under Secure Boot) ---
./install.sh || {
  echo "ERROR: ./install.sh failed; the kernel log names the reason:" >&2
  echo "       sudo dmesg | grep -iE 'nvidia_rs|Unknown symbol' | tail -n 30" >&2
  exit 1
}

# Default install is TRIAL mode (loads for the current boot only).
# To make nvidia_rs the permanent display driver (blacklists stock nvidia*):
#   AUTOLOAD=1 ./install.sh
# After a reboot the machine is back on stock nvidia; to run and verify the trial
# again from a TTY use the companion script next to this file: ./nvdriver-trial.sh
# (start | status | restore).

# Step 5 — Rebuild Initramfs, Reboot & Verify
# Needed for AUTOLOAD=1 (blacklist must take effect in early boot); harmless in trial mode
sudo update-initramfs -u
# Trial mode (AUTOLOAD=0) writes no blacklist, so a reboot brings the stock driver
# back. nvidia_rs can only take the GPU in a boot where stock nvidia was unloaded:
# free the GPU first (see the note at the namespace launcher below).

# Verify the running driver
lsmod | grep nvidia_rs
# dmesg needs sudo here: kernel.dmesg_restrict=1 hides the log from plain users,
# which is exactly where the insert error (e.g. "Unknown symbol ...") is named
sudo dmesg | grep -i nvidia_rs | tail -n 30
# When stock nvidia.ko is unloaded, run NVML/CUDA clients via the namespace launcher
# (find your BDF with: lspci -D | grep -i nvidia):
if [ ! -c /dev/nvidia-rs-rmapi-ctl ]; then
  echo "note: /dev/nvidia-rs-rmapi-ctl does not exist — nvidia_rs did not load;"
  echo "      the reason is in the kernel log: sudo dmesg | grep -i nvidia_rs | tail -n 30"
elif [ ! -c /dev/nvidia-rs-rmapi-gpu0 ]; then
  echo "note: nvidia_rs is loaded but has not taken the GPU (/dev/nvidia-rs-rmapi-gpu0 missing):"
  echo "      stock nvidia still owns the card while its holders are alive (sudo lsof /dev/nvidia*)."
  echo "      On a desktop the holder is the session itself (gnome-shell holds /dev/nvidia-modeset),"
  echo "      so log out, switch to a TTY (Ctrl+Alt+F3) and from there:"
  echo "      sudo systemctl stop gdm3 && sudo pkill -f nvidia-persistenced"
  echo "      sudo rmmod nvidia_uvm nvidia_drm nvidia_modeset nvidia && ./nvdriver.sh"
else
  sudo python3 tools/rmapi_namespace_launcher.py \
    --gpu-node 0=/dev/nvidia-rs-rmapi-gpu0 \
    --bdf 0=0000:01:00.0 -- nvidia-smi
fi

# Check native Linux hwmon telemetry (works even without nvidia-smi):
for h in /sys/class/hwmon/hwmon*; do
  [ "$(cat "$h/name" 2>/dev/null)" = "nvdriver" ] && \
    echo "$h: temp=$(($(cat "$h/temp1_input")/1000))C gpc=$(cat "$h/gpc_clock_mhz")MHz mem=$(cat "$h/mem_clock_mhz")MHz"
done

# sudo apt-mark hold $(dpkg -l | awk '/^ii/ && /nvidia|libnvidia/ {print $2}')
# apt-mark showhold
# sudo apt-mark unhold $(apt-mark showhold | grep -E 'nvidia|libnvidia')

# Rolling Back / Uninstalling (return to stock nvidia / nouveau)
# Manual rollback (NOT executed by a normal run, so it cannot wipe a fresh install):
# curl -fsSL "$NVDRIVER_RAW/uninstall.sh" -o /tmp/nvdriver-uninstall.sh && sudo bash /tmp/nvdriver-uninstall.sh
# (removes installer-managed files only; full manual cleanup below)
# Full manual removal:
# sudo systemctl disable --now nvdriver-devnodes.service 2>/dev/null || true
# sudo rm -f \
#   /etc/modprobe.d/nvdriver.conf \
#   /etc/modules-load.d/nvdriver.conf \
#   /etc/udev/rules.d/70-nvdriver.rules \
#   /etc/systemd/system/nvdriver-devnodes.service \
#   /etc/systemd/system/nvidia-cdi-refresh.service.d/10-nvdriver-dev-char.conf \
#   /usr/local/sbin/nvdriver-bind-dev-nodes \
#   /usr/local/sbin/nvdriver-cdi-patch
# sudo rm -rf "/lib/modules/$(uname -r)/updates/nvdriver"
# sudo depmod -a
# sudo systemctl daemon-reload
# # Rebuild your distro's initramfs (update-initramfs -u / dracut --force --regenerate-all / mkinitcpio -P)
# sudo reboot
