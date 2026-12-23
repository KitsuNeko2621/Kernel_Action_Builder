#!/usr/bin/env bash
# Source-level patches applied to the cloned kernel (all idempotent):
#   GPU OC, GPU sysfs (FKM), swappiness, VM tuning, DTB-only Image.gz-dtb, zram compressor, zram minimum size.
# Toggles come from resolve_options.sh (SWAPPINESS_PATCH, VM_TUNE, LOWRAM, ZRAM_MIN_PERCENT, ...).
set -uo pipefail
source "$(dirname "$0")/common.sh"
cd "${KERNEL_DIR}" || exit 1

DTB_ONLY="${DTB_ONLY:-1}"
VM_PAGE_CLUSTER="${VM_PAGE_CLUSTER:-0}"
VM_WATERMARK_SCALE="${VM_WATERMARK_SCALE:-30}"

# ── GPU overclock: unlock the OPPs above the stock maximum ─────────────────
# mtk_gpufreq_core.c keeps ONE table with every OPP (idx 0 = fastest, 900 MHz) and picks the first
# usable index per efuse segment (g_segment_max_opp_idx). Helio G90T (MT6785T = Realme 6) starts
# at idx 14/15 (~806-821 MHz); the faster rows above it are only used by the G95 (MT6785U) segment.
# This patch lowers that start index for the T segment (and the "unknown efuse" fallback), so the
# faster rows become reachable. Voltages come from the same table (no manual voltage change).
patch_gpu_oc() {
  [ "${GPU_OC:-off}" = "off" ] && return 0
  log_info "Patch GPU OC: max clock ${GPU_OC} MHz"
  python3 - "${KERNEL_DIR}" "${GPU_OC}" <<'PY' 2>&1 | tee -a "${BUILD_LOG}"
import os, re, sys
root, want = sys.argv[1], int(sys.argv[2])
files = []
for d, _, fs in os.walk(os.path.join(root, "drivers")):
    if "mtk_gpufreq_core.c" in fs and "mt6785" in d:
        files.append(os.path.join(d, "mtk_gpufreq_core.c"))
if not files:
    print("[ERROR] mt6785 mtk_gpufreq_core.c not found under drivers/")
    sys.exit(1)
ok = 0
for f in files:
    rel = os.path.relpath(f, root)
    src = open(f).read()
    if "g_segment_max_opp_idx" not in src or "MT6785T_SEGMENT" not in src:
        print(f"[SKIP] {rel}: not the MT6785 segment driver")
        continue
    # OPP table (freq per idx) from the header next to the .c; the table in the .c refers to it
    hdr = f[:-1] + "h"
    freqs = {}
    if os.path.exists(hdr):
        h = open(hdr).read()
        freqs = {int(i): int(k) for i, k in re.findall(r"SEG_GPU_DVFS_FREQ(\d+)\s+\((\d+)\)", h)}
    if want < 100:
        idx = want                      # bare OPP index
    elif freqs:
        cand = [i for i, k in freqs.items() if k <= want * 1000]
        if not cand:
            print(f"[ERROR] {rel}: no OPP at or below {want} MHz")
            sys.exit(1)
        idx = min(cand)                 # fastest OPP not above the request
    else:
        print(f"[ERROR] {rel}: OPP table not found in the header, pass an OPP index (0-42) instead")
        sys.exit(1)
    if freqs and idx not in freqs:
        print(f"[ERROR] {rel}: OPP index {idx} does not exist")
        sys.exit(1)
    t = re.compile(r"(g_segment_id == MT6785T_SEGMENT\)\s*\n\s*g_segment_max_opp_idx = )(\d+)(;)")
    e = re.compile(r"(\n\s*else\s*\n\s*g_segment_max_opp_idx = )(\d+)(;)")
    m_t, m_e = t.search(src), e.search(src)
    if not m_t:
        print(f"[ERROR] {rel}: MT6785T segment line not found (different source?)")
        sys.exit(1)
    old = m_t.group(2)
    src = t.sub(lambda m: m.group(1) + str(idx) + m.group(3), src, count=1)
    if m_e:
        src = e.sub(lambda m: m.group(1) + str(idx) + m.group(3), src, count=1)
    open(f, "w").write(src)
    mhz = f"{freqs[idx] // 1000} MHz" if idx in freqs else "?"
    print(f"[PATCH] {rel}: MT6785T max OPP idx {old} -> {idx} ({mhz})")
    ok += 1
sys.exit(0 if ok else 1)
PY
  [ "${PIPESTATUS[0]}" -eq 0 ] || { log_error "GPU OC patch failed, stopping the build."; exit 1; }
}

