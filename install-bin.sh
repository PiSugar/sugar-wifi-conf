#!/bin/bash
set -e

# Sugar WiFi Config — One-Click Installer (pre-built binary)
# Usage:
#   curl -sSL https://repo.pisugar.uk/PiSugar/sugar-wifi-conf/raw/master/install-bin.sh | sudo bash
#   curl -sSL https://repo.pisugar.uk/PiSugar/sugar-wifi-conf/raw/master/install-bin.sh | sudo bash -s -- v0.1.0

REPO="PiSugar/sugar-wifi-conf"
PROXY="https://repo.pisugar.uk"
INSTALL_DIR="/opt/sugar-wifi-config"
SERVICE_NAME="sugar-wifi-config.service"
SERVICE_FILE="/etc/systemd/system/$SERVICE_NAME"
TMP_BINARY="$INSTALL_DIR/sugar-wifi-conf.tmp"

# --- Detect architecture ---
detect_arch() {
    if [ -r /proc/device-tree/model ] &&
        [ "$(tr -d '\000' </proc/device-tree/model)" = "Luckfox Lyra Zero W" ] &&
        [ -f /etc/network/if-pre-up.d/wpa-conf.sh ]; then
        echo "lyra-zero-w"
        return
    fi
    local arch
    arch="$(uname -m)"
    case "$arch" in
        aarch64|arm64)  echo "aarch64" ;;
        armv7*)         echo "armv7"   ;;
        armv6*)         echo "armv6"   ;;
        *)
            echo "Error: unsupported architecture '$arch'" >&2
            echo "Supported: aarch64 (Pi 3/4/5 64-bit), armv7l (Pi 2/3/4 32-bit), armv6l (Pi Zero/1)" >&2
            exit 1
            ;;
    esac
}

# --- Resolve download URL ---
resolve_url() {
    local version="$1"
    local suffix="$2"

    if [ -n "$version" ]; then
        # Explicit version
        echo "${PROXY}/${REPO}/releases/download/${version}/sugar-wifi-conf-${suffix}"
    else
        # Latest release — use the latest/download redirect to avoid API rate limits
        echo "${PROXY}/${REPO}/releases/latest/download/sugar-wifi-conf-${suffix}"
    fi
}

# --- Main ---
echo "=== Sugar WiFi Config Installer ==="

VERSION="${1:-}"
SUFFIX="$(detect_arch)"
URL="$(resolve_url "$VERSION" "$SUFFIX")"

echo "Architecture : $SUFFIX"
echo "Download URL : $URL"

if [ "$SUFFIX" = lyra-zero-w ]; then
    mkdir -p "$INSTALL_DIR" /usr/local/bin
    TMP_BINARY=$(mktemp "$INSTALL_DIR/.sugar-wifi-conf.XXXXXX")
    trap 'rm -f "$TMP_BINARY"' EXIT
    if [ -n "${SUGAR_WIFI_BINARY:-}" ]; then
        cp "$SUGAR_WIFI_BINARY" "$TMP_BINARY"
    else
        curl -fSL "$URL" -o "$TMP_BINARY"
    fi
    chmod 755 "$TMP_BINARY"
    "$TMP_BINARY" --help >/dev/null
    if [ ! -f "$INSTALL_DIR/custom_config.json" ]; then
        cat > "$INSTALL_DIR/custom_config.json" <<'JSON'
{"info":[{"label":"CPU Temp","command":"awk '{printf \"%.1f C\", $1/1000}' /sys/class/thermal/thermal_zone0/temp","interval":5}],"commands":[]}
JSON
    fi
    init=/etc/init.d/S99sugar-wifi-config
    if [ -x "$init" ]; then
        "$init" stop
    elif [ -x "$INSTALL_DIR/init-service" ]; then
        "$INSTALL_DIR/init-service" stop
    fi
    # S03modules_init loads generic btusb. The AIC driver must probe the
    # cold controller first to upload the board-supplied Bluetooth patch.
    modprobe aic_btusb
    early=/etc/init.d/S02sugar-lyra-bluetooth
    cat > "$early" <<'DRIVER'
#!/bin/sh
case "$1" in
    start) modprobe aic_btusb ;;
esac
DRIVER
    chmod 755 "$early"
    mv -f "$TMP_BINARY" "$INSTALL_DIR/sugar-wifi-conf"
    ln -sf "$INSTALL_DIR/sugar-wifi-conf" /usr/local/bin/sugar-wifi-conf
    # Keep failed probes out of Buildroot's S??* boot sequence.
    if [ -f "$init" ]; then mv -f "$init" "$INSTALL_DIR/init-service"; fi
    cat > "$INSTALL_DIR/init-service" <<'INIT'
