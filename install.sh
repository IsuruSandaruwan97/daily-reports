#!/usr/bin/env bash
#
# Sets up server-report to run from this folder. Safe to run again: after
# changing the times in .env, after an update, or after moving the folder.
# The only thing it downloads is jq, from Ubuntu's own packages.

set -euo pipefail

SELF=$(readlink -f -- "${BASH_SOURCE[0]}")
readonly PROJECT_DIR=${SELF%/*}
readonly ENV_FILE=$PROJECT_DIR/.env
readonly STATE_DIR=/var/lib/server-report
readonly UNIT_DIR=/etc/systemd/system
readonly TIMERS=(server-report.timer server-check.timer)
readonly UNITS=(server-report.service server-check.service "${TIMERS[@]}")

# Where earlier versions kept their copy and settings
readonly OLD_DIR=/opt/server-report
readonly OLD_ENV=/root/.server-report.env

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# True when only root can change this file or folder.
only_root() {
  local owner mode
  read -r owner mode < <(stat -c '%u %a' -- "$1")
  [[ $owner == 0 ]] && (((8#$mode & 8#022) == 0))
}

# The timers run these files as root, so nobody else may be able to change them.
check_folder() {
  local file path=$PROJECT_DIR
  local fix="Run: chown -R root:root '$PROJECT_DIR' && chmod -R go-w '$PROJECT_DIR'"

  # systemd gives characters such as % $ " : a meaning of their own.
  [[ $PROJECT_DIR =~ ^/[A-Za-z0-9._+@/\ -]+$ ]] ||
    die 'the path of this folder has unusual characters. Use only letters, digits, spaces and . _ - + @'

  only_root "$PROJECT_DIR" || die "other users can change the folder $PROJECT_DIR. $fix"
  while [[ -n $path ]]; do
    path=${path%/*}
    only_root "${path:-/}" ||
      die "other users can change ${path:-/}, which is above this folder. Move the project to a place only root controls, such as /root/server-report, and run install.sh there."
  done

  for file in report.sh install.sh uninstall.sh .env.example "${UNITS[@]/%/.in}"; do
    [[ -f $PROJECT_DIR/$file && ! -L $PROJECT_DIR/$file ]] || die "$file is missing from $PROJECT_DIR."
    only_root "$PROJECT_DIR/$file" || die "other users can change $PROJECT_DIR/$file. $fix"
    if grep -q $'\r' -- "$PROJECT_DIR/$file"; then
      die "$file has Windows line endings. Fix it with: sed -i 's/\\r\$//' '$PROJECT_DIR/$file'"
    fi
  done
}

# True for a copy made by an earlier version. A folder with its own .env or .git
# is a project folder, and is left alone.
is_old_copy() {
  [[ -f $OLD_DIR/report.sh && ! -e $OLD_DIR/.env && ! -e $OLD_DIR/.git ]] &&
    [[ $(readlink -f -- "$OLD_DIR") != "$PROJECT_DIR" ]]
}

# Runs last, so the old install keeps working if anything fails before.
remove_old_install() {
  local file
  if [[ -f $OLD_ENV && ! -L $OLD_ENV ]]; then
    if cmp -s -- "$OLD_ENV" "$ENV_FILE"; then
      rm -f -- "$OLD_ENV"
      changes+=("Removed $OLD_ENV. Its settings are in $ENV_FILE.")
    else
      changes+=("Kept $OLD_ENV, because $ENV_FILE has other settings. It holds secrets, so delete it when you no longer need it.")
    fi
  fi
  if is_old_copy; then
    for file in report.sh install.sh uninstall.sh README.md .env.example; do
      rm -f -- "$OLD_DIR/$file"
    done
    for file in "${UNITS[@]}"; do
      rm -f -- "$OLD_DIR/$file" "$OLD_DIR/$file.in"
    done
    if rmdir -- "$OLD_DIR" 2>/dev/null; then
      changes+=("Removed the old copy in $OLD_DIR.")
    else
      changes+=("Removed the old copy from $OLD_DIR, but kept files there that are not part of it.")
    fi
  fi
}

main() {
  local file content schedule missing skipped calendars=() changes=()
  ((EUID == 0)) || die 'run this as root: sudo bash install.sh'
  check_folder

  for file in curl flock timeout systemctl systemd-analyze; do
    command -v "$file" >/dev/null || die "$file is not installed."
  done
  command -v docker >/dev/null || say 'Note: docker was not found. App numbers will be missing.'

  if ! command -v jq >/dev/null; then
    say 'Installing jq from the Ubuntu packages...'
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends jq
  fi

  if [[ -e $ENV_FILE || -L $ENV_FILE ]]; then
    say "Keeping your settings in $ENV_FILE."
  elif [[ -f $OLD_ENV && ! -L $OLD_ENV ]]; then
    install -o root -g root -m 600 -- "$OLD_ENV" "$ENV_FILE"
    say "Copied your settings from $OLD_ENV to $ENV_FILE."
    changes+=("Copied your settings from $OLD_ENV to $ENV_FILE.")
  else
    install -o root -g root -m 600 -- "$PROJECT_DIR/.env.example" "$ENV_FILE"
    say "Created $ENV_FILE. Fill it in before the first report."
  fi

  # Stops here, before touching the timers, if a setting is wrong.
  schedule=$(bash "$PROJECT_DIR/report.sh" --schedule) || die "check the settings in $ENV_FILE."
  mapfile -t calendars <<<"$schedule"
  ((${#calendars[@]} == 2)) || die 'could not read the report times.'
  for content in "${calendars[@]}"; do
    systemd-analyze calendar "$content" >/dev/null || die 'systemd did not accept TIMEZONE or REPORT_HOURS.'
  done

  install -d -o root -g root -m 700 -- "$STATE_DIR"
  for file in "${UNITS[@]}"; do
    content=$(<"$PROJECT_DIR/$file.in")
    content=${content//@REPORT_CALENDAR@/"${calendars[0]}"}
    content=${content//@CHECK_CALENDAR@/"${calendars[1]}"}
    content=${content//@PROJECT_DIR@/"$PROJECT_DIR"}
    printf '%s\n' "$content" >"$UNIT_DIR/$file"
    chown root:root -- "$UNIT_DIR/$file"
    chmod 644 -- "$UNIT_DIR/$file"
  done

  systemctl daemon-reload
  systemctl enable --quiet "${TIMERS[@]}"
  systemctl restart "${TIMERS[@]}"

  say "Installed. It runs from $PROJECT_DIR. Next runs:"
  systemctl list-timers --no-pager "${TIMERS[@]}"

  remove_old_install
  if ((${#changes[@]} > 0)); then
    say 'An older install was found:'
    printf '  - %s\n' "${changes[@]}"
  fi

  missing=$(bash "$PROJECT_DIR/report.sh" --missing) || die "check the settings in $ENV_FILE."
  skipped=$(bash "$PROJECT_DIR/report.sh" --skipped)
  [[ -z $skipped ]] || say "Optional parts that are not set up: ${skipped//$'\n'/, }"
  if [[ -n $missing ]]; then
    say "Still to fill in, in $ENV_FILE:"
    say "  ${missing//$'\n'/, }"
    say 'Then send a test message with:'
    say "  sudo bash '$PROJECT_DIR/report.sh' --test"
    return 0
  fi
  say 'Sending a test message to Slack...'
  bash "$PROJECT_DIR/report.sh" --test ||
    die "server-report is installed, but the test message failed. Fix $ENV_FILE, then run: sudo bash '$PROJECT_DIR/report.sh' --test"
}

main "$@"
exit