# ── GPU sysfs for Franco Kernel Manager ────────────────────────────────────
# Adds /sys/kernel/gpu/{gpu_busy,gpu_clock,gpu_max_clock,gpu_min_clock,gpu_freq_table,
# gpu_governor,gpu_available_governor} to mtk_gpufreq_core.c. That is the node set FKM's generic
# GPU page reads (MHz / percent). gpu_max_clock / gpu_min_clock are writable and only narrow the OPP
# window (Thermal / PBM limits still win). The frequency list follows g_segment_max_opp_idx, so it
# shows the extra OPPs unlocked by gpu_oc automatically.
patch_gpu_sysfs() {
  [ "${GPU_SYSFS:-0}" = "1" ] || return 0
  log_info "Patch GPU sysfs: /sys/kernel/gpu/* (Franco Kernel Manager GPU page)"
  python3 - "${KERNEL_DIR}" <<'PY' 2>&1 | tee -a "${BUILD_LOG}"
import os, re, sys
root = sys.argv[1]

VARS = r'''/*
 * OPP window set from /sys/kernel/gpu/gpu_{max,min}_clock (real OPP index).
 * smaller index = higher frequency. Defaults mean "no user limit".
 */
static unsigned int g_user_max_idx;
static unsigned int g_user_min_idx = UINT_MAX;

static unsigned int __mt_gpufreq_apply_user_limit(unsigned int idx)
{
	if (idx < g_user_max_idx)
		idx = g_user_max_idx;
	if (g_user_min_idx != UINT_MAX && idx > g_user_min_idx)
		idx = g_user_min_idx;

	return idx;
}
'''
HOOK = r'''	/* OPP window set by user via /sys/kernel/gpu (Thermal/PBM still win) */
	target_idx = __mt_gpufreq_apply_user_limit(target_idx);
	target_freq = g_opp_table[target_idx].gpufreq_khz;
'''
SYSFS = r'''/**
 * ===============================================
 * SECTION : SYSFS interface (/sys/kernel/gpu/)
 * Nodes that Franco Kernel Manager's generic GPU page expects.
 * All frequencies are in MHz, loading is in percent.
 * gpu_max_clock / gpu_min_clock are writable (OPP window); the rest are RO.
 * ===============================================
 */
static struct kobject *g_gpu_kobj;

static unsigned int __mt_gpufreq_sysfs_mhz(unsigned int real_idx)
{
	if (!g_opp_table || real_idx >= g_max_opp_idx_num)
		return 0;

	return g_opp_table[real_idx].gpufreq_khz / 1000;
}

static ssize_t gpu_busy_show(struct kobject *kobj,
		struct kobj_attribute *attr, char *buf)
{
	unsigned int loading = 0;

	if (!mtk_get_gpu_loading(&loading))
		loading = 0;

	return scnprintf(buf, PAGE_SIZE, "%u\n", loading);
}

static ssize_t gpu_clock_show(struct kobject *kobj,
		struct kobj_attribute *attr, char *buf)
{
	/*
	 * g_cur_opp_freq is only the last programmed OPP. When the GPU is
	 * power-gated (MTCMOS/BUCK off) it is stale, so report the lowest
	 * OPP instead to reflect the idle state.
	 */
	if (!g_mtcmos_on || !g_buck_on)
		return scnprintf(buf, PAGE_SIZE, "%u\n",
				__mt_gpufreq_sysfs_mhz(g_segment_min_opp_idx));

	return scnprintf(buf, PAGE_SIZE, "%u\n", g_cur_opp_freq / 1000);
}

static unsigned int __mt_gpufreq_sysfs_find_idx(unsigned int mhz)
{
	unsigned int i;

	if (!g_opp_table)
		return UINT_MAX;

	for (i = g_segment_max_opp_idx;
			i <= g_segment_min_opp_idx && i < g_max_opp_idx_num; i++)
		if (g_opp_table[i].gpufreq_khz / 1000 == mhz)
			return i;

	return UINT_MAX;
}

static ssize_t gpu_max_clock_show(struct kobject *kobj,
		struct kobj_attribute *attr, char *buf)
{
	unsigned int idx = max(g_user_max_idx, g_segment_max_opp_idx);

	return scnprintf(buf, PAGE_SIZE, "%u\n", __mt_gpufreq_sysfs_mhz(idx));
}

static ssize_t gpu_max_clock_store(struct kobject *kobj,
		struct kobj_attribute *attr, const char *buf, size_t count)
{
	unsigned int mhz, idx;

	if (kstrtouint(buf, 10, &mhz))
		return -EINVAL;

	idx = __mt_gpufreq_sysfs_find_idx(mhz);
	if (idx == UINT_MAX)
		return -EINVAL;

	mutex_lock(&mt_gpufreq_lock);
	g_user_max_idx = idx;
	/* keep min <= max: lower the floor if it is above the new ceiling */
	if (g_user_min_idx != UINT_MAX && g_user_min_idx < idx)
		g_user_min_idx = idx;
	mutex_unlock(&mt_gpufreq_lock);

	/* apply right away instead of waiting for the next GED request */
	mt_gpufreq_target(g_cur_opp_idx, true);

	return count;
}

static ssize_t gpu_min_clock_show(struct kobject *kobj,
		struct kobj_attribute *attr, char *buf)
{
	unsigned int idx = min(g_user_min_idx, g_segment_min_opp_idx);

	return scnprintf(buf, PAGE_SIZE, "%u\n", __mt_gpufreq_sysfs_mhz(idx));
}

static ssize_t gpu_min_clock_store(struct kobject *kobj,
		struct kobj_attribute *attr, const char *buf, size_t count)
{
	unsigned int mhz, idx;

	if (kstrtouint(buf, 10, &mhz))
		return -EINVAL;

	idx = __mt_gpufreq_sysfs_find_idx(mhz);
	if (idx == UINT_MAX)
		return -EINVAL;

	mutex_lock(&mt_gpufreq_lock);
	g_user_min_idx = idx;
	/* keep min <= max: raise the ceiling if it is below the new floor */
	if (g_user_max_idx > idx)
		g_user_max_idx = idx;
	mutex_unlock(&mt_gpufreq_lock);

	mt_gpufreq_target(g_cur_opp_idx, true);

	return count;
}

static ssize_t gpu_freq_table_show(struct kobject *kobj,
		struct kobj_attribute *attr, char *buf)
{
	ssize_t len = 0;
	unsigned int i;

	for (i = g_segment_max_opp_idx;
			i <= g_segment_min_opp_idx && i < g_max_opp_idx_num; i++)
		len += scnprintf(buf + len, PAGE_SIZE - len, "%s%u",
				(i == g_segment_max_opp_idx) ? "" : " ",
				__mt_gpufreq_sysfs_mhz(i));

	len += scnprintf(buf + len, PAGE_SIZE - len, "\n");

	return len;
}

static ssize_t gpu_governor_show(struct kobject *kobj,
		struct kobj_attribute *attr, char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "ged_dvfs\n");
}

static ssize_t gpu_available_governor_show(struct kobject *kobj,
		struct kobj_attribute *attr, char *buf)
{
	return scnprintf(buf, PAGE_SIZE, "ged_dvfs\n");
}

static struct kobj_attribute g_gpufreq_attr_busy = __ATTR_RO(gpu_busy);
static struct kobj_attribute g_gpufreq_attr_clock = __ATTR_RO(gpu_clock);
static struct kobj_attribute g_gpufreq_attr_max = __ATTR_RW(gpu_max_clock);
static struct kobj_attribute g_gpufreq_attr_min = __ATTR_RW(gpu_min_clock);
static struct kobj_attribute g_gpufreq_attr_table = __ATTR_RO(gpu_freq_table);
static struct kobj_attribute g_gpufreq_attr_gov = __ATTR_RO(gpu_governor);
static struct kobj_attribute g_gpufreq_attr_avail_gov =
		__ATTR_RO(gpu_available_governor);

static struct attribute *g_gpufreq_sysfs_attrs[] = {
	&g_gpufreq_attr_busy.attr,
	&g_gpufreq_attr_clock.attr,
	&g_gpufreq_attr_max.attr,
	&g_gpufreq_attr_min.attr,
	&g_gpufreq_attr_table.attr,
	&g_gpufreq_attr_gov.attr,
	&g_gpufreq_attr_avail_gov.attr,
	NULL,
};

static const struct attribute_group g_gpufreq_sysfs_group = {
	.attrs = g_gpufreq_sysfs_attrs,
};

static int __mt_gpufreq_create_sysfs(void)
{
	int ret;

	if (g_gpu_kobj)
		return 0;

	g_gpu_kobj = kobject_create_and_add("gpu", kernel_kobj);
	if (!g_gpu_kobj) {
		gpufreq_pr_err(
				"@%s: fail to create /sys/kernel/gpu\n",
				__func__);
		return -ENOMEM;
	}

	ret = sysfs_create_group(g_gpu_kobj, &g_gpufreq_sysfs_group);
	if (ret) {
		gpufreq_pr_err(
				"@%s: fail to create sysfs group, ret = %d\n",
				__func__, ret);
		kobject_put(g_gpu_kobj);
		g_gpu_kobj = NULL;
	}

	return ret;
}
'''
CALL = r'''	/* /sys/kernel/gpu/* for Franco Kernel Manager (non-fatal on failure) */
	__mt_gpufreq_create_sysfs();
'''

files = []
for d, _, fs in os.walk(os.path.join(root, "drivers")):
    if "mtk_gpufreq_core.c" in fs and "mt6785" in d:
        files.append(os.path.join(d, "mtk_gpufreq_core.c"))
if not files:
    print("[ERROR] mt6785 mtk_gpufreq_core.c not found under drivers/")
    sys.exit(1)

ok = 0
for f in files:
    rel = os.path.relpath(f, root)
    src = open(f).read()
    if "g_segment_max_opp_idx" not in src or "mt_gpufreq_target" not in src:
        print(f"[SKIP] {rel}: not the MT6785 segment driver")
        continue
    if "g_gpufreq_sysfs_group" in src:
        print(f"[PATCH] {rel}: /sys/kernel/gpu already present, no change")
        ok += 1
        continue

    def once(pattern, text, what, flags=0):
        n = len(re.findall(pattern, text, flags))
        if n != 1:
            print(f"[ERROR] {rel}: anchor for {what} found {n}x (expected 1) - different source?")
            sys.exit(1)

    a_vars  = r"^static unsigned int g_fixed_freq;\n"
    a_hook  = r"^\t/\* OPP freq is limited by Thermal/Power/PBM \*/\n"
    a_sysfs = r"^/\*\*\n \* =+\n \* SECTION : Local functions definition\n"
    a_call  = r"^\t__mt_gpufreq_init_others\(\);\n"
    for pat, what in ((a_vars, "state variables"), (a_hook, "mt_gpufreq_target hook"),
                      (a_sysfs, "sysfs section"), (a_call, "probe call")):
        once(pat, src, what, re.M)

    src = re.sub(a_vars,  lambda m: VARS + "\n" + m.group(0), src, count=1, flags=re.M)
    src = re.sub(a_hook,  lambda m: HOOK + "\n" + m.group(0), src, count=1, flags=re.M)
    src = re.sub(a_sysfs, lambda m: SYSFS + "\n" + m.group(0), src, count=1, flags=re.M)
    src = re.sub(a_call,  lambda m: m.group(0) + "\n" + CALL, src, count=1, flags=re.M)
    open(f, "w").write(src)
    print(f"[PATCH] {rel}: added /sys/kernel/gpu/* (FKM GPU page)")
    ok += 1
sys.exit(0 if ok else 1)
PY
  [ "${PIPESTATUS[0]}" -eq 0 ] || { log_error "GPU sysfs patch failed, stopping the build."; exit 1; }
}

