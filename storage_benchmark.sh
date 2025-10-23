#!/usr/bin/env bash
set -euo pipefail

MP="${1:-}"
[[ -n "$MP" ]] || { echo "Usage: $0 <mountpoint>"; exit 1; }
[[ -d "$MP" ]] || { echo "ERROR: not a directory: $MP"; exit 1; }
command -v fio >/dev/null || { echo "ERROR: fio not found."; exit 1; }

# --- Link info
print_link_info() {
  # Figure out the sysfs path of the block device
  local blk base devpath
  base="$(basename "$DISK")"
  blk="$base"
  devpath="$(readlink -f "/sys/class/block/${blk}/device" 2>/dev/null || true)"
  [[ -z "$devpath" ]] && { echo "Link      : (no sysfs path)"; return; }

  # --- USB path (sdX via USB bridge) ---
  if [[ "$BUS" == "usb" || "$TRAN" == "usb" ]]; then
    # Walk up until we find a USB device that exposes 'speed'
    local p="$devpath"
    while [[ "$p" != "/" && ! -f "$p/speed" ]]; do
      p="$(dirname "$p")"
    done
    if [[ -f "$p/speed" ]]; then
      local sp ver human
      sp="$(cat "$p/speed" 2>/dev/null || true)"      # e.g., 5000, 10000, 480
      ver="$(cat "$p/version" 2>/dev/null || true)"   # e.g., 3.20
      case "$sp" in
        20000) human="SuperSpeed+ (20 Gb/s, USB 3.2 Gen2x2)";;
        10000) human="SuperSpeed+ (10 Gb/s, USB 3.1 Gen2)";;
        5000)  human="SuperSpeed (5 Gb/s, USB 3.0/3.1 Gen1)";;
        480)   human="High-Speed (480 Mb/s, USB 2.0)";;
        12000) human="SuperSpeed+ (12 Gb/s)";; # rare
        *)     human="${sp} Mb/s";;
      esac
      echo "Link      : USB ${ver:+v$ver }$human"
    else
      # Fallback: lsusb -t snippet (best-effort)
      if command -v lsusb >/dev/null 2>&1; then
        local t
        t="$(lsusb -t 2>/dev/null | sed -n 's/.*Driver=\(uas\|usb-storage\).*speed \(.*\)/USB \1, \2/p' | head -n1)"
        echo "Link      : ${t:-USB (speed unknown; try 'lsusb -t')}"
      else
        echo "Link      : USB (speed unknown)"
      fi
    fi
    return
  fi

  # --- NVMe path (PCIe link speeds/widths) ---
if [[ "$blk" =~ ^nvme[0-9]+n[0-9]+$ ]]; then
  # try both possible sysfs patterns
  local ctrlpath=""
  for p in \
      "/sys/class/nvme/${blk%%n[0-9]*}/device" \
      "/sys/block/${blk}/device/device"; do
    [[ -d "$p" && -f "$p/current_link_speed" ]] && { ctrlpath="$p"; break; }
  done
  if [[ -n "$ctrlpath" ]]; then
    local cls clw mls mlw
    cls="$(cat "$ctrlpath/current_link_speed" 2>/dev/null || true)"
    clw="$(cat "$ctrlpath/current_link_width" 2>/dev/null || true)"
    mls="$(cat "$ctrlpath/max_link_speed" 2>/dev/null || true)"
    mlw="$(cat "$ctrlpath/max_link_width" 2>/dev/null || true)"
    echo "Link      : PCIe ${cls:-?} x${clw:-?}  (max ${mls:-?} x${mlw:-?})"
  else
    echo "Link      : NVMe (PCIe link info not exposed by this kernel/driver)"
  fi
  return
fi

  # Other buses (SATA/AHCI behind PCIe, etc.) — no generic portable link readout
  echo "Link      : (no link info available for this bus)"
}


# ---- Interrupt-safe cleanup ----
TMPFILES=()   # push paths here as you create them

