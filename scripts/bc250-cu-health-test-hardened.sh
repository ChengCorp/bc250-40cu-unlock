#!/usr/bin/env bash
# bc250-cu-health-test-hardened.sh
# Hardened per-WGP health test for the BC-250 (gfx1013) HARVESTED CUs.
#
# Differences vs upstream bc250-cu-health-test.sh:
#   * Only the 8 HARVESTED WGPs are tested (WGP3 & WGP4 in each of 2 SE x 2 SH).
#     The stock 24 CUs (WGP0,1,2 of every SH) are already proven good, so they
#     are the baseline, not test targets.
#   * Each run keeps the stock 24 active and ADDS exactly ONE harvested WGP
#     (=> 26 active CUs). The GPU therefore always initialises on healthy
#     silicon; a boot is never at the mercy of a lone, possibly-defective WGP.
#     Because the base 24 are clean, any verifier error is attributable to the
#     one candidate WGP.
#   * If a boot did not actually isolate to 26 CUs, the candidate is recorded
#     ERROR (re-test) instead of a misleading PASS/FAIL.
#   * Per-run verifier watchdog (timeout): a hung verify -> FAIL + reboot,
#     instead of an apparently-dead box.
#   * Reboots return to the CURRENT kernel (pinned as grub default at start).
#   * finish leaves the machine in the SAFE stock state (mode 0 / 24 CU); you
#     then install the real mask with bc250-cu-mask.sh (which masks FAIL+ERROR).
#
# disable_cu 3rd field = WGP index 0-4 (gfx10 semantics, verified in kernel src:
#   amdgpu_gfx_parse_disable_cu stores 1<<field as INACTIVE_WGPS).
#
# NOTE: harvested layout assumed contiguous WGP3,WGP4 per SH. preflight verifies
# the stock layout is exactly WGP0,1,2-active (######....) before starting.

set -euo pipefail

KVER="$(uname -r)"
STATEDIR="${BC250_HH_STATE:-/var/lib/bc250-cu-health-hardened}"
CONF="${BC250_HH_CONF:-/etc/modprobe.d/bc250-cu-health-isolate.conf}"
SERVICE="${BC250_HH_SERVICE:-bc250-cu-health-resume-hardened.service}"
VERIFY="${BC250_HH_VERIFY:-$(dirname "$(readlink -f "$0")")/bc250-compute-verify.sh}"
MASK="$(dirname "$(readlink -f "$0")")/bc250-cu-mask.sh"
ELEMENTS="${BC250_HH_ELEMENTS:-16777216}"
PASSES="${BC250_HH_PASSES:-2}"
ITERS="${BC250_HH_ITERS:-64}"
VERIFY_TIMEOUT="${BC250_HH_VERIFY_TIMEOUT:-300}"   # seconds; healthy 26-CU run is ~15s
REBOOT_DELAY="${BC250_HH_REBOOT_DELAY:-5}"

# Harvested (stock-disabled) WGPs to test, as "SE SH WGP". NOT hardcoded: derived
# from THIS board's live stock CU map at `start` (the harvest layout differs per
# die — e.g. one board harvests SE1/SH1 WGP1, another WGP3) and frozen in
# $STATEDIR/candidates so every reboot in the campaign uses the same set.
declare -a CANDIDATES=()

die(){ echo "ERROR: $*" >&2; exit 1; }
need_root(){ [ "$(id -u)" = 0 ] || die "must run as root"; }
current_cu_count(){ dmesg 2>/dev/null | grep -o 'active_cu_number [0-9]*' | tail -1 | awk '{print $2}'; }