# ── swappiness (max 100 -> 200, default value, optional lock) ──────────────
patch_swappiness() {
  [ "${SWAPPINESS_PATCH:-0}" = "1" ] || return 0
  log_info "Patch swappiness: max 200, default ${SWAPPINESS_DEFAULT}, lock=${SWAPPINESS_LOCK}"
  python3 - "${KERNEL_DIR}" "${SWAPPINESS_DEFAULT}" "${SWAPPINESS_LOCK}" <<'PY' 2>&1 | tee -a "${BUILD_LOG}"
import re, sys
root, default, lock = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
failed = False

def edit(path, fn, label):
    global failed
    f = f"{root}/{path}"
    src = open(f).read()
    out, msg = fn(src)
    if out is None:
        print(f"[ERROR] {path}: {label} -> pattern not found (different source?)")
        failed = True
        return
    if out != src:
        open(f, "w").write(out)
    print(f"[PATCH] {path}: {label} ({msg})")

# kernel/sysctl.c : limit 200 (+ mode 0444 when locked)
def sysctl(src):
    if "static int two_hundred" not in src:
        src, n = re.subn(r"(static int one_hundred = 100;\n)", r"\1static int two_hundred = 200;\n", src, count=1)
        if n == 0:
            return None, ""
    m = re.search(r'\{\s*\.procname\s*=\s*"swappiness",.*?\n\t\},', src, re.S)
    if not m:
        return None, ""
    blk = m.group(0)
    new = blk.replace("&one_hundred", "&two_hundred")
    if lock:
        new = re.sub(r"\.mode(\s*)= 0[0-7]{3}", r".mode\1= 0444", new, count=1)
    return src.replace(blk, new, 1), ("max=200, mode=" + ("0444" if lock else "unchanged"))
edit("kernel/sysctl.c", sysctl, "sysctl vm.swappiness")

# mm/memcontrol.c : limit 200 (+ ignore writes to the root cgroup when locked)
def memcg(src):
    m = re.search(r"static int mem_cgroup_swappiness_write\(.*?\n\}\n", src, re.S)
    if not m:
        return None, ""
    fn = m.group(0)
    new = fn.replace("if (val > 100)", "if (val > 200)")
    if lock:
        new = re.sub(
            r"\tif \(css->parent\)\n\t\tmemcg->swappiness = val;\n\telse\n\t\tvm_swappiness = val;\n",
            "\tif (css->parent)\n\t\tmemcg->swappiness = val;\n"
            "\t/* root cgroup: global value is locked, write ignored but reported as success */\n",
            new)
        if "vm_swappiness = val" in new:
            return None, ""
    return src.replace(fn, new, 1), "max=200" + (", root ignored" if lock else "")
edit("mm/memcontrol.c", memcg, "memory.swappiness")

# mm/vmscan.c : default value
def vmscan(src):
    new, n = re.subn(r"int vm_swappiness = \d+;", f"int vm_swappiness = {default};", src, count=1)
    return (new, f"default={default}") if n else (None, "")
edit("mm/vmscan.c", vmscan, "vm_swappiness default")

sys.exit(1 if failed else 0)
PY
  [ "${PIPESTATUS[0]}" -eq 0 ] || { log_error "Swappiness patch failed, stopping the build."; exit 1; }
}