cleanup() {
  local rc=$?
  for f in "${TMPFILES[@]}"; do
    [[ -n "$f" ]] && rm -f -- "$f" 2>/dev/null || true
  done
  # Optional: print a friendly note only if interrupted
  if [[ $rc -eq 130 ]]; then
    echo -e "\nInterrupted. Temporary files cleaned up."
  fi
  exit $rc
}
# Trap INT (Ctrl+C) and TERM; use 130 for Ctrl+C exit code
trap 'exit 130' INT
trap 'cleanup' TERM EXIT

# -------- Tunables (override via env) --------
TEST_SIZE="${TEST_SIZE:-8G}"         # fio testfile size
RUNTIME="${RUNTIME:-60}"             # fio time per test
IODEPTH_SEQ="${IODEPTH_SEQ:-32}"
IODEPTH_RND="${IODEPTH_RND:-64}"
BS_SEQ="${BS_SEQ:-1M}"
BS_RND="${BS_RND:-4k}"
NUMJOBS="${NUMJOBS:-1}"
ENGINE="${ENGINE:-io_uring}"         # or libaio

# dd sanity block (2 GiB by default)
DO_DD_SANITY="${DO_DD_SANITY:-1}"    # set to 0 to skip
DD_SIZE_MB="${DD_SIZE_MB:-2048}"     # requires DD_BS=1M
DD_BS="${DD_BS:-1M}"                 # keep 1M so count=MB
# QD1 add-ons
QD1_RUNTIME="${QD1_RUNTIME:-30}"
# --------------------------------------------

timestamp(){ date +"%Y%m%d_%H%M%S"; }
drop_caches(){
  if [[ -w /proc/sys/vm/drop_caches ]]; then
    sync; (echo 3 | sudo tee /proc/sys/vm/drop_caches) >/dev/null || true
  fi
}

# Resolve block device + parent disk
# Resolve source device and parent disk robustly (NVMe, sdX, mmcblk, dm-*, md-*)
SRC_DEV="$(df -P "$MP" | awk 'NR==2{print $1}')"
PKNAME="$(lsblk -no PKNAME "$SRC_DEV" 2>/dev/null || true)"
if [[ -n "$PKNAME" ]]; then
  DISK="/dev/$PKNAME"
else
  # Walk to the top-level parent; if none, fall back to the path itself
  TOP="$(lsblk -no PKNAME,NAME,PATH -pr "$SRC_DEV" 2>/dev/null | awk 'NR==1{print $3}')"
  DISK="${TOP:-$SRC_DEV}"
fi

# -------- Non-fatal attribute collection --------
# Every probe is wrapped so failures don't abort the script.
_trim(){ sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }

MODEL="$({ lsblk -dn -o MODEL  "$DISK" 2>/dev/null || true; } | _trim)"
SERIAL="$({ lsblk -dn -o SERIAL "$DISK" 2>/dev/null || true; } | _trim)"
SIZE_HUM="$({ lsblk -dn -o SIZE   "$DISK" 2>/dev/null || true; })"
SIZE_BYTES="$({ lsblk -b -dn -o SIZE "$DISK" 2>/dev/null || true; })"
TRAN="$({ lsblk -dn -o TRAN  "$DISK" 2>/dev/null || true; })"
ROTA="$({ lsblk -dn -o ROTA  "$DISK" 2>/dev/null || true; })"

FSTYPE="$({ findmnt -T "$MP" -no FSTYPE 2>/dev/null || true; })"
MNTOPTS="$({ findmnt -T "$MP" -no OPTIONS 2>/dev/null || true; })"

BUS="$({ udevadm info --query=property --name "$DISK" 2>/dev/null | awk -F= '/^ID_BUS=/{print $2}' || true; })"
USB_DRIVER="$({ udevadm info --query=property --name "$DISK" 2>/dev/null | awk -F= '/^ID_USB_DRIVER=/{print $2}' || true; })"
# -----------------------------------------------

# Read-only check
if [[ "$(findmnt -T "$MP" -no OPTIONS 2>/dev/null || echo "")" =~ (^|,)ro(,|$) ]]; then
  echo "ERROR: mount appears read-only: $MP (options: $MNTOPTS)"; exit 1
fi

# Host and OS info
HOSTNAME="$(hostname)"
OSINFO="$(lsb_release -ds 2>/dev/null || grep PRETTY_NAME /etc/os-release | cut -d= -f2 | tr -d '"')"