# --- Derive harvested (stock-disabled) WGPs from the live CU bitmap -----------
# Prints "SE SH WGP" for each fully-harvested WGP (both CUs off at stock), or
# "HALF SE SH WGP" if a WGP has exactly one CU off (can't be WGP-masked). Reuses
# the same libdrm query as cu_map.sh (AMDGPU_INFO_DEV_INFO = 0x16).
detect_harvested_wgps(){
	python3 - <<'PYEOF'
import ctypes, struct, os, sys
try:
    libdrm = ctypes.CDLL("libdrm_amdgpu.so.1")
    fd = os.open("/dev/dri/renderD128", os.O_RDWR)
    dev = ctypes.c_void_p()
    maj, mn = ctypes.c_uint32(), ctypes.c_uint32()
    libdrm.amdgpu_device_initialize(fd, ctypes.byref(maj), ctypes.byref(mn), ctypes.byref(dev))
    buf = (ctypes.c_uint8 * 1024)()
    libdrm.amdgpu_query_info(dev, 0x16, 1024, ctypes.byref(buf))
    raw = bytes(buf)
    num_se = struct.unpack_from('<I', raw, 20)[0]
    num_sh = struct.unpack_from('<I', raw, 24)[0]
    for se in range(num_se):
        for sh in range(num_sh):
            bm = struct.unpack_from('<I', raw, 56 + (se * 4 + sh) * 4)[0]
            for wgp in range(5):
                c0 = 1 if bm & (1 << (2 * wgp)) else 0
                c1 = 1 if bm & (1 << (2 * wgp + 1)) else 0
                if c0 == 0 and c1 == 0:
                    print(f"{se} {sh} {wgp}")
                elif c0 != c1:
                    print(f"HALF {se} {sh} {wgp}")
    libdrm.amdgpu_device_deinitialize(dev)
    os.close(fd)
except Exception as e:
    print(f"PYERR {e}", file=sys.stderr)
    sys.exit(1)
PYEOF
}

# Detect + validate this board's harvested set; populate the CANDIDATES array
# (in memory). Fails closed unless exactly 8 clean WGP pairs (16 harvested CUs).
compute_candidates(){
	local raw; raw="$(detect_harvested_wgps)" || die "harvested-WGP detection failed (libdrm query). Boot clean/stock with amdgpu loaded first."
	case "$raw" in
		*HALF*) die $'a WGP is half-harvested (exactly one CU disabled) — WGP masking cannot represent it:\n'"$(echo "$raw" | grep HALF)" ;;
	esac
	CANDIDATES=()
	local line
	while read -r line; do [ -z "$line" ] && continue; CANDIDATES+=("$line"); done <<< "$raw"
	[ "${#CANDIDATES[@]}" -eq 8 ] || die "expected 8 harvested WGPs (16 CUs); detected ${#CANDIDATES[@]}: ${CANDIDATES[*]:-none}. Boot clean/stock (24/40) first."
}

persist_candidates(){ : >"$STATEDIR/candidates"; local c; for c in "${CANDIDATES[@]}"; do printf '%s\n' "$c" >>"$STATEDIR/candidates"; done; }

load_candidates(){
	[ -f "$STATEDIR/candidates" ] || die "no persisted candidate set at $STATEDIR/candidates (was 'start' run on this board?)."
	CANDIDATES=()
	local line
	while read -r line; do [ -z "$line" ] && continue; CANDIDATES+=("$line"); done <"$STATEDIR/candidates"
	[ "${#CANDIDATES[@]}" -gt 0 ] || die "persisted candidate set is empty."
}

# disable_cu list for candidate index = every harvested WGP EXCEPT the candidate.
disable_cu_for_index(){
	local ci="$1" out=() i
	for i in "${!CANDIDATES[@]}"; do
		[ "$i" = "$ci" ] && continue
		set -- ${CANDIDATES[$i]}
		out+=("$1.$2.$3")
	done
	local IFS=,
	echo "${out[*]}"
}

write_config_for_index(){
	local ci="$1" se sh wgp dis
	set -- ${CANDIDATES[$ci]}; se=$1 sh=$2 wgp=$3
	dis="$(disable_cu_for_index "$ci")"
	cat >"$CONF" <<EOF
# BC-250 hardened health test: stock 24 CUs + ONE harvested candidate WGP.
# Candidate index=$ci  SE$se SH$sh WGP$wgp  (CUs $((wgp * 2))-$((wgp * 2 + 1))).
# Expect active_cu = 26 (24 stock + 2 candidate). Generated $(date -Iseconds).
options amdgpu bc250_cc_write_mode=3 disable_cu=$dis
EOF
}

refresh_initramfs(){
	if command -v dracut >/dev/null 2>&1; then dracut -f --kver "$KVER" || true
	elif command -v update-initramfs >/dev/null 2>&1; then update-initramfs -u -k "$KVER" || true
	fi
}

