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

# Step 2 — Install Rust (rustup)
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
source "$HOME/.cargo/env"

# Everything below must run inside the repo dir
cd ~
git clone https://github.com/nvdriver/nvdriver.git
cd nvdriver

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
# ~/nvdriver sources (Step 2), so fetch it by direct link and run it from the repo.
if echo "$SB_STATE" | grep -q "SecureBoot enabled"; then
  # --- Step 3, Secure Boot ON: make sure a MOK is enrolled (Ubuntu/Debian) ---
  if sudo mokutil --test-key /var/lib/shim-signed/mok/MOK.der >/dev/null 2>&1; then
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
  ./install.sh
  # curl -fsSL "$NVDRIVER_RAW/install.sh" -o install.sh
  # bash install.sh
else
  # --- Steps 3+4, Secure Boot OFF: nothing to enroll, plain install without signing ---
  ./install.sh
  # curl -fsSL "$NVDRIVER_RAW/install.sh" -o install.sh
  # bash install.sh
fi

# Default install is TRIAL mode (loads for the current boot only).
# To make nvidia_rs the permanent display driver (blacklists stock nvidia*):
#   AUTOLOAD=1 ./install.sh

# Step 5 — Rebuild Initramfs, Reboot & Verify
# Needed for AUTOLOAD=1 (blacklist must take effect in early boot); harmless in trial mode
sudo update-initramfs -u
# If stock nvidia.ko already initialized the GPU this boot, reboot once first:
# sudo reboot

# Verify the running driver
lsmod | grep nvidia_rs
dmesg | grep -i nvidia_rs | tail -n 30
# When stock nvidia.ko is unloaded, run NVML/CUDA clients via the namespace launcher
# (find your BDF with: lspci -D | grep -i nvidia):
sudo python3 tools/rmapi_namespace_launcher.py \
  --gpu-node 0=/dev/nvidia-rs-rmapi-gpu0 \
  --bdf 0=0000:01:00.0 -- nvidia-smi

# Check native Linux hwmon telemetry (works even without nvidia-smi):
for h in /sys/class/hwmon/hwmon*; do
  [ "$(cat "$h/name" 2>/dev/null)" = "nvdriver" ] && \
    echo "$h: temp=$(($(cat "$h/temp1_input")/1000))C gpc=$(cat "$h/gpc_clock_mhz")MHz mem=$(cat "$h/mem_clock_mhz")MHz"
done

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
