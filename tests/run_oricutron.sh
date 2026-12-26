#!/bin/bash
# Test sysinit and bkload in Oricutron. Each case runs in its own copy of the emulator, at the same time.
#   tests/run_oricutron.sh <oricutron folder>
# Needs systemd.rom (bpm build) and cc65. twilighte.cfg must have the kernel, the kernel bank 8 and the bash ROM.
# After a power on the RAM banks of the emulator are empty. A reset is simulated : the RAM banks are
# already loaded when Orix starts (twilbankramXX, bank id = 32 + XX).
# LIMIT=seconds : max time of a case, 90 by default.  SHOT=folder : pictures of the last screen.
set -eu
cd "$(dirname "$0")"
EMU=$(realpath "${1:?usage: $0 <oricutron folder>}")
VERSION=$(sed -n 's/^version = "\(.*\)"/\1/p' ../bpm.tml | tr -d '\r')
ROM=$PWD/../build/usr/share/systemd/$VERSION/systemd.rom
CFG=~/.bpm/plugins/asm_rom_tpl/2024.4/orix-cart-master/cfg/rom.cfg
SHOT=${SHOT:-}
WORK=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "${WORK:?}"' EXIT
[ -n "$SHOT" ] || export SDL_VIDEODRIVER=dummy
export SDL_AUDIODRIVER=dummy

# ---- Test ROMs : <id><version><a = autostart | n>.rom, r and m : the same built again
rom() { # id, version, a|n|r|m
    local as=0 re=0; [[ $3 != [ar] ]] || as=1; [[ $3 != [rm] ]] || re=1
    ca65 -ttelestrat -D AUTOSTART=$as -D VERSION=$2 -D REBUILT=$re -D ID=$(printf %d "'$1") testrom.s -o "$WORK/$1$2$3.o"
    ld65 -C "$CFG" "$WORK/$1$2$3.o" -o "$WORK/$1$2$3.rom" 2> "$WORK/ld.log" || { cat "$WORK/ld.log"; exit 1; }
}
for i in 1 2 3; do rom $i 1 a; rom $i 1 n; rom $i 2 a; rom $i 2 n; done; rom f 1 n; rom 1 1 r; rom 2 1 m
cp "$ROM" "$WORK/systemd.rom"
head -c 8000 "$WORK/11a.rom" > "$WORK/short.rom"
cat "$WORK/11a.rom" "$WORK/11a.rom" > "$WORK/long.rom"
head -c 16384 /dev/zero > "$WORK/zero.rom"

# A case : files banks.cnf, autoboot, ram and rom (lines "XX file") in its folder W
CASES=
prepare() {
    W=$WORK/$1; mkdir "$W"; : > "$W/ram"; : > "$W/rom"; : > "$W/autoboot"; CASES="$CASES $1"
}
start() {
    local W=$WORK/$1 SD=$WORK/$1/emu/sdcard c=$WORK/$1/emu/plugins/twilighte.cfg n f pid end
    cp -r "$EMU" "$W/emu"
    find "$SD" -maxdepth 1 -iname t -exec rm -rf {} +
    find "$SD/ETC" -maxdepth 1 \( -iname autoboot -o -iname banks.cnf \) -delete
    mkdir -p "$SD/T/R"
    for f in "$WORK"/*.rom; do n=${f##*/}; cp "$f" "$SD/T/R/${n^^}"; done
    cp "$ROM" "$W/emu/roms/systemd.rom"
    sed -i '/^ *twilbankram/d; /^ *twilbankrom0[1-4]=/d' "$c"
    { echo; grep -q systemd "$W/ram" || echo "twilbankrom02='roms/systemd'"
      while read -r n f; do cp "$WORK/$f" "$W/emu/roms/$f"; echo "twilbankram$n='roms/${f%.rom}'"; done < "$W/ram"
      while read -r n f; do cp "$WORK/$f" "$W/emu/roms/$f"; echo "twilbankrom$n='roms/${f%.rom}'"; done < "$W/rom"; } >> "$c"
    [ ! -d "$W/share" ] || { mkdir -p "$SD/USR"; cp -r "$W/share" "$SD/USR/SHARE"; }
    [ ! -f "$W/banks.cnf" ] || cp "$W/banks.cnf" "$SD/ETC/BANKS.CNF"
    { echo "#!/bin/bash"; cat "$W/autoboot"; echo "cd /t"; echo "touch done"; } > "$SD/ETC/AUTOBOOT"
    cd "$W/emu"; ./oricutron > "$W/log" 2>&1 & pid=$!
    end=$((SECONDS + ${LIMIT:-90}))
    while [ ! -e "$SD/T/DONE" ] && kill -0 $pid 2>/dev/null && [ $SECONDS -lt $end ]; do sleep 0.1; done
    if [ -n "$SHOT" ]; then import -window "$(xdotool search --pid $pid | tail -1)" "$SHOT/$1.png" 2>/dev/null || true; fi
    kill $pid 2>/dev/null || true
    (cd "$SD/T"; ls -d [RV][12]* DONE 2>/dev/null | LC_ALL=C sort | tr '\n' ' ') > "$W/found" || true
}
FAILED=0
check() { # case, text, expected
    local got; got=$(cat "$WORK/$1/found")
    if [ "$got" = "$3 " ]; then echo "$2 : OK"; else echo "$2 : FAILED"; echo "  got      $got"; echo "  expected $3"; FAILED=1; fi
}

