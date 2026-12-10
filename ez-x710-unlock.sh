#!/usr/bin/env bash
#
# ez-x710-unlock.sh - clear the SFP+ module-qualification bit on Intel X710 / XL710 NICs
#
# Version: 1.0.0
# Date: 2026-12-04
# Authors: Jason Rabel, Claude (Sonnet 5.5)
#
# Based on Wesley Terpstra's xl710-unlocker research, sretalla/xl710-unlocker,
# bibigon812/xl710-unlocker, and Maxcyber86/x710-unlock.
#
# The NVM holds four "PHY capability" structures. Bit 11 (0x0800) of the MISC0
# word in each one enables module qualification. This script clears that bit
# in all four, then asks the driver to recompute the NVM checksum.
#
# Structure discovery follows the NVM pointers (same as bibigon812's tool):
#   emp    = word[0x48]
#   phy    = emp + 0x19 + word[emp + 0x19]
#   size   = word[phy]            (stride between structures = size + 1)
#   MISC0  = phy + 8 + (size + 1) * i,  i = 0..3
# Each value must pass sanity checks before anything is written.
#
# Usage: sudo ./ez-x710-unlock.sh [options]
#   -i, --iface IFACE    use this interface (default: auto-detect)
#   -y, --yes            do not ask for confirmation
#       --dry-run        analyse only, write nothing
#       --restore        set bit 11 again (re-lock the card)
#       --fix-checksum   only recompute the NVM checksum (after a failed run)
#       --force          continue past failed sanity checks / untested device ID
#       --no-backup      skip the NVM backup (not recommended)
#       --build-only     build static helper binaries into ./ez-x710-prebuilt, exit
#       --prebuilt DIR   use helper binaries from DIR instead of compiling
#   -h, --help           show this help
#
# Environment:
#   BACKUP_DIR           where NVM backups go (default: ./ez-x710-unlock-backups)
#   CONSOLE_OVERRIDE=1   proceed even though your connection runs over this card
#
set -euo pipefail

# ---------- Configuration ----------
QUAL_BIT=$((0x0800))                 # bit 11: module qualification enable
NVM_WORDS=$((0x8000))                # size of the NVM region read for backup / bounds
TESTED_DEVID="0x1572"                # X710 10GbE SFP+
SYS_NET="${SYS_NET:-/sys/class/net}"
SETTLE="${X710_SETTLE:-4}"           # seconds to wait after loading the driver
BACKUP_DIR="${BACKUP_DIR:-$PWD/ez-x710-unlock-backups}"

IFACE=""
ASSUME_YES=0
DRY_RUN=0
RESTORE=0
FIX_CHECKSUM=0
FORCE=0
NO_BACKUP=0
BUILD_ONLY=0
PREBUILT_DIR=""
WORKDIR=""
DEVID=""

# ---------- Output ----------
if [[ -t 2 ]]; then
    R=$'\033[0;31m'; G=$'\033[0;32m'; Y=$'\033[0;33m'; B=$'\033[0;34m'; C=$'\033[0;36m'; N=$'\033[0m'; BOLD=$'\033[1m'
else
    R=''; G=''; Y=''; B=''; C=''; N=''; BOLD=''
fi
info() { echo -e "${C}[*]${N} $*" >&2; }
ok()   { echo -e "${G}[+]${N} $*" >&2; }
warn() { echo -e "${Y}[!]${N} $*" >&2; }
err()  { echo -e "${R}[x]${N} $*" >&2; }
step() { echo -e "\n${B}${BOLD}=== $* ===${N}" >&2; }
die()  { err "$*"; exit 1; }

hx()   { printf '0x%x' "$1"; }
hx4()  { printf '0x%04x' "$1"; }

cleanup() { [[ -n "$WORKDIR" ]] && rm -rf "$WORKDIR" 2>/dev/null || true; }

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

