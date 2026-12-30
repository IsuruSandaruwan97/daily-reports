#!/usr/bin/env bash
#
# server-report: posts server and website reports to Slack.
# All settings come from the .env file next to it. There is nothing to edit here.
#
#   report.sh --full       full report, up to the last report hour (default)
#   report.sh --check      hourly check, posts only when something changed
#   report.sh --test       send one short message to see if everything is connected
#   report.sh --dry-run    with any of these: print the message JSON, send nothing
#
# install.sh uses these:
#   report.sh --missing    list required settings that are still empty
#   report.sh --skipped    list optional parts that are not set up
#   report.sh --schedule   print the systemd times: full report, then check
#
# Read-only towards Cloudflare, Docker and Dokploy. Needs bash, curl and jq.
#
# shellcheck disable=SC2016 # single quotes here hold jq programs and GraphQL

set -uo pipefail
umask 077
export LC_ALL=C.UTF-8

# --- Fixed values --------------------------------------------------------------

readonly CRASH_LOOP=3                 # this many restarts in one period = restarting
readonly REMIND_AFTER=$((6 * 3600))
readonly KEEP_BLOCKS=$((50 * 3600))   # two days and a summer time change
readonly LOCK_WAIT=600
readonly CF_TIME_BUDGET=240           # seconds for all Cloudflare calls together
readonly CF_API='https://api.cloudflare.com/client/v4'

