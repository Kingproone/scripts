#!/usr/bin/env bash
#
# steam-icon-sync.sh - fix missing or blank Steam game shortcut icons on KDE Plasma
#
# Based on: https://github.com/itsARCn/Steam-Icon-Sync
#
# Usage:
#   steam-icon-sync.sh          sync icons
#   steam-icon-sync.sh --undo   restore the recorded Icon= values
#
# Features:
#   - Scans shortcuts in the app menu and on the Desktop
#   - Reads icons from native and Flatpak Steam caches
#   - Icon sources, first match wins:
#       1. your override: ~/.local/share/steam-kde-icon-sync/override/<appid>.<ext>
#       2. icon installed by Steam (steam_icon_<appid>)
#       3. client .jpg (hashed name, then old layout)
#       4. logo.png
#       5. full-size icon from steam/games, looked up in appinfo.vdf
#   - Skips one-color (blank) images, except overrides
#   - Leaves custom icons you set yourself untouched
#   - Records original Icon= values for --undo
#   - Reports each updated shortcut, its icon source and skipped blanks
#
# Optional: ImageMagick (blank check, .ico extraction), python3 (source 5)

set -euo pipefail
shopt -s nullglob

APP_DIR="$HOME/.local/share/applications"
DESK_DIR=$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")
THEME_DIR="$HOME/.local/share/icons/hicolor"
STATE_DIR="$HOME/.local/share/steam-kde-icon-sync"
STATE_FILE="$STATE_DIR/managed"
ROOTS=("$HOME/.local/share/Steam"
       "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam")

mkdir -p "$STATE_DIR/icons" "$STATE_DIR/override" "$STATE_DIR/extracted"
touch "$STATE_FILE"
changed=0

# true if the image is one flat color, e.g. Steam's white-square icons
is_blank() {
    command -v convert >/dev/null || return 1
    [[ $(convert "$1[0]" -depth 4 -format '%k' info: 2>/dev/null) == 1 ]]
}

usable() {
    [[ -f $1 ]] || return 1
    is_blank "$1" || return 0
    skipped+=("$1")
    return 1
}

# last resort: full-size icon from steam/games, hashes looked up in appinfo.vdf
# args: steam root, appid
find_hd() {
    local out="$STATE_DIR/extracted/$2.png"
    command -v python3 >/dev/null || return 1
    origin=$(python3 - "$1" "$2" "$out" 2>/dev/null <<'PY'
import os, re, struct, subprocess, sys, zipfile

root, appid, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
data = open(f"{root}/appcache/appinfo.vdf", "rb").read()
version = struct.unpack_from("<I", data)[0]
if version not in (0x07564427, 0x07564428, 0x07564429):
    sys.exit(1)

pos, strings = 8, None
if version == 0x07564429:  # keys are indexes into a string table
    table = struct.unpack_from("<q", data, 8)[0]
    strings, pos = data[table + 4:].split(b"\0"), 16

blob = b""
while pos + 8 <= len(data):
    aid, size = struct.unpack_from("<II", data, pos)
    if aid == 0:
        break
    if aid == appid:
        blob = data[pos + 8:pos + 8 + size]
        break
    pos += 8 + size

hashes = []
for name in (b"linuxclienticon", b"clienticon"):
    if strings is None:
        key = name + b"\0"
    elif name in strings:
        key = struct.pack("<I", strings.index(name))
    else:
        continue
    m = re.search(re.escape(b"\x01" + key) + rb"([0-9a-f]{40})\0", blob)
    if m:
        hashes.append(m[1].decode())

for h in hashes:
    for ext in ("zip", "ico"):
        path = f"{root}/steam/games/{h}.{ext}"
        if not os.path.isfile(path):
            continue
        if zipfile.is_zipfile(path):  # some .ico files are really zips
            with zipfile.ZipFile(path) as z:
                pngs = [z.read(n) for n in z.namelist() if n.lower().endswith(".png")]
            pngs = [p for p in pngs if p[:8] == b"\x89PNG\r\n\x1a\n"]
            if pngs:
                best = max(pngs, key=lambda p: struct.unpack(">I", p[16:20])[0])
                open(out, "wb").write(best)
                print(path)
                sys.exit(0)
        else:
            frames = subprocess.check_output(
                ["identify", "-format", "%w %p\n", path], text=True)
            best = max((tuple(map(int, l.split())) for l in frames.splitlines()))
            subprocess.check_call(
                ["convert", f"{path}[{best[1]}]", "-strip", f"png32:{out}"])
            print(path)
            sys.exit(0)
sys.exit(1)
PY
    ) || return 1
    src=$out
    usable "$src"
}

