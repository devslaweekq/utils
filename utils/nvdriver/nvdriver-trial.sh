#!/usr/bin/env bash
# nvdriver-trial.sh — bring up and verify nvidia_rs from a TTY after ./nvdriver.sh (AUTOLOAD=0).
#
# After the install and a reboot the machine boots with the STOCK nvidia driver — that is
# how trial mode works: no blacklist is written, so the desktop always stays safe. The
# nvidia_rs modules stay installed on disk (/lib/modules/$(uname -r)/updates/nvdriver +
# options in /etc/modprobe.d/nvdriver.conf), nothing needs rebuilding. This script does
# everything from a text console:
#
#   ./nvdriver-trial.sh           free the GPU, unload stock, load nvidia_rs, verify it
#                                 owns the card, and run nvidia-smi
#   ./nvdriver-trial.sh status    show the current state only (changes nothing)
#   ./nvdriver-trial.sh restore   give the card back to stock nvidia and start gdm3
#
# Run it AFTER logging out of the GUI session, from a TTY (Ctrl+Alt+F3): stopping gdm3
# kills the session together with any terminal opened inside GNOME.
# The simplest rollback after testing is a reboot: stock comes back on its own.
#
# The card only moves to nvidia_rs if stock nvidia is unloaded at modprobe time. Stock
# keepers (nvidia-persistenced, docker/cdi, the GNOME session) tend to come back to life,
# so the script unloads stock and loads nvidia_rs as one continuous step, with no pauses.
set -u

NVDRIVER_DIR="${NVDRIVER_DIR:-$HOME/nvdriver}"
CTL_NODE=/dev/nvidia-rs-rmapi-ctl
UVM_NODE=/dev/nvidia-rs-uvm
GPU_NODE=/dev/nvidia-rs-rmapi-gpu0
KREL="$(uname -r)"

# BDF of the single NVIDIA card (for several cards set it manually: BDF=0000:01:00.0 ./…)
BDF="${BDF:-$(lspci -D 2>/dev/null | grep -i nvidia | grep -iE '3D controller|VGA compatible|Display' | head -n1 | cut -d' ' -f1)}"

die() { echo "ERROR: $*" >&2; exit 1; }
note() { echo "note: $*"; }
module_loaded() { grep -q "^$1 " <<<"$(lsmod 2>/dev/null)"; }
gpu_holders() { sudo lsof -w /dev/nvidia* 2>/dev/null | awk 'NR>1 {print $1}' | sort -u; }

card_driver() {
  [ -n "${BDF:-}" ] && [ -e "/sys/bus/pci/devices/$BDF/driver" ] \
    && basename "$(readlink -f "/sys/bus/pci/devices/$BDF/driver")" || echo "-"
}

print_status() {
  echo "== modules =="
  lsmod | grep -E '^nvidia' || echo "(nvidia* not loaded)"
  echo "== nvidia_rs nodes =="
  local n
  for n in "$CTL_NODE" "$GPU_NODE" "$UVM_NODE"; do
    if [ -e "$n" ]; then ls -l "$n"; else echo "(missing $n)"; fi
  done
  echo "== owner of card ${BDF:-?} =="
  echo "driver: $(card_driver)"
  echo "== holders of /dev/nvidia* =="
  gpu_holders || true
  echo "== hwmon telemetry (works without nvidia-smi too) =="
  local h temp
  for h in /sys/class/hwmon/hwmon*; do
    [ "$(cat "$h/name" 2>/dev/null)" = "nvdriver" ] || continue
    temp=$(($(cat "$h/temp1_input" 2>/dev/null || echo 0) / 1000))
    echo "$h: temp=${temp}C gpc=$(cat "$h/gpc_clock_mhz" 2>/dev/null || echo '?')MHz mem=$(cat "$h/mem_clock_mhz" 2>/dev/null || echo '?')MHz"
  done
}

# Stop everything able to (re)load stock nvidia or hold /dev/nvidia*.
kill_stock_keepers() {
  echo "== stopping the GUI session, persistenced and the docker stack =="
  sudo systemctl stop gdm3 2>/dev/null || sudo systemctl stop gdm 2>/dev/null || true
  sudo systemctl stop docker.socket docker.service containerd nvidia-cdi-refresh.service \
    nvidia-persistenced.service 2>/dev/null || true
  # persistenced can survive systemctl stop (a process outside the unit) and restart —
  # keep killing it in a loop until lsof comes back empty.
  local i holders
  for i in 1 2 3 4 5; do
    sudo pkill -f nvidia-persistenced 2>/dev/null || true
    sleep 1
    holders="$(gpu_holders)"
    [ -z "$holders" ] && return 0
    echo "attempt $i: still held by: $(echo "$holders" | tr '\n' ' ')"
    # the session does not die instantly — give the non-persistenced ones more time
    sleep 4
  done
  echo "Holders of /dev/nvidia* will not let go:" >&2
  gpu_holders >&2
  return 1
}

unload_stock() {
  local m
  for m in nvidia_drm nvidia_modeset nvidia_uvm nvidia; do
    module_loaded "$m" || continue
    sudo rmmod "$m" 2>/dev/null || {
      echo "failed to unload $m; holders: $(gpu_holders | tr '\n' ' ')" >&2
      echo "the kernel says why: sudo dmesg | tail -n 10" >&2
      return 1
    }
  done
}

