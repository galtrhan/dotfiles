#!/usr/bin/env bash
# Capture Cursor traffic and, when possible, log plaintext.
#
# Reality check:
#   Almost all Cursor API traffic is TLS. Without keys you only get ciphertext.
#   Chromium/Electron (and modern Node) can write TLS session keys when
#   SSLKEYLOGFILE is set in the process environment at start.
#
# This WILL log prompts, code, cookies, and API tokens. Treat the output as secret.
#
# Setup (once per Cursor session):
#   1) Install tools:  sudo pacman -S wireshark-cli tcpdump
#   2) Quit Cursor fully
#   3) Start Cursor with keylog enabled, e.g.:
#        SSLKEYLOGFILE=/tmp/cursor-sslkeys.log /usr/bin/cursor
#      Or export SSLKEYLOGFILE before your normal launcher.
#   4) Run this script:
#        cursor_netcap.sh -k /tmp/cursor-sslkeys.log -o /tmp/cursor-traffic
#
# Outputs under -o prefix:
#   *.pcapng     raw packets
#   *.keys       copy/path of TLS key log
#   *.http.txt   decrypted HTTP/1 request/response bodies (best effort)
#   *.http2.txt  decrypted HTTP/2 stream data (best effort)

set -euo pipefail

KEYLOG=""
OUT_PREFIX="/tmp/cursor-netcap-$(date +%Y%m%d-%H%M%S)"
IFACE="any"
DURATION=0
FILTER='tcp port 443 or tcp port 80'

usage() {
    sed -n '2,28p' "$0" | sed 's/^# \?//'
    exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -k|--keylog) KEYLOG="${2:?}"; shift 2 ;;
        -o|--output) OUT_PREFIX="${2:?}"; shift 2 ;;
        -i|--iface) IFACE="${2:?}"; shift 2 ;;
        -t|--seconds) DURATION="${2:?}"; shift 2 ;;
        -f|--filter) FILTER="${2:?}"; shift 2 ;;
        -h|--help) usage 0 ;;
        *) echo "unknown arg: $1" >&2; usage 1 ;;
    esac
done

need() {
    command -v "$1" >/dev/null 2>&1 || {
        echo "missing tool: $1" >&2
        echo "install with: sudo pacman -S wireshark-cli tcpdump" >&2
        exit 1
    }
}

need tshark
need tcpdump

PCAP="${OUT_PREFIX}.pcapng"
HTTP_OUT="${OUT_PREFIX}.http.txt"
HTTP2_OUT="${OUT_PREFIX}.http2.txt"
META="${OUT_PREFIX}.meta.txt"

mkdir -p "$(dirname "$OUT_PREFIX")"

{
    echo "started=$(date -Iseconds)"
    echo "iface=$IFACE"
    echo "filter=$FILTER"
    echo "keylog=${KEYLOG:-none}"
    echo "pcap=$PCAP"
    echo "warning=plaintext may include prompts, source, and auth tokens"
} >"$META"

if [[ -n $KEYLOG ]]; then
    if [[ ! -f $KEYLOG ]]; then
        : >"$KEYLOG"
        echo "created empty keylog: $KEYLOG"
        echo "Restart Cursor NOW with SSLKEYLOGFILE=$KEYLOG or decryption stays empty."
    fi
    ln -sfn "$(readlink -f "$KEYLOG")" "${OUT_PREFIX}.keys"
else
    echo "No -k keylog given. Capture will be ciphertext only."
    echo "Restart Cursor with SSLKEYLOGFILE=/tmp/cursor-sslkeys.log then pass -k that path."
fi

echo "Capturing on $IFACE ($FILTER)"
echo "Writing $PCAP"
echo "Ctrl-C to stop and decode."

cleanup() {
    local ec=$?
    echo
    echo "Capture stopped. Decoding..."
    decode || true
    echo "done=$(date -Iseconds)" >>"$META"
    echo "Wrote:"
    echo "  $PCAP"
    echo "  $HTTP_OUT"
    echo "  $HTTP2_OUT"
    echo "  $META"
    exit "$ec"
}
trap cleanup INT TERM

decode() {
    local tshark_args=( -r "$PCAP" -Q )
    if [[ -n ${KEYLOG:-} && -s ${KEYLOG} ]]; then
        tshark_args+=( -o "tls.keylog_file:$KEYLOG" )
    fi

    # HTTP/1 bodies
    tshark "${tshark_args[@]}" \
        -Y 'http.request or http.response' \
        -T fields \
        -e frame.time \
        -e ip.dst \
        -e tcp.dstport \
        -e http.host \
        -e http.request.method \
        -e http.request.uri \
        -e http.response.code \
        -e http.file_data \
        >"$HTTP_OUT" 2>/dev/null || true

    # HTTP/2 data frames (often where JSON bodies live)
    tshark "${tshark_args[@]}" \
        -Y 'http2.data.data' \
        -T fields \
        -e frame.time \
        -e ip.dst \
        -e tcp.dstport \
        -e http2.streamid \
        -e http2.data.data \
        >"$HTTP2_OUT" 2>/dev/null || true

    # Also dump followable summary of TLS handshakes / ALPN
    tshark "${tshark_args[@]}" \
        -Y 'tls.handshake.type == 1 or http2.headers' \
        -T fields \
        -e frame.time \
        -e ip.dst \
        -e tls.handshake.extensions_server_name \
        -e http2.headers.path \
        -e http2.headers.method \
        -e http2.headers.authority \
        >>"${OUT_PREFIX}.headers.txt" 2>/dev/null || true
}

# tcpdump write pcap; tshark can read pcap/pcapng. Use pcap for tcpdump compatibility.
PCAP_RAW="${OUT_PREFIX}.pcap"
PCAP="$PCAP_RAW"

if [[ $DURATION -gt 0 ]]; then
    timeout "$DURATION" tcpdump -i "$IFACE" -s 0 -w "$PCAP_RAW" $FILTER
else
    tcpdump -i "$IFACE" -s 0 -w "$PCAP_RAW" $FILTER
fi

decode
echo "done=$(date -Iseconds)" >>"$META"
echo "Wrote $PCAP_RAW $HTTP_OUT $HTTP2_OUT"