echo "Host       : $HOSTNAME"
echo "OS         : ${OSINFO:-unknown}"

echo "===== Drive under test ====="
echo "Mountpoint : $MP"
echo "Source dev : $SRC_DEV"
echo "Parent disk: $DISK"
echo "Model      : ${MODEL:-unknown}"
echo "Serial     : ${SERIAL:-unknown}"
echo "Capacity   : ${SIZE_HUM:-unknown}${SIZE_BYTES:+  (${SIZE_BYTES} bytes)}"
echo "Interface  : ${TRAN:-${BUS:-unknown}}${USB_DRIVER:+  (driver: $USB_DRIVER)}"
echo "Rotational : ${ROTA:-?}  (1=HDD, 0=SSD)"
echo "FS/opts    : ${FSTYPE:-unknown}  [${MNTOPTS:-none}]"
echo "Engine     : ${ENGINE}"
print_link_info
echo "============================"
echo

# Derive a safe label for use in filenames (no slashes/spaces)
raw_label="$(basename "$MP")"
if [[ "$MP" == "/" || "$raw_label" == "/" || -z "$raw_label" ]]; then
  LABEL="root"
else
  LABEL="$raw_label"
fi
# replace '/' and any non [A-Za-z0-9._-] with '_'
LABEL="$(printf "%s" "$LABEL" | sed -e 's|/|_|g' -e 's|[^A-Za-z0-9._-]|_|g')"

BASE="fio_${LABEL}_$(timestamp)"
OUTDIR="./${BASE}_results"
mkdir -p "$OUTDIR"

LOGFILE="${OUTDIR}/summary.log"
if command -v tee >/dev/null 2>&1; then
  echo "Logging to $LOGFILE"
  exec > >(tee -a "$LOGFILE") 2>&1    # duplicate all stdout/stderr to file + console
else
  echo "Logging to $LOGFILE (tee not found; console will not mirror)"
  exec >>"$LOGFILE" 2>&1              # fallback: only log to file
fi

# ---------- dd sanity (optional) ----------
if [[ "$DO_DD_SANITY" == "1" ]]; then
  FILE_DD="${MP}/.dd-test-${BASE}"
  TMPFILES+=("$FILE_DD")  
  BYTES=$((DD_SIZE_MB * 1024 * 1024))
  echo "==> dd sanity WRITE ${DD_SIZE_MB}MB (oflag=direct)"
  start_ns=$(date +%s%N)
  dd if=/dev/zero of="${FILE_DD}" bs="${DD_BS}" count="${DD_SIZE_MB}" oflag=direct status=progress
  end_ns=$(date +%s%N)
  elapsed=$(awk -v s="$start_ns" -v e="$end_ns" 'BEGIN{printf "%.3f",(e-s)/1e9}')
  mbps=$(awk -v bytes="$BYTES" -v t="$elapsed" 'BEGIN{printf "%.1f", (bytes/t)/1e6}')
  echo "   -> dd write: ${mbps} MB/s in ${elapsed}s"

  drop_caches
  echo "==> dd sanity READ ${DD_SIZE_MB}MB (iflag=direct)"
  start_ns=$(date +%s%N)
  dd if="${FILE_DD}" of=/dev/null bs="${DD_BS}" iflag=direct status=progress
  end_ns=$(date +%s%N)
  elapsed=$(awk -v s="$start_ns" -v e="$end_ns" 'BEGIN{printf "%.3f",(e-s)/1e9}')
  mbps=$(awk -v bytes="$BYTES" -v t="$elapsed" 'BEGIN{printf "%.1f", (bytes/t)/1e6}')
  echo "   -> dd read : ${mbps} MB/s in ${elapsed}s"
  rm -f "${FILE_DD}"
  echo
fi
# -----------------------------------------

FILE="${MP}/.fio-testfile-${BASE}"
TMPFILES+=("$FILE")

echo "==> Preparing test file on ${MP} (${TEST_SIZE})"
fio --name=prep --filename="${FILE}" --rw=write --bs="${BS_SEQ}" \
    --size="${TEST_SIZE}" --iodepth="${IODEPTH_SEQ}" --numjobs=1 \
    --direct=1 --ioengine="${ENGINE}" --group_reporting \
    --output="${OUTDIR}/00_prep.json" --output-format=json

