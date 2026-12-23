#!/usr/bin/env bash
# NetHunter source patches (only for nethunter=full). Patches come from the official Kali
# kernel builder and are stored in .github/nethunter-patches/4.19/.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

[ "${NETHUNTER:-off}" = "full" ] || { log_info "NetHunter patches: skipped (${NETHUNTER:-off})."; exit 0; }

PATCH_DIR="${SCRIPT_DIR}/../nethunter-patches/4.19"

cd "${KERNEL_DIR}"
for name in add-wifi-injection-4.19.patch fix-ath9k-naming-conflict.patch \
            add-rtl88xxau-5.6.4.2-drivers.patch add-ub500-to-btusb.patch add-rtw88-drivers-4.19.patch; do
  p="${PATCH_DIR}/${name}"
  [ -f "${p}" ] || { log_error "NetHunter patch not found: ${p}"; exit 1; }
  if patch -p1 -N --dry-run -s -f < "${p}" >/dev/null 2>&1; then
    patch -p1 -N -s -f < "${p}"
    log_success "Applied ${name}"
  elif patch -p1 -R --dry-run -s -f < "${p}" >/dev/null 2>&1; then
    log_info "${name} already present."
  else
    log_error "${name} does not apply to this source:"
    patch -p1 -N --dry-run -f < "${p}" | tail -n 15
    exit 1
  fi
done

# rtw88 patch in the repo: only rtw88/ and mac80211.h. Kconfig/Makefile are wired up here
# (the original hunks conflict); the SDIO/eMMC core hunks are dropped (USB adapters only).
rt=drivers/net/wireless/realtek
grep -q 'rtw88/Kconfig' $rt/Kconfig || sed -i '/rtl8xxxu\/Kconfig/a source "drivers/net/wireless/realtek/rtw88/Kconfig"' $rt/Kconfig
grep -q 'CONFIG_RTW88' $rt/Makefile || printf 'obj-$(CONFIG_RTW88)\t\t+= rtw88/\n' >> $rt/Makefile
# rtl8812au and rtw88 are both built in and export two identical names (ld.lld: duplicate symbol).
grep -rlwE 'rtw_regd_init|rtw_sec_write_cam' $rt/rtw88 \
  | xargs -r sed -i -E 's/\brtw_regd_init\b/rtw88_regd_init/g; s/\brtw_sec_write_cam\b/rtw88_sec_write_cam/g'

# Newer 4.19 trees define `fallthrough` as a macro, which breaks __attribute__((fallthrough))
# in the rtl8812au driver (clang: undeclared identifier '__fallthrough__').
grep -rlE '__attribute__ *\(\(fallthrough\)\)' drivers/net/wireless/realtek/rtl8812au \
  | xargs -r sed -i -E 's/__attribute__ *\(\(fallthrough\)\)/__attribute__ ((__fallthrough__))/g'
log_success "NetHunter patches done."