# ── VM defaults for zram + gaming ──────────────────────────────────────────
patch_vm_tuning() {
  [ "${VM_TUNE:-0}" = "1" ] || return 0
  local v
  for v in "${VM_PAGE_CLUSTER}:0:6:VM_PAGE_CLUSTER" "${VM_WATERMARK_SCALE}:1:1000:VM_WATERMARK_SCALE"; do
    local val="${v%%:*}" rest="${v#*:}"
    local lo="${rest%%:*}"; rest="${rest#*:}"
    local hi="${rest%%:*}" name="${rest#*:}"
    if ! [[ "${val}" =~ ^[0-9]+$ ]] || [ "${val}" -lt "${lo}" ] || [ "${val}" -gt "${hi}" ]; then
      log_error "${name} must be ${lo}-${hi} (got '${val}')"; exit 1
    fi
  done
  local swp="${KERNEL_DIR}/mm/swap.c" pga="${KERNEL_DIR}/mm/page_alloc.c"
  if grep -qE '^[[:space:]]+page_cluster = [0-9]+;' "${swp}" && grep -qE '^int watermark_scale_factor = [0-9]+;' "${pga}"; then
    sed -i -E "s/^([[:space:]]+page_cluster = )[0-9]+;/\1${VM_PAGE_CLUSTER};/" "${swp}"
    sed -i -E "s/^(int watermark_scale_factor = )[0-9]+;/\1${VM_WATERMARK_SCALE};/" "${pga}"
    log_info "VM tuning: page-cluster=${VM_PAGE_CLUSTER}, watermark_scale_factor=${VM_WATERMARK_SCALE}"
  else
    log_warn "VM code pattern (swap.c / page_alloc.c) not recognised, VM tuning skipped."
  fi
}

