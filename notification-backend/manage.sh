#!/usr/bin/env bash
# Run on the Pi. Does not touch the older wallet-watchers service.
set -euo pipefail
notification_app_dir="$HOME/.local/lib/kassigner-notifications"
notification_data_dir="$HOME/.local/share/kassigner-notifications"
notification_unit_dir="$HOME/.config/systemd/user"
notification_source_dir="$(cd "$(dirname "$0")" && pwd)"
# Install only the optional QR renderer, using the server's package manager.
notification_ensure_qrencode() {
  if command -v qrencode >/dev/null; then
    return 0
  fi
  local notification_package_manager=""
  for notification_candidate in apt-get dnf pacman zypper; do
    if command -v "$notification_candidate" >/dev/null; then
      notification_package_manager="$notification_candidate"
      break
    fi
  done
  if [[ -z "$notification_package_manager" ]]; then
    printf '\nNo supported package manager found for qrencode. Use the printed setup code to pair.\n'
    return 1
  fi
  local -a notification_admin=(command)
  if [[ "$(id -u)" != 0 ]]; then
    if ! command -v sudo >/dev/null; then
      printf '\nInstalling qrencode needs administrator access. Use the printed setup code to pair.\n'
      return 1
    fi
    notification_admin=(sudo)
  fi
  printf '\nInstalling qrencode; administrator authentication may be required.\n'
  case "$notification_package_manager" in
    apt-get)
      "${notification_admin[@]}" apt-get update &&
        "${notification_admin[@]}" apt-get install -y --no-install-recommends qrencode || return 1
      ;;
    dnf) "${notification_admin[@]}" dnf install -y qrencode || return 1 ;;
    pacman) "${notification_admin[@]}" pacman -S --needed --noconfirm qrencode || return 1 ;;
    zypper) "${notification_admin[@]}" zypper --non-interactive install qrencode || return 1 ;;
  esac
  command -v qrencode >/dev/null
}

notification_show_pairing() {
  local notification_pairing
  notification_pairing="$(python3 "$notification_app_dir/server.py" --pair "$@")" || return 1
  if command -v qrencode >/dev/null; then
    printf '\nScan this QR in KasSigner → Notifications → Backend → Scan Setup Code:\n\n'
    if ! printf '%s' "$notification_pairing" | qrencode -t UTF8 -l M -m 4; then
      printf '\nQR rendering failed. Paste the setup code below instead.\n'
    fi
  else
    printf '\nQR rendering is unavailable. Paste the setup code below instead.\n'
  fi
  printf '\nPaste Setup Code in KasSigner → Settings → Notifications → Backend:\n%s\n' "$notification_pairing"
}

case "${1:-install}" in
  install|update)
    command -v python3 >/dev/null
    command -v systemctl >/dev/null
    if ! notification_ensure_qrencode; then
      printf '\nAutomatic QR setup could not finish. Backend setup will continue with a pasteable code.\n'
    fi
    mkdir -p "$notification_app_dir" "$notification_unit_dir"
    chmod 700 "$notification_app_dir"
    if [[ "$notification_source_dir" != "$notification_app_dir" ]]; then
      cp "$notification_source_dir/server.py" "$notification_app_dir/server.py"
      cp "$notification_source_dir/manage.sh" "$notification_app_dir/manage.sh"
    fi
    notification_python="$(command -v python3)"
    # Quote systemd values; the paths never come from a network request.
    python3 - "$notification_unit_dir/kassigner-notifications.service" "$notification_python" "$notification_app_dir/server.py" <<'PY'
import sys
from pathlib import Path
def quoted(value):
    return '"' + value.replace('\\', '\\\\').replace('"', '\\"').replace('%', '%%') + '"'
Path(sys.argv[1]).write_text('[Unit]\nDescription=KasSigner Notifications\nAfter=network-online.target\n\n[Service]\nExecStart=' + quoted(sys.argv[2]) + ' ' + quoted(sys.argv[3]) + ' --host 0.0.0.0\nRestart=on-failure\nRestartSec=5\nUMask=0077\nNoNewPrivileges=true\nPrivateTmp=true\n\n[Install]\nWantedBy=default.target\n')
PY
    # Stop only this new backend before probing; leave all other services alone.
    if systemctl --user cat kassigner-notifications.service >/dev/null 2>&1; then
      systemctl --user stop kassigner-notifications.service
    fi
    "$notification_python" "$notification_app_dir/server.py" --configure-port
    # Create the credential before the service and pairing command can race.
    "$notification_python" "$notification_app_dir/server.py" --pair >/dev/null
    systemctl --user daemon-reload
    systemctl --user enable kassigner-notifications.service
    systemctl --user restart kassigner-notifications.service
    if [[ "$(loginctl show-user "$USER" -p Linger --value)" != yes ]]; then
      if ! loginctl enable-linger "$USER"; then
        printf '\nAutomatic startup before login needs lingering enabled by your Pi administrator.\n'
      fi
    fi
    "$notification_python" "$notification_app_dir/server.py" --wait-ready
    notification_show_pairing
    ;;
  pair)
    python3 "$notification_app_dir/server.py" --wait-ready
    notification_show_pairing "${@:2}"
    ;;
  rotate-token)
    # Stop the old process first: it keeps its token in memory until restarted.
    systemctl --user stop kassigner-notifications.service
    if ! python3 "$notification_app_dir/server.py" --rotate-token; then
      systemctl --user start kassigner-notifications.service
      printf '\nToken rotation failed. The previous token remains in use.\n' >&2
      exit 1
    fi
    systemctl --user start kassigner-notifications.service
    python3 "$notification_app_dir/server.py" --wait-ready
    notification_show_pairing "${@:2}"
    ;;
  status)
    systemctl --user status kassigner-notifications.service --no-pager
    ;;
  stop)
    systemctl --user stop kassigner-notifications.service
    ;;
  start)
    systemctl --user start kassigner-notifications.service
    ;;
  uninstall)
    systemctl --user disable --now kassigner-notifications.service
    # Preserve all files and configuration. Reinstall reuses the pairing and history.
    printf 'Service disabled. Files and configuration preserved in %s and %s.\n' "$notification_app_dir" "$notification_data_dir"
    ;;
  *) printf 'Usage: bash manage.sh install|update|pair|rotate-token|status|stop|start|uninstall\n' >&2; exit 1 ;;
esac
