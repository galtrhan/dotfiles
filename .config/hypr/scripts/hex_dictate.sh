#!/usr/bin/env bash

case "${1:-}" in
    start|toggle)
        # If already recording, stop (makes single-press macro act as toggle).
        if hex status 2>/dev/null | grep -q "Capture.*recording"; then
            exec "$0" stop
        fi
        exec hex dictation start
        ;;
    stop)
        text=$(hex dictation stop --print 2>/dev/null)
        status=$?
        [ "$status" -ne 0 ] && exit 0
        [ -z "$text" ] && exit 0

        printf '%s' "$text" | wl-copy

        if command -v wtype >/dev/null 2>&1; then
            wtype -- "$text" || wtype -k ctrl+v
        elif command -v ydotool >/dev/null 2>&1; then
            ydotool type -- "$text" || ydotool key --clearmodifiers ctrl+v
        else
            notify-send -a Hex "Dictation copied" "Auto-paste needs wtype or ydotool. Text copied to clipboard."
        fi
        ;;
    *)
        echo "Usage: $0 {start|stop|toggle}" >&2
        exit 2
        ;;
esac
