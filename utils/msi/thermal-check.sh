#!/bin/bash

# ./utils/msi/thermal-check.sh [idle_sec=60] [load_sec=180] [cool_sec=60] [burst_sec=40] [four_sec=60]
#                              [cold_temp=65] [cold_max=180]
#
# Full thermal check of the laptop:
#   system info -> idle -> burst (cold start, 0.5 s step) -> 4 P-cores -> full CPU load -> cooldown.
# Writes ~/thermal-report-<stamp>/report.txt (+ raw logs) and a .tar.gz to hand to service.
# Does not change any fan / shift / power settings: it measures the mode that is set now.
# Before the burst / 4-core / full-load phases it waits until the package is <= cold_temp °C,
# or stops cooling down (< 1 °C drop in 30 s), or cold_max s pass, so that every phase starts
# from a comparable state; the live progress line goes to the terminal only, not to report.txt.
# A phase length of 0 skips that phase. Expect ~10-15 min with the defaults.

set -u

IDLE_SECS=${1:-60}
LOAD_SECS=${2:-180}
COOL_SECS=${3:-60}
BURST_SECS=${4:-40}
FOUR_SECS=${5:-60}
COLD_TEMP=${6:-65}   # start burst / 4-core / full-load phases when Package <= this, °C
COLD_MAX=${7:-180}   # ...but never wait longer than this, s
INTERVAL=2
BURST_INTERVAL=0.5

# Intel Core i7-12700H (ARK, intel.com product 132228): Processor Base Power 45 W,
# Maximum Turbo Power 115 W, Minimum Assured Power 35 W, P-core max turbo 4.70 GHz,
# E-core max turbo 3.50 GHz, TJunction 100 °C. Used only for the comparison section.

for v in "$IDLE_SECS" "$LOAD_SECS" "$COOL_SECS" "$BURST_SECS" "$FOUR_SECS" "$COLD_TEMP" "$COLD_MAX"; do
  [[ $v =~ ^[0-9]+$ ]] || { echo "Usage: $0 [idle_sec] [load_sec] [cool_sec] [burst_sec] [four_sec] [cold_temp] [cold_max]"; exit 1; }
done

if [ "$EUID" -ne 0 ]; then
  exec sudo bash "$0" "$@"
fi

if ! command -v turbostat >/dev/null; then
  echo "turbostat is missing: sudo apt install linux-tools-common linux-tools-$(uname -r)"
  exit 1
fi
if ! command -v sensors >/dev/null; then
  echo "sensors is missing: sudo apt install lm-sensors"
  exit 1
fi
modprobe msr 2>/dev/null

# The /usr/bin/turbostat wrapper on Ubuntu refuses to run on a kernel that has no matching
# linux-tools package (e.g. XanMod). Probe every candidate with a real 1-iteration run.
TURBOSTAT=
for cand in "$(command -v turbostat)" $(ls -1 /usr/lib/linux-tools/*/turbostat 2>/dev/null | sort -rV); do
  [ -x "$cand" ] || continue
  if "$cand" --quiet --interval 1 --num_iterations 1 --show Core,PkgTmp --out /dev/null >/dev/null 2>&1; then
    TURBOSTAT=$cand
    break
  fi
done
if [ -z "$TURBOSTAT" ]; then
  echo "turbostat fails to run on kernel $(uname -r). Error:"
  turbostat --quiet --interval 1 --num_iterations 1 --show Core,PkgTmp 2>&1 | head -5
  echo "Hint: sudo apt install linux-tools-generic (searched /usr/lib/linux-tools/*/turbostat)"
  exit 1
fi
# sub-second sampling for the burst phase; fall back to 1 s if this turbostat rejects it
"$TURBOSTAT" --quiet --interval "$BURST_INTERVAL" --num_iterations 1 --show Core,PkgTmp --out /dev/null >/dev/null 2>&1 \
  || BURST_INTERVAL=1

OWNER=${SUDO_USER:-root}
OWNER_HOME=$(getent passwd "$OWNER" | cut -d: -f6)
STAMP=$(date +%Y%m%d-%H%M%S)
OUT="$OWNER_HOME/thermal-report-$STAMP"
mkdir -p "$OUT"
REPORT="$OUT/report.txt"
exec > >(tee -a "$REPORT") 2>&1