drop_caches
echo "==> Sequential READ (${BS_SEQ})"
fio --name=seqread --filename="${FILE}" --rw=read --bs="${BS_SEQ}" \
    --iodepth="${IODEPTH_SEQ}" --numjobs="${NUMJOBS}" \
    --direct=1 --ioengine="${ENGINE}" --time_based=1 --runtime="${RUNTIME}" --ramp_time=5 \
    --group_reporting --output="${OUTDIR}/10_seqread.json" --output-format=json

drop_caches
echo "==> Sequential WRITE (${BS_SEQ})"
fio --name=seqwrite --filename="${FILE}" --rw=write --bs="${BS_SEQ}" \
    --iodepth="${IODEPTH_SEQ}" --numjobs="${NUMJOBS}" \
    --direct=1 --ioengine="${ENGINE}" --time_based=1 --runtime="${RUNTIME}" --ramp_time=5 \
    --group_reporting --output="${OUTDIR}/20_seqwrite.json" --output-format=json

drop_caches
echo "==> Random READ (${BS_RND})"
fio --name=randread --filename="${FILE}" --rw=randread --bs="${BS_RND}" \
    --iodepth="${IODEPTH_RND}" --numjobs="${NUMJOBS}" \
    --direct=1 --ioengine="${ENGINE}" --time_based=1 --runtime="${RUNTIME}" --ramp_time=5 \
    --group_reporting --output="${OUTDIR}/30_randread.json" --output-format=json

drop_caches
echo "==> Random WRITE (${BS_RND})"
fio --name=randwrite --filename="${FILE}" --rw=randwrite --bs="${BS_RND}" \
    --iodepth="${IODEPTH_RND}" --numjobs="${NUMJOBS}" \
    --direct=1 --ioengine="${ENGINE}" --time_based=1 --runtime="${RUNTIME}" --ramp_time=5 \
    --group_reporting --output="${OUTDIR}/40_randwrite.json" --output-format=json

# QD1 add-ons (realistic HDD feel)
drop_caches
echo "==> Random READ QD1 (4k)"
fio --name=randread_qd1 --filename="${FILE}" --rw=randread --bs="${BS_RND}" \
    --iodepth=1 --numjobs=1 --direct=1 --ioengine="${ENGINE}" \
    --time_based=1 --runtime="${QD1_RUNTIME}" --ramp_time=3 \
    --group_reporting --output="${OUTDIR}/50_randread_qd1.json" --output-format=json

drop_caches
echo "==> Random WRITE QD1 (4k)"
fio --name=randwrite_qd1 --filename="${FILE}" --rw=randwrite --bs="${BS_RND}" \
    --iodepth=1 --numjobs=1 --direct=1 --ioengine="${ENGINE}" \
    --time_based=1 --runtime="${QD1_RUNTIME}" --ramp_time=3 \
    --group_reporting --output="${OUTDIR}/60_randwrite_qd1.json" --output-format=json

echo "==> Cleaning up test file"
rm -f "${FILE}"

# Summary
if command -v jq >/dev/null 2>&1; then
  echo
  echo "==> Summary (MB/s, IOPS)  [sum of read+write]"
  for f in "${OUTDIR}/10_seqread.json" "${OUTDIR}/20_seqwrite.json" \
           "${OUTDIR}/30_randread.json" "${OUTDIR}/40_randwrite.json" \
           "${OUTDIR}/50_randread_qd1.json" "${OUTDIR}/60_randwrite_qd1.json"; do
    job=$(basename "$f" .json)
    bw_sum=$(jq -r '(.jobs[0].read.bw_bytes + .jobs[0].write.bw_bytes)' "$f")
    iops_sum=$(jq -r '(.jobs[0].read.iops + .jobs[0].write.iops)' "$f")
    mbps=$(awk -v bps="$bw_sum" 'BEGIN{printf "%.1f", bps/1000000}')
    printf "  %-18s  %7s MB/s   %10.0f IOPS\n" "$job" "$mbps" "$iops_sum"
  done
  echo "Raw logs: ${OUTDIR}"
fi
