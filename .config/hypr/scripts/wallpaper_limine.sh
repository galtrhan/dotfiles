#!/bin/bash

# Sync the current desktop wallpaper to the Limine bootloader.
# Copies the wallpaper to /boot and updates /boot/limine.conf.

set -euo pipefail

STATE_FILE="$HOME/.config/hypr/wallpaper_state"
BOOT_WALLPAPER_NAME="limine-wallpaper"
LIMINE_CONF="/boot/limine.conf"
SUDO_ASKPASS="${SUDO_ASKPASS:-$HOME/.config/hypr/scripts/sudo_askpass.sh}"

log() {
    echo "wallpaper_limine: $*"
}

wallpaper="${1:-}"
if [[ -z "$wallpaper" ]]; then
    if [[ -f "$STATE_FILE" ]]; then
        wallpaper=$(cat "$STATE_FILE" 2>/dev/null || true)
    fi
fi

if [[ -z "$wallpaper" || ! -f "$wallpaper" ]]; then
    log "no wallpaper to sync"
    exit 0
fi

ext="${wallpaper##*.}"
ext_lower=$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')
case "$ext_lower" in
    jpg|jpeg|png|bmp) target_ext="$ext_lower" ;;
    *)
        # Limine supports bmp/png/jpeg/qoi; convert others (e.g. webp) to png.
        target_ext="png"
        ;;
esac

tmp="$(mktemp --suffix=".$target_ext")"
cleanup() { rm -f "$tmp"; }
trap cleanup EXIT

if [[ "$target_ext" == "$ext_lower" ]]; then
    cp "$wallpaper" "$tmp"
else
    if command -v magick >/dev/null 2>&1; then
        magick "$wallpaper" "$tmp"
    elif command -v convert >/dev/null 2>&1; then
        convert "$wallpaper" "$tmp"
    elif command -v ffmpeg >/dev/null 2>&1; then
        ffmpeg -loglevel error -y -i "$wallpaper" "$tmp"
    else
        log "cannot convert $ext_lower to a Limine-supported format"
        exit 0
    fi
fi

export SUDO_ASKPASS
sudo_cmd=(sudo -A)

# Copy wallpaper to /boot
"${sudo_cmd[@]}" cp "$tmp" "/boot/${BOOT_WALLPAPER_NAME}.${target_ext}"
# Remove old variants with different extensions
for old in /boot/${BOOT_WALLPAPER_NAME}.jpg /boot/${BOOT_WALLPAPER_NAME}.jpeg /boot/${BOOT_WALLPAPER_NAME}.png /boot/${BOOT_WALLPAPER_NAME}.bmp /boot/${BOOT_WALLPAPER_NAME}.qoi; do
    if [[ "$old" != "/boot/${BOOT_WALLPAPER_NAME}.${target_ext}" ]]; then
        "${sudo_cmd[@]}" rm -f "$old"
    fi
done

wallpaper_line="wallpaper: boot():/${BOOT_WALLPAPER_NAME}.${target_ext}"
style_line="wallpaper_style: stretched"
backdrop_line="backdrop: 000000"

current_conf="$("${sudo_cmd[@]}" cat "$LIMINE_CONF")"

new_conf=$(printf '%s\n' "$current_conf" | awk -v wl="$wallpaper_line" -v sl="$style_line" -v bl="$backdrop_line" '
BEGIN { saw_wallpaper=0; saw_style=0; saw_backdrop=0 }
{
    if ($0 ~ /^wallpaper:/) {
        if (!saw_wallpaper) { print wl; saw_wallpaper=1 }
        next
    }
    if ($0 ~ /^wallpaper_style:/) {
        if (!saw_style) { print sl; saw_style=1 }
        next
    }
    if ($0 ~ /^backdrop:/) {
        if (!saw_backdrop) { print bl; saw_backdrop=1 }
        next
    }
    print
}
END {
    # If none existed, they were not inserted; caller handles insertion.
}
')

# If the keys were not present at all, insert them after the first line.
if ! printf '%s\n' "$new_conf" | grep -q '^wallpaper:'; then
    new_conf=$(printf '%s\n' "$new_conf" | awk -v wl="$wallpaper_line" -v sl="$style_line" -v bl="$backdrop_line" '
        NR==1 { print; print wl; print sl; print bl; next }
        { print }
    ')
fi

if [[ "$new_conf" != "$current_conf" ]]; then
    printf '%s\n' "$new_conf" | "${sudo_cmd[@]}" tee "$LIMINE_CONF" >/dev/null
    log "updated $LIMINE_CONF"
else
    log "limine.conf already up to date"
fi

log "synced $(basename "$wallpaper") -> /boot/${BOOT_WALLPAPER_NAME}.${target_ext}"