# ---------- Helper programs (tiny ethtool NVM read/write wrappers) ----------
write_helper_sources() {
    cat > "$WORKDIR/syscalls.h" <<'EOF'
#ifndef SYSCALLS_H
#define SYSCALLS_H
#include <linux/types.h>
#include <linux/ethtool.h>
/* i40e NVM access. Magic = (devid<<16)|(trans<<8)|module */
#define I40E_NVM_TRANS_SHIFT 8
#define I40E_NVM_SNT  0x1
#define I40E_NVM_LCB  0x2
#define I40E_NVM_SA   (I40E_NVM_SNT | I40E_NVM_LCB)
#define I40E_NVM_CSUM 0x8
#endif
EOF
    # Reads <len> words starting at <word_off>, prints "offset value" (hex words)
    cat > "$WORKDIR/x710_read.c" <<'EOF'
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <net/if.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <linux/sockios.h>
#include "syscalls.h"
int main(int argc, char **argv){
    if(argc<5){fprintf(stderr,"usage: %s <devid> <iface> <word_off> <word_len>\n",argv[0]);return 2;}
    uint32_t DEVID = strtol(argv[1],0,0);
    const char *dev = argv[2];
    int off = strtol(argv[3],0,0)*2;
    int len = strtol(argv[4],0,0)*2;
    int fd = socket(AF_INET,SOCK_DGRAM,0); if(fd<0){perror("socket");return 1;}
    struct ethtool_eeprom *e = calloc(1,sizeof(*e)+len); if(!e){perror("calloc");return 1;}
    e->cmd=ETHTOOL_GEEPROM;
    e->magic=(DEVID<<16)|((I40E_NVM_SA)<<I40E_NVM_TRANS_SHIFT);
    e->len=len; e->offset=off;
    struct ifreq ifr; memset(&ifr,0,sizeof(ifr));
    strncpy(ifr.ifr_name,dev,IFNAMSIZ-1); ifr.ifr_data=(void*)e;
    if(ioctl(fd,SIOCETHTOOL,&ifr)<0){perror("ioctl");return 1;}
    uint16_t *p=(uint16_t*)(e+1);
    for(int i=0;i<len/2;i++) printf("%04x %04x\n", (off/2)+i, p[i]);
    return 0;
}
EOF
    # Writes ONE word <value> at <word_off>
    cat > "$WORKDIR/x710_write.c" <<'EOF'
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <net/if.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <linux/sockios.h>
#include "syscalls.h"
int main(int argc, char **argv){
    if(argc<5){fprintf(stderr,"usage: %s <devid> <iface> <word_off> <value>\n",argv[0]);return 2;}
    uint32_t DEVID=strtol(argv[1],0,0);
    const char *dev=argv[2];
    int off=strtol(argv[3],0,0)*2;
    uint16_t val=(uint16_t)strtol(argv[4],0,0);
    int fd=socket(AF_INET,SOCK_DGRAM,0); if(fd<0){perror("socket");return 1;}
    struct ethtool_eeprom *e=calloc(1,sizeof(*e)+2); if(!e){perror("calloc");return 1;}
    e->cmd=ETHTOOL_SEEPROM;
    e->magic=(DEVID<<16)|((I40E_NVM_SA)<<I40E_NVM_TRANS_SHIFT);
    e->len=2; e->offset=off; *(uint16_t*)(e+1)=val;
    struct ifreq ifr; memset(&ifr,0,sizeof(ifr));
    strncpy(ifr.ifr_name,dev,IFNAMSIZ-1); ifr.ifr_data=(void*)e;
    if(ioctl(fd,SIOCETHTOOL,&ifr)<0){perror("write");return 1;}
    return 0;
}
EOF
    # Triggers the NVM checksum recalculation (magic = CSUM|SA)
    cat > "$WORKDIR/x710_csum.c" <<'EOF'
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <net/if.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <linux/sockios.h>
#include "syscalls.h"
int main(int argc, char **argv){
    if(argc<3){fprintf(stderr,"usage: %s <devid> <iface>\n",argv[0]);return 2;}
    uint32_t DEVID=strtol(argv[1],0,0);
    const char *dev=argv[2];
    int fd=socket(AF_INET,SOCK_DGRAM,0); if(fd<0){perror("socket");return 1;}
    struct ethtool_eeprom *e=calloc(1,sizeof(*e)+2); if(!e){perror("calloc");return 1;}
    struct ifreq ifr;
    e->cmd=ETHTOOL_SEEPROM;
    e->magic=(DEVID<<16)|((I40E_NVM_CSUM|I40E_NVM_SA)<<I40E_NVM_TRANS_SHIFT);
    e->len=2; e->offset=0;
    memset(&ifr,0,sizeof(ifr)); strncpy(ifr.ifr_name,dev,IFNAMSIZ-1); ifr.ifr_data=(void*)e;
    if(ioctl(fd,SIOCETHTOOL,&ifr)==0){printf("ok CSUM|SA\n");return 0;}
    e->cmd=ETHTOOL_SEEPROM;
    e->magic=(DEVID<<16)|((I40E_NVM_CSUM)<<I40E_NVM_TRANS_SHIFT);
    e->len=2; e->offset=0;
    memset(&ifr,0,sizeof(ifr)); strncpy(ifr.ifr_name,dev,IFNAMSIZ-1); ifr.ifr_data=(void*)e;
    if(ioctl(fd,SIOCETHTOOL,&ifr)==0){printf("ok CSUM\n");return 0;}
    perror("csum"); return 1;
}
EOF
}

