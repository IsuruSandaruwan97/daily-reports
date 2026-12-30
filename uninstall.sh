#!/usr/bin/env bash
#
# Removes server-report. Your settings and saved numbers stay,
# unless you add --purge. jq stays installed either way.

set -euo pipefail

readonly APP_DIR=/opt/server-report
readonly ENV_FILE=/root/.server-report.env
readonly STATE_DIR=/var/lib/server-report
readonly UNIT_DIR=/etc/systemd/system
readonly UNITS=(server-report.service server-report.timer server-check.service server-check.timer)

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

main() {
  local purge=0 unit
  ((EUID == 0)) || die 'run this as root: sudo bash uninstall.sh'
  case ${1:-} in
    '') ;;
    --purge) purge=1 ;;
    *) die 'unknown option. Only --purge is supported.' ;;
  esac

  systemctl disable --now --quiet server-report.timer server-check.timer 2>/dev/null || true
  systemctl stop server-report.service server-check.service 2>/dev/null || true
  for unit in "${UNITS[@]}"; do
    rm -f -- "$UNIT_DIR/$unit" "$APP_DIR/$unit" "$APP_DIR/$unit.in"
  done
  systemctl daemon-reload
  systemctl reset-failed server-report.service server-check.service 2>/dev/null || true

  # Only files install.sh put there. Anything you added yourself stays.
  rm -f -- "$APP_DIR"/{report.sh,install.sh,uninstall.sh,README.md,.env.example}
  rmdir -- "$APP_DIR" 2>/dev/null || true

  if ((purge)); then
    rm -f -- "$ENV_FILE" "$STATE_DIR"/{state.json,check-state.json,lock}
    rm -f -- "$STATE_DIR"/{state.json,check-state.json}.{new,bad}
    rmdir -- "$STATE_DIR" 2>/dev/null || true
    printf 'Removed, with settings and saved numbers.\n'
  else
    printf 'Removed. Kept %s and %s. Use --purge to delete them too.\n' "$ENV_FILE" "$STATE_DIR"
  fi
}

main "$@"
exit