# sets $src: client jpg (hashed name, then old layout), logo.png, then steam/games
find_source() {
    local root lib
    for root in "${ROOTS[@]}"; do
        lib="$root/appcache/librarycache"
        while IFS= read -r src; do
            usable "$src" && return
        done < <(find "$lib/$1" -maxdepth 1 -regextype posix-extended \
                 -regex '.*/[0-9a-f]{40}\.jpg' 2>/dev/null)
        src="$lib/${1}_icon.jpg"
        usable "$src" && return
    done
    for root in "${ROOTS[@]}"; do
        while IFS= read -r src; do
            usable "$src" && return
        done < <(find "$root/appcache/librarycache/$1" -type f -name logo.png 2>/dev/null)
    done
    for root in "${ROOTS[@]}"; do
        find_hd "$root" "$1" && return
    done
    src=
    return 1
}

refresh() {
    kbuildsycoca6 &>/dev/null || kbuildsycoca5 &>/dev/null || true
    update-desktop-database "$APP_DIR" &>/dev/null || true
}

# restore every Icon= recorded in the state file, then drop our copies
undo() {
    local appid desktop original icon f restored=0
    while IFS='|' read -r appid desktop original; do
        [[ -f $desktop && $original ]] || continue
        icon=$(sed -n '/^Icon=/{s///p;q}' "$desktop")
        case $icon in
            "$original") continue ;;
            "steam_$appid" | "steam_icon_$appid" | "$STATE_DIR/icons/steam_$appid".*) ;;
            *) printf 'Skipped, icon changed by you: %s\n' "$desktop"; continue ;;
        esac
        sed -i "0,/^Icon=/s|^Icon=.*|Icon=$original|" "$desktop"
        [[ $original == "steam_$appid" ]] ||
            rm -f "$THEME_DIR/256x256/apps/steam_$appid.png"    # from older versions
        printf 'Restored: %s\n  Icon=%s\n\n' "$desktop" "$original"
        restored=$((restored + 1))
    done < "$STATE_FILE"

    # keep any copy a shortcut still points to
    for f in "$STATE_DIR"/icons/*; do
        grep -qsF "Icon=$f" "$APP_DIR"/*.desktop "$DESK_DIR"/*.desktop || rm -f "$f"
    done
    rm -f "$STATE_DIR"/extracted/*
    : > "$STATE_FILE"

    ((restored == 0)) || refresh
    printf 'Undo finished. Restored %d shortcut(s).\n' "$restored"
}

case ${1-} in
    '') ;;
    --undo) undo; exit ;;
    *) printf 'Usage: %s [--undo]\n' "${0##*/}" >&2; exit 1 ;;
esac

for desktop in "$APP_DIR"/*.desktop "$DESK_DIR"/*.desktop; do
    appid=$(grep -om1 'steam://rungameid/[0-9]\+' "$desktop") || continue
    appid=${appid##*/}
    icon=$(sed -n '/^Icon=/{s///p;q}' "$desktop")

    # only touch generic, Steam's own, or previously synced icons
    case $icon in
        steam | "steam_$appid" | "steam_icon_$appid" | "$STATE_DIR/icons/steam_$appid".*) ;;
        *) continue ;;
    esac

    updated=0 src= origin= skipped=()
    override=("$STATE_DIR/override/$appid".*)
    native=("$THEME_DIR"/*/apps/steam_icon_"$appid".*)
    good=()
    for f in "${native[@]}"; do
        usable "$f" && good+=("$f")
    done

    if ((${#override[@]})); then
        src=${override[0]}          # your own icon always wins
    elif ((${#good[@]} && ${#good[@]} == ${#native[@]})); then
        want="steam_icon_$appid"    # Steam installed a proper one
        from=${good[-1]}
    elif ((${#good[@]})); then
        src=${good[-1]}             # some sizes are blank, use a good one
    elif ! find_source "$appid"; then
        ((${#skipped[@]})) &&
            printf 'Only blank icons for %s, add %s/override/%s.png\n' \
                "$appid" "$STATE_DIR" "$appid"
        continue
    fi

    if [[ $src ]]; then
        from=${origin:-$src}
        want="$STATE_DIR/icons/steam_$appid.${src##*.}"
        if ! cmp -s "$src" "$want"; then
            cp -f "$src" "$want"
            updated=1
        fi
    fi

    if [[ $icon != "$want" ]]; then
        grep -Fq "|$desktop|" "$STATE_FILE" ||
            printf '%s|%s|%s\n' "$appid" "$desktop" "$icon" >> "$STATE_FILE"
        sed -i "0,/^Icon=/s|^Icon=.*|Icon=$want|" "$desktop"
        updated=1
    fi

    if ((updated)); then
        printf 'Updated icon: %s [%s]\n  shortcut: %s\n  from:     %s\n' \
            "$(sed -n '/^Name=/{s///p;q}' "$desktop")" "$appid" "$desktop" "$from"
        ((${#skipped[@]})) && printf '  blank:    %s\n' "${skipped[@]}"
        echo
        changed=$((changed + 1))
    fi
done

if ((changed == 0)); then
    printf 'No icons needed updating.\n'
    exit 0
fi

refresh

printf 'Finished. Updated %d icon(s).\n' "$changed"
printf 'Icons not showing? Reload Plasma: systemctl --user restart plasma-plasmashell\n'