CPU_SYSFS=${CPU_SYSFS:-/sys/devices/system/cpu}

rd() { [ -r "$1" ] && cat "$1" 2>/dev/null || echo "n/a"; }
kv() { printf '%-34s %s\n' "$1" "$2"; }
section() { echo; echo "=== $* ==="; }
gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

thr_pkg() { rd "$CPU_SYSFS/cpu0/thermal_throttle/package_throttle_count"; }
thr_core() {
  cat "$CPU_SYSFS"/cpu*/thermal_throttle/core_throttle_count 2>/dev/null \
    | awk '{ s += $1 } END { print s + 0 }'
}
fans() { sensors -u 2>/dev/null | awk '/^ *fan[0-9]+_input:/ { printf "%d ", $2 }'; }
temp_now() { sensors 2>/dev/null | awk '/^Package id 0:/ { print $4; exit }'; }
temp_c() { sensors 2>/dev/null | awk '/^Package id 0:/ { gsub(/[+°C]/, "", $4); print $4; exit }'; }

# Live progress: one line rewritten in place on the terminal (kept out of report.txt).
# Without a terminal it falls back to a plain line at most every 30 s.
PROGRESS_TTY=0
{ : > /dev/tty; } 2>/dev/null && PROGRESS_TTY=1
PROGRESS_LAST=-30
progress() {
  if [ "$PROGRESS_TTY" = 1 ]; then
    printf '\r\033[K%s' "$*" > /dev/tty
  elif [ $(( SECONDS - PROGRESS_LAST )) -ge 30 ]; then
    echo "$*"
    PROGRESS_LAST=$SECONDS
  fi
}
progress_end() { [ "$PROGRESS_TTY" = 1 ] && printf '\r\033[K' > /dev/tty; return 0; }

# P-cores are the CPUs that have an SMT sibling, E-cores have a single thread.
# Sets P_SET / E_SET (comma lists of all threads) and FOUR_CPUS (first thread of the first 4 P-cores).
detect_cpus() {
  local cpu s
  local -a p_all=() p_first=() e_all=()
  while read -r cpu; do
    s=$(<"$CPU_SYSFS/cpu$cpu/topology/thread_siblings_list")
    if [[ $s == *[,-]* ]]; then
      p_all+=("$cpu")
      [ "${s%%[,-]*}" = "$cpu" ] && p_first+=("$cpu")
    else
      e_all+=("$cpu")
    fi
  done < <(ls -d "$CPU_SYSFS"/cpu[0-9]* | sed 's|.*/cpu||' | sort -n)

  P_SET=$(IFS=,; echo "${p_all[*]:-}")
  E_SET=$(IFS=,; echo "${e_all[*]:-}")
  [ -z "$P_SET" ] && E_SET=   # no SMT/hybrid split: do not label classes
  if [ "${#p_first[@]}" -ge 4 ]; then
    FOUR_CPUS=$(IFS=,; echo "${p_first[*]:0:4}")
  else
    FOUR_CPUS=0,1,2,3
  fi
}

# ---------------------------------------------------------------- system info

