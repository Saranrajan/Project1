#!/usr/bin/env bash
set -euo pipefail

ROOTFS="${1:?usage: patch-arm64-runtime.sh <rootfs> }"
INTERPRETER="/data/data/com.winlator/files/rootfs/lib/ld-linux-aarch64.so.1"
RPATH='$ORIGIN/../lib:$ORIGIN/../../lib/aarch64-linux-gnu:$ORIGIN/../../../lib'

command -v patchelf >/dev/null
command -v file >/dev/null

BIN_DIR="$ROOTFS/usr/local/bin"
test -d "$BIN_DIR"

patched=0
declare -A seen=()

patch_one() {
    local path="$1" target base kind old_interp interp
    [ -e "$path" ] || return 0
    target="$(readlink -f "$path")"
    [ -f "$target" ] || return 0

    if [ -n "${seen[$target]+x}" ]; then
        return 0
    fi
    seen["$target"]=1

    base="$(basename "$target")"
    case "$base" in
        *-preloader)
            echo "Skipping preloader binary: $target"
            return 0
            ;;
    esac

    kind="$(file -b "$target" || true)"
    case "$kind" in
        *"ELF 64-bit LSB"*"ARM aarch64"*)
            old_interp="$(patchelf --print-interpreter "$target" 2>/dev/null || true)"
            if [ -n "$old_interp" ]; then
                echo "Patching ARM64 ELF executable: $target"
                echo "  before: $old_interp"
                patchelf --set-interpreter "$INTERPRETER" --set-rpath "$RPATH" "$target"
                interp="$(patchelf --print-interpreter "$target")"
                test "$interp" = "$INTERPRETER"
                echo "  after:  $interp"
                echo "  rpath:  $(patchelf --print-rpath "$target")"
            else
                echo "Patching ARM64 ELF library: $target"
                patchelf --set-rpath "$RPATH" "$target" 2>/dev/null || true
            fi
            patched=$((patched + 1))
            ;;
        *)
            ;;
    esac
}

# Explicitly cover Wine launch binaries across bin and lib/wine directories
for name in wine wine64 wineserver wine-arm64; do
    patch_one "$BIN_DIR/$name"
    patch_one "$ROOTFS/usr/local/lib/wine/aarch64-unix/$name"
done

# Recursively patch all ELF files in usr/local
while IFS= read -r -d '' path; do
    patch_one "$path"
done < <(find "$ROOTFS/usr/local" -type f -print0)

if [ "$patched" -eq 0 ]; then
    echo "ERROR: no ARM64 ELF Wine/helper binaries were patched" >&2
    exit 1
fi

# Strictly verify core Wine launchers carry the Android glibc PT_INTERP.
for required in "$BIN_DIR/wine" "$BIN_DIR/wineserver" "$ROOTFS/usr/local/lib/wine/aarch64-unix/wine"; do
    if [ -e "$required" ]; then
        target="$(readlink -f "$required")"
        interp="$(patchelf --print-interpreter "$target")"
        if [ "$interp" != "$INTERPRETER" ]; then
            echo "ERROR: $target has unexpected PT_INTERP: $interp (expected $INTERPRETER)" >&2
            exit 1
        fi
    fi
done

# Verify wine-preloader was not corrupted (regression check against patchelf filling entry with 0x5a5a5a5a).
PRELOADER="$ROOTFS/usr/local/lib/wine/aarch64-unix/wine-preloader"
if [ -f "$PRELOADER" ]; then
    python3 - "$PRELOADER" <<'PY'
import pathlib, struct, sys
p = pathlib.Path(sys.argv[1])
b = p.read_bytes()
e_entry, e_phoff = struct.unpack_from('<QQ', b, 24)
e_phentsize, e_phnum = struct.unpack_from('<HH', b, 54)
for i in range(e_phnum):
    p_type, p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align = struct.unpack_from('<IIQQQQQQ', b, e_phoff + i * e_phentsize)
    if p_type == 1 and p_vaddr <= e_entry < p_vaddr + p_filesz:
        foff = p_offset + (e_entry - p_vaddr)
        first = struct.unpack_from('<I', b, foff)[0]
        if first == 0x5a5a5a5a:
            raise SystemExit(f"ERROR: {p} entry point {hex(e_entry)} is corrupted (0x5a5a5a5a)")
        print(f"Verified wine-preloader entry {hex(e_entry)} first insn: {first:08x}")
        sys.exit(0)
raise SystemExit(f"ERROR: could not locate PT_LOAD for {p} entry {hex(e_entry)}")
PY
fi

echo "Patched $patched unique ARM64 ELF binaries."