install_service(){
	local self; self="$(readlink -f "$0")"
	cat >/etc/systemd/system/"$SERVICE" <<EOF
[Unit]
Description=Resume BC-250 hardened CU health test
After=multi-user.target

[Service]
Type=oneshot
TimeoutStartSec=infinity
TimeoutStopSec=infinity
ExecStart=/bin/bash "$self" resume
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=multi-user.target
EOF
	systemctl daemon-reload
	systemctl enable "$SERVICE"
}

remove_service(){
	systemctl disable "$SERVICE" >/dev/null 2>&1 || true
	rm -f /etc/systemd/system/"$SERVICE"
	systemctl daemon-reload || true
}

run_verify_for_index(){
	local ci="$1" se sh wgp log st rc cu started finished
	set -- ${CANDIDATES[$ci]}; se=$1 sh=$2 wgp=$3
	mkdir -p "$STATEDIR/logs"
	log="$STATEDIR/logs/cand-${ci}-se${se}-sh${sh}-wgp${wgp}.log"
	started="$(date -Iseconds)"; cu="$(current_cu_count || true)"; st=PASS; rc=0
	echo "Testing candidate idx=$ci SE$se SH$sh WGP$wgp (expect active_cu=26, got ${cu:-?})..."
	if [ -n "${cu:-}" ] && [ "$cu" != 26 ]; then
		# Isolation did not apply this boot (e.g. config not in initramfs). Do NOT
		# record PASS/FAIL — a 24-CU boot never even enabled the candidate (false PASS),
		# a 40-CU boot tested everything (false FAIL). Flag ERROR for re-test instead.
		echo "ERROR: active_cu=$cu (expected 26) — isolation did NOT apply; recording ERROR (re-test this candidate)."
		printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
			"$ci" "$se" "$sh" "$wgp" "ERROR" "90" "${cu:-unknown}" "$started" "$(date -Iseconds)" >>"$STATEDIR/results.tsv"
		return 0
	fi
	set +e
	timeout "$VERIFY_TIMEOUT" "$VERIFY" --elements "$ELEMENTS" --passes "$PASSES" --iters "$ITERS" 2>&1 | tee "$log"
	rc=${PIPESTATUS[0]}
	set -e
	[ "$rc" -eq 0 ] || st=FAIL
	finished="$(date -Iseconds)"
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
		"$ci" "$se" "$sh" "$wgp" "$st" "$rc" "${cu:-unknown}" "$started" "$finished" >>"$STATEDIR/results.tsv"
}

next_reboot(){
	local ci="$1"
	set -- ${CANDIDATES[$ci]}
	write_config_for_index "$ci"
	echo "$ci" >"$STATEDIR/current_index"
	refresh_initramfs
	echo "Configured candidate idx=$ci (SE$1 SH$2 WGP$3). Rebooting in ${REBOOT_DELAY}s..."
	sleep "$REBOOT_DELAY"
	reboot
}

finish_test(){
	rm -f "$CONF"
	refresh_initramfs
	echo done >"$STATEDIR/phase"
	local r="$STATEDIR/results.tsv"
	local idx se sh wgp st rest
	local np=0 nf=0 ne=0 good="" bad="" er=""
	while IFS=$'\t' read -r idx se sh wgp st rest; do
		case "$idx" in ''|\#*) continue ;; esac
		case "$st" in
			PASS)  np=$((np + 1)); good="$good $se.$sh.$wgp" ;;
			FAIL)  nf=$((nf + 1)); bad="$bad $se.$sh.$wgp" ;;
			ERROR) ne=$((ne + 1)); er="$er $se.$sh.$wgp" ;;
		esac
	done <"$r"
	echo "=== Hardened health test complete ==="
	echo "harvested WGPs  PASS=$np  FAIL=$nf  ERROR=$ne  -> usable = $((24 + np * 2))/40 CUs"
	echo "  good (PASS) WGPs:${good:- (none)}"
	echo "  bad  (FAIL) WGPs:${bad:- (none)}"
	if [ "$ne" -gt 0 ]; then echo "  ERROR (untested -> will be MASKED; re-test to recover):$er"; fi
	echo "Results: $r"
	echo "Install the mask (masks FAILED + ERROR harvested WGPs) with:"
	echo "  sudo $MASK --results $r --install"
	echo "Rebooting to SAFE stock (mode 0 / 24 CU) in ${REBOOT_DELAY}s..."
	# Schedule the reboot in a DETACHED transient unit BEFORE removing our own
	# resume service: remove_service runs `systemctl daemon-reload`, which SIGTERMs
	# this still-running ExecStart and would otherwise kill us before `reboot`
	# (seen once: campaign finished + phase=done but the box stayed on the last
	# test config because the final reboot never fired).
	if command -v systemd-run >/dev/null 2>&1; then
		systemd-run --collect --on-active="${REBOOT_DELAY}s" systemctl reboot >/dev/null 2>&1 || true
	else
		( sleep "$REBOOT_DELAY"; reboot ) >/dev/null 2>&1 &
	fi
	remove_service
}