#!/bin/sh
dir=/opt/sugar-wifi-config
bin=$dir/sugar-wifi-conf
pid=/run/sugar-wifi-config.pid
case "$1" in
    start)
        case "$(readlink /sys/class/bluetooth/hci0/device/driver)" in
            */aic_btusb) ;;
            *) echo "AIC Bluetooth driver is not active. Reboot to load it before btusb." >&2
               exit 1 ;;
        esac
        cd "$dir" || exit 1
        start-stop-daemon -S -o -b -m -p "$pid" -x "$bin" -- \
            --name luckfox --key pisugar --config "$dir/custom_config.json" ;;
    stop)
        start-stop-daemon -K -o -s INT -p "$pid" -x "$bin" || exit 1
        remaining=10
        while start-stop-daemon -K -t -p "$pid" -x "$bin" >/dev/null 2>&1; do
            [ "$remaining" -gt 0 ] || exit 1
            remaining=$((remaining - 1))
            sleep 1
        done
        rm -f "$pid" ;;
    restart) "$0" stop && "$0" start ;;
    *) echo "Usage: $0 {start|stop|restart}" >&2; exit 2 ;;
esac
INIT
    runner="$INSTALL_DIR/init-service"
    chmod 755 "$runner"
    if [[ "$(readlink /sys/class/bluetooth/hci0/device/driver)" != */aic_btusb ]]; then
        cp "$runner" "$init"
        echo "Installed. Reboot the board to initialize AIC Bluetooth and start $init."
        exit 0
    fi
    "$runner" start
    # The AIC controller on some images resets a few seconds after accepting
    # the advertisement. Require sustained registration before enabling boot.
    for ((second=0, stable=0; second<45; second++)); do
        state=$(bluetoothctl show 2>/dev/null || true)
        if [[ "$state" == *fd2b4448-aa0f-4a15-a62f-eb0be77a0000* ]] &&
            grep -Eq 'ActiveInstances:.*\([1-9][0-9]*\)' <<<"$state"; then
            ((++stable >= 15)) && break
        elif ((stable > 0)); then
            break
        fi
        sleep 1
    done
    if ((stable < 15)); then
        "$runner" stop
        echo "BLE registration or advertising was lost. Check BlueZ and the AIC Wi-Fi/BT firmware. Boot service disabled." >&2
        exit 1
    fi
    cp "$runner" "$init"
    echo "Installed Luckfox Buildroot service $init"
    exit 0
fi

# Stop existing service before replacing the binary to avoid "Text file busy"
if [ -f "$SERVICE_FILE" ]; then
    echo "Stopping existing service..."
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    rm -f "$SERVICE_FILE"
fi

# Install runtime dependencies
echo ""
echo "Installing runtime dependencies..."
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export APT_LISTCHANGES_FRONTEND=none
export UCF_FORCE_CONFOLD=1
apt-get update -qq
apt-get install -y -qq -o Dpkg::Options::=--force-confold bluez libdbus-1-3 rfkill

# Download binary
echo ""
echo "Downloading sugar-wifi-conf-${SUFFIX}..."
mkdir -p "$INSTALL_DIR"
curl -fSL "$URL" -o "$TMP_BINARY"
mv -f "$TMP_BINARY" "$INSTALL_DIR/sugar-wifi-conf"
chmod +x "$INSTALL_DIR/sugar-wifi-conf"

# Download default config if not present
if [ ! -f "$INSTALL_DIR/custom_config.json" ]; then
    echo "Downloading default custom_config.json..."
    if [ -n "$VERSION" ]; then
        curl -fSL "${PROXY}/${REPO}/releases/download/${VERSION}/custom_config.json" \
             -o "$INSTALL_DIR/custom_config.json"
    else
        curl -fSL "${PROXY}/${REPO}/releases/latest/download/custom_config.json" \
             -o "$INSTALL_DIR/custom_config.json"
    fi
fi

# Symlink
ln -sf "$INSTALL_DIR/sugar-wifi-conf" /usr/local/bin/sugar-wifi-conf

# Clean up old rc.local entries
sed -i '/sugar-wifi-conf/d' /etc/rc.local 2>/dev/null || true

# Create systemd service
echo "Creating systemd service..."
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Sugar WiFi Configuration Service
After=network.target bluetooth.target
Wants=bluetooth.target

[Service]
ExecStartPre=/usr/sbin/rfkill unblock bluetooth
ExecStart=$INSTALL_DIR/sugar-wifi-conf --name raspberrypi --key pisugar --config $INSTALL_DIR/custom_config.json
WorkingDirectory=$INSTALL_DIR
Restart=always
RestartSec=5
User=root
Environment=RUST_LOG=info

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable "$SERVICE_NAME"
systemctl start "$SERVICE_NAME"

echo ""
echo "=== Installation complete! ==="
echo ""
echo "Binary  : $INSTALL_DIR/sugar-wifi-conf"
echo "Config  : $INSTALL_DIR/custom_config.json"
echo "Service : $SERVICE_NAME"
echo ""
echo "Useful commands:"
echo "  sudo systemctl status  $SERVICE_NAME"
echo "  sudo systemctl restart $SERVICE_NAME"
echo "  sudo journalctl -u $SERVICE_NAME -f"
echo ""
echo "To edit configuration interactively:"
echo "  sugar-wifi-conf config --config $INSTALL_DIR/custom_config.json"
