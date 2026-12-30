#!/usr/bin/env bash
#
# Installs or updates server-report. Safe to run again.
# The only thing it downloads is jq, from Ubuntu's own packages.

set -euo pipefail

readonly APP_DIR=/opt/server-report
readonly ENV_FILE=/root/.server-report.env
readonly STATE_DIR=/var/lib/server-report
readonly UNIT_DIR=/etc/systemd/system
readonly SERVICES=(server-report.service server-check.service)
readonly TIMERS=(server-report.timer server-check.timer)

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

main() {
  local src file schedule missing skipped calendars=() content
  ((EUID == 0)) || die 'run this as root: sudo bash install.sh'
  src=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

  for file in report.sh uninstall.sh .env.example README.md "${SERVICES[@]}" "${TIMERS[@]/%/.in}"; do
    [[ -f $src/$file ]] || die "$file is missing next to install.sh."
    if grep -q $'\r' -- "$src/$file"; then
      die "$file has Windows line endings. Fix it with: sed -i 's/\\r\$//' $src/$file"
    fi
  done
  for file in curl flock timeout systemctl systemd-analyze; do
    command -v "$file" >/dev/null || die "$file is not installed."
  done
  command -v docker >/dev/null || say 'Note: docker was not found. App numbers will be missing.'

  if ! command -v jq >/dev/null; then
    say 'Installing jq from the Ubuntu packages...'
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends jq
  fi

  install -d -o root -g root -m 755 -- "$APP_DIR"
  if [[ $src != "$APP_DIR" ]]; then
    install -o root -g root -m 755 -- "$src/report.sh" "$src/install.sh" "$src/uninstall.sh" "$APP_DIR/"
    install -o root -g root -m 644 -- "$src/README.md" "$src/.env.example" "$APP_DIR/"
    for file in "${SERVICES[@]}" "${TIMERS[@]/%/.in}"; do
      install -o root -g root -m 644 -- "$src/$file" "$APP_DIR/"
    done
  else
    chown root:root -- "$APP_DIR"/*.sh
    chmod 755 -- "$APP_DIR"/*.sh
  fi
  install -d -o root -g root -m 700 -- "$STATE_DIR"

  if [[ -e $ENV_FILE || -L $ENV_FILE ]]; then
    say "Keeping your settings in $ENV_FILE."
  else
    install -o root -g root -m 600 -- "$src/.env.example" "$ENV_FILE"
    say "Created $ENV_FILE. Fill it in before the first report."
  fi

  # Stops here, before touching the timers, if a setting is wrong.
  schedule=$("$APP_DIR/report.sh" --schedule) || die "check the settings in $ENV_FILE."
  mapfile -t calendars <<<"$schedule"
  ((${#calendars[@]} == 2)) || die 'could not read the report times.'
  for file in "${calendars[@]}"; do
    systemd-analyze calendar "$file" >/dev/null || die 'systemd did not accept TIMEZONE or REPORT_HOURS.'
  done

  for file in "${SERVICES[@]}"; do
    install -o root -g root -m 644 -- "$src/$file" "$UNIT_DIR/"
  done
  for file in "${TIMERS[@]}"; do
    content=$(<"$src/$file.in")
    content=${content//@REPORT_CALENDAR@/"${calendars[0]}"}
    content=${content//@CHECK_CALENDAR@/"${calendars[1]}"}
    printf '%s\n' "$content" >"$UNIT_DIR/$file"
    chown root:root -- "$UNIT_DIR/$file"
    chmod 644 -- "$UNIT_DIR/$file"
  done

  systemctl daemon-reload
  systemctl enable --quiet "${TIMERS[@]}"
  systemctl restart "${TIMERS[@]}"

  say 'Installed. Next runs:'
  systemctl list-timers --no-pager "${TIMERS[@]}"

  missing=$("$APP_DIR/report.sh" --missing) || die "check the settings in $ENV_FILE."
  skipped=$("$APP_DIR/report.sh" --skipped)
  [[ -z $skipped ]] || say "Optional parts that are not set up: ${skipped//$'\n'/, }"
  if [[ -n $missing ]]; then
    say "Still to fill in, in $ENV_FILE:"
    say "${missing//$'\n'/, }"
    say 'Then send a test message with:'
    say "  sudo $APP_DIR/report.sh --test"
    return 0
  fi
  say 'Sending a test message to Slack...'
  "$APP_DIR/report.sh" --test ||
    die "server-report is installed, but the test message failed. Fix $ENV_FILE, then run: sudo $APP_DIR/report.sh --test"
}

main "$@"
exit