preflight(){
	need_root
	[ -x "$VERIFY" ] || die "verifier not executable: $VERIFY"
	# Capture modinfo and pattern-match in pure bash. Piping modinfo (many lines) into
	# `grep -q` makes grep close the pipe early -> modinfo gets SIGPIPE -> false failure
	# under `set -o pipefail`.
	local mi; mi="$(modinfo amdgpu 2>/dev/null || true)"
	case "$mi" in *bc250_cc_write_mode*) ;; *) die "patched amdgpu (bc250_cc_write_mode) not installed for $KVER" ;; esac
	command -v glslangValidator >/dev/null 2>&1 || die "glslangValidator missing (install vulkan toolchain)"
	command -v gcc >/dev/null 2>&1 || die "gcc missing"
	# FAIL CLOSED: confirm clean stock via the DRM query (cu_map) — authoritative and
	# not dependent on the dmesg ring buffer (which can scroll on a long-uptime box).
	local cmap; cmap="$(timeout 20 "$(dirname "$(readlink -f "$0")")/cu_map.sh" --no-health 2>/dev/null || true)"
	[ -n "$cmap" ] || die "could not read cu_map (GPU/renderD128 not ready?). Boot clean/stock (mode 0) first; refusing to run."
	case "$cmap" in *"24/40 CUs active"*) ;; *) die $'not at stock 24/40 active CUs:\n'"$cmap"$'\nBoot clean/stock (mode 0) first; refusing to run.' ;; esac
	# Derive THIS board's harvested WGPs from the live stock map (layouts differ per
	# die). compute_candidates fails closed unless it finds exactly 8 clean WGP pairs.
	compute_candidates
	echo "Detected harvested WGPs on this board (${#CANDIDATES[@]}): $(printf '%s; ' "${CANDIDATES[@]}")"
}

case "${1:-}" in
	start)
		preflight
		command -v grubby >/dev/null 2>&1 && grubby --set-default "/boot/vmlinuz-$KVER" >/dev/null 2>&1 || true
		rm -rf "$STATEDIR"; mkdir -p "$STATEDIR/logs"
		persist_candidates    # freeze this board's harvested set (preflight detected it)
		printf '#idx\tse\tsh\twgp\tstatus\trc\tactive_cu\tstarted\tfinished\n' >"$STATEDIR/results.tsv"
		echo running >"$STATEDIR/phase"
		install_service
		echo "Hardened campaign: ${#CANDIDATES[@]} harvested WGPs, 26 active CUs each, kernel $KVER (pinned default)."
		next_reboot 0
		;;
	resume)
		need_root
		[ -x "$VERIFY" ] || die "verifier not executable: $VERIFY"
		[ "$(cat "$STATEDIR/phase" 2>/dev/null)" = running ] || die "not running"
		load_candidates    # restore this board's frozen harvested set
		ci="$(cat "$STATEDIR/current_index" 2>/dev/null || echo 0)"
		run_verify_for_index "$ci"
		next=$((ci + 1))
		if [ "$next" -lt "${#CANDIDATES[@]}" ]; then next_reboot "$next"; else finish_test; fi
		;;
	status)
		[ -f "$STATEDIR/results.tsv" ] && cat "$STATEDIR/results.tsv" || echo "no results in $STATEDIR"
		;;
	reset)
		need_root; remove_service; rm -rf "$STATEDIR"; rm -f "$CONF"; refresh_initramfs
		echo "Reset: removed resume service, state, isolate config; initramfs rebuilt."
		;;
	*)
		echo "Usage: sudo $0 start|resume|status|reset"
		echo "  Tunables via env: BC250_HH_ITERS, BC250_HH_VERIFY_TIMEOUT, ..."
		;;
esac