# Unload the nvidia_rs stack (for example one stuck without the card) before a clean start.
unload_rs() {
  local m
  for m in nvidia_rs_drm nvidia_rs_modeset nvidia_rs_peermem nvidia_rs_modeset_bridge \
           nvidia_rs_uvm_bridge nvidia_rs nvidia_rs_dma_retention; do
    module_loaded "$m" || continue
    sudo rmmod "$m" 2>/dev/null || note "$m did not unload (continuing; see sudo dmesg | tail)"
  done
}

load_and_verify() {
  echo "== loading nvidia_rs (options come from /etc/modprobe.d/nvdriver.conf) =="
  sudo modprobe nvidia_rs || die "modprobe nvidia_rs: see sudo dmesg | grep -i nvidia_rs | tail -n 30"
  sudo modprobe nvidia_rs_uvm_bridge 2>/dev/null || note "nvidia_rs_uvm_bridge did not insert (not critical for the CUDA trial)"
  sudo modprobe nvidia_rs_modeset_bridge 2>/dev/null || true
  # the card may have been taken in a race — bind it to nvidia_rs explicitly
  if [ "$(card_driver)" != "nvidia_rs" ] && [ -d /sys/bus/pci/drivers/nvidia_rs ]; then
    note "card is not on nvidia_rs yet, binding explicitly"
    echo "$BDF" | sudo tee /sys/bus/pci/drivers/nvidia_rs/bind >/dev/null 2>&1 || true
  fi
  local i
  for i in $(seq 1 15); do [ -c "$GPU_NODE" ] && break; sleep 1; done
  [ -c "$GPU_NODE" ] || die "node $GPU_NODE did not appear, card is on '$(card_driver)' (see sudo dmesg | grep -i nvidia_rs | tail -n 30)"

  echo "== verification =="
  lsmod | grep -E '^nvidia_rs'
  echo "owner of $BDF: $(card_driver)"
  sudo dmesg | grep -i nvidia_rs | tail -n 15

  echo "== nvidia-smi via the namespace launcher =="
  cd "$NVDRIVER_DIR" || die "no directory $NVDRIVER_DIR (reinstall with ./nvdriver.sh)"
  sudo python3 tools/rmapi_namespace_launcher.py \
    --gpu-node "0=$GPU_NODE" \
    --bdf "0=$BDF" -- nvidia-smi || die "launcher/nvidia-smi failed"

  echo
  echo "DONE: the card is on nvidia_rs. Run CUDA programs through the launcher as well, for example:"
  echo "  cd $NVDRIVER_DIR && sudo python3 tools/rmapi_namespace_launcher.py \\"
  echo "    --gpu-node 0=$GPU_NODE --bdf 0=$BDF -- <your program>"
  echo "To give the card back and restore the desktop:  ./nvdriver-trial.sh restore   (or just reboot)."
}

restore_stock() {
  echo "== giving the card back to stock nvidia =="
  if [ -d /sys/bus/pci/drivers/nvidia_rs ]; then
    for dev in /sys/bus/pci/drivers/nvidia_rs/[0-9a-f][0-9a-f][0-9a-f][0-9a-f]:*; do
      [ -e "$dev" ] || continue
      echo "$(basename "$dev")" | sudo tee /sys/bus/pci/drivers/nvidia_rs/unbind >/dev/null 2>&1 || true
    done
  fi
  unload_rs
  sudo modprobe nvidia || die "stock nvidia did not load; a plain reboot is the reliable way back."
  sudo modprobe nvidia_uvm nvidia_modeset nvidia_drm 2>/dev/null || true
  sudo systemctl start nvidia-persistenced.service docker.socket docker.service 2>/dev/null || true
  echo "== starting gdm3 =="
  sudo systemctl start gdm3 2>/dev/null || sudo systemctl start gdm 2>/dev/null || echo "WARN: gdm did not start: sudo systemctl start gdm3 (or reboot)."
  echo "DONE: stock owns the card, the session is coming up."
}

case "${1:-start}" in
  start)
    [ -n "$BDF" ] || die "could not detect the card BDF; set it manually: BDF=0000:01:00.0 $0"
    [ -d "$NVDRIVER_DIR" ] || die "no $NVDRIVER_DIR (run ./nvdriver.sh first)"
    if [ -c "$GPU_NODE" ]; then
      echo "nvidia_rs already owns the card; state:"
      print_status
      exit 0
    fi
    # nvidia_rs may sit loaded without the card (stock never gave it up) — restart cleanly
    # A terminal inside GNOME would die together with the session when gdm3 stops — refuse.
    if [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] && [ -z "${FORCE_TTY:-}" ]; then
      die "this looks like a run from inside the GUI session. Log out, switch to a TTY (Ctrl+Alt+F3) and run it from there (or FORCE_TTY=1 at your own risk)."
    fi
    module_loaded nvidia_rs && { echo "== unloading nvidia_rs stuck without the card =="; unload_rs; }
    kill_stock_keepers || die "free /dev/nvidia* (list above) and rerun."
    unload_stock || die "stock did not unload — see the output above."
    load_and_verify
    ;;
  status) print_status ;;
  restore) restore_stock ;;
  *) echo "usage: $0 [start|status|restore]" >&2; exit 2 ;;
esac
