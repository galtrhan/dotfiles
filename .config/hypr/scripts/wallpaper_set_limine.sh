#!/bin/bash

# Set the current wallpaper as the Limine bootloader wallpaper (on-demand).

set -euo pipefail

SCRIPT_DIR="$HOME/.config/hypr/scripts"
STATE_FILE="$HOME/.config/hypr/wallpaper_state"

wallpaper=""
if [[ -f "$STATE_FILE" ]]; then
    wallpaper=$(cat "$STATE_FILE" 2>/dev/null || true)
fi

if [[ -z "$wallpaper" || ! -f "$wallpaper" ]]; then
    # Fallback to hyprpaper's active wallpaper
    wallpaper=$(hyprctl hyprpaper listactive 2>/dev/null | head -n1 | rev | cut -d':' -f1 | rev | xargs || true)
fi

if [[ -z "$wallpaper" || ! -f "$wallpaper" ]]; then
    notify-send -a "Wallpaper" -u normal -t 3000 "Limine Wallpaper" "No active wallpaper found"
    exit 1
fi

if "$SCRIPT_DIR/wallpaper_limine.sh" "$wallpaper"; then
    notify-send -a "Wallpaper" -u normal -t 3000 -i "$wallpaper" "Limine Wallpaper" "Boot wallpaper updated"
else
    notify-send -a "Wallpaper" -u critical -t 4000 "Limine Wallpaper" "Failed to update boot wallpaper"
    exit 1
fi