prepare_helpers() {
    local b static_flag=""
    if [[ -n "$PREBUILT_DIR" ]]; then
        for b in x710_read x710_write x710_csum; do
            [[ -x "$PREBUILT_DIR/$b" ]] || die "Prebuilt helper missing or not executable: $PREBUILT_DIR/$b"
            cp "$PREBUILT_DIR/$b" "$WORKDIR/$b"
        done
        ok "Using prebuilt helpers from $PREBUILT_DIR"
        return
    fi
    command -v gcc >/dev/null 2>&1 || die "gcc not found. Install it (gcc & libc6-dev) or build once with --build-only on another machine and use --prebuilt DIR."
    write_helper_sources
    if (( BUILD_ONLY )); then
        echo 'int main(void){return 0;}' > "$WORKDIR/t.c"
        if gcc -static -o "$WORKDIR/t" "$WORKDIR/t.c" 2>/dev/null; then
            static_flag="-static"
        else
            warn "Static linking unavailable; building dynamic binaries (same-distro targets only)."
        fi
    fi
    for b in x710_read x710_write x710_csum; do
        # shellcheck disable=SC2086
        gcc -O2 $static_flag -o "$WORKDIR/$b" "$WORKDIR/$b.c" || die "Compiling $b failed"
    done
    ok "Helpers compiled"
}

# ---------- Driver reload (works around the i40e NVM lock) ----------
reload_driver() {
    local out
    if lsmod 2>/dev/null | awk '$1=="i40e"{f=1} END{exit !f}'; then
        if ! out="$(modprobe -r i40e 2>&1)"; then
            err "Cannot unload i40e: $out"
            err "Stop VMs/containers/bridges that use the i40e ports, then run again."
            die "Driver reload failed."
        fi
    fi
    sleep 2
    modprobe i40e || die "Cannot load i40e."
    sleep "$SETTLE"
    if [[ -n "$IFACE" ]]; then ip link set "$IFACE" up 2>/dev/null || true; fi
    sleep 1
}

# ---------- NVM access ----------
# read_word <word_offset>: sets RW_VAL to the 4-digit hex value, returns 1 on failure
read_word() {
    local out v
    out="$("$WORKDIR/x710_read" "$DEVID" "$IFACE" "$1" 1 2>/dev/null)" || return 1
    v="$(awk 'NR==1{print $2}' <<<"$out")"
    [[ "$v" =~ ^[0-9a-fA-F]{4}$ ]] || return 1
    RW_VAL="$v"
}

# rw <word_offset>: like read_word, but reloads the driver and retries once
rw() {
    if ! read_word "$1"; then
        warn "Read of word $1 failed - reloading i40e and retrying"
        reload_driver
        read_word "$1" || die "Cannot read NVM word $1 (driver NVM lock?)"
    fi
}

# write_word <word_offset> <value>   (blocked in dry-run mode)
write_word() {
    if (( DRY_RUN )); then
        echo -e "${Y}[dry-run]${N} would write $1 <- $2" >&2
        return 0
    fi
    "$WORKDIR/x710_write" "$DEVID" "$IFACE" "$1" "$2"
}

run_csum() {
    if (( DRY_RUN )); then
        echo -e "${Y}[dry-run]${N} would update the NVM checksum" >&2
        return 0
    fi
    "$WORKDIR/x710_csum" "$DEVID" "$IFACE" >&2
}

# ---------- Interface selection ----------
pci_of() {
    local dl; dl="$(readlink -f "$SYS_NET/$1/device" 2>/dev/null)" || return 1
    basename "$dl"
}