# ── Image.gz-dtb with only the main DTB (4.19 Makefile also appends .dtbo overlays) ──
patch_dtb_append() {
  [ "${DTB_ONLY}" = "1" ] || return 0
  [ -f "${KERNEL_DIR}/arch/arm64/boot/Makefile" ] || return 0
  python3 - "${KERNEL_DIR}/arch/arm64/boot/Makefile" <<'PY' 2>&1 | tee -a "${BUILD_LOG}"
import sys
p = sys.argv[1]
s = open(p).read()
obj = "DTB_OBJS := $(addprefix $(obj)/dts/,$(DTB_LIST))\n"
i_obj = s.find(obj)
i_dtbo = s.find("DTBO_NAMES :=")
if i_obj < 0 or i_dtbo < 0:
    print("[PATCH] arch/arm64/boot/Makefile: pattern not recognised, skipped")
    sys.exit(0)
if i_obj < i_dtbo:
    print("[PATCH] arch/arm64/boot/Makefile: already main-DTB only, no change")
    sys.exit(0)
s = s.replace(obj, "", 1)
s = s.replace("DTBO_NAMES :=", obj + "\nDTBO_NAMES :=", 1)
open(p, "w").write(s)
print("[PATCH] arch/arm64/boot/Makefile: Image.gz-dtb holds only the main DTB (overlays not appended)")
PY
}