# The project folder is wherever this file really is, also through symlinks.
SELF=$(readlink -f -- "${BASH_SOURCE[0]}")
readonly PROJECT_DIR=${SELF%/*}
readonly ENV_FILE=$PROJECT_DIR/.env

# These can only be changed by root's own environment. The tests use them.
STATE_DIR=${SERVER_REPORT_STATE_DIR:-/var/lib/server-report}
PROC_DIR=${SERVER_REPORT_PROC_DIR:-/proc}
NOW=${SERVER_REPORT_NOW:-$(date +%s)}

SLACK_WEBHOOK_URL='' SLACK_ALERT_WEBHOOK_URL='' CF_API_TOKEN=''
DOKPLOY_API_KEY='' DOKPLOY_API_URL='http://localhost:3000'
DOKPLOY_BUTTON_URL='' CLOUDFLARE_BUTTON_URL=''
REPORT_NAME='Server report' IGNORE_HOSTS='' IGNORE_APPS=''
TIMEZONE=UTC REPORT_HOURS=0,3,6,9,12,15,18,21 DAILY_TOTAL_HOUR=''
REPORT_WINDOW_HOURS=3 CHECK_WINDOW_HOURS=1
MAX_DISK_PERCENT=80 MIN_FREE_MEMORY_MB=1024 MAX_5XX_ERRORS=5

TMP=''
MODE=full
DRY_RUN=0

log() { printf 'server-report: %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
cleanup() { [[ -n $TMP && -d $TMP ]] && rm -rf -- "$TMP"; }

# --- Env file ----------------------------------------------------------------

# Reads plain KEY=value lines. Nothing in the file is ever executed.
load_env() {
  local line key value n=0 mode

  [[ -e $ENV_FILE ]] || die "$ENV_FILE is missing. Run install.sh first."
  [[ -f $ENV_FILE && ! -L $ENV_FILE ]] || die "$ENV_FILE must be a normal file."
  [[ $(stat -c %u -- "$ENV_FILE") == 0 ]] || die "$ENV_FILE must be owned by root. Run: chown root:root '$ENV_FILE'"
  mode=$(stat -c %a -- "$ENV_FILE")
  (((8#$mode & 8#077) == 0)) ||
    die "other users can access $ENV_FILE. Run: chmod 600 '$ENV_FILE'"

  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line || $line == '#'* ]] && continue
    [[ $line =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] ||
      die "line $n of the env file is not KEY=value."
    key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
    if [[ $value =~ ^\"(.*)\"$ || $value =~ ^\'(.*)\'$ ]]; then
      value=${BASH_REMATCH[1]}
    fi
    [[ $value == *YOUR_* ]] && value='' # still a placeholder
    case $key in
      SLACK_WEBHOOK_URL | SLACK_ALERT_WEBHOOK_URL | CF_API_TOKEN | \
        DOKPLOY_API_KEY | DOKPLOY_BUTTON_URL | CLOUDFLARE_BUTTON_URL | \
        IGNORE_HOSTS | IGNORE_APPS)
        printf -v "$key" '%s' "$value"
        ;;
      DOKPLOY_API_URL | REPORT_NAME | TIMEZONE | REPORT_HOURS | DAILY_TOTAL_HOUR | \
        REPORT_WINDOW_HOURS | CHECK_WINDOW_HOURS | \
        MAX_DISK_PERCENT | MIN_FREE_MEMORY_MB | MAX_5XX_ERRORS)
        [[ -n $value ]] && printf -v "$key" '%s' "$value"
        ;;
      *) log "line $n of the env file has an unknown setting. Ignored." ;;
    esac
  done <"$ENV_FILE"

  # Error messages name the setting, never its value.
  local hook='^https://hooks\.slack\.com/[A-Za-z0-9/_-]+$'
  local token='^[A-Za-z0-9._~+/=-]+$'
  local button='^https://[A-Za-z0-9._~:/?#@!&=%+,;-]+$'
  local local_url='^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?/?$'
  local https_url='^https://[A-Za-z0-9.-]+(:[0-9]+)?/?$'

  [[ -z $SLACK_WEBHOOK_URL || $SLACK_WEBHOOK_URL =~ $hook ]] ||
    die 'SLACK_WEBHOOK_URL is not a https://hooks.slack.com/ address.'
  [[ -z $SLACK_ALERT_WEBHOOK_URL || $SLACK_ALERT_WEBHOOK_URL =~ $hook ]] ||
    die 'SLACK_ALERT_WEBHOOK_URL is not a https://hooks.slack.com/ address.'
  [[ -z $CF_API_TOKEN || $CF_API_TOKEN =~ $token ]] ||
    die 'CF_API_TOKEN has unexpected characters.'
  [[ -z $DOKPLOY_API_KEY || $DOKPLOY_API_KEY =~ $token ]] ||
    die 'DOKPLOY_API_KEY has unexpected characters.'
  [[ $DOKPLOY_API_URL =~ $local_url || $DOKPLOY_API_URL =~ $https_url ]] ||
    die 'DOKPLOY_API_URL must use https, or http on localhost only.'
  DOKPLOY_API_URL=${DOKPLOY_API_URL%/}
  if [[ -n $DOKPLOY_BUTTON_URL && ! $DOKPLOY_BUTTON_URL =~ $button ]]; then
    log 'DOKPLOY_BUTTON_URL is not a https address. The button is left out.'
    DOKPLOY_BUTTON_URL=''
  fi
  if [[ -n $CLOUDFLARE_BUTTON_URL && ! $CLOUDFLARE_BUTTON_URL =~ $button ]]; then
    log 'CLOUDFLARE_BUTTON_URL is not a https address. The button is left out.'
    CLOUDFLARE_BUTTON_URL=''
  fi

  check_times
  check_number REPORT_WINDOW_HOURS 1 24
  check_number CHECK_WINDOW_HOURS 1 24
  check_number MAX_DISK_PERCENT 1 99
  check_number MIN_FREE_MEMORY_MB 0 9999999
  check_number MAX_5XX_ERRORS 0 9999999
}

# check_number SETTING LOWEST HIGHEST. Also drops leading zeros.
check_number() {
  if ! [[ ${!1} =~ ^[0-9]{1,7}$ ]] || ((10#${!1} < $2 || 10#${!1} > $3)); then
    die "$1 must be a whole number from $2 to $3."
  fi
  printf -v "$1" '%d' "$((10#${!1}))"
}

# Checks TIMEZONE, REPORT_HOURS and DAILY_TOTAL_HOUR. HOUR_LIST is the result,
# sorted and without repeats.
check_times() {
  local h i on=()
  if ! [[ $TIMEZONE =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] ||
    [[ $TIMEZONE != UTC && ! -f /usr/share/zoneinfo/$TIMEZONE ]]; then
    die 'TIMEZONE is not known on this server. Use a name such as UTC or Europe/Berlin. List them with: timedatectl list-timezones'
  fi

  REPORT_HOURS=${REPORT_HOURS//[[:space:]]/}
  [[ $REPORT_HOURS =~ ^[0-9]{1,2}(,[0-9]{1,2})*$ ]] ||
    die 'REPORT_HOURS must be hours from 0 to 23 with commas between them, such as 9,21.'
  for h in ${REPORT_HOURS//,/ }; do
    ((10#$h <= 23)) || die 'REPORT_HOURS must be hours from 0 to 23 with commas between them, such as 9,21.'
    on[10#$h]=1
  done
  HOUR_LIST=("${!on[@]}")

  # Empty means the last report of the day.
  if [[ -z $DAILY_TOTAL_HOUR ]]; then
    DAILY_TOTAL_HOUR=${HOUR_LIST[-1]}
  fi
  check_number DAILY_TOTAL_HOUR 0 23
  for i in "${HOUR_LIST[@]}"; do
    ((i == DAILY_TOTAL_HOUR)) && return 0
  done
  die 'DAILY_TOTAL_HOUR must be one of the REPORT_HOURS.'
}

# The systemd times of both timers, for install.sh.
print_schedule() {
  local h list='' last gap=0 overlap=0
  last=$((HOUR_LIST[-1] - 24))
  for h in "${HOUR_LIST[@]}"; do
    list+=$(printf '%s%02d' "${list:+,}" "$h")
    ((h - last > REPORT_WINDOW_HOURS)) && gap=1
    ((h - last < REPORT_WINDOW_HOURS)) && overlap=1
    last=$h
  done
  ((gap)) && log 'Note: REPORT_WINDOW_HOURS is shorter than the time between some reports, so some hours are in no full report.'
  ((overlap)) && log 'Note: REPORT_WINDOW_HOURS is longer than the time between some reports, so some hours are counted in two of them.'
  printf '*-*-* %s:00:00 %s\n' "$list" "$TIMEZONE"
  printf '*-*-* *:00:00 %s\n' "$TIMEZONE"
}

print_empty() {
  local key
  for key in "$@"; do
    [[ -n ${!key} ]] || printf '%s\n' "$key"
  done
}

# --- Time --------------------------------------------------------------------

in_zone() { TZ=$TIMEZONE date -d "@$1" "+$2"; }

day() { TZ=UTC date -d "$1 $2 day" +%F; } # DATE DAYS

# clock "DATE HOUR"...: when the clock shows those hours, sorted. An hour that
# comes twice when summer time ends gives two times. An hour skipped by summer
# time gives none, just as systemd does not run a timer then.
clock() {
  local -A wanted=()
  local t date hour
  for t in "$@"; do wanted[$t]=1; done
  while read -r t date hour; do
    [[ -n ${wanted["$date $hour"]:-} ]] && printf '%s\n' "$t"
  done < <(printf '%s:00\n' "$@" | TZ=$TIMEZONE date -f - +%s 2>/dev/null |
    while read -r t; do printf '@%s\n' "$((t - 3600))" "$t" "$((t + 3600))"; done |
    TZ=$TIMEZONE date -f - '+%s %F %-H' | sort -nu)
}

# Sets END, START, NEXT and OLD_END from the clock and the settings.
find_period() {
  local today d date h t offset sign hours=()
  today=$(in_zone "$NOW" %F)
  END=0 NEXT=0
  for d in -2 -1 0 1 2; do
    date=$(day "$today" "$d")
    for h in "${HOUR_LIST[@]}"; do hours+=("$date $h"); done
  done
  while read -r t; do
    if ((t <= NOW)); then END=$t; elif ((NEXT == 0)); then NEXT=$t; fi
  done < <(clock "${hours[@]}")
  HOURS=$REPORT_WINDOW_HOURS
  if [[ $MODE == check ]]; then
    HOURS=$CHECK_WINDOW_HOURS
    # The last full hour. Some timezones are not whole hours away from UTC.
    offset=$(in_zone "$NOW" %z) sign=${offset:0:1}
    offset=$((10#${offset:1:2} * 3600 + 10#${offset:3:2} * 60))
    [[ $sign == - ]] && offset=$((-offset))
    END=$(((NOW + offset) / 3600 * 3600 - offset))
  fi
  START=$((END - HOURS * 3600))
  # The same clock time yesterday, which is not always 24 hours ago.
  OLD_END=$(clock "$(day "$(in_zone "$END" %F)" -1) $(in_zone "$END" %-H)" | tail -n 1)
  OLD_END=${OLD_END:-0} # yesterday may not have had this hour
}

# --- HTTP --------------------------------------------------------------------

# http OUT URL [HEADER] [BODY_FILE]. Prints the HTTP status, 000 for no answer.
# URL and header go through stdin, so secrets never show in the process list.
# curl's own errors are dropped because they can contain the URL.
http() {
  local out=$1 url=$2 header=${3:-} body=${4:-} proto='=https' code
  [[ $url =~ ^http://(localhost|127\.0\.0\.1|\[::1\])[:/] ]] && proto='=http'
  : >"$out"
  code=$({
    printf 'url = "%s"\n' "$url"
    [[ -n $header ]] && printf 'header = "%s"\n' "$header"
    [[ -n $body ]] && printf 'header = "Content-Type: application/json"\ndata-binary = "@%s"\n' "$body"
    :
  } | curl -q --config - --silent --proto "$proto" --max-redirs 0 \
    --noproxy 'localhost,127.0.0.1,::1' \
    --connect-timeout 10 --max-time 25 --max-filesize 30000000 \
    --output "$out" --write-out '%{http_code}' 2>/dev/null) || code=000
  [[ $code =~ ^[0-9]{3}$ ]] || code=000
  printf '%s' "$code"
}

explain() {
  case $1 in
    000) printf 'no answer' ;;
    401 | 403) printf 'access refused (HTTP %s)' "$1" ;;
    2??) printf 'unexpected answer' ;;
    *) printf 'HTTP %s' "$1" ;;
  esac
}

# --- Shared jq helpers -------------------------------------------------------

readonly JQ_LIB='
def rep(s; n): if n > 0 then s * n else "" end;
def clean(n): tostring | explode
  | map(select(. >= 32 and (. < 127 or . > 159)
      and (. < 8203 or . > 8207) and (. < 8232 or . > 8238)
      and (. < 8288 or . > 8303) and . != 65279)) | implode
  | gsub("[`*~]"; "\u0027")
  | if length > n then .[0:n-1] + "…" else . end;
def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
def safe(n): clean(n) | esc;
def rpad(n): . + rep(" "; n - length);
def lpad(n): rep(" "; n - length) + .;
def commas: if length > 3 then (.[0:-3] | commas) + "," + .[-3:] else . end;
def fnum: round
  | if . < 10000 then tostring | commas
    elif . < 999950 then "\(. / 100 | round / 10)k"
    elif . < 999950000 then "\(. / 100000 | round / 10)M"
    else "\(. / 100000000 | round / 10)B" end;
def fbytes:
  if . < 1024 then "\(round) B"
  elif . < 1048576 then "\(. / 1024 | round) KB"
  elif . < 1073741824 then "\(. / 1048576 | round) MB"
  elif . < 1099511627776 then "\(. / 107374182.4 | round / 10) GB"
  else "\(. / 109951162777.6 | round / 10) TB" end;
def bar(p): p as $p
  | (if $p <= 0 then 0 else [[($p * 10 | round), 1] | max, 10] | min end) as $f
  | rep("█"; $f) + rep("░"; 10 - $f);
def change(now; old):
  if now == null or old == null or old == 0 then ""
  else ((now - old) / old * 100 | round) as $p
    | if $p == 0 then "" elif $p > 999 then " ▲ 999%+"
      elif $p > 0 then " ▲ \($p)%" else " ▼ \(-$p)%" end end;
def points(now; old):
  if now == null or old == null then ""
  else (now - old | round) as $p
    | if $p == 0 then "" elif $p > 0 then " ▲ \($p) pts" else " ▼ \(-$p) pts" end end;
def plural(n; one; many): if n == 1 then "\(n) \(one)" else "\(n) \(many)" end;
# Not for use with |=, where jq 1.6 turns the result into null.
def epoch: try (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) catch null;
def unread: "incomplete: \(plural(.; "container"; "containers")) could not be read";
def complete: .ok == true and (.unread // 0) == 0;
def ignored(list): ascii_downcase as $x
  | any(list[]; . as $i | $x == $i or (($i | startswith("*.")) and ($x | endswith($i[1:]))));
def csv: ascii_downcase | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""));
def lines(max): reduce .[] as $l ([];
  if length > 0 and ((.[-1] | length) + ($l | length) + 1) <= max
  then .[-1] += "\n" + $l else . + [$l] end);
def md: {type: "section", text: {type: "mrkdwn", text: ., verbatim: true}};
def code: lines(2800) | map("```\n" + . + "\n```" | md);
def text: lines(2900) | map(md);
def buttons(d; c): [
    (if d != "" then {type: "button", action_id: "open_dokploy", url: d,
      text: {type: "plain_text", text: "Dokploy"}} else empty end),
    (if c != "" then {type: "button", action_id: "open_cloudflare", url: c,
      text: {type: "plain_text", text: "Cloudflare Analytics"}} else empty end)]
  | if length > 0 then [{type: "actions", elements: .}] else [] end;
def message(color; fallback; blocks; buttons):
  {attachments: [{color: color, fallback: (fallback | esc),
    blocks: (blocks[0:49 - (buttons | length)] + buttons)}]};
'

# --- Linux -------------------------------------------------------------------

collect_linux() {
  local up load cores
  read -r up _ <"$PROC_DIR/uptime"
  read -r load <"$PROC_DIR/loadavg"
  cores=$(grep -c '^processor' "$PROC_DIR/cpuinfo")
  timeout 20 df -P -B1 -l -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs \
    >"$TMP/df.txt" 2>/dev/null
  jq -n --rawfile mem "$PROC_DIR/meminfo" --rawfile df "$TMP/df.txt" \
    --arg up "$up" --arg load "$load" --arg cores "$cores" '
    ($mem | split("\n") | map(capture("^(?<k>[A-Za-z]+):\\s+(?<v>[0-9]+) kB")
      | {(.k): (.v | tonumber * 1024)}) | add) as $m
    | {
        mem: {total: $m.MemTotal, avail: $m.MemAvailable},
        swap: {total: $m.SwapTotal, used: ($m.SwapTotal - $m.SwapFree)},
        load: ($load | split(" ")[0:3]), cores: ($cores | tonumber),
        uptime: ($up | tonumber | floor),
        disks: ($df | split("\n")[1:] | map(split(" ") | map(select(. != "")))
          | map(select(length >= 6 and (.[4] | test("^[0-9]+%$")))
            | {dev: .[0], used: (.[2] | tonumber), total: ((.[2] | tonumber) + (.[3] | tonumber)),
               pct: (.[4][:-1] | tonumber), mount: (.[5:] | join(" "))})
          | (map(select(.mount == "/")) + map(select(.mount != "/")))
          | reduce .[] as $d ([]; if any(.[]; .dev == $d.dev) then . else . + [$d] end))
      }' >"$TMP/linux.json" || die 'could not read memory and disk numbers.'
}

# --- Docker ------------------------------------------------------------------

# Only read commands: ps, info, inspect, stats, service ls, service ps.
# The templates pick single fields, so container environments are never read.
collect_docker() {
  local ids=() services=() tasks=() swarm unread=0
  local container_fmt service_fmt task_fmt
  printf '{"ok":false,"reason":"no answer"}' >"$TMP/docker.json"

  timeout 30 docker ps -aq --no-trunc >"$TMP/ids" 2>/dev/null || return 0
  mapfile -t ids <"$TMP/ids"
  : >"$TMP/containers" && : >"$TMP/stats" && : >"$TMP/services"
  : >"$TMP/replicas" && : >"$TMP/tasks"

  # The whole State, because Docker leaves Health out when there is no health
  # check, and asking for a missing field fails for that container.
  container_fmt='{"id":{{json .Id}},"name":{{json .Name}},"created":{{json .Created}},"state":{{json .State}},'
  container_fmt+='"restarts":{{json .RestartCount}},"policy":{{json .HostConfig.RestartPolicy.Name}},'
  container_fmt+='"labels":{{json .Config.Labels}}}'
  if ((${#ids[@]} > 0)); then
    # A container can vanish between the two calls, so the exit code says little.
    # What counts is whether one that is still there was left out.
    timeout 60 docker inspect --type container --format "$container_fmt" "${ids[@]}" \
      >"$TMP/containers" 2>/dev/null
    timeout 30 docker ps -aq --no-trunc >"$TMP/ids.now" 2>/dev/null || return 0
    unread=$(jq -rn --slurpfile c "$TMP/containers" --rawfile before "$TMP/ids" --rawfile now "$TMP/ids.now" '
      ($before | split("\n") | map(select(. != ""))) as $listed | ($now | split("\n")) as $there
      | [$listed[] | select(IN($there[]))] - [$c[].id] | length' 2>/dev/null) || return 0
    timeout 60 docker stats --no-stream --no-trunc \
      --format '{"id":{{json .ID}},"mem":{{json .MemUsage}}}' >"$TMP/stats" 2>/dev/null
  fi

  swarm=$(timeout 30 docker info --format '{{.Swarm.ControlAvailable}}' 2>/dev/null) || return 0
  if [[ $swarm == true ]]; then
    timeout 30 docker service ls --format '{"name":{{json .Name}},"replicas":{{json .Replicas}}}' \
      >"$TMP/replicas" 2>/dev/null || return 0
    timeout 30 docker service ls -q >"$TMP/ids" 2>/dev/null || return 0
    mapfile -t services <"$TMP/ids"
    if ((${#services[@]} > 0)); then
      service_fmt='{"id":{{json .ID}},"name":{{json .Spec.Name}},"labels":{{json .Spec.Labels}},'
      service_fmt+='"mode":{{json .Spec.Mode}},"update":{{if .UpdateStatus}}{{json .UpdateStatus.State}}{{else}}null{{end}}}'
      timeout 60 docker service inspect --format "$service_fmt" "${services[@]}" \
        >"$TMP/services" 2>/dev/null
      timeout 60 docker service ps -q --no-trunc "${services[@]}" >"$TMP/ids" 2>/dev/null
      mapfile -t tasks <"$TMP/ids"
      if ((${#tasks[@]} > 0)); then
        task_fmt='{"service":{{json .ServiceID}},"state":{{json .Status.State}},"at":{{json .Status.Timestamp}}}'
        timeout 60 docker inspect --type task --format "$task_fmt" "${tasks[@]}" \
          >"$TMP/tasks" 2>/dev/null
      fi
    fi
  fi

  jq -n --slurpfile c "$TMP/containers" --slurpfile s "$TMP/stats" --slurpfile v "$TMP/services" \
    --slurpfile r "$TMP/replicas" --slurpfile t "$TMP/tasks" --argjson unread "$unread" "$JQ_LIB"'
    def units: {"B": 1, "kB": 1000, "KB": 1000, "MB": 1e6, "GB": 1e9, "TB": 1e12,
      "KiB": 1024, "MiB": 1048576, "GiB": 1073741824, "TiB": 1099511627776};
    def membytes: split(" / ")[0]
      | (capture("^(?<n>[0-9.]+)(?<u>[A-Za-z]+)$") // null)
      | if . == null then null else (.n | tonumber) * (units[.u] // 0) end;
    {ok: true, unread: $unread,
     containers: ($c | map(. as $x | .name |= ltrimstr("/") | .created = ($x.created | epoch) | .labels |= (. // {})
       | .state = $x.state.Status | .exit = $x.state.ExitCode | .error = $x.state.Error
       | .health = $x.state.Health.Status | .finished = ($x.state.FinishedAt // "" | epoch)
       | .mem = ([$s[] | select(.id == $x.id) | .mem | membytes][0]))),
     services: ($v | map(. as $x | .labels |= (. // {})
       | (([$r[] | select(.name == $x.name) | .replicas][0] // "0/0")
          | capture("^(?<run>[0-9]+)/(?<want>[0-9]+)")) as $n
       | .run = ($n.run | tonumber) | .want = ($n.want | tonumber)
       | .job = ((.mode // {}) | has("ReplicatedJob") or has("GlobalJob"))
       | del(.mode)
       | .ended = [$t[] | select(.service == $x.id and (.state | IN("failed", "rejected", "complete")))
           | .at | epoch])),
     hosts: ([($c[], $v[]) | .labels // {} | to_entries[]
       | select(.key | test("^traefik\\.http\\.routers\\..+\\.rule$")) | .value
       | scan("Host\\(([^)]*)\\)")[0] | scan("[A-Za-z0-9.-]+")] | unique)}
  ' >"$TMP/docker.new" 2>/dev/null && mv -- "$TMP/docker.new" "$TMP/docker.json"
}

# --- Dokploy -----------------------------------------------------------------

dokploy() { http "$1" "$DOKPLOY_API_URL/api/$2" "x-api-key: $DOKPLOY_API_KEY"; }

dokploy_failed() {
  jq -n --arg r "$1" '{ok: false, reason: $r, apps: [], deploys: [], hosts: []}' >"$TMP/dokploy.json"
}

# The domain list of one app. Falls back to the app itself when the key may not
# read domains, and then keeps nothing but the hostnames.
dokploy_domains() {
  local type=$1 id=$2 out=$3 path=domain.byApplicationId param=applicationId
  [[ $type == compose ]] && path=domain.byComposeId param=composeId
  if [[ $(dokploy "$out.raw" "$path?$param=$id") == 200 ]]; then
    jq -c '[.[] | select(.enabled != false) | .host]' "$out.raw" >"$out" 2>/dev/null
  elif [[ $(dokploy "$out.raw" "$type.one?$param=$id") == 200 ]]; then
    jq -c '[.domains[]? | select(.enabled != false) | .host]' "$out.raw" >"$out" 2>/dev/null
  fi
  rm -f -- "$out.raw"
}

collect_dokploy() {
  local code type id offset total query n=0 partial=false
  if [[ -z $DOKPLOY_API_KEY ]]; then
    printf '{"ok":true,"skipped":true,"apps":[],"deploys":[],"hosts":[]}' >"$TMP/dokploy.json"
    return 0
  fi

  code=$(dokploy "$TMP/deploys.raw" deployment.allCentralized)
  if [[ $code != 200 ]] || ! jq -e 'type == "array"' "$TMP/deploys.raw" >/dev/null 2>&1; then
    dokploy_failed "$(explain "$code")"
    return 0
  fi

  : >"$TMP/apps.nd"
  for type in application compose postgres mysql mariadb mongo redis libsql; do
    offset=0
    query='limit=100&offset='
    while :; do
      code=$(dokploy "$TMP/search.raw" "$type.search?$query${query:+$offset}")
      if [[ $code == 400 && -n $query ]]; then # an older version may refuse the numbers
        query=''
        continue
      fi
      if [[ $code != 200 ]] || ! jq -c --arg t "$type" '.items[]
          | {type: $t, id: .[$t + "Id"], name, key: .appName,
             status: (.applicationStatus // .composeStatus)}
          | select((.id | strings | test("^[A-Za-z0-9_-]+$")) and (.key | type == "string"))' \
          "$TMP/search.raw" >>"$TMP/apps.nd" 2>/dev/null; then
        # libsql is newer than the rest, so 404 there is normal.
        [[ $type == libsql && $code == 404 ]] && break
        partial=true
        break
      fi
      total=$(jq -r '.total // 0 | floor' "$TMP/search.raw" 2>/dev/null)
      [[ $total =~ ^[0-9]+$ ]] || total=0
      offset=$((offset + 100))
      if [[ -z $query ]]; then
        ((total > 20)) && partial=true
        break
      fi
      ((offset < total && offset < 1000)) || break
    done
  done

  mkdir -p -- "$TMP/domains"
  while IFS=$'\t' read -r type id; do
    n=$((n + 1))
    dokploy_domains "$type" "$id" "$TMP/domains/$n" &
    ((n % 6 == 0)) && wait
  done < <(jq -r 'select(.type | IN("application", "compose")) | [.type, .id] | @tsv' "$TMP/apps.nd")
  wait
  cat -- "$TMP/domains/"* >"$TMP/domains.nd" 2>/dev/null
  ((n == $(wc -l <"$TMP/domains.nd"))) || partial=true

  jq -n --slurpfile a "$TMP/apps.nd" --slurpfile d "$TMP/domains.nd" \
    --slurpfile x "$TMP/deploys.raw" --argjson partial "$partial" "$JQ_LIB"'
    {ok: true, partial: $partial, apps: $a,
     hosts: ($d | add // [] | map(strings | ascii_downcase) | unique),
     deploys: ($x[0] | map({key: (.application.appName // .compose.appName),
       name: (.application.name // .compose.name), status,
       at: ((.finishedAt // .createdAt) | epoch)}
       | select(.key != null and .at != null)))}
  ' >"$TMP/dokploy.json" 2>/dev/null || dokploy_failed 'unexpected answer'
  rm -f -- "$TMP/deploys.raw"
}

# Apps Dokploy knows but Docker does not have. They may live on another server,
# so ask Dokploy before calling one down. Dokploy uses its own name for the app as
# the name of the Swarm service, the Swarm stack or the Compose project.
find_missing_apps() {
  local type id key status server
  : >"$TMP/missing.nd"
  while IFS=$'\t' read -r type id key status; do
    [[ $(dokploy "$TMP/one.raw" "$type.one?${type}Id=$id") == 200 ]] || continue
    server=$(jq -r 'if .serverId == null then "here" else "elsewhere" end' "$TMP/one.raw" 2>/dev/null)
    rm -f -- "$TMP/one.raw"
    [[ $server == here ]] || server=elsewhere
    jq -nc --arg k "$key" --arg s "$status" --arg w "$server" \
      '{key: $k, status: $s, where: $w}' >>"$TMP/missing.nd"
  done < <(jq -r --slurpfile d "$TMP/docker.json" '
    if .ok and $d[0].ok then
      ([$d[0].services[] | .name, .labels["com.docker.stack.namespace"]]
       + [$d[0].containers[] | .labels["com.docker.compose.project"]]) as $have
      | .apps[] | select(.key as $k | $have | index($k) | not)
      | [.type, .id, .key, (.status // "")] | @tsv
    else empty end' "$TMP/dokploy.json")
}

# --- Apps: Docker and Dokploy put together ------------------------------------

build_apps() {
  jq -n --slurpfile docker "$TMP/docker.json" --slurpfile dokploy "$TMP/dokploy.json" \
    --slurpfile missing "$TMP/missing.nd" --slurpfile state "$TMP/state.json" \
    --argjson start "$START" --argjson until "$END" --argjson crash "$CRASH_LOOP" \
    --arg ignore "$IGNORE_APPS" "$JQ_LIB"'
    $docker[0] as $d | $dokploy[0] as $k | $state[0] as $st
    | ($st.counts[$start | tostring] // null) as $r
    # Old counts are only good when they were taken at the start of this period.
    | (if $r != null and ($r.at - $start | . >= 0 and . <= 1200) then $r.ids else null end) as $seen
    | (($st.names // {}) + ([$k.apps[] | {(.key): .name}] | add // {})) as $names
    | ([$k.apps[] | {(.key): .status}] | add // {}) as $status
    | def group: if IN("dokploy", "dokploy-postgres", "dokploy-redis", "dokploy-traefik",
          "dokploy-monitoring") then "dokploy" else . end;
      def level: {finished: 0, stopped: 1, unknown: 2, ok: 3, starting: 4, partly: 4.5,
          unhealthy: 5, restarting: 6, down: 7}[.];
      def total: [.[] | numbers] | if length > 0 then add else null end;
      def restarts: .restarts as $n
        | if $seen != null and $seen[.id] != null then [$n - $seen[.id], 0] | max
          elif (.created // 0) >= $start then $n else null end;
      def no_policy: .policy | IN("no", "", null);
      # The state of a container that should be up
      def running($re):
        if .state == "restarting" then "restarting"
        elif .state != "running" then "down"
        elif .health == "unhealthy" then "unhealthy"
        elif ($re // 0) >= $crash then "restarting" else "ok" end;

      # Compose: all containers of a project are one app.
      ([[($d.containers // [])[]
          | select(.labels["com.docker.swarm.service.name"] == null and .labels["com.docker.compose.project"] != null
              and (.labels["com.docker.compose.oneoff"] // "" | ascii_downcase) != "true")]
        | group_by(.labels["com.docker.compose.project"])[]
        | . as $all | (map(.created // 0) | max) as $newest
        | (.[0].labels["com.docker.compose.project"] | group) as $key | $status[$key] as $asked
        # Leave out what an earlier deploy left behind, and jobs that are done.
        | map(. as $c
            | select((.state | IN("exited", "dead", "created")) and (
                any($all[]; (.created // 0) > ($c.created // 0)
                  and .labels["com.docker.compose.service"] == $c.labels["com.docker.compose.service"]
                  and .labels["com.docker.compose.container-number"] == $c.labels["com.docker.compose.container-number"])
                or (.state != "created" and .finished != null and .finished < $newest)
                or (.state == "exited" and .exit == 0 and .policy != "always" and .policy != "unless-stopped")) | not)
            | restarts as $re | . + {re: $re, now: running($re)}) as $mine
        | ([$mine[] | select(.now == "ok")] | length) as $up
        # Without an answer from Dokploy, the restart policy has to tell: Docker
        # itself brings these back unless someone stopped them.
        | (if $asked != null then $asked == "idle"
           else all($mine[]; .state == "paused" or (.state == "exited" and (.policy | IN("always", "unless-stopped")))) end) as $on_purpose
        | {key: $key, mem: ([$mine[].mem] | total), run: $up, want: ($mine | length),
           restarts: (if any($mine[]; .re == null) then null else [$mine[].re] | add // 0 end),
           label: ([$mine[].labels["dokploy.application"] | strings][0]), asked: ($asked != null), state:
            (if $up > 0 and $up == ($mine | length) then "ok"
             elif $up == 0 and $on_purpose and all($mine[]; .now == "down") then "stopped"
             elif ($d.unread // 0) > 0 and all($mine[]; .now | IN("ok", "down")) then "unknown"
             else [$mine[].now | select(. != "ok")] | max_by(level) // "down" end)}]
      # Containers started without Compose or Swarm
      + [($d.containers // [])[]
        | select(.labels["com.docker.swarm.service.name"] == null and .labels["com.docker.compose.project"] == null)
        | select((.state == "exited" and no_policy) | not)
        | restarts as $re
        | {key: (.name | group), mem, restarts: $re, label: .labels["dokploy.application"], run: 0, want: 0, state:
            (if .state | IN("running", "restarting") then running($re)
             elif .state == "paused" then "stopped"
             elif .state == "created" then (if no_policy then "finished" else "down" end)
             elif .state == "dead" or (.error // "") != "" then "down"
             elif .policy | IN("always", "unless-stopped") then "stopped"
             elif .exit == 0 then "finished" else "down" end)}]
      + [($d.services // [])[] | select(.job | not)
        | . as $s
        | ([.ended[] | select(. != null and . >= $start)] | length) as $re
        | ([$d.containers[] | select(.labels["com.docker.swarm.service.name"] == $s.name
            and .state == "running")]) as $mine
        | {key: (.labels["com.docker.stack.namespace"] // .name | group),
           mem: ([$mine[].mem] | total),
           restarts: $re, more: ($re >= 4 and $re == (.ended | length)),
           label: ([$mine[].labels["dokploy.application"] | strings][0]), want,
           # A crash loop cannot be pinned on one copy, so then none counts as up.
           run: (if $re >= $crash then 0
             else [.run - ([$mine[] | select(.health == "unhealthy")] | length), 0] | max end), state:
            (if .want == 0 then "stopped"
             elif any($mine[]; .health == "unhealthy") then "unhealthy"
             elif $re >= $crash then "restarting"
             elif .run >= .want then "ok"
             elif .update == "updating" then "starting"
             elif $re > 0 then "restarting" else "down" end)}]) as $parts

    | ([$k.deploys[] | select(.status | IN("done", "error"))] | group_by(.key)
       | map({(.[0].key): {
           name: .[0].name,
           ok: map(select(.status == "done" and .at >= $start and .at < $until)) | length,
           failed: map(select(.status == "error" and .at >= $start and .at < $until)) | length,
           more: (length >= 10 and (map(.at) | min) >= $start),
           last: max_by(.at)}}) | add // {}) as $deploys

    | ([$missing[] | select(.where == "here") | {key,
          state: (if ($d.unread // 0) > 0 then "unknown" elif .status == "done" then "down" else "stopped" end),
          viaDokploy: true}]
       + (if $d.ok then [] else [$k.apps[] | {key, state: "unknown"}] end)) as $extra

    | ($parts + $extra | group_by(.key) | map(
        .[0].key as $key
        | (map(.state) | max_by(level)) as $lowest
        # Every part of Dokploy itself matters, so there one part down is down.
        | (if ($lowest | level) >= 5 and $key != "dokploy" and any(.[]; .run > 0) then "partly" else $lowest end) as $worst
        | {key: $key,
           name: (if $key == "dokploy" then "Dokploy"
             else $names[$key] // $deploys[$key].name // ([.[].label | strings][0]) // $key end),
           state: (if $worst == "finished" then "stopped" else $worst end),
           parts: length, bad: (map(select(.state | level >= 5)) | length),
           run: (map(.run // 0) | add), want: (map(.want // 0) | add),
           mem: ([.[].mem] | total),
           restarts: (if any(.[]; .restarts == null and .viaDokploy != true) then null
             else map(.restarts // 0) | add end),
           more_restarts: any(.[]; .more == true),
           needs: (["docker"] + if any(.[]; .viaDokploy or .asked) then ["dokploy"] else [] end),
           deploys: (if $k.ok and $k.skipped != true and $key != "dokploy" then $deploys[$key] // {ok: 0, failed: 0, more: false, last: null}
             else null end)})) as $all
    | ($all | group_by(.name) | map(select(length > 1) | .[0].name)) as $twice
    | ($ignore | csv) as $skip
    | $all
    | map(select(((.name | ignored($skip)) or (.key | ignored($skip))) | not))
    | map(if .name | IN($twice[]) then .name = .key else . end)
    | sort_by([(.state | -level), (.name | ascii_downcase)])
  ' >"$TMP/apps.json" || die 'could not put the app list together.'

  jq -n --slurpfile d "$TMP/docker.json" --argjson now "$(taken_at)" \
    '{at: $now, ids: ([($d[0].containers // [])[] | {(.id): .restarts}] | add // {})}' \
    >"$TMP/restarts.json"
}

# When the restart counters were read. Tests move the clock with SERVER_REPORT_NOW.
taken_at() { if [[ -n ${SERVER_REPORT_NOW:-} ]]; then printf '%s' "$SERVER_REPORT_NOW"; else date +%s; fi; }

# --- Cloudflare --------------------------------------------------------------

readonly Q_LIMITS='query($zone:string!){viewer{zones(filter:{zoneTag:$zone}){settings{
  httpRequestsAdaptiveGroups{enabled maxDuration maxPageSize notOlderThan}
  firewallEventsAdaptive{enabled maxDuration maxPageSize notOlderThan}}}}}'
readonly HTTP_FILTER='ZoneHttpRequestsAdaptiveGroupsFilter_InputObject!'
readonly Q_ERRORS="query(\$zone:string!,\$err:$HTTP_FILTER){viewer{zones(filter:{zoneTag:\$zone}){
  errors:httpRequestsAdaptiveGroups(limit:LIMIT,filter:\$err,orderBy:[count_DESC]){
    count avg{sampleInterval} dimensions{clientRequestHTTPHost}}}}}"
readonly Q_HOSTS="query(\$zone:string!,\$all:$HTTP_FILTER){viewer{zones(filter:{zoneTag:\$zone}){
  hosts:httpRequestsAdaptiveGroups(limit:LIMIT,filter:\$all,orderBy:[count_DESC]){
    count avg{sampleInterval} sum{visits edgeResponseBytes} dimensions{clientRequestHTTPHost}}}}}"
readonly Q_TRAFFIC="query(\$zone:string!,\$all:$HTTP_FILTER,\$err:$HTTP_FILTER){viewer{zones(filter:{zoneTag:\$zone}){
  hosts:httpRequestsAdaptiveGroups(limit:LIMIT,filter:\$all,orderBy:[count_DESC]){
    count avg{sampleInterval} sum{visits edgeResponseBytes} dimensions{clientRequestHTTPHost}}
  errors:httpRequestsAdaptiveGroups(limit:LIMIT,filter:\$err,orderBy:[count_DESC]){
    count avg{sampleInterval} dimensions{clientRequestHTTPHost}}
  cache:httpRequestsAdaptiveGroups(limit:LIMIT,filter:\$all,orderBy:[count_DESC]){
    count dimensions{cacheStatus}}
  countries:httpRequestsAdaptiveGroups(limit:LIMIT,filter:\$all,orderBy:[count_DESC]){
    count dimensions{clientCountryName}}}}}"
readonly Q_PAGES="query(\$zone:string!,\$pages:$HTTP_FILTER){viewer{zones(filter:{zoneTag:\$zone}){
  pages:httpRequestsAdaptiveGroups(limit:LIMIT,filter:\$pages,orderBy:[count_DESC]){
    count dimensions{clientRequestHTTPHost clientRequestPath}}}}}"
readonly Q_THREATS='query($zone:string!,$fw:ZoneFirewallEventsAdaptiveFilter_InputObject!){viewer{zones(filter:{zoneTag:$zone}){
  threats:firewallEventsAdaptive(limit:LIMIT,filter:$fw,orderBy:[datetime_DESC]){sampleInterval}}}}'
readonly Q_RUM='query($account:string!,$rum:AccountRumPageloadEventsAdaptiveGroupsFilter_InputObject!){viewer{accounts(filter:{accountTag:$account}){
  rum:rumPageloadEventsAdaptiveGroups(limit:1000,filter:$rum,orderBy:[sum_visits_DESC]){
    avg{sampleInterval} sum{visits} dimensions{requestHost}}}}}'

CF_CODE=000
CF_STARTED=0

cf() { # OUT PATH [BODY_FILE]
  if ((SECONDS - CF_STARTED > CF_TIME_BUDGET)); then
    CF_CODE=000
    return 1
  fi
  CF_CODE=$(http "$1" "$CF_API/$2" "Authorization: Bearer $CF_API_TOKEN" "${3:-}")
  [[ $CF_CODE == 200 ]]
}

# graphql OUT SCOPE QUERY VARIABLES_FILE. SCOPE is zones or accounts.
graphql() {
  jq -n --arg q "$3" --slurpfile v "$4" '{query: $q, variables: $v[0]}' >"$TMP/body.json"
  cf "$1" graphql "$TMP/body.json" &&
    jq -e --arg s "$2" '((.errors // []) | length) == 0
      and (.data.viewer[$s] | length) == 1' "$1" >/dev/null 2>&1
}

# Splits a time range into pieces no longer than Cloudflare allows.
chunks() { # START END MAX
  local a=$1 b
  while ((a < $2)); do
    b=$((a + $3 < $2 ? a + $3 : $2))
    printf '%s %s\n' "$a" "$b"
    a=$b
  done
}

# All REST pages of one list, as one JSON object per line.
cf_list() { # OUT PATH PER_PAGE
  local page=1 pages=1
  : >"$1"
  while ((page <= pages && page <= 50)); do
    cf "$TMP/page.json" "$2?per_page=$3&page=$page" || return 1
    jq -e '.success == true and (.result | type == "array")' "$TMP/page.json" >/dev/null 2>&1 || return 1
    jq -c '.result[]' "$TMP/page.json" >>"$1"
    pages=$(jq -r '.result_info | (.total_pages // ((.total_count // 0) / (.per_page // 1) | ceil)) | floor' \
      "$TMP/page.json" 2>/dev/null)
    [[ $pages =~ ^[0-9]+$ ]] || pages=1
    page=$((page + 1))
  done
}

cf_filters() { # OUT ZONE FROM TO
  jq -n --arg z "$2" --argjson a "$3" --argjson b "$4" --slurpfile h "$TMP/zone_hosts.json" '
    {datetime_geq: ($a | todate), datetime_lt: ($b | todate), clientRequestHTTPHost_in: $h[0]} as $w
    | ($w + {requestSource: "eyeball"}) as $all
    | {zone: $z, all: $all,
       err: ($all + {edgeResponseStatus_geq: 500, edgeResponseStatus_leq: 599}),
       pages: ($all + {edgeResponseStatus_geq: 200, edgeResponseStatus_leq: 399,
         edgeResponseContentTypeName: "html", verifiedBotCategory: ""}),
       fw: ($w + {action: "block"})}' >"$1"
}

# Picks only the variables a query declares, runs it and appends the rows.
cf_query() { # QUERY LIMIT TAG
  local query=${1//LIMIT/$2}
  jq --arg q "$1" 'with_entries(select(.key as $k | $q | contains("$" + $k + ":")))' \
    "$TMP/filters.json" >"$TMP/vars.json"
  graphql "$TMP/answer.json" zones "$query" "$TMP/vars.json" || return 1
  jq -c --arg tag "$3" --argjson limit "$2" '.data.viewer.zones[0] | to_entries[]
    | .key as $k | (.value | length) as $n
    | if $k == "threats" then {tag: $tag, k: $k, n: ([.value[].sampleInterval // 1] | add // 0),
        more: ($n >= $limit), est: any(.value[]; .sampleInterval > 1)}
      else .value[] | {tag: $tag, k: $k, n: .count, est: ((.avg.sampleInterval // 1) > 1),
        visits: .sum.visits, bytes: .sum.edgeResponseBytes} + .dimensions end' \
    "$TMP/answer.json" >>"$TMP/cf.nd"
}

cf_failed() {
  jq -n --arg r "$1" '{ok: false, reason: $r, notes: []}' >"$TMP/cf.json"
}

collect_cloudflare() {
  local zone name account on max size fw_on fw_max fw_size a b tag
  local dns_ok=true web_note=false failed=() notes=() from
  CF_STARTED=$SECONDS
  : >"$TMP/cf.nd"
  printf '[]' >"$TMP/hosts.json"
  if [[ -z $CF_API_TOKEN ]]; then
    printf '{"ok":true,"skipped":true,"notes":[]}' >"$TMP/cf.json"
    return 0
  fi

  if ! cf_list "$TMP/zones.nd" zones 50; then
    cf_failed "$(explain "$CF_CODE")"
    return 0
  fi
  jq -c 'select(.status == "active" and (.id | test("^[a-f0-9]+$")) and (.account.id | test("^[a-f0-9]+$")))
    | {id, name, account: .account.id}' "$TMP/zones.nd" >"$TMP/zones.ok" 2>/dev/null
  [[ -s $TMP/zones.ok ]] || { cf_failed 'the token cannot read any website'; return 0; }

  # Which hostnames are real: Dokploy domains, Traefik labels and DNS records.
  : >"$TMP/dns.nd"
  while IFS=$'\t' read -r zone name; do
    if cf_list "$TMP/records.nd" "zones/$zone/dns_records" 1000; then
      jq -c 'select((.type | IN("A", "AAAA", "CNAME")) and .proxied == true) | .name' \
        "$TMP/records.nd" >>"$TMP/dns.nd"
    else
      dns_ok=false
      notes+=("DNS records of $name")
    fi
  done < <(jq -r '[.id, .name] | @tsv' "$TMP/zones.ok")

  jq -n --slurpfile dns "$TMP/dns.nd" --slurpfile d "$TMP/docker.json" --slurpfile k "$TMP/dokploy.json" \
    --slurpfile st "$TMP/state.json" --argjson dns_ok "$dns_ok" --arg ignore "$IGNORE_HOSTS" "$JQ_LIB"'
    ($dns + ($d[0].hosts // []) + ($k[0].hosts // [])
      # When a source is missing, use the list from the last run for its part.
      + (if $dns_ok and $k[0].ok and ($k[0].partial | not) then [] else $st[0].hosts // [] end))
    | map(strings | ascii_downcase | rtrimstr("."))
    | map(select(test("^[a-z0-9.-]+$") and contains(".")))
    | unique | map(select(ignored($ignore | csv) | not))' >"$TMP/hosts.json"

  while IFS=$'\t' read -r zone name; do
    jq -c --arg z "$name" 'map(select(. == $z or endswith("." + $z)))' "$TMP/hosts.json" >"$TMP/zone_hosts.json"
    [[ $(<"$TMP/zone_hosts.json") == '[]' ]] && continue

    jq -n --arg z "$zone" '{zone: $z}' >"$TMP/vars.json"
    if ! graphql "$TMP/limits.json" zones "$Q_LIMITS" "$TMP/vars.json"; then
      failed+=("$name")
      continue
    fi
    read -r on max size fw_on fw_max fw_size < <(jq -r '.data.viewer.zones[0].settings
      | [.httpRequestsAdaptiveGroups, .firewallEventsAdaptive]
      | map(.enabled == true, (.maxDuration // 0), ([.maxPageSize // 0, 10000] | min)) | map(tostring) | join(" ")' \
      "$TMP/limits.json" 2>/dev/null)
    if [[ $on != true || ! $max =~ ^[1-9][0-9]*$ || ! $size =~ ^[1-9][0-9]*$ ]]; then
      failed+=("$name")
      continue
    fi

    while read -r a b; do
      cf_filters "$TMP/filters.json" "$zone" "$a" "$b"
      if [[ $MODE == check ]]; then
        cf_query "$Q_ERRORS" "$size" now || { failed+=("$name"); break; }
        continue
      fi
      cf_query "$Q_TRAFFIC" "$size" now || { failed+=("$name"); break; }
      cf_query "$Q_PAGES" "$((size < 500 ? size : 500))" now || notes+=("top pages of $name")
    done < <(chunks "$START" "$END" "$max")
    [[ $MODE == check ]] && continue

    if [[ $fw_on == true && $fw_max =~ ^[1-9][0-9]*$ && $fw_size =~ ^[1-9][0-9]*$ ]]; then
      while read -r a b; do
        cf_filters "$TMP/filters.json" "$zone" "$a" "$b"
        cf_query "$Q_THREATS" "$fw_size" now || { notes+=("blocked threats of $name"); break; }
      done < <(chunks "$START" "$END" "$fw_max")
    else
      notes+=("blocked threats of $name")
    fi

    if ((DAILY)); then
      while read -r a b; do
        cf_filters "$TMP/filters.json" "$zone" "$a" "$b"
        cf_query "$Q_HOSTS" "$size" day || { printf '{"tag":"day","k":"broken"}\n' >>"$TMP/cf.nd"; break; }
      done < <(chunks $((END - 86400)) "$END" "$max")
    fi
  done < <(jq -r '[.id, .name] | @tsv' "$TMP/zones.ok")

  # Web Analytics, which gives better visit numbers where it is switched on.
  if [[ $MODE == full ]]; then
    while read -r account; do
      if ! cf_list "$TMP/sites.nd" "accounts/$account/rum/site_info/list" 100; then
        web_note=true
        continue
      fi
      jq -sc 'map(.site_tag | strings)' "$TMP/sites.nd" >"$TMP/tags.json"
      [[ $(<"$TMP/tags.json") == '[]' ]] && continue
      for tag in now day; do
        from=$START
        if [[ $tag == day ]]; then
          ((DAILY)) || continue
          from=$((END - 86400))
        fi
        jq -n --arg acc "$account" --argjson a "$from" --argjson b "$END" \
          --slurpfile t "$TMP/tags.json" --slurpfile h "$TMP/hosts.json" \
          '{account: $acc, rum: {siteTag_in: $t[0], requestHost_in: $h[0], bot: 0,
            datetime_geq: ($a | todate), datetime_lt: ($b | todate)}}' >"$TMP/vars.json"
        if graphql "$TMP/answer.json" accounts "$Q_RUM" "$TMP/vars.json"; then
          jq -c --arg tag "$tag" '.data.viewer.accounts[0].rum[] | {tag: $tag, k: "rum",
            visits: .sum.visits, est: ((.avg.sampleInterval // 1) > 1),
            clientRequestHTTPHost: .dimensions.requestHost}' "$TMP/answer.json" >>"$TMP/cf.nd"
        else
          web_note=true
        fi
      done
    done < <(jq -r '.account' "$TMP/zones.ok" | sort -u)
    [[ $web_note == true ]] && notes+=('Web Analytics, so some visits come from edge traffic')
  fi

  printf '%s\n' "${failed[@]}" | jq -R . | jq -s 'map(select(. != "")) | unique' >"$TMP/failed.json"
  printf '%s\n' "${notes[@]}" | jq -R . | jq -s 'map(select(. != "")) | unique' >"$TMP/notes.json"

  jq -n --slurpfile rows "$TMP/cf.nd" --slurpfile failed "$TMP/failed.json" --slurpfile notes "$TMP/notes.json" \
    --slurpfile st "$TMP/state.json" --argjson until "$END" --argjson web_failed "$web_note" '
    def host: .clientRequestHTTPHost | ascii_downcase;
    def total(f): map(f // 0) | add // 0;
    # Websites that sent Web Analytics data in the last 7 days keep using it.
    (($st[0].web // {}) | with_entries(select(.value > $until - 604800))) as $known
    | ([$rows[] | select(.k == "rum") | {(host): $until}] | add // {}) as $fresh
    | ($known + $fresh) as $web
    | def traffic($tag):
        [$rows[] | select(.tag == $tag)] as $r
        | ([$r[] | select(.k == "rum")] | group_by(host)
            | map({(.[0] | host): {v: total(.visits), est: any(.[]; .est)}}) | add // {}) as $rum
        | ([$r[] | select(.k == "errors")] | group_by(host)
            | map({(.[0] | host): total(.n)}) | add // {}) as $err
        | ([$r[] | select(.k == "hosts")] | group_by(host)
            | map({(.[0] | host): {r: total(.n), b: total(.bytes), v: total(.visits), est: any(.[]; .est)}})
            | add // {}) as $edge
        | [($rum + $err + $edge) | keys[]] | map(. as $h
            | ($web[$h] != null and ($web_failed | not)) as $use
            | {h: $h, r: ($edge[$h].r // 0), b: ($edge[$h].b // 0), e: ($err[$h] // 0),
               src: (if $use then "web" else "edge" end),
               v: (if $use then $rum[$h].v // 0 else $edge[$h].v // 0 end),
               est: ($edge[$h].est // false or (if $use then $rum[$h].est // false else false end))});
      def sums: {v: total(.v), r: total(.r), b: total(.b), est: any(.[]; .est)};
      traffic("now") as $hosts
    | [$rows[] | select(.k == "cache")] as $cache
    | [$rows[] | select(.k == "threats")] as $threats
    | ($cache | total(.n)) as $asked
    | {ok: (($failed[0] | length) == 0), failed: $failed[0], notes: $notes[0],
       reason: "no answer for \($failed[0] | join(", "))",
       web: $web, hosts: $hosts, totals: ($hosts | sums),
       cache: (if $asked > 0 then ($cache
         | map(select(.cacheStatus | IN("hit", "stale", "updating", "revalidated"))) | total(.n)) / $asked * 100
         else null end),
       threats: (if ($threats | length) > 0 then {n: ($threats | total(.n)),
         more: any($threats[]; .more), est: any($threats[]; .est)} else null end),
       countries: ([$rows[] | select(.k == "countries")] | total(.n) as $all | group_by(.clientCountryName)
         | map({c: .[0].clientCountryName, n: total(.n), p: (total(.n) / $all * 100)}) | sort_by(-.n)[0:3]),
       pages: ([$rows[] | select(.k == "pages")
           | select(.clientRequestPath | ascii_downcase
             | test("\\.(css|js|mjs|map|json|xml|txt|ico|png|jpe?g|gif|svg|webp|avif|woff2?|ttf|otf|eot|mp4|webm|mp3|pdf|zip|gz|webmanifest|wasm)$|^/(api|graphql|trpc|_next|_nuxt|cdn-cgi|static|assets|\\.well-known)(/|$)") | not)]
         | group_by([host, .clientRequestPath])
         | map({p: ((.[0] | host) + .[0].clientRequestPath), n: total(.n)}) | sort_by(-.n)[0:5]),
       day: (if any($rows[]; .tag == "day") and (any($rows[]; .k == "broken") | not)
           and (($failed[0] | length) == 0) then traffic("day") | sums else null end)}
  ' >"$TMP/cf.json" || cf_failed 'unexpected answer'
}

# --- Problems ----------------------------------------------------------------

# Each problem: id, the sources it depends on, rank, colour level and text.
find_problems() {
  jq -n --slurpfile apps "$TMP/apps.json" --slurpfile cf "$TMP/cf.json" --slurpfile lin "$TMP/linux.json" \
    --slurpfile st "$TMP/state.json" --arg mode "$MODE" --argjson start "$START" \
    --argjson max "$MAX_5XX_ERRORS" --argjson disk "$MAX_DISK_PERCENT" \
    --argjson mem "$((MIN_FREE_MEMORY_MB * 1024 * 1024))" "$JQ_LIB"'
    $st[0] as $s
    # After a Dokploy outage, look back to the last time it answered.
    | ([([$s.dokploy_seen // $start, $start] | min), $start - 86400] | max) as $since
    | [
      ($apps[0][] | select(.state | IN("down", "restarting", "unhealthy"))
        | {id: "app:\(.key)", name, needs, level: "red",
           rank: (if .state == "unhealthy" then 1 else 2 end),
           text: ("*\(.name | safe(40))* "
             + {down: "is down", restarting: "keeps restarting", unhealthy: "is unhealthy"}[.state]
             + (if .parts > 1 then " (\(.bad) of \(.parts) parts)" else "" end))}),
      ($apps[0][] | select(.state == "partly")
        # The lowest rank, so the hourly check posts again when it gets worse.
        | {id: "app:\(.key)", name, needs, level: "yellow", rank: 0,
           text: "*\(.name | safe(40))* is only partly up (\(.run) of \(.want))"}),
      ($apps[0][] | select(.deploys != null) | . as $a | .deploys
        | (.last.status == "error" and
           (.last.at >= $since or $s.open["deploy:\($a.key)"] != null)) as $open
        | select(if $mode == "check" then $open else .failed > 0 end)
        | {id: "deploy:\($a.key)", name: $a.name, needs: ["docker", "dokploy"], level: "red", rank: 1,
           text: ("*\($a.name | safe(40))*: "
             + if $mode == "check" then "the last deploy failed"
               else plural(.failed; "deploy"; "deploys") + " failed"
                 + (if .last.status == "done" then ", a later one worked" else "" end) end)}),
      (($cf[0].hosts // [])[] | select(.e > $max)
        | {id: "web:\(.h)", name: .h, needs: ["cloudflare"], level: "yellow", rank: 1,
           text: "*\(.h | safe(60))* had \(.e | fnum) server errors (5xx)"}),
      ($lin[0].disks[] | select(.pct > $disk)
        | {id: "disk:\(.mount)", name: .mount, needs: [], level: "yellow", rank: 1,
           text: "Disk \(.mount | safe(40)) is \(.pct)% full"}),
      ($lin[0].mem | select(.avail < $mem)
        | {id: "memory", name: "memory", needs: [], level: "yellow", rank: 1,
           text: "Only \(.avail | fbytes) of memory is available"})
    ] | sort_by(.level)' >"$TMP/problems.json" || die 'could not work out the problems.'
}

# --- Full report -------------------------------------------------------------

render_full() {
  jq -n --slurpfile apps "$TMP/apps.json" --slurpfile cf "$TMP/cf.json" --slurpfile lin "$TMP/linux.json" \
    --slurpfile problems "$TMP/problems.json" --slurpfile docker "$TMP/docker.json" \
    --slurpfile dokploy "$TMP/dokploy.json" --slurpfile st "$TMP/state.json" \
    --argjson until "$END" --argjson hours "$HOURS" --argjson daily "$DAILY" \
    --argjson old_end "$OLD_END" --argjson max_disk "$MAX_DISK_PERCENT" \
    --arg name "$REPORT_NAME" --arg date "$DATE_TEXT" --arg time "$END_TEXT" --arg range "$RANGE_TEXT" \
    --arg dbtn "$DOKPLOY_BUTTON_URL" --arg cbtn "$CLOUDFLARE_BUTTON_URL" "$JQ_LIB"'
    $cf[0] as $c | $lin[0] as $l | $docker[0] as $d | $dokploy[0] as $k | $apps[0] as $a
    | ($st[0].blocks[$old_end | tostring] // null
       | if . != null and .hours == $hours then . else null end) as $old
    | (if $old.complete and $c.ok then $old else null end) as $oldweb
    | ([$oldweb.hosts // {} | to_entries[] | {(.key): .value}] | add // {}) as $oldhosts
    # Visits from different sources cannot be compared.
    | ($oldweb != null and all($c.hosts[]; $oldhosts[.h] == null or $oldhosts[.h].src == .src)) as $samesrc
    | def about: if .est then "~" else "" end;

    [(if $c.ok then empty else "Cloudflare data is \(if $c.hosts then "incomplete" else "missing" end): \($c.reason | safe(200))" end),
     (if $d.ok then empty else "Docker data is missing: \($d.reason)" end),
     (if ($d.unread // 0) > 0 then "Docker data is \($d.unread | unread)" else empty end),
     (if $k.ok then empty else "Dokploy data is missing: \($k.reason)" end),
     (if $k.partial then "Dokploy did not list every app or domain" else empty end)] as $gaps
    | ($problems[0] | map((if .level == "red" then "🔴 " else "🟡 " end) + .text)) as $bad
    | (if any($problems[0][]; .level == "red") then "red"
       elif ($bad | length) + ($gaps | length) > 0 then "yellow" else "green" end) as $level
    | (if ($bad | length) > 0 then "\(plural($bad | length; "problem needs"; "problems need")) attention"
       elif ($gaps | length) > 0 then "No problems found, but some data is missing"
       else "Everything is fine" end) as $words

    | [{type: "header", text: {type: "plain_text", text: ($name | clean(100)), emoji: false}},
       ("\($date), \($time)\nLast \(if $hours == 1 then "hour" else "\($hours) hours" end), \($range)\n"
         + {red: "🔴", yellow: "🟡", green: "🟢"}[$level] + " *\($words)*" | md)]

    + (if ($bad | length) + ($gaps | length) > 0 then
        ["*Problems*"] + $bad[0:40]
        + (if ($bad | length) > 40 then ["…and \(($bad | length) - 40) more"] else [] end)
        + ($gaps | map("⚠️ " + .)) | text else [] end)

    + (if $c.skipped then [] else [{type: "divider"}] end)
    + (if $c.skipped then [] elif ($c.hosts // null) == null then ["*Cloudflare*\nNo data: \($c.reason | safe(200))" | md] else
        ([$c.hosts[].src] | unique) as $src
        | ($c.hosts | sort_by([-.v, -.r, .h])) as $sites
        | ([$sites[].v] | max // 0) as $top
        | [(["*Cloudflare*",
            "Visits *\($c.totals | about)\($c.totals.v | fnum)*\(if $samesrc then change($c.totals.v; $oldweb.totals.v) else "" end)",
            "Requests *\($c.totals | about)\($c.totals.r | fnum)*\(change($c.totals.r; $oldweb.totals.r))",
            "Data *\($c.totals | about)\($c.totals.b | fbytes)*\(change($c.totals.b; $oldweb.totals.b))"]
            + (if $daily == 1 then
                (if $c.day then ["Last 24 hours: \($c.day | about)\($c.day.v | fnum) visits, \($c.day | about)\($c.day.r | fnum) requests, \($c.day | about)\($c.day.b | fbytes)"]
                 else ["Last 24 hours: not available"] end) else [] end)
            | join("\n") | md)]
        + (if ($sites | length) == 0 then ["No website had traffic." | md] else
            ($sites[0:10] | map((bar(if $top > 0 then .v / $top else 0 end)) + " "
              + (about + (.v | fnum) | lpad(6)) + " " + (.h | clean(18) | rpad(18) | esc)
              + (if $oldhosts[.h].src == .src then change(.v; $oldhosts[.h].v) else "" end)
              + (if .e > 0 then "  \(.e | fnum) err" else "" end)
              | sub(" +$"; ""))) as $rows
            | (["*Visits per website*" | md] + ($rows | code))
            + ([(if ($sites | length) > 10 then ($sites[10:]
                  | "\(plural(length; "other website"; "other websites")): \(map(.v) | add | fnum) visits, \(map(.e) | add | fnum) errors") else empty end),
                (if all($sites[]; .e == 0) then "No 5xx errors" else "err = 5xx errors" end),
                (if $src == ["web"] then "Visits from Web Analytics" elif $src == ["edge"] then "Visits from edge traffic"
                 else "Visits from Web Analytics where it is on" end)]
              | [{type: "context", elements: [{type: "mrkdwn", text: join(" · "), verbatim: true}]}]) end)
        + ([(if $c.cache != null then "Cache hit rate *\($c.cache | round)%*\(points($c.cache; $oldweb.cache))" else empty end),
            (if $c.threats then "Threats blocked *\($c.threats | about)\($c.threats.n | fnum)\(if $c.threats.more then "+" else "" end)*\(change($c.threats.n; $oldweb.threats))" else empty end),
            (if ($c.countries | length) > 0 then "Top countries: " + ($c.countries | map("\(.c | safe(20)) \(.p | round)%") | join(", ")) else empty end)]
            | if length > 0 then [join("\n") | md] else [] end)
        + (if ($c.pages | length) > 0 then ["*Top pages*" | md]
            + ($c.pages | map((.n | fnum | lpad(6)) + " " + (.p | safe(48))) | code) else [] end)
        + (if ($c.notes | length) > 0 then [{type: "context", elements: [{type: "mrkdwn", verbatim: true,
            text: ("Not available: " + ($c.notes | map(safe(120)) | join("; ")) | .[0:1500])}]}] else [] end)
      end)

    + [{type: "divider"}]
    + (["*Apps*" + (if $k.ok and $k.skipped != true then " (deploys: ok/failed)" else "" end)]
      + (if ($a | length) == 0 then [if $d.ok then "No apps found." else "No data." end] else
          # Problems sort first, so cutting the end only drops healthy apps.
          ([$a[] | select(.state | IN("down", "restarting", "unhealthy", "partly"))] | length) as $n
          | ([40, $n] | max) as $show
          | ($a[0:$show] | map({down: "🔴", restarting: "🔴", unhealthy: "🔴", partly: "🟡", starting: "🟡",
                ok: "🟢", stopped: "⚪", unknown: "⚪"}[.state]
              + " *\(.name | safe(32))*"
              + (if .state == "ok" then "" elif .state == "partly" then " \(.run) of \(.want) up" else " " + {down: "down", restarting: "restarting", unhealthy: "unhealthy",
                  starting: "starting", stopped: "stopped", unknown: "status unknown"}[.state] end)
              + ([(if .mem != null then .mem | fbytes else empty end),
                  (if .deploys then (if .deploys.more then "+" else "" end) as $p
                    | "deploys \(.deploys.ok)\($p)/\(.deploys.failed)\($p)" else empty end),
                  (if .restarts != null and .state != "stopped" then
                    "\(.restarts)\(if .more_restarts then "+" else "" end) \(if .restarts == 1 then "restart" else "restarts" end)"
                   else empty end)] | map(" · " + .) | join(""))))
            + (if ($a | length) > $show then ["…and \(($a | length) - $show) more without problems"] else [] end)
        end) | text)

    + [{type: "divider"}, ("*Server*" | md)]
    + ((($l.mem.total - $l.mem.avail) / $l.mem.total * 100) as $m
      | ([["Memory", $m, "\($l.mem.total - $l.mem.avail | fbytes) of \($l.mem.total | fbytes)", points($m; $old.server.mem)]]
         + ($l.disks | to_entries | map(select(.key == 0 or .value.pct > $max_disk) | .value
            | [(if .mount == "/" then "Disk" else .mount | clean(6) end), .pct, "\(.used | fbytes) of \(.total | fbytes)",
               (if .mount == "/" then points(.pct; $old.server.disk) else "" end)]))
         | map((.[0] | rpad(6)) + " " + bar(.[1] / 100) + " " + ("\(.[1] | round)%" | lpad(4)) + .[3] + "\n       " + .[2] | esc)
         | code)
      + [["Swap: " + (if $l.swap.total > 0 then "\($l.swap.used | fbytes) of \($l.swap.total | fbytes)" else "none" end),
          "Load: \($l.load | join(", ")) on \(plural($l.cores; "core"; "cores"))",
          "Uptime: " + ($l.uptime | if . >= 86400 then "\(plural(. / 86400 | floor; "day"; "days")) \(. % 86400 / 3600 | floor) h"
            else "\(. / 3600 | floor) h \(. % 3600 / 60 | floor) min" end)] | join("\n") | md])

    | message({red: "#d92d20", yellow: "#f5a623", green: "#2eb67d"}[$level];
        "\($name | clean(100)): \($words) (\($date), \($time))"; .; buttons($dbtn; $cbtn))
  ' >"$TMP/message.json" || die 'could not build the full report.'
}

save_full() {
  jq -n --slurpfile st "$TMP/state.json" --slurpfile cf "$TMP/cf.json" --slurpfile lin "$TMP/linux.json" \
    --slurpfile apps "$TMP/apps.json" --slurpfile hosts "$TMP/hosts.json" --slurpfile r "$TMP/restarts.json" \
    --slurpfile k "$TMP/dokploy.json" --argjson until "$END" --argjson hours "$HOURS" --argjson keep "$KEEP_BLOCKS" '
    $st[0] as $s | $cf[0] as $c | $lin[0] as $l | ($until | tostring) as $id
    | {version: 1,
       hosts: (if ($hosts[0] | length) > 0 then $hosts[0] else $s.hosts // [] end),
       names: (if $k[0].ok then [$k[0].apps[] | {(.key): .name}] | add // {} else $s.names // {} end),
       web: ($c.web // $s.web // {}),
       blocks: (($s.blocks // {}) + {($id): {
         hours: $hours, complete: ($c.ok == true and $c.skipped != true),
         totals: ($c.totals // null | if . then {v, r, b} else null end),
         hosts: ([($c.hosts // [])[] | {(.h): {v, src}}] | add // {}),
         cache: ($c.cache // null), threats: ($c.threats.n // null),
         server: {mem: (($l.mem.total - $l.mem.avail) / $l.mem.total * 100), disk: $l.disks[0].pct}}}
         | with_entries(select((.key | tonumber) > $until - $keep))),
       # A second run for the same period must not move the starting point.
       counts: (({($id): $r[0]} + ($s.counts // {}))
         | with_entries(select((.key | tonumber) > $until - $keep)))}
  ' >"$TMP/newstate.json" || die 'could not build the new saved numbers.'
}

# --- Hourly check ------------------------------------------------------------

compare_check() {
  jq -n --slurpfile st "$TMP/state.json" --slurpfile now "$TMP/problems.json" --slurpfile apps "$TMP/apps.json" \
    --slurpfile cf "$TMP/cf.json" --slurpfile d "$TMP/docker.json" --slurpfile k "$TMP/dokploy.json" \
    --slurpfile lin "$TMP/linux.json" --slurpfile hosts "$TMP/hosts.json" --slurpfile r "$TMP/restarts.json" \
    --argjson until "$END" --argjson hours "$HOURS" --argjson remind "$REMIND_AFTER" "$JQ_LIB"'
    $st[0] as $s
    | {cloudflare: $cf[0], docker: $d[0], dokploy: $k[0]} as $src
    | {cloudflare: "Cloudflare", docker: "Docker", dokploy: "Dokploy"} as $title
    # Running the same hour twice must not count a failure twice.
    | (if $s.last_end == $until then $s.fails_before // {} else $s.fails // {} end) as $before
    | ($src | with_entries(.value = (if .value | complete then 0 else ($before[.key] // 0) + 1 end))) as $fails
    | ($now[0] + [$fails | to_entries[] | select(.value >= 2) | .key as $n
        | {id: "source:\($n)", name: $title[$n], needs: [], level: "yellow", rank: 1,
           text: ("*\($title[$n])* " + if $src[$n].ok then "data is \($src[$n].unread | unread)"
             else "is not answering: \($src[$n].reason | safe(200))" end)}]) as $cur
    | ($s.open // {}) as $open
    | [$cur[] | . as $p | $open[.id] as $o
        | .kind = (if $o == null or .rank > $o.rank then "new"
            elif $until - $o.posted >= $remind then "still" else "quiet" end)
        | .first = ($o.first // $until)
        | .posted = (if .kind == "quiet" then $o.posted else $until end)
        | .rank = ([.rank, $o.rank // 0] | max)] as $list
    | [$cur[].id] as $ids
    | [$open | to_entries[] | select(.key as $i | $ids | index($i) | not)
        | .key as $id | .value as $o
        | ($id | split(":")[0]) as $type | ($id | sub("^[^:]*:?"; "")) as $what
        | ([$apps[0][] | select(.key == $what)][0]) as $app
        | {id: $id, old: $o,
           # Someone removed the settings of its source: forget it quietly.
           drop: any(($o.needs + if $type == "source" then [$what] else [] end)[]; $src[.].skipped == true),
           keep: (any($o.needs[]; $src[.].ok != true)
             or ($type == "source" and ($src[$what] | complete | not))
             or ($type == "app" and ($app.state | IN("starting", "unknown")))),
           text: ("*\($o.name | safe(60))* " + (
             if $type == "app" then (if $app == null then "was removed" elif $app.state == "stopped"
               then "was stopped on purpose" else "is running again" end)
             elif $type == "deploy" then (if $app.deploys.last.status == "done" then "deployed fine again"
               else "has no failed deploy any more" end)
             elif $type == "web" then "is back to normal, with \([($cf[0].hosts // [])[] | select(.h == $what) | .e][0] // 0) server errors (5xx) in the last \(if $hours == 1 then "hour" else "\($hours) hours" end)"
             elif $type == "source" then "is answering again" else "" end)
             | if $type == "disk" then "Disk \($what | safe(40)) is back to \([$lin[0].disks[] | select(.mount == $what) | .pct][0] // "?")%"
               elif $type == "memory" then "Memory is fine again, with \($lin[0].mem.avail | fbytes) available" else . end)}] as $gone
    | {new: [$list[] | select(.kind == "new")], still: [$list[] | select(.kind == "still")],
       fixed: [$gone[] | select((.keep or .drop) | not)],
       quiet: (([$list[] | select(.kind == "quiet")] | length) + ([$gone[] | select(.keep and (.drop | not))] | length)),
       state: {version: 1, last_end: $until, fails: $fails, fails_before: $before,
         hosts: (if ($hosts[0] | length) > 0 then $hosts[0] else $s.hosts // [] end),
         names: (if $k[0].ok then [$k[0].apps[] | {(.key): .name}] | add // {} else $s.names // {} end),
         dokploy_seen: (if $k[0].ok then $until else $s.dokploy_seen end),
         counts: (({($until | tostring): $r[0]} + ($s.counts // {}))
           | with_entries(select((.key | tonumber) > $until - 90000))),
         open: (([$list[] | {(.id): {name, needs, rank, first, posted}}]
           + [$gone[] | select(.keep and (.drop | not)) | {(.id): .old}]) | add // {})}}
  ' >"$TMP/check.json" || die 'could not compare with the last check.'
  jq '.state' "$TMP/check.json" >"$TMP/newstate.json"
}

render_check() {
  jq --argjson until "$END" --argjson hours "$HOURS" --arg name "$REPORT_NAME" --arg date "$DATE_TEXT" --arg time "$END_TEXT" \
    --arg range "$RANGE_TEXT" --arg dbtn "$DOKPLOY_BUTTON_URL" --arg cbtn "$CLOUDFLARE_BUTTON_URL" "$JQ_LIB"'
    (.new + .still) as $bad
    | def dot: if .level == "red" then "🔴 " else "🟡 " end;
    (if any($bad[]; .level == "red") then "#d92d20" elif ($bad | length) > 0 then "#f5a623" else "#2eb67d" end) as $color
    | ([(if (.new | length) > 0 then plural(.new | length; "new problem"; "new problems") else empty end),
        (if (.still | length) > 0 then "\(.still | length) still open" else empty end),
        (if (.fixed | length) > 0 then "\(.fixed | length) fixed" else empty end)] | join(", ")) as $words
    | [{type: "header", text: {type: "plain_text", text: ($name | clean(100)), emoji: false}},
       ("\($date), \($time)\nLast \(if $hours == 1 then "hour" else "\($hours) hours" end), \($range)\n*\($words)*" | md)]
    + (if (.new | length) > 0 then ["*New*"] + (.new[0:40] | map(dot + .text)) | text else [] end)
    + (if (.still | length) > 0 then ["*Still not fixed*"]
        + (.still[0:40] | map(dot + .text + " (for \(plural(($until - .first) / 3600 | round; "hour"; "hours")))")) | text else [] end)
    + (if (.fixed | length) > 0 then ["*Fixed*"] + (.fixed[0:40] | map("🟢 " + .text)) | text else [] end)
    + (if .quiet > 0 then [{type: "context", elements: [{type: "mrkdwn", verbatim: true,
        text: "\(plural(.quiet; "older problem is"; "older problems are")) still open"}]}] else [] end)
    | message($color; "\($name | clean(100)): \($words) (\($date), \($time))"; .; buttons($dbtn; $cbtn))
  ' "$TMP/check.json" >"$TMP/message.json" || die 'could not build the check message.'
}

# --- Test message ------------------------------------------------------------

# A quick look at each source. Reads and writes no saved numbers.
probe_sources() {
  local code zone cf='' dokploy='' docker='' server='' sites=0
  CF_STARTED=$SECONDS

  if [[ -z $CF_API_TOKEN ]]; then
    cf=skipped
  elif ! cf_list "$TMP/zones.nd" zones 50; then
    cf=$(explain "$CF_CODE")
  else
    zone=$(jq -r 'select(.status == "active") | .id | select(test("^[a-f0-9]+$"))' "$TMP/zones.nd" 2>/dev/null)
    if [[ -z $zone ]]; then
      cf='the token cannot read any website'
    else
      sites=$(wc -l <<<"$zone")
      # Listing websites and reading traffic are separate permissions.
      jq -n --arg z "${zone%%$'\n'*}" '{zone: $z}' >"$TMP/vars.json"
      graphql "$TMP/limits.json" zones "$Q_LIMITS" "$TMP/vars.json" ||
        cf='lists websites, but refuses the traffic numbers'
    fi
  fi

  if [[ -z $DOKPLOY_API_KEY ]]; then
    dokploy=skipped
  else
    code=$(dokploy "$TMP/deploys.raw" deployment.allCentralized)
    if [[ $code != 200 ]] || ! jq -e 'type == "array"' "$TMP/deploys.raw" >/dev/null 2>&1; then
      dokploy=$(explain "$code")
    fi
    rm -f -- "$TMP/deploys.raw"
  fi

  collect_docker
  docker=$(jq -r "$JQ_LIB"' if .ok != true then .reason elif .unread > 0 then .unread | unread else "" end' "$TMP/docker.json")
  (collect_linux) 2>/dev/null || server='could not read memory and disk numbers'

  jq -n --arg cf "$cf" --arg docker "$docker" --arg dokploy "$dokploy" --arg server "$server" \
    --argjson sites "$sites" "$JQ_LIB"'
    [{n: "Cloudflare", e: $cf, i: " (\(plural($sites; "website"; "websites")))"},
     {n: "Docker", e: $docker, i: ""}, {n: "Dokploy", e: $dokploy, i: ""},
     {n: "Server", e: $server, i: ""}]' >"$TMP/sources.json"
}

render_test() { # NOTE
  jq --arg note "$1" --arg name "$REPORT_NAME" --arg next "$NEXT_TEXT" --arg zone "$TIMEZONE" "$JQ_LIB"'
    (["✅ *\($name | safe(100)) is connected*"]
      + map(if .e == "skipped" then "⚪ \(.n) is not set up" elif .e == "" then "🟢 \(.n) answered\(.i)" elif .e | startswith("incomplete") then "🟡 \(.n) data is \(.e | safe(100))"
          else "🔴 \(.n) did not answer: \(.e | safe(100))" end)
      + ["Next report: \($next) (\($zone))"]
      + (if $note != "" then [$note] else [] end) | join("\n") | md) as $block
    | message(if all(.[]; .e | IN("", "skipped")) then "#2eb67d" else "#f5a623" end;
        "✅ \($name | clean(100)) is connected"; [$block]; [])
  ' "$TMP/sources.json" >"$TMP/message.json" || die 'could not build the test message.'
}

run_test() {
  local result=0 note=''
  probe_sources
  if [[ -n $SLACK_ALERT_WEBHOOK_URL && $SLACK_ALERT_WEBHOOK_URL != "$SLACK_WEBHOOK_URL" ]]; then
    note='Full reports come to this channel.'
  fi
  test_webhook SLACK_WEBHOOK_URL "$note" || result=1
  if [[ -n $note ]]; then
    test_webhook SLACK_ALERT_WEBHOOK_URL 'Problems come to this channel.' || result=1
  fi
  return "$result"
}

test_webhook() { # SETTING NOTE
  render_test "$2"
  if ((DRY_RUN)); then
    jq . "$TMP/message.json"
  elif (send "${!1}"); then
    log "test message sent with $1."
  else
    log "the test message did not get through with $1."
    return 1
  fi
}

# --- State and Slack ---------------------------------------------------------

load_state() {
  printf '{}' >"$TMP/state.json"
  [[ -s $STATE_FILE ]] || return 0
  if jq -e 'type == "object" and .version == 1' "$STATE_FILE" >/dev/null 2>&1; then
    cp -- "$STATE_FILE" "$TMP/state.json"
  else
    log "$STATE_FILE is damaged. Starting without earlier numbers."
    ((DRY_RUN)) || mv -- "$STATE_FILE" "$STATE_FILE.bad"
  fi
}

save_state() {
  local new="$STATE_FILE.new"
  if ! { cp -- "$TMP/newstate.json" "$new" && chmod 600 -- "$new" && mv -- "$new" "$STATE_FILE"; }; then
    die "could not save $STATE_FILE."
  fi
}

send() { # WEBHOOK
  local try code reason
  jq -e '(.attachments[0].blocks | length) <= 50
    and all(.attachments[0].blocks[].text.text? // ""; length <= 3000)' "$TMP/message.json" >/dev/null ||
    die 'the message is over the Slack size limits.'
  for try in 1 2 3; do
    code=$(http "$TMP/slack.txt" "$1" '' "$TMP/message.json")
    [[ $code == 200 ]] && return 0
    # Slack answers with a short code such as invalid_payload. Keep only that.
    reason=$(head -c 40 -- "$TMP/slack.txt" 2>/dev/null | tr -cd 'a-z_')
    log "Slack did not accept the message, try $try of 3: $(explain "$code") $reason"
    ((try < 3)) && sleep $((try * 10))
  done
  die 'the message could not be sent to Slack.'
}

# --- Main --------------------------------------------------------------------

main() {
  local arg print='' webhook
  for arg in "$@"; do
    case $arg in
      --full) MODE=full ;;
      --check) MODE=check ;;
      --test) MODE='test' ;;
      --dry-run) DRY_RUN=1 ;;
      --missing | --skipped | --schedule) print=$arg ;;
      -h | --help)
        sed -n '3,9s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
        exit 0
        ;;
      *) die 'unknown option. Use --full, --check, --test, --dry-run or --help.' ;;
    esac
  done

  ((EUID == 0)) || die 'run this as root.'
  load_env
  case $print in
    --missing) print_empty SLACK_WEBHOOK_URL ;;
    --skipped) print_empty CF_API_TOKEN DOKPLOY_API_KEY ;;
    --schedule) print_schedule ;;
  esac
  [[ -z $print ]] || exit 0
  for arg in curl jq flock timeout docker; do
    command -v "$arg" >/dev/null || {
      [[ $arg == docker ]] && continue # reported as a missing source instead
      die "$arg is not installed."
    }
  done
  [[ -n $SLACK_WEBHOOK_URL || $DRY_RUN == 1 ]] || die "SLACK_WEBHOOK_URL is required. Set it in $ENV_FILE."
  [[ $NOW =~ ^[0-9]+$ ]] || die 'the clock gave no usable time.'

  # The period is fixed before waiting for the lock, so a late run still covers
  # exactly the hours it was meant for.
  STATE_FILE=$STATE_DIR/state.json
  [[ $MODE == check ]] && STATE_FILE=$STATE_DIR/check-state.json
  find_period
  ((END > 0 && NEXT > 0)) || die 'could not work out the report times.'
  DATE_TEXT=$(in_zone "$END" '%a %-d %b %Y')
  END_TEXT=$(in_zone "$END" '%-I:%M %p')
  RANGE_TEXT="$(in_zone "$START" '%-I:%M %p') to $END_TEXT"
  NEXT_TEXT=$(in_zone "$NEXT" '%a %-d %b, %-I:%M %p')
  DAILY=0
  if [[ $MODE == full && $(in_zone "$END" %-H) == "$DAILY_TOTAL_HOUR" ]] && ((HOURS != 24)); then
    DAILY=1
  fi

  trap cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  if [[ ! -d $STATE_DIR ]]; then
    install -d -m 700 -- "$STATE_DIR" || die "could not create $STATE_DIR."
  fi
  exec 9>"$STATE_DIR/lock" || die 'could not open the lock file.'
  flock -n 9 || log 'another run is busy, waiting for it.'
  flock -w "$LOCK_WAIT" 9 || die 'another run did not finish in time.'
  TMP=$(mktemp -d) || die 'could not create a temp folder.'

  if [[ $MODE == test ]]; then
    run_test
    return
  fi

  load_state
  collect_linux
  collect_docker
  collect_dokploy
  find_missing_apps
  build_apps
  collect_cloudflare
  find_problems

  if [[ $MODE == full ]]; then
    render_full
    save_full
    webhook=$SLACK_WEBHOOK_URL
  else
    compare_check
    webhook=${SLACK_ALERT_WEBHOOK_URL:-$SLACK_WEBHOOK_URL}
    if jq -e '(.new + .still + .fixed) | length == 0' "$TMP/check.json" >/dev/null; then
      log 'check done, nothing to post.'
      ((DRY_RUN)) || save_state
      return 0
    fi
    render_check
  fi

  if ((DRY_RUN)); then
    jq . "$TMP/message.json"
    return 0
  fi
  send "$webhook"
  save_state
  log "$MODE message sent to Slack."
}

main "$@"