select_interface() {
    local n drv p slot func ifc idx mac pci man_pci man_slot cand cp i
    local -a ifaces=() cards=() order=()
    local -A first=() anyport=()

    for n in "$SYS_NET"/*; do
        [[ -e "$n/device/driver" ]] || continue
        drv="$(basename "$(readlink -f "$n/device/driver")")"
        [[ "$drv" == "i40e" ]] && ifaces+=("$(basename "$n")")
    done

    if [[ -n "$IFACE" ]]; then
        [[ -e "$SYS_NET/$IFACE/device/driver" ]] || die "Interface $IFACE not found."
        drv="$(basename "$(readlink -f "$SYS_NET/$IFACE/device/driver")")"
        [[ "$drv" == "i40e" ]] || die "$IFACE is not driven by i40e (driver: $drv)."
        # Both ports share one NVM: normalise to the first port of the same card
        man_pci="$(pci_of "$IFACE" || true)"
        if [[ -n "$man_pci" ]]; then
            man_slot="${man_pci%.*}"
            for cand in "${ifaces[@]}"; do
                cp="$(pci_of "$cand" || true)"
                if [[ "$cp" == "${man_slot}.0" && "$cand" != "$IFACE" ]]; then
                    warn "$IFACE is not the first port; both ports share one NVM, using $cand (PCI $cp)."
                    IFACE="$cand"
                    break
                fi
            done
        fi
        ok "Interface: $IFACE"
        return
    fi

    (( ${#ifaces[@]} > 0 )) || die "No i40e interface found. Is the X710 installed and the driver loaded?"

    for ifc in "${ifaces[@]}"; do
        p="$(pci_of "$ifc" || true)"; [[ -z "$p" ]] && continue
        slot="${p%.*}"; func="${p##*.}"
        if [[ -z "${anyport[$slot]:-}" ]]; then anyport[$slot]="$ifc"; order+=("$slot"); fi
        [[ "$func" == "0" ]] && first[$slot]="$ifc"
    done
    for slot in "${order[@]}"; do cards+=("${first[$slot]:-${anyport[$slot]}}"); done

    if (( ${#cards[@]} == 1 )); then
        IFACE="${cards[0]}"
        ok "One X710 card found, first port: $IFACE"
    else
        warn "Several i40e cards found (first port of each shown):"
        for i in "${!cards[@]}"; do
            ifc="${cards[$i]}"
            mac="$(cat "$SYS_NET/$ifc/address" 2>/dev/null || echo '?')"
            pci="$(pci_of "$ifc")"
            echo "    [$i] card @ ${pci%.*}  ->  $ifc  (MAC $mac)" >&2
        done
        if (( ASSUME_YES )); then
            IFACE="${cards[0]}"; warn "--yes: using the first card ($IFACE)"
        else
            read -rp "Which card (index)? " idx
            [[ "$idx" =~ ^[0-9]+$ && -n "${cards[$idx]:-}" ]] || die "Invalid index."
            IFACE="${cards[$idx]}"
        fi
        ok "Selected: $IFACE"
    fi
}

identify_device() {
    local vendor
    vendor="$(cat "$SYS_NET/$IFACE/device/vendor" 2>/dev/null || true)"
    DEVID="$(cat "$SYS_NET/$IFACE/device/device" 2>/dev/null || true)"
    [[ -n "$DEVID" && -n "$vendor" ]] || die "Cannot read PCI IDs for $IFACE from sysfs."
    info "PCI ID ${vendor#0x}:${DEVID#0x} ($(pci_of "$IFACE" || echo '?'))"
    [[ "$vendor" == "0x8086" ]] || die "Not an Intel device."
    if [[ "$DEVID" != "$TESTED_DEVID" ]]; then
        (( FORCE )) || die "Device ID $DEVID is untested (only $TESTED_DEVID is). Run with --dry-run --force first."
        warn "Device ID $DEVID is untested - continuing because of --force."
    fi
}

# ---------- Self-cut protection ----------
# Reloading i40e drops every interface on the card, including bridges/VLANs/
# bonds stacked on top. Abort if our own connection or the default route uses it.
dev_of_route() { awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}'; }

resolve_underlying() {   # physical interfaces below a (virtual) interface
    local seen=" " queue="$1" result="" cur has_lower m l ln
    while [[ -n "$queue" ]]; do
        cur="${queue%% *}"
        queue="${queue#"$cur"}"; queue="${queue# }"
        [[ "$seen" == *" $cur "* ]] && continue
        seen="$seen$cur "
        has_lower=0
        if [[ -d "$SYS_NET/$cur/brif" ]]; then
            for m in "$SYS_NET/$cur/brif"/*; do
                [[ -e "$m" ]] || continue
                queue="$queue $(basename "$m")"; has_lower=1
            done
        fi
        for l in "$SYS_NET/$cur"/lower_*; do
            [[ -e "$l" ]] || continue
            ln="$(basename "$l")"; queue="$queue ${ln#lower_}"; has_lower=1
        done
        if (( has_lower == 0 )) && [[ -e "$SYS_NET/$cur/device" ]]; then
            result="$result $cur"
        fi
    done
    echo "$result" | tr ' ' '\n' | grep -v '^$' | sort -u || true
}

selfcut_check() {
    local target_pci target_slot danger=0 reason="" client_ip ssh_if def_if anyif

    target_pci="$(pci_of "$IFACE" || true)"
    target_slot="${target_pci%.*}"

    is_same_card() {
        local p; p="$(pci_of "$1" || true)"
        [[ -z "$p" ]] && return 1
        [[ "$p" == "$target_pci" || ( -n "$target_slot" && "${p%.*}" == "$target_slot" ) ]]
    }
    route_hits_card() {
        local rif="$1" phys
        [[ -z "$rif" ]] && return 1
        [[ "$rif" == "$IFACE" ]] && return 0
        for phys in $(resolve_underlying "$rif"); do
            is_same_card "$phys" && return 0
        done
        return 1
    }

    step "Checking connection path (self-cut protection)"
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        client_ip="$(awk '{print $1}' <<<"$SSH_CONNECTION")"
        ssh_if="$(ip route get "$client_ip" 2>/dev/null | dev_of_route || true)"
        info "SSH client $client_ip is reached via '${ssh_if:-?}'"
        if route_hits_card "${ssh_if:-}"; then
            danger=1; reason="Your SSH session runs over the card ($IFACE) being patched."
        fi
    fi
    def_if="$(ip route show default 2>/dev/null | dev_of_route || true)"
    info "Default route via '${def_if:-none}'"
    if route_hits_card "${def_if:-}"; then
        danger=1; reason="${reason:+$reason }The default route runs over the card ($IFACE) being patched."
    fi
    if (( danger == 0 )); then
        while read -r anyif; do
            [[ -z "$anyif" ]] && continue
            route_hits_card "$anyif" && warn "'$anyif' also sits on this card (has an IP address) and will drop briefly during driver reloads."
        done < <(ip -o -4 addr show 2>/dev/null | awk '{print $2}' | sort -u)
    fi

    if (( danger )); then
        err "$reason"
        err "Reloading i40e would cut that connection mid-write and can leave the NVM half patched."
        err "Work from the local console, or connect over a NIC that is not on this card."
        if [[ "${CONSOLE_OVERRIDE:-0}" == "1" ]]; then
            warn "CONSOLE_OVERRIDE=1 set - continuing at your own risk."
        else
            die "Aborting. If you are at the local console, re-run with CONSOLE_OVERRIDE=1 prepended."
        fi
    else
        ok "No self-cut risk detected."
    fi
}

# ---------- Discovery ----------
# Sets: EMP PHY SIZE STRIDE, REGS[0..3] (word offsets), CUR[0..3] (values)
discover_layout() {
    local i rel base problems=()
    EMP=0; PHY=0; SIZE=0; STRIDE=0; REGS=(); CUR=()

    rw 0x48;                        EMP=$((16#$RW_VAL))
    rw "$(hx $((EMP + 0x19)))";     rel=$((16#$RW_VAL))
    PHY=$((EMP + 0x19 + rel))
    rw "$(hx "$PHY")";              SIZE=$((16#$RW_VAL))
    STRIDE=$((SIZE + 1))

    info "EMP SR offset:        $(hx4 "$EMP")"
    info "PHY offset:           $(hx4 "$PHY")"
    info "PHY structure size:   $(hx4 "$SIZE")  (stride $(hx "$STRIDE"))"

    (( EMP >= 0x100 && EMP < NVM_WORDS ))        || problems+=("EMP offset $(hx "$EMP") outside plausible range")
    (( PHY > EMP && PHY < NVM_WORDS ))           || problems+=("PHY offset $(hx "$PHY") outside plausible range")
    (( SIZE >= 0x8 && SIZE <= 0x20 ))            || problems+=("structure size $(hx "$SIZE") outside plausible range")

    if (( ${#problems[@]} == 0 )); then
        for i in 0 1 2 3; do
            REGS[i]=$((PHY + 8 + STRIDE * i))
            (( REGS[i] < NVM_WORDS )) || problems+=("struct $i offset $(hx "${REGS[i]}") beyond NVM region")
        done
    fi

    if (( ${#problems[@]} == 0 )); then
        for i in 0 1 2 3; do
            rw "$(hx "${REGS[i]}")"; CUR[i]=$((16#$RW_VAL))
            info "Struct $i @ $(hx4 "${REGS[i]}") = $(hx4 "${CUR[i]}")  ($( ((CUR[i] & QUAL_BIT)) && echo locked || echo unlocked))"
        done
        # All four must agree on every bit except bit 11 (a partly patched card is fine)
        base=$((CUR[0] & ~QUAL_BIT))
        for i in 1 2 3; do
            (( (CUR[i] & ~QUAL_BIT) == base )) || problems+=("struct $i ($(hx4 "${CUR[i]}")) differs from struct 0 ($(hx4 "${CUR[0]}")) in bits other than bit 11")
        done
    fi

    if (( ${#problems[@]} )); then
        err "Sanity check failed - this does not look like the expected NVM layout:"
        for i in "${!problems[@]}"; do err "  - ${problems[$i]}"; done
        if (( FORCE )); then
            (( ${#CUR[@]} == 4 )) || die "Cannot continue even with --force: structure values unavailable."
            warn "--force given: continuing anyway."
        else
            die "Nothing was written."
        fi
    else
        ok "Layout looks sane: four structures, identical apart from bit 11."
    fi
}

# ---------- Main unlock / restore flow ----------
run_unlock() {
    local i changed=0 mode_word new_hex backup blines
    local -a NEWV=()

    step "Locating PHY structures"
    discover_layout

    step "Plan"
    for i in 0 1 2 3; do
        if (( RESTORE )); then NEWV[i]=$((CUR[i] | QUAL_BIT)); else NEWV[i]=$((CUR[i] & ~QUAL_BIT)); fi
        if (( NEWV[i] != CUR[i] )); then
            echo "    struct $i @ $(hx4 "${REGS[i]}"):  $(hx4 "${CUR[i]}") -> $(hx4 "${NEWV[i]}")" >&2
            changed=$((changed + 1))
        else
            echo "    struct $i @ $(hx4 "${REGS[i]}"):  $(hx4 "${CUR[i]}")  (no change needed)" >&2
        fi
    done
    mode_word="unlocked"; (( RESTORE )) && mode_word="locked"
    if (( changed == 0 )); then
        ok "All four structures are already $mode_word. Nothing to do."
        info "If a previous run failed at the checksum step, use --fix-checksum."
        return 0
    fi

    if (( DRY_RUN )); then
        step "Dry run"
        for i in 0 1 2 3; do
            (( NEWV[i] != CUR[i] )) && write_word "$(hx "${REGS[i]}")" "$(hx4 "${NEWV[i]}")"
        done
        run_csum
        ok "Dry run finished. Nothing was written."
        return 0
    fi

    if (( ! NO_BACKUP )); then
        step "NVM backup"
        mkdir -p "$BACKUP_DIR"
        backup="$BACKUP_DIR/nvm_${IFACE}_$(date +%Y%m%d_%H%M%S).txt"
        if ! "$WORKDIR/x710_read" "$DEVID" "$IFACE" 0 "$(hx $NVM_WORDS)" > "$backup" 2>/dev/null; then
            reload_driver
            "$WORKDIR/x710_read" "$DEVID" "$IFACE" 0 "$(hx $NVM_WORDS)" > "$backup" 2>/dev/null \
                || die "Backup failed. Nothing was written. (--no-backup skips this, not recommended.)"
        fi
        blines="$(wc -l < "$backup")"
        (( blines == NVM_WORDS )) || die "Backup incomplete ($blines of $NVM_WORDS words). Nothing was written."
        ok "Backup: $(readlink -f "$backup")  - copy it off this machine."
    else
        backup="(none)"
        warn "Skipping backup (--no-backup)."
    fi

    if (( ! ASSUME_YES )); then
        echo >&2
        warn "About to write $changed word(s) to the NVM of $IFACE."
        read -rp "Type 'yes' to continue: " confirm
        [[ "$confirm" == "yes" ]] || die "Aborted. Nothing was written."
    fi

    step "Writing (driver reload before every write)"
    for i in 0 1 2 3; do
        (( NEWV[i] != CUR[i] )) || continue
        new_hex="$(hx4 "${NEWV[i]}")"
        reload_driver
        info "struct $i @ $(hx4 "${REGS[i]}") <- $new_hex"
        if ! write_word "$(hx "${REGS[i]}")" "$new_hex"; then
            warn "Write failed, retrying after a driver reload..."
            reload_driver
            write_word "$(hx "${REGS[i]}")" "$new_hex" || {
                err "Write of struct $i failed. The NVM may be partly patched. Backup: $backup"
                die "Do NOT power off. Re-run this script (it handles partly patched cards) or use --restore."
            }
        fi
        ok "struct $i written"
    done

    step "NVM checksum"
    reload_driver
    if ! run_csum; then
        warn "Checksum update failed, retrying after a driver reload..."
        reload_driver
        run_csum || {
            err "Checksum update FAILED after the words were written."
            die "Do NOT power off. Retry with:  $0 -i $IFACE --fix-checksum"
        }
    fi
    ok "Checksum updated"

    step "Verification"
    local bad=0
    reload_driver
    for i in 0 1 2 3; do
        rw "$(hx "${REGS[i]}")"
        if (( 16#$RW_VAL == NEWV[i] )); then
            echo "    ${G}struct $i @ $(hx4 "${REGS[i]}") = 0x$RW_VAL  OK${N}" >&2
        else
            echo "    ${R}struct $i @ $(hx4 "${REGS[i]}") = 0x$RW_VAL  (expected $(hx4 "${NEWV[i]}"))  MISMATCH${N}" >&2
            bad=1
        fi
    done
    if (( bad )); then
        err "Verification failed. Backup: $backup"
        die "Do NOT power off. Re-run the script, or use --restore."
    fi

    echo >&2
    if (( RESTORE )); then
        ok "${BOLD}Card re-locked.${N} Power off completely, unplug for 30 s, then boot."
    else
        ok "${BOLD}All four structures unlocked.${N}"
        info "Next: power off completely (not just reboot), unplug for 30 s, boot."
        info "To undo: $0 -i $IFACE --restore"
    fi
}

do_fix_checksum() {
    step "Recomputing NVM checksum"
    reload_driver
    if ! run_csum; then
        reload_driver
        run_csum || die "Checksum update failed again. Do NOT power off; paste the output when asking for help."
    fi
    ok "Checksum updated. Re-run with --dry-run to confirm the state, then power-cycle."
}

# ---------- Entry point ----------
main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -i|--iface)      [[ $# -ge 2 ]] || die "$1 needs an argument"; IFACE="$2"; shift 2 ;;
            -y|--yes)        ASSUME_YES=1; shift ;;
            --dry-run)       DRY_RUN=1; shift ;;
            --restore)       RESTORE=1; shift ;;
            --fix-checksum)  FIX_CHECKSUM=1; shift ;;
            --force)         FORCE=1; shift ;;
            --no-backup)     NO_BACKUP=1; shift ;;
            --build-only)    BUILD_ONLY=1; shift ;;
            --prebuilt)      [[ $# -ge 2 ]] || die "$1 needs an argument"; PREBUILT_DIR="$2"; shift 2 ;;
            -h|--help)       usage; exit 0 ;;
            *)               die "Unknown option: $1 (see --help)" ;;
        esac
    done

    [[ $EUID -eq 0 ]] || die "Run as root (sudo)."
    local t
    for t in ip modprobe lsmod awk; do
        command -v "$t" >/dev/null 2>&1 || die "Required command not found: $t"
    done

    WORKDIR="$(mktemp -d /tmp/ez-x710-unlock.XXXXXX)"
    trap cleanup EXIT

    step "Preparing helper programs"
    prepare_helpers

    if (( BUILD_ONLY )); then
        mkdir -p ./ez-x710-prebuilt
        cp "$WORKDIR/x710_read" "$WORKDIR/x710_write" "$WORKDIR/x710_csum" ./ez-x710-prebuilt/
        ok "Helpers saved to ./ez-x710-prebuilt  (use on other machines: --prebuilt ./ez-x710-prebuilt)"
        exit 0
    fi

    step "Selecting interface"
    select_interface
    identify_device
    selfcut_check

    if (( FIX_CHECKSUM )); then
        do_fix_checksum
        exit 0
    fi
    run_unlock
}

if [[ "${X710_SOURCE_ONLY:-0}" != "1" ]]; then
    main "$@"
fi