sysinfo() {
  section "1. System"
  kv "Date" "$(date '+%F %T %Z')"
  kv "Host" "$(hostname)"
  kv "Vendor / model" "$(rd /sys/class/dmi/id/sys_vendor) $(rd /sys/class/dmi/id/product_name)"
  kv "Product version" "$(rd /sys/class/dmi/id/product_version)"
  kv "Serial number" "$(rd /sys/class/dmi/id/product_serial)"
  kv "BIOS" "$(rd /sys/class/dmi/id/bios_version) ($(rd /sys/class/dmi/id/bios_date))"
  kv "CPU" "$(lscpu | awk -F: '/Model name/ { gsub(/^ +/, "", $2); print $2; exit }')"
  kv "Logical CPUs" "$(nproc)"
  kv "P-cores (all threads)" "${P_SET:-not detected}"
  kv "E-cores" "${E_SET:-not detected}"
  kv "OS" "$(. /etc/os-release; echo "$PRETTY_NAME")"
  kv "Kernel" "$(uname -r)"
  kv "Uptime" "$(uptime -p)"
  kv "Load average (1/5/15 min)" "$(cut -d' ' -f1-3 /proc/loadavg)"
  kv "Zombie processes" "$(ps -eo stat | grep -c '^Z')"

  section "2. Power and modes"
  AC_ONLINE=0
  local ps
  for ps in /sys/class/power_supply/*; do
    case "$(rd "$ps/type")" in
      Mains) [ "$(rd "$ps/online")" = 1 ] && AC_ONLINE=1 ;;
      Battery) kv "Battery" "$(rd "$ps/status"), $(rd "$ps/capacity")%" ;;
    esac
  done
  kv "On AC power (1 = yes)" "$AC_ONLINE"
  command -v powerprofilesctl >/dev/null && kv "power-profiles-daemon" "$(powerprofilesctl get 2>/dev/null)"

  local ec=/sys/devices/platform/msi-ec f
  if [ -d "$ec" ]; then
    for f in fw_version fw_release_date fan_mode shift_mode cooler_boost super_battery; do
      kv "msi-ec/$f" "$(rd "$ec/$f")"
    done
  else
    kv "msi-ec" "not loaded"
  fi

  local cf=$CPU_SYSFS/cpu0/cpufreq
  kv "Governor" "$(rd $cf/scaling_governor)"
  kv "Energy perf preference" "$(rd $cf/energy_performance_preference)"
  kv "Max frequency (cpuinfo), MHz" "$(rd $cf/cpuinfo_max_freq | awk '{ print ($1 + 0) / 1000 }')"
  kv "scaling_max_freq limit, MHz" "$(rd $cf/scaling_max_freq | awk '{ print ($1 + 0) / 1000 }')"
  kv "intel_pstate no_turbo" "$(rd $CPU_SYSFS/intel_pstate/no_turbo)"
  kv "intel_pstate max_perf_pct" "$(rd $CPU_SYSFS/intel_pstate/max_perf_pct)"

  local c n
  for c in /sys/class/powercap/intel-rapl:0/constraint_*_name; do
    [ -r "$c" ] || continue
    n=$(cat "$c")
    kv "RAPL limit $n, W" "$(rd "${c%_name}_power_limit_uw" | awk '{ printf "%.1f", $1 / 1e6 }')"
  done

  section "3. Sensors (sensors)"
  sensors 2>&1
  if command -v nvidia-smi >/dev/null; then
    echo
    echo "GPU (nvidia-smi):"
    nvidia-smi --query-gpu=name,temperature.gpu,power.draw,utilization.gpu,pstate,clocks_throttle_reasons.active \
      --format=csv 2>&1
  fi

  section "4. Throttle counters since boot"
  kv "package_throttle_count (cpu0)" "$(thr_pkg)"
  kv "core_throttle_count (sum)" "$(thr_core)"

  section "5. Top processes before the test"
  ps -eo pid,user,%cpu,%mem,comm --sort=-%cpu | head -8
}

# -------------------------------------------------------------------- phases

LOAD_PIDS=()
SAMPLER_PID=
TS_PID=
LOAD_TOOL=

# start_load seconds [ncpu] [cpulist]: stress-ng matrixprod (or sha256sum fallback), optionally pinned
start_load() {
  local secs=$1 n=${2:-$(nproc)} cpus=${3:-} i
  local -a pin=()
  [ -n "$cpus" ] && pin=(taskset -c "$cpus")

  if command -v stress-ng >/dev/null; then
    LOAD_TOOL="${pin[*]:+${pin[*]} }stress-ng --cpu $n --cpu-method matrixprod"
    "${pin[@]}" stress-ng --cpu "$n" --cpu-method matrixprod --timeout "${secs}s" >/dev/null 2>&1 &
    LOAD_PIDS+=($!)
  else
    LOAD_TOOL="${pin[*]:+${pin[*]} }sha256sum /dev/zero x$n (stress-ng not found: sudo apt install stress-ng)"
    for i in $(seq "$n"); do
      "${pin[@]}" timeout "$secs" sha256sum /dev/zero >/dev/null 2>&1 &
      LOAD_PIDS+=($!)
    done
  fi
}

stop_load() {
  local p
  for p in "${LOAD_PIDS[@]:-}"; do
    [ -n "$p" ] && kill "$p" 2>/dev/null
  done
  LOAD_PIDS=()
  pkill -f 'sha256sum /dev/zero' 2>/dev/null
}

start_sampler() {
  (
    while :; do
      printf '%s %s %s\n' "$(date +%s)" "$(thr_pkg)" "$(fans)" >> "$1"
      sleep 5
    done
  ) &
  SAMPLER_PID=$!
}

stop_sampler() {
  [ -n "$SAMPLER_PID" ] && kill "$SAMPLER_PID" 2>/dev/null
  SAMPLER_PID=
}

cleanup() {
  stop_load
  stop_sampler
  [ -n "$TS_PID" ] && kill "$TS_PID" 2>/dev/null
}
trap cleanup EXIT
trap 'echo; echo "Interrupted."; exit 130' INT TERM

# Wait so burst-type phases start from a comparable state. Stops when Package <= COLD_TEMP,
# or when it stops cooling (< 1 °C drop over the last 30 s), or after COLD_MAX s; says which.
wait_cold() {
  local waited=0 t old reason
  local -a hist=()
  t=$(temp_c)
  while :; do
    if [ -z "$t" ]; then reason="no temperature sensor data"; break; fi
    if ! gt "$t" "$COLD_TEMP"; then reason="reached <= ${COLD_TEMP} °C"; break; fi
    if [ "$waited" -ge "$COLD_MAX" ]; then reason="timeout ${COLD_MAX} s"; break; fi
    hist+=("$t")
    if [ "${#hist[@]}" -gt 6 ]; then
      old=${hist[$(( ${#hist[@]} - 7 ))]}
      if ! gt "$(awk -v a="$old" -v b="$t" 'BEGIN { print a - b }')" 1; then
        reason="temperature stopped dropping (< 1 °C in 30 s)"
        break
      fi
    fi
    progress "  Cooling before phase: Package ${t} °C, target <= ${COLD_TEMP} °C, waited ${waited}/${COLD_MAX} s"
    sleep 5
    waited=$(( waited + 5 ))
    t=$(temp_c)
  done
  progress_end
  echo "  Start at Package ${t:-n/a} °C (waited ${waited} s: ${reason})"
}

# stats of the turbostat log: human lines to stdout, key=value to $3 with prefix $2.
# $4 = sampling interval, $5/$6 = comma lists of P / E threads (frequency of busy threads per class)
ts_stats() {
  awk -v interval="${4:-$INTERVAL}" -v pfx="$2" -v out="$3" -v pset="${5:-}" -v eset="${6:-}" '
    BEGIN {
      np = split(pset, pa, ","); for (i = 1; i <= np; i++) isP[pa[i]] = 1
      ne = split(eset, ea, ","); for (i = 1; i <= ne; i++) isE[ea[i]] = 1
    }
    $1 == "Core" { delete h; for (i = 1; i <= NF; i++) h[$i] = i; next }
    $1 == "-" && h["PkgTmp"] {
      n++
      T[n] = $(h["PkgTmp"]); W[n] = $(h["PkgWatt"])
      F[n] = $(h["Bzy_MHz"]); B[n] = $(h["Busy%"])
      next
    }
    $1 != "-" && h["CPU"] && h["Busy%"] && $(h["Busy%"]) >= 50 {
      c = $(h["CPU"]); f = $(h["Bzy_MHz"])
      if (c in isP) { pn++; ps += f; if (pn == 1 || f < pmin) pmin = f; if (f > pmax) pmax = f }
      else if (c in isE) { en++; es += f; if (en == 1 || f < emin) emin = f; if (f > emax) emax = f }
    }
    END {
      if (!n) { print "  no turbostat data (check sudo / the msr module)"; print pfx "n=0" > out; exit }
      t90 = -1; t95 = -1
      for (i = 1; i <= n; i++) {
        ts += T[i]; ws += W[i]; fs += F[i]; bs += B[i]
        if (i == 1 || T[i] < tmin) tmin = T[i]
        if (i == 1 || T[i] > tmax) tmax = T[i]
        if (i == 1 || W[i] < wmin) wmin = W[i]
        if (i == 1 || W[i] > wmax) wmax = W[i]
        if (i == 1 || F[i] < fmin) fmin = F[i]
        if (i == 1 || F[i] > fmax) fmax = F[i]
        if (T[i] >= 85) c85++
        if (T[i] >= 90) c90++
        if (T[i] >= 95) c95++
        if (t90 < 0 && T[i] >= 90) t90 = i * interval
        if (t95 < 0 && T[i] >= 95) t95 = i * interval
      }
      k = (n < 5) ? n : 5
      for (i = 1; i <= k; i++) {
        tf += T[i]; ff += F[i]; wf += W[i]
        tl += T[n - i + 1]; fl += F[n - i + 1]; wl += W[n - i + 1]
      }
      tf /= k; ff /= k; wf /= k; tl /= k; fl /= k; wl /= k
      printf "  Samples: %d (step %.1f s)\n", n, interval
      printf "  Package temperature, °C: min %d / avg %.1f / max %d\n", tmin, ts / n, tmax
      printf "  Package power, W       : min %.1f / avg %.1f / max %.1f\n", wmin, ws / n, wmax
      printf "  Bzy_MHz frequency (all): min %d / avg %d / max %d\n", fmin, fs / n, fmax
      if (pn) printf "  P threads at Busy>=50%%: Bzy avg %d / min %d / max %d MHz\n", ps / pn, pmin, pmax
      if (en) printf "  E cores at Busy>=50%%  : Bzy avg %d / min %d / max %d MHz\n", es / en, emin, emax
      printf "  Busy%% load             : avg %.1f\n", bs / n
      printf "  Samples with T >= 85 / 90 / 95 °C: %d / %d / %d\n", c85, c90, c95
      printf "  First 5 samples        : T %.1f °C, %d MHz, %.1f W\n", tf, ff, wf
      printf "  Last 5 samples         : T %.1f °C, %d MHz, %.1f W\n", tl, fl, wl
      if (t90 >= 0) printf "  Time to first 90 °C    : %.1f s from start\n", t90
      if (t95 >= 0) printf "  Time to first 95 °C    : %.1f s from start\n", t95
      printf "%sn=%d\n%stmin=%d\n%stavg=%.1f\n%stmax=%d\n%swavg=%.1f\n%swmax=%.1f\n", pfx, n, pfx, tmin, pfx, ts / n, pfx, tmax, pfx, ws / n, pfx, wmax > out
      printf "%sfavg=%d\n%sbavg=%.1f\n%sc85=%d\n%sc90=%d\n%sc95=%d\n", pfx, fs / n, pfx, bs / n, pfx, c85 + 0, pfx, c90 + 0, pfx, c95 + 0 >> out
      printf "%stfirst=%.1f\n%stlast=%.1f\n%sffirst=%d\n%sflast=%d\n%st90=%.1f\n%st95=%.1f\n", pfx, tf, pfx, tl, pfx, ff, pfx, fl, pfx, t90, pfx, t95 >> out
      if (pn) printf "%spfavg=%d\n%spfmin=%d\n%spfmax=%d\n", pfx, ps / pn, pfx, pmin, pfx, pmax >> out
      if (en) printf "%sefavg=%d\n%sefmin=%d\n%sefmax=%d\n", pfx, es / en, pfx, emin, pfx, emax >> out
    }' "$1"
}

# time-windowed table for the burst phase: where the package power goes in the first seconds
# from a cold start; appends key=value to $3 (ts_stats must run first, it truncates the file)
burst_stats() { # file pfx out interval
  awk -v interval="$4" -v pfx="$2" -v out="$3" '
    $1 == "Core" { delete h; for (i = 1; i <= NF; i++) h[$i] = i; next }
    $1 == "-" && h["PkgTmp"] {
      n++
      T[n] = $(h["PkgTmp"]); W[n] = $(h["PkgWatt"]); F[n] = $(h["Bzy_MHz"])
      if (W[n] > pmax) { pmax = W[n]; tpmax = n * interval }
    }
    END {
      if (!n) exit
      split("2 5 10 20 30 40 60 90", edge, " ")
      lo = 0
      printf "  Windows from start (sample step %.1f s):\n", interval
      for (k = 1; k in edge; k++) {
        hi = edge[k]; c = 0; sT = sW = sF = 0; mT = mW = 0
        for (i = 1; i <= n; i++) {
          t = i * interval
          if (t > lo && t <= hi) {
            c++; sT += T[i]; sW += W[i]; sF += F[i]
            if (T[i] > mT) mT = T[i]
            if (W[i] > mW) mW = W[i]
          }
        }
        if (c) printf "   %2d-%2d s: T avg %.1f / max %d °C, P avg %.1f / max %.1f W, Bzy avg %d MHz\n", lo, hi, sT / c, mT, sW / c, mW, sF / c
        lo = hi
      }
      tend = n * interval
      for (i = 1; i <= n; i++) {
        t = i * interval
        if (t <= 5) { a5 += W[i]; c5++ }
        if (t > tend - 10) { al += W[i]; cl++ }
      }
      printf "  First sample: T %d °C. Power peak: %.1f W at %.1f s from start\n", T[1], pmax, tpmax
      printf "%spmax=%.1f\n%stpmax=%.1f\n%stfirst1=%d\n%sw5=%.1f\n%swl=%.1f\n", pfx, pmax, pfx, tpmax, pfx, T[1], pfx, a5 / c5, pfx, al / cl >> out
    }' "$1"
}

phase_stats() { ts_stats "$1" "$2" "$3" "$4" "$P_SET" "$E_SET"; }
burst_phase_stats() { phase_stats "$@"; burst_stats "$@"; }

# fan stats from the sampler log: fans start at column 3
fan_stats() {
  awk '
    { for (i = 3; i <= NF; i++) { s[i] += $i; if ($i > m[i]) m[i] = $i }; n++; nf = NF }
    END {
      if (!n) { print "  no fan data"; exit }
      for (i = 3; i <= nf; i++)
        printf "  fan%d: avg %d / max %d RPM%s\n", i - 2, s[i] / n, m[i], (m[i] == 0 ? " (not spinning or no such fan)" : "")
    }' "$1"
}

# run_phase name PFX seconds interval [loadspec] [statsfn]
#   loadspec: "" = no load, "all" = every CPU, "cpus:0,2,4,6" = pinned to that list
run_phase() {
  local name=$1 pfx=$2 secs=$3 interval=$4 loadspec=${5:-} statsfn=${6:-phase_stats}
  local tsf="$OUT/$name.turbostat.txt" smp="$OUT/$name.samples.txt"
  local p0 c0 p1 c1 left t0 rc iters lcpus

  iters=$(awk -v s="$secs" -v i="$interval" 'BEGIN { printf "%d", s / i }')
  LOAD_TOOL=
  p0=$(thr_pkg); c0=$(thr_core)
  t0=$(date +%s)
  start_sampler "$smp"
  case $loadspec in
    all) start_load "$secs" ;;
    cpus:*)
      lcpus=${loadspec#cpus:}
      start_load "$secs" "$(awk -F, '{ print NF }' <<<"$lcpus")" "$lcpus"
      ;;
  esac
  "$TURBOSTAT" --quiet --interval "$interval" --num_iterations "$iters" \
    --show Core,CPU,Busy%,Bzy_MHz,PkgTmp,PkgWatt --out "$tsf" 2>"$OUT/$name.turbostat.err" &
  TS_PID=$!

  left=$secs
  while kill -0 "$TS_PID" 2>/dev/null; do
    sleep 1
    left=$(( left - 1 ))
    [ $(( left % 2 )) -eq 0 ] && progress "  [$name] elapsed $(( secs - left ))/${secs} s, Package $(temp_now)"
  done
  progress_end
  wait "$TS_PID" 2>/dev/null
  rc=$?
  TS_PID=
  stop_load
  stop_sampler
  p1=$(thr_pkg); c1=$(thr_core)

  # a phase that ended early or without data is a failed measurement, never report it as a result
  if [ "$rc" -ne 0 ] || [ ! -s "$tsf" ] || [ $(( $(date +%s) - t0 )) -lt $(( secs - 5 )) ]; then
    echo "ERROR: turbostat exited early (code $rc) in phase '$name'. stderr:"
    head -5 "$OUT/$name.turbostat.err"
    exit 1
  fi

  [ -n "$LOAD_TOOL" ] && echo "  Load: ${LOAD_TOOL}"
  "$statsfn" "$tsf" "${pfx}_" "$OUT/$name.stats" "$interval"
  echo "  Fans:"
  fan_stats "$smp"
  echo "  Throttling during phase: package +$(( p1 - p0 )), core (sum over CPUs) +$(( c1 - c0 ))"
  echo "${pfx}_thr_pkg=$(( p1 - p0 ))" >> "$OUT/$name.stats"
  echo "${pfx}_thr_core=$(( c1 - c0 ))" >> "$OUT/$name.stats"
  # shellcheck disable=SC1090
  . "$OUT/$name.stats"
}

# phase name PFX seconds interval loadspec statsfn needs_cold(0|1)
# 0 s (or anything shorter than one sampling step) means "skip this phase", not an error.
phase() {
  local iters
  iters=$(awk -v s="$3" -v i="$4" 'BEGIN { printf "%d", s / i }')
  if [ "$iters" -lt 1 ]; then
    echo "  Skipped (${3} s)"
    return 0
  fi
  [ "${7:-0}" = 1 ] && wait_cold
  printf -v "START_T_$1" "%s" "$(temp_c)"   # Package right before the phase starts
  run_phase "$1" "$2" "$3" "$4" "$5" "$6"
}

# ------------------------------------------------------- spec comparison, remarks

# facts only: Intel numbers (page fetched from intel.com) next to what was measured on this machine
spec_compare() {
  section "11. Comparison with Intel data (i7-12700H) and measurements"
  kv "Intel: Base / Max Turbo / Min Assured" "45 W / 115 W / 35 W"
  kv "Intel: P-core / E-core max turbo" "4700 MHz / 3500 MHz (TJunction 100 °C)"
  kv "RAPL on this system" "$(for c in /sys/class/powercap/intel-rapl:0/constraint_*_name; do [ -r "$c" ] && printf '%s=%s W ' "$(cat "$c")" "$(rd "${c%_name}_power_limit_uw" | awk '{ printf "%.0f", $1 / 1e6 }')"; done)"
  kv "Burst (start ${START_T_burst:-n/a} °C, first sample ${BURST_tfirst1:-n/a} °C)" "peak ${BURST_pmax:-n/a} W at ${BURST_tpmax:-n/a} s; first 5 s avg ${BURST_w5:-n/a} W; last 10 s ${BURST_wl:-n/a} W"
  kv "4 P-cores (CPU ${FOUR_CPUS})" "P Bzy avg ${FOUR_pfavg:-n/a} MHz (min ${FOUR_pfmin:-n/a} / max ${FOUR_pfmax:-n/a}); T avg ${FOUR_tavg:-n/a} / max ${FOUR_tmax:-n/a} °C; ${FOUR_wavg:-n/a} W avg"
  kv "Full load (${LOAD_SECS} s)" "${LOAD_wavg:-n/a} W avg; P ${LOAD_pfavg:-n/a} MHz, E ${LOAD_efavg:-n/a} MHz; T avg ${LOAD_tavg:-n/a} / max ${LOAD_tmax:-n/a} °C"
}

remarks() {
  section "12. Automatic remarks"
  local found=0
  note() { echo " * $*"; found=1; }

  [ "$AC_ONLINE" = 1 ] || note "NOT on AC power: power limits are reduced, results are not representative. Rerun the test on the AC adapter."

  if gt "${IDLE_tavg:-0}" 55; then
    note "Idle: avg T ${IDLE_tavg} °C at Busy ${IDLE_bavg}% and ${IDLE_wavg} W (idle reference 40-55 °C)."
  fi
  if [ "${IDLE_c85:-0}" -gt 0 ]; then
    note "Idle: ${IDLE_c85} samples with T >= 85 °C (max ${IDLE_tmax} °C) at avg power ${IDLE_wavg} W, which points to poor heat transfer from the die."
  fi
  if [ "${LOAD_tmax:-0}" -ge 95 ]; then
    note "Load: package reached ${LOAD_tmax} °C (critical threshold is around 100 °C), samples with T >= 95 °C: ${LOAD_c95}."
  fi
  if [ "${LOAD_thr_pkg:-0}" -gt 0 ]; then
    note "Load: package_throttle_count grew by ${LOAD_thr_pkg}, throttling confirmed."
  fi
  if [ "${IDLE_thr_pkg:-0}" -gt 50 ]; then
    note "Idle: package_throttle_count grew by ${IDLE_thr_pkg} even at idle."
  fi
  if gt "$(( ${LOAD_ffirst:-0} - ${LOAD_flast:-0} ))" 300; then
    note "Load: frequency dropped from ${LOAD_ffirst} to ${LOAD_flast} MHz over the test."
  fi
  if gt "${COOL_tfirst:-0}" 0 && gt "${COOL_tlast:-0}" 65; then
    note "Cooldown: ${COOL_SECS} s after load T is still ${COOL_tlast} °C (slow)."
  fi
  [ "$found" -eq 0 ] && echo " No clear signs of overheating found in this test."
}

# ---------------------------------------------------------------------- main

detect_cpus

echo "Full thermal check. Report: $OUT"
echo "Duration: idle ${IDLE_SECS} s, burst ${BURST_SECS} s (step ${BURST_INTERVAL} s), 4 P-cores ${FOUR_SECS} s, load ${LOAD_SECS} s, cooldown ${COOL_SECS} s (+ cooling waits before phases)."
echo "Close heavy programs and do not touch the laptop until the test finishes."

sysinfo

section "6. Idle (${IDLE_SECS} s)"
echo "  Mode at test time: fan_mode=$(rd /sys/devices/platform/msi-ec/fan_mode), shift_mode=$(rd /sys/devices/platform/msi-ec/shift_mode), cooler_boost=$(rd /sys/devices/platform/msi-ec/cooler_boost)"
phase idle IDLE "$IDLE_SECS" "$INTERVAL" "" phase_stats 0

section "7. Burst: start after cooldown, all CPUs, step ${BURST_INTERVAL} s (${BURST_SECS} s)"
phase burst BURST "$BURST_SECS" "$BURST_INTERVAL" all burst_phase_stats 1

section "8. 4 P-cores: one thread per core, CPU ${FOUR_CPUS} (${FOUR_SECS} s)"
phase four FOUR "$FOUR_SECS" "$INTERVAL" "cpus:${FOUR_CPUS}" phase_stats 1

section "9. Full load (${LOAD_SECS} s)"
phase load LOAD "$LOAD_SECS" "$INTERVAL" all phase_stats 1

section "10. Cooldown (${COOL_SECS} s)"
phase cool COOL "$COOL_SECS" "$INTERVAL" "" phase_stats 0

spec_compare
remarks

section "13. Kernel throttle/thermal messages (dmesg)"
dmesg 2>/dev/null | grep -iE 'throttl|thermal|prochot' | tail -20
[ "${PIPESTATUS[1]}" -ne 0 ] && echo "  (nothing found)"

section "Final throttle counters (since boot)"
kv "package_throttle_count (cpu0)" "$(thr_pkg)"
kv "core_throttle_count (sum)" "$(thr_core)"

echo
echo "Files: $OUT"
sleep 1
chown -R "$OWNER": "$OUT" 2>/dev/null
tar -C "$OWNER_HOME" -czf "$OUT.tar.gz" "$(basename "$OUT")" 2>/dev/null && chown "$OWNER:" "$OUT.tar.gz" 2>/dev/null
echo "Archive for the service shop: $OUT.tar.gz"