# Power on : comments, CR LF, spaces, errors. bt1 is started once, bt2 is only loaded (no "AS").
# bkload does not load them again, or else the counter of bt2 would be 1 again
prepare cold
printf '# test\r\n\r\n  /t/r/11a.rom\r\n/t/r/none.rom\n/t/r/short.rom\n/t/r/long.rom\n/t/r/zero.rom\n#/t/r/31a.rom\n/t/r/21n.rom # bt2' > "$W/banks.cnf"
printf 'bt2\nbkload\nbt2\nbt1\n' > "$W/autoboot"
# Reset : bt1 (started by the kernel) and bt2 are there. bt2 is not reserved by the kernel and is in the
# first free bank : neither bt3 nor the history of bash must be loaded over it
prepare reset
printf '02 21n.rom\n05 11a.rom\n' > "$W/ram"
printf '/t/r/31a.rom\n/t/r/11a.rom\n/t/r/21n.rom\n' > "$W/banks.cnf"
printf 'bt2\nbt1\nbkload\nbt2\n' > "$W/autoboot"
# A RAM bank which is not in the configuration is kept too
prepare other
printf '02 21n.rom\n' > "$W/ram"
printf '/t/r/31n.rom\n/t/r/11a.rom\n' > "$W/banks.cnf"
printf 'bt2\nbt3\n' > "$W/autoboot"
# New version : loaded and started in place of the old one, which was started by the kernel
prepare update
printf '07 11a.rom\n08 21n.rom\n' > "$W/ram"
printf '/t/r/12a.rom\n/t/r/22n.rom\n' > "$W/banks.cnf"
printf 'bt1\nbt2\n' > "$W/autoboot"
# In a ROM bank : never loaded. The counter can not change : always 0
prepare rom
printf '03 11n.rom\n04 21n.rom\n' > "$W/rom"
printf '/t/r/11n.rom\n/t/r/22a.rom\n/t/r/31a.rom\n' > "$W/banks.cnf"
printf 'bt1\nbt2\nbkload\n' > "$W/autoboot"
# No free RAM bank : the boot is not blocked
prepare full
for i in $(seq -w 2 32); do echo "$i f1n.rom"; done > "$W/ram"
printf '/t/r/11a.rom\n' > "$W/banks.cnf"
# No configuration : like before
prepare noconf
printf 'bkload\n' > "$W/autoboot"
# -f : same signatures, but the files are not the same. Without it or with a wrong option, nothing is loaded.
# bt1 can not be started by bkload in autoboot (4 processes max for the kernel) : no KPANIC
prepare force
printf '02 11a.rom\n03 21n.rom\n' > "$W/ram"
printf '/t/r/11r.rom\n/t/r/21m.rom\n' > "$W/banks.cnf"
printf 'bkload\nbkload -x\nbkload -f x\nbt1\nbkload -f\nbt1\nbt2\n' > "$W/autoboot"
# systemd in RAM, and in its own list : never loaded again. The next bank is loaded
prepare self
printf '04 systemd.rom\n' > "$W/ram"
printf '/t/r/systemd.rom\n/t/r/11a.rom\n' > "$W/banks.cnf"
printf 'bkload -f\n' > "$W/autoboot"
# -l : newest folder with a ROM, the versions are compared as numbers. Wrong arguments : nothing is loaded
prepare latest
for v in 2026.4 2026.9 2025.12 999.1 OLD; do mkdir -p "$W/share/BT1/$v"; cp "$WORK/11n.rom" "$W/share/BT1/$v/BT1.ROM"; done
mkdir -p "$W/share/BT1/2026.12" "$W/share/BT1/2026.10" "$W/share/BT2"; cp "$WORK/12n.rom" "$W/share/BT1/2026.10/BT1.ROM"
printf 'bkload -l\nbkload -l bt2\nbkload -l bt3\nbkload -l a/b\nbkload -l longername\nbkload -l bt1\nbt1\n' > "$W/autoboot"

PIDS=
for c in $CASES; do start $c & PIDS="$PIDS $!"; done
wait $PIDS
check cold   "power on"                 "DONE V1B1_1 V1B1_2 V1B2_1 V1B2_2"
check reset  "reset"                    "DONE V1B1_1 V1B1_2 V1B2_1 V1B2_2 V1B3_1"
check other  "bank not in banks.cnf"    "DONE V1B1_1 V1B2_1 V1B3_1"
check update "new version"              "DONE V1B1_1 V2B1_1 V2B1_2 V2B2_1"
check rom    "bank in ROM"              "DONE V1B1_0 V1B2_0 V1B3_1"
check full   "no free RAM bank"         "DONE"
check noconf "no /etc/banks.cnf"        "DONE"
check force  "bkload -f"               "DONE R1B1_1 R1B2_1 V1B1_1 V1B1_2"
check latest "bkload -l"               "DONE V2B1_1"
check self   "systemd in RAM"           "DONE V1B1_1"
exit $FAILED