# ── zram default compressor (4.19: hard-coded in zram_drv.c, 4.14: Kconfig ZRAM_DEF_COMP_*) ──
patch_zram_compressor() {
  [ "${LOWRAM:-0}" = "1" ] || return 0
  case "${ZRAM_COMP}" in
    lzo|lzo-rle|lz4|lz4hc|zstd) ;;
    *) log_error "Invalid zram compressor: '${ZRAM_COMP}' (lzo lzo-rle lz4 lz4hc zstd)"; exit 1 ;;
  esac
  local f="${KERNEL_DIR}/drivers/block/zram/zram_drv.c"
  local k="${KERNEL_DIR}/drivers/block/zram/Kconfig"
  local mode
  if grep -qE 'static const char \*default_compressor = "[^"]*";' "${f}" 2>/dev/null; then
    sed -i -E "s|(static const char \*default_compressor = )\"[^\"]*\";|\1\"${ZRAM_COMP}\";|" "${f}"
    mode="source"; log_info "Default zram compressor (source): ${ZRAM_COMP}"
  elif grep -q 'config ZRAM_DEF_COMP_LZ4' "${k}" 2>/dev/null; then
    mode="kconfig"; log_info "Default zram compressor (Kconfig): ${ZRAM_COMP}"
  else
    mode="none"; log_warn "default_compressor pattern not recognised, zram compressor unchanged."
  fi
  set_env ZRAM_COMP_MODE "${mode}"
}

# ── zram minimum size, % of RAM ────────────────────────────────────────────
patch_zram_size() {
  [ "${ZRAM_MIN_PERCENT:-0}" = "0" ] && return 0
  local f="${KERNEL_DIR}/drivers/block/zram/zram_drv.c"
  [ -f "${f}" ] || { log_warn "zram_drv.c not found, zram size unchanged."; return 0; }
  python3 - "${f}" "${ZRAM_MIN_PERCENT}" <<'PY' 2>&1 | tee -a "${BUILD_LOG}"
import re, sys
p, pct = sys.argv[1], sys.argv[2]
s = open(p).read()
define = f"#define NEKO_ZRAM_MIN_PCT {pct}\n"
if "NEKO_ZRAM_MIN_PCT" in s:
    open(p, "w").write(re.sub(r"#define NEKO_ZRAM_MIN_PCT \d+\n", define, s, count=1))
    print(f"[PATCH] zram_drv.c: minimum zram size updated -> {pct}% RAM (already patched)")
    sys.exit(0)
inc = '#include "zram_drv.h"\n'
m = re.search(r"(\tdisksize = memparse\(buf, NULL\);\n\tif \(!disksize\)\n\t\treturn -EINVAL;\n)", s)
if inc not in s or not m:
    print("[WARN] zram_drv.c: disksize_store pattern not recognised, zram size unchanged")
    sys.exit(3)
block = (
    "\n\t/* NEKO: minimum zram size = NEKO_ZRAM_MIN_PCT% of RAM (userspace may ask for more) */\n"
    "\t{\n"
    "\t\tstruct sysinfo neko_si;\n"
    "\t\tu64 neko_min;\n\n"
    "\t\tsi_meminfo(&neko_si);\n"
    "\t\tneko_min = (u64)neko_si.totalram * neko_si.mem_unit / 100 * NEKO_ZRAM_MIN_PCT;\n"
    "\t\tif (disksize < neko_min)\n"
    "\t\t\tdisksize = neko_min;\n"
    "\t}\n"
)
s = s.replace(inc, inc + define, 1)
s = s.replace(m.group(1), m.group(1) + block, 1)
open(p, "w").write(s)
print(f"[PATCH] zram_drv.c: minimum zram size = {pct}% of RAM")
PY
  [ "${PIPESTATUS[0]}" -eq 0 ] || log_warn "zram size patch skipped (see message above)."
}

patch_gpu_oc
patch_gpu_sysfs
patch_swappiness
patch_vm_tuning
patch_dtb_append
patch_zram_compressor
patch_zram_size
log_success "Source patches done."
