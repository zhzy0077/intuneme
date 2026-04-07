#!/bin/bash
# Fix the session-level microsoft-identity-broker inside the container.
#
# The broker crashes at boot because D-Bus activates it before DISPLAY is set.
# This script fixes the D-Bus activation environment (so it won't break again
# this boot), kills any crashed broker instances so D-Bus re-activates them
# with the correct environment, and warms up device state.
#
# Run once after `intuneme start`, before launching Edge.

set -euo pipefail

MACHINE="${1:-intuneme}"

echo "Fixing broker on machine: $MACHINE ..."

# Write the inner script to a temp file inside the container to avoid quoting issues.
sudo machinectl shell "root@${MACHINE}" /bin/bash -c 'cat > /tmp/fix-broker.sh << '\''INNEREOF'\''
#!/bin/bash
set -eu

DEST=com.microsoft.identity.broker1
IFACE=com.microsoft.identity.Broker1
OBJ=/com/microsoft/identity/broker1

export XDG_RUNTIME_DIR=/run/user/$(id -u)
export DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus

# Source DISPLAY from the marker file
[ -f /etc/intuneme-host-display ] && . /etc/intuneme-host-display && export DISPLAY
[ -f /run/host-xauthority ] && export XAUTHORITY=/run/host-xauthority

# 1. Fix D-Bus activation environment for the rest of this boot
dbus-update-activation-environment DISPLAY XAUTHORITY 2>/dev/null

# 2. Kill any crashed broker instances AND any Edge that already cached
#    "unregistered" from the broken broker. D-Bus will re-spawn the broker
#    (with correct env) on next use, and Edge must be relaunched fresh.
pkill -u "$(id -u)" -f microsoft-identity-broker || true
pkill -u "$(id -u)" -f msedge || true
sleep 2

# 3. Verify the broker responds after re-activation
if ! dbus-send --session \
  --dest=$DEST \
  --print-reply \
  --reply-timeout=10000 \
  $OBJ \
  $IFACE.getLinuxBrokerVersion \
  string:"1.0" string:"" string:"{}" >/dev/null 2>&1; then
  echo "FAIL: broker not responding" >&2
  exit 1
fi

# 4. Warm up: getAccounts triggers device state loading and PRT refresh
dbus-send --session \
  --dest=$DEST \
  --print-reply \
  --reply-timeout=10000 \
  $OBJ \
  $IFACE.getAccounts \
  string:"1.0" string:"" \
  string:"{\"clientId\":\"d7b530a4-7680-4c23-a8bf-c52c121d2e87\",\"redirectUri\":\"https://login.microsoftonline.com/common/oauth2/nativeclient\"}" >/dev/null 2>&1

echo "OK — broker ready, Edge killed (relaunch it now)"
INNEREOF
chmod +x /tmp/fix-broker.sh'

# Get the container username, then run the fix script as that user via machinectl
# shell (not root + su). machinectl shell creates a proper PAM/loginctl session
# so that systemctl --user can reach the user's systemd instance.
CONTAINER_USER=$(sudo machinectl shell "root@${MACHINE}" /bin/bash -c 'loginctl list-users --no-legend | awk "NR==1{print \$2}"' 2>&1 | grep -v "^Connected\|^Connection\|Press")
CONTAINER_USER=$(echo "$CONTAINER_USER" | tr -d '[:space:]')
sudo machinectl shell "${CONTAINER_USER}@${MACHINE}" /bin/bash --login -c /tmp/fix-broker.sh

echo "Broker is ready. You can now launch Edge."
