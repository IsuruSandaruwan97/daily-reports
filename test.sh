#!/usr/bin/env bash
#
# Tests report.sh with made-up data. Never touches the network, Docker or your
# real settings, and does not need real root. Needs bash, jq, flock and unshare.
#
#   bash test.sh                run every test
#   bash test.sh --keep DIR     also write the message JSON files to DIR
#
# shellcheck disable=SC2016 # single quotes here hold jq programs
set -uo pipefail
export LC_ALL=C.UTF-8
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
readonly HERE

# report.sh insists on root. A user namespace gives a pretend root.
if ((EUID != 0)); then
  exec unshare -r -- bash "${BASH_SOURCE[0]}" "$@"
fi

KEEP=''
if [[ ${1:-} == --keep ]]; then
  KEEP=${2:?--keep needs a folder}
  mkdir -p -- "$KEEP"
fi
ROOT=$(mktemp -d)
trap 'rm -rf -- "$ROOT"' EXIT

# 30 December 2026, 9 PM UTC
readonly T21=1798664400
readonly HOUR=3600

# --- Fake commands -----------------------------------------------------------

mkdir -p "$ROOT/bin"
cat >"$ROOT/bin/sleep" <<'E'
#!/usr/bin/env bash
echo "$1" >>"$FAKE/sleeps"
E
cat >"$ROOT/bin/df" <<'E'
#!/usr/bin/env bash
pct=$(jq .disk "$FAKE/world.json")
echo 'Filesystem 1-blocks Used Available Capacity Mounted on'
echo "/dev/vda1 200000000000 $((pct * 2000000000)) $(((100 - pct) * 2000000000)) $pct% /"
echo '/dev/vda15 100000000 6000000 94000000 6% /boot/efi'
E
cat >"$ROOT/bin/docker" <<'E'
#!/usr/bin/env bash
echo "$*" >>"$FAKE/docker_calls"
[[ $(jq -r '.docker_down // false' "$FAKE/world.json") == true ]] && exit 1
w() { jq "$@" "$FAKE/world.json"; }
case "$1 ${2:-}" in
  'ps -aq')
    # A container marked gone is in the first list only.
    w -r --arg again "$(grep -c '^ps -aq' "$FAKE/docker_calls")" \
      '.containers[] | select(.gone != true or $again == "1") | .id' ;;
  'inspect --type')
    [[ $3 == container ]] || { w -c '.tasks[]?'; exit; }
    # Like the real one: Health is only there with a health check, and a template
    # that asks for a missing field fails for that container.
    w -r --arg format "$5" '
      def field($p): reduce ($p | split(".")[1:][]) as $x (.;
        if type == "object" and has($x) then .[$x] else error("map has no entry for key \($x)") end);
      .containers[] | select(.gone != true)
      | (if .broken then {} else {Id: .id, Name: .name, Created: .created, RestartCount: .restarts,
          State: ({Status: .state, ExitCode: .exit, Error: .error, FinishedAt: (.finished // "0001-01-01T00:00:00Z")}
            + (if .health then {Health: {Status: .health, FailingStreak: 0, Log: []}} else {} end)),
          HostConfig: {RestartPolicy: {Name: .policy}}, Config: {Env: ["MODE=never-read"], Labels: .labels}} end) as $c
      | try ($format
          | gsub("\\{\\{if (?<p>[^}]+)\\}\\}(?<a>.*?)\\{\\{else\\}\\}(?<b>.*?)\\{\\{end\\}\\}";
              . as $m | if ($c | field($m.p)) then $m.a else $m.b end)
          | gsub("\\{\\{json (?<p>[^}]+)\\}\\}"; .p as $p | $c | field($p) | tojson))
        catch "template parsing error: \(.)"' >"$FAKE/inspect.$$"
    grep -v '^template parsing error' "$FAKE/inspect.$$"
    ! grep '^template parsing error' "$FAKE/inspect.$$" >&2 ;;
  'stats --no-stream') w -c '.containers[] | select(.state == "running") | {id, mem: "\(.mem)MiB / 8GiB"}' ;;
  'info --format') echo true ;;
  'service ls')
    if [[ $3 == -q ]]; then w -r '.services[].id'; else w -c '.services[] | {name, replicas: "\(.run)/\(.want)"}'; fi ;;
  'service inspect') w -c '.services[] | {id, name, labels, mode: {Replicated: {Replicas: .want}}, update}' ;;
  'service ps') w -r '.tasks // [] | to_entries[] | "task\(.key)"' ;;
  *) echo "unexpected docker command: $*" >>"$FAKE/bad_calls"; exit 1 ;;
esac
E
cat >"$ROOT/bin/curl" <<'E'
#!/usr/bin/env bash
echo "$*" >>"$FAKE/curl_args"
out='' url='' header='' body=''
while (($#)); do [[ $1 == --output ]] && out=$2; shift; done
while IFS= read -r line; do
  [[ $line =~ ^url\ =\ \"(.*)\"$ ]] && url=${BASH_REMATCH[1]}
  [[ $line =~ ^header\ =\ \"(.*)\"$ && ${BASH_REMATCH[1]} != Content-Type* ]] && header=${BASH_REMATCH[1]}
  [[ $line =~ ^data-binary\ =\ \"@(.*)\"$ ]] && body=${BASH_REMATCH[1]}
done
echo "$url" >>"$FAKE/urls"
w() { jq "$@" "$FAKE/world.json" >"$out"; }
page='{success: true, result: ., result_info: {page: 1, total_pages: 1}}'
code=200
case $url in
  https://hooks.slack.com/*)
    code=$(head -n 1 "$FAKE/slack_codes" 2>/dev/null); sed -i 1d "$FAKE/slack_codes" 2>/dev/null
    code=${code:-200}
    [[ $code == 200 ]] && { cp "$body" "$FAKE/sent.json"; echo "$url" >>"$FAKE/sent_to"; printf ok >"$out"; } || printf 'invalid_payload' >"$out"
    ;;
  https://api.cloudflare.com/*)
    cf=$(jq -r '.cf // "up"' "$FAKE/world.json")
    [[ $header == 'Authorization: Bearer cf-fake-token' ]] || cf=403
    if [[ $cf == down ]]; then printf 000; exit 28; fi
    if [[ $cf != up ]]; then printf '{}' >"$out"; printf '%s' "$cf"; exit 0; fi
    case $url in
      */zones\?*) w '[{id: "aa11", name: "example.com", status: "active", account: {id: "cc33"}}] | '"$page" ;;
      */dns_records\?*) w '.dns | '"$page" ;;
      */site_info/list\?*) w '(if .rum then [{site_tag: "dd44"}] else [] end) | '"$page" ;;
      */graphql)
        jq --slurpfile b "$body" '
          . as $w | $b[0].query as $q | $b[0].variables as $v
          | (($v.all // $v.err // $v.rum // $v.fw // $v.pages // {}) | (.clientRequestHTTPHost_in // .requestHost_in // [])) as $in
          | (if $v.all then (($v.all.datetime_lt | fromdate) - ($v.all.datetime_geq | fromdate)) / 10800 else 1 end) as $f
          | [$w.sites[] | select(.h | IN($in[]))] as $s
          | def rows(f): [$s[] | f];
          {errors: null, data: {viewer: (
            if $q | contains("settings") then {zones: [{settings: {
              httpRequestsAdaptiveGroups: {enabled: true, maxDuration: ($w.max // 86400), maxPageSize: 10000, notOlderThan: 2678400},
              firewallEventsAdaptive: {enabled: true, maxDuration: 86400, maxPageSize: 10000, notOlderThan: 2678400}}}]}
            elif $q | contains("rum:") then {accounts: [{rum: rows(select(.web != null) | {avg: {sampleInterval: 1}, sum: {visits: .web}, dimensions: {requestHost: .h}})}]}
            else {zones: [({}
              + (if $q | contains("hosts:") then {hosts: rows({count: (.r * $f | round), avg: {sampleInterval: (.sample // 1)}, sum: {visits: (.v * $f | round), edgeResponseBytes: (.b * $f | round)}, dimensions: {clientRequestHTTPHost: .h}})} else {} end)
              + (if $q | contains("errors:") then {errors: rows(select(.e > 0) | {count: .e, avg: {sampleInterval: 1}, dimensions: {clientRequestHTTPHost: .h}})} else {} end)
              + (if $q | contains("cache:") then {cache: [{count: 700, dimensions: {cacheStatus: "hit"}}, {count: 300, dimensions: {cacheStatus: "dynamic"}}]} else {} end)
              + (if $q | contains("countries:") then {countries: [{count: 600, dimensions: {clientCountryName: "FR"}}, {count: 250, dimensions: {clientCountryName: "US"}}, {count: 100, dimensions: {clientCountryName: "DE"}}, {count: 50, dimensions: {clientCountryName: "NL"}}]} else {} end)
              + (if $q | contains("pages:") then {pages: ($w.pages // [])} else {} end)
              + (if $q | contains("threats:") then {threats: [range(14) | {sampleInterval: 1}]} else {} end))]} end)}}' \
          "$FAKE/world.json" >"$out" ;;
    esac
    ;;
  http://localhost:3000/api/*)
    if [[ $(jq -r '.dokploy_down // false' "$FAKE/world.json") == true ]]; then printf 000; exit 7; fi
    [[ $header == 'x-api-key: dokploy-fake-key' ]] || { printf '{}' >"$out"; printf 401; exit 0; }
    path=${url#http://localhost:3000/api/}
    case $path in
      deployment.allCentralized) w '[.deploys[] | {application: {name, appName: .key}, compose: null, status, createdAt: .at, finishedAt: .at}]' ;;
      libsql.search*) code=404; printf '{}' >"$out" ;;
      *.search*) w --arg t "${path%%.*}" '[.dokploy_apps[] | select(.type == $t) | {($t + "Id"): .id, name, appName: .key, applicationStatus: .status}] | {items: ., total: length}' ;;
      domain.by*) w --arg id "${path##*=}" '[.dokploy_apps[] | select(.id == $id) | .hosts[]? | {host: ., enabled: true}]' ;;
      *.one*) w --arg id "${path##*=}" '.dokploy_apps[] | select(.id == $id) | {name, serverId: (.server // null), env: "SECRET=must-not-show"}' ;;
      *) code=404 ;;
    esac
    ;;
  *) echo "$url" >>"$FAKE/bad_calls"; printf 000; exit 6 ;;
esac
printf '%s' "$code"
E
chmod +x "$ROOT/bin/"*

# --- Helpers -----------------------------------------------------------------

# Each test runs in its own folder and its own process.
setup() {
  FAKE=$ROOT/$1
  PROJECT="$FAKE/my project" # the space is on purpose
  export FAKE SERVER_REPORT_STATE_DIR=$FAKE/state SERVER_REPORT_PROC_DIR=$FAKE/proc
  export PATH=$ROOT/bin:$PATH
  mkdir -p "$FAKE/proc" "$PROJECT"
  cp -- "$HERE/report.sh" "$PROJECT/"
  : >"$FAKE/failed"
  printf '1000000.00 5000.00\n' >"$FAKE/proc/uptime"
  printf '0.42 0.38 0.31 1/300 999\n' >"$FAKE/proc/loadavg"
  printf 'processor : 0\nprocessor : 1\nprocessor : 2\nprocessor : 3\n' >"$FAKE/proc/cpuinfo"
  meminfo 5000000
  cat >"$PROJECT/.env" <<'E'
# test settings
SLACK_WEBHOOK_URL=https://hooks.slack.com/services/FAKE/MAIN/fakefakefake
CF_API_TOKEN=cf-fake-token
DOKPLOY_API_KEY="dokploy-fake-key"
DOKPLOY_BUTTON_URL=https://dokploy.example.com
CLOUDFLARE_BUTTON_URL=https://dash.cloudflare.com/
REPORT_NAME=Test server
E
  chmod 600 "$PROJECT/.env"
  world 4
}

meminfo() {
  printf 'MemTotal: 8000000 kB\nMemFree: 900000 kB\nMemAvailable: %s kB\nSwapTotal: 2000000 kB\nSwapFree: 1900000 kB\n' \
    "$1" >"$FAKE/proc/meminfo"
}

# A made-up server with N apps.
world() {
  jq -n --argjson n "$1" --argjson t "$T21" '
    ["shop", "api", "blog", "docs", "admin", "crm", "wiki", "mail", "chat", "files", "forms", "stats", "auth", "maps", "news"][:$n] as $names
    | def key: "app-\(.)-x1y2z3";
    {disk: 62, rum: false,
     containers: ([$names | to_entries[] | {id: "c\(.key)", name: "/\(.value | key).1.abc", created: "2026-12-01T00:00:00.123456789Z",
         state: "running", exit: 0, error: "", health: null, restarts: 0, policy: "", mem: (90 + .key * 37),
         labels: {"com.docker.swarm.service.name": (.value | key)}}]
       + [{id: "t1", name: "/dokploy-traefik", created: "2026-12-01T00:00:00Z", state: "running", exit: 0, error: "",
           health: null, restarts: 0, policy: "always", mem: 60, labels: {}}]),
     services: [$names[] | {id: "s-\(.)", name: key, labels: {}, run: 1, want: 1, update: null}],
     tasks: [],
     dokploy_apps: [$names[] | {type: "application", id: "id-\(.)", name: ., key: key, status: "done", hosts: ["\(.).example.com"]}],
     deploys: [{name: "shop", key: ("shop" | key), status: "done", at: ($t - 3000 | todate)}],
     dns: [{type: "A", name: "example.com", proxied: true}, {type: "A", name: "*.example.com", proxied: true},
       {type: "MX", name: "example.com", proxied: false}],
     sites: ([$names | to_entries[] | {h: "\(.value).example.com", v: (900 - .key * 55), r: (9000 - .key * 500), b: (90000000 - .key * 5000000), e: 0}]
       + [{h: "xk29q.example.com", v: 5, r: 40, b: 1000, e: 40}]),
     pages: [{count: 410, dimensions: {clientRequestHTTPHost: "shop.example.com", clientRequestPath: "/"}},
       {count: 220, dimensions: {clientRequestHTTPHost: "shop.example.com", clientRequestPath: "/products/blue-shoes"}},
       {count: 200, dimensions: {clientRequestHTTPHost: "shop.example.com", clientRequestPath: "/app.css"}},
       {count: 190, dimensions: {clientRequestHTTPHost: "api.example.com", clientRequestPath: "/api/items"}},
       {count: 95, dimensions: {clientRequestHTTPHost: "blog.example.com", clientRequestPath: "/hello-world"}}]}
  ' >"$FAKE/world.json"
}

# compose_app STATUS CONTAINERS: adds the Compose app "board" with this status in
# Dokploy. CONTAINERS is a jq list with what differs from a healthy container.
compose_app() {
  change --arg status "$1" '
    .dokploy_apps += [{type: "compose", id: "id-board", name: "board", key: "board-a1b2c3", status: $status}]
    | .containers += [('"$2"')[]
        | (.service // "web") as $service | (.number // 1) as $number | (.project // "board-a1b2c3") as $project
        | {id: "k-\($service)-\($number)", name: "/\($project)-\($service)-\($number)", created: "2026-12-30T10:00:00.5Z",
           state: "running", exit: 0, error: "", health: null, restarts: 0, policy: "unless-stopped", mem: 100,
           labels: {"com.docker.compose.project": $project, "com.docker.compose.service": $service,
             "com.docker.compose.container-number": "\($number)", "com.docker.compose.oneoff": "False"}} * .]'
}

# Both modes at 9 PM, with the messages in full.json and check.json. No file
# means no message.
both() {
  forget
  run "$T21"
  cp -- "$FAKE/sent.json" "$FAKE/full.json"
  forget
  rm -f "$FAKE/check.json"
  run "$T21" --check
  [[ ! -e $FAKE/sent.json ]] || cp -- "$FAKE/sent.json" "$FAKE/check.json"
}
full() { cp -- "$FAKE/full.json" "$FAKE/sent.json" && "$@"; }
hourly() { rm -f "$FAKE/sent.json"; [[ ! -e $FAKE/check.json ]] || cp -- "$FAKE/check.json" "$FAKE/sent.json"; "$@"; }

# Replaces settings in the test env file.
set_env() {
  local pair
  for pair in "$@"; do
    sed -i "/^${pair%%=*}=/d" "$PROJECT/.env"
    printf '%s\n' "$pair" >>"$PROJECT/.env"
  done
}

change() { jq "$@" "$FAKE/world.json" >"$FAKE/w" && mv "$FAKE/w" "$FAKE/world.json"; }
app_down() { change --arg k "app-$1-x1y2z3" '(.services[] | select(.name == $k)).run = 0 | .containers |= map(select(.labels["com.docker.swarm.service.name"] != $k))'; }
run() { SERVER_REPORT_NOW=$1 bash "$PROJECT/report.sh" "${@:2}" >"$FAKE/out" 2>"$FAKE/err"; }
forget() { rm -f "$FAKE/sent.json" "$FAKE/sent_to"; }

# check NAME COMMAND...: the command has to succeed.
check() {
  if ! "${@:2}"; then
    printf '     not true: %s\n' "$1" >>"$FAKE/failed"
  fi
}
has() { jq -r '.. | strings' "$FAKE/sent.json" 2>/dev/null | grep -qF -- "$1"; }
hasnt() { [[ -f $FAKE/sent.json ]] && ! has "$1"; }
silent() { [[ ! -e $FAKE/sent.json ]]; }
color() { [[ $(jq -r '.attachments[0].color' "$FAKE/sent.json") == "$1" ]]; }
within_limits() {
  jq -e '(.attachments[0].blocks | length) <= 50
    and all(.attachments[0].blocks[] | .text.text? // ""; length <= 3000)' "$FAKE/sent.json" >/dev/null
}
readonly GREEN='#2eb67d' YELLOW='#f5a623' RED='#d92d20'

keep() { [[ -z $KEEP ]] || jq . "$FAKE/sent.json" >"$KEEP/$1.json"; }

# --- Tests: full report ------------------------------------------------------

test_all_good() {
  run $((T21 - 5 * HOUR)) # 3 to 6 PM block has nothing to compare with
  run "$T21"
  check 'exit code' [ $? -eq 0 ]
  check 'green' color "$GREEN"
  check 'status words' has 'Everything is fine'
  check 'time range' has '6:00 PM to 9:00 PM'
  check 'app row' has '🟢 *shop* · 90 MB · deploys 1/0 · 0 restarts'
  check 'bot hostname left out' hasnt 'xk29q'
  check 'total without the bot hostname' has 'Visits *3,270*'
  check 'static file left out of the pages' hasnt 'app.css'
  check 'API call left out of the pages' hasnt '/api/items'
  check 'no arrows without yesterday' hasnt '▲'
  check 'limits' within_limits
  check 'only read commands' [ ! -e "$FAKE/bad_calls" ]
  keep all-good
}

test_daily_line() {
  run "$T21"
  check '24 hours at 9 PM' has 'Last 24 hours: 26.2k visits'
  run $((T21 + 3 * HOUR))
  check 'not at midnight' hasnt 'Last 24 hours'
}

test_short_plan_limit() {
  change '.max = 3600'
  run "$T21"
  check 'three pieces of one hour' [ "$(grep -c graphql "$FAKE/urls")" -gt 25 ]
  check 'day total still right' has 'Last 24 hours: 26.2k visits'
}

test_yesterday() {
  run $((T21 - 24 * HOUR))
  change '(.sites[] | .v) *= 1.5 | .disk = 70'
  run $((T21 - 3 * HOUR))
  check 'previous report is not compared' hasnt '▲ 50%'
  run "$T21"
  check 'visits up' has 'Visits *4,906* ▲ 50%'
  check 'requests unchanged, no arrow' has $'Requests *33k*\n'
  check 'disk points' has '▲ 8 pts'
  check 'eight blocks at most kept' jq -e '.blocks | length <= 16' "$FAKE/state/state.json" >/dev/null
  keep with-yesterday
}

test_app_down() {
  app_down api
  run "$T21"
  check 'red' color "$RED"
  check 'problem' has '🔴 *api* is down'
  check 'app row' has '🔴 *api* down'
  check 'problem app first' jq -e '[.. | strings | select(contains("*Apps*"))][0] | split("\n")[1] | contains("api")' "$FAKE/sent.json" >/dev/null
  keep app-down
}

test_cloudflare_down() {
  change '.cf = "down"'
  run "$T21"
  check 'sent anyway' [ $? -eq 0 ]
  check 'yellow' color "$YELLOW"
  check 'says so' has 'Cloudflare data is missing: no answer'
  check 'apps are there' has '*shop*'
  keep cloudflare-down
}

test_dokploy_down() {
  run $((T21 - 3 * HOUR))
  change '.dokploy_down = true'
  run "$T21"
  check 'says so' has 'Dokploy data is missing: no answer'
  check 'app names remembered' has '🟢 *shop* · 90 MB · 0 restarts'
  check 'websites remembered' has 'shop.example.com'
  check 'no deploy numbers' hasnt 'deploys'
  keep dokploy-down
}

test_docker_down() {
  change '.docker_down = true'
  run "$T21"
  check 'says so' has 'Docker data is missing'
  check 'status unknown, not down' has '⚪ *shop* status unknown'
}

test_first_run() {
  run "$T21"
  check 'no up arrow' hasnt '▲'
  check 'no down arrow' hasnt '▼'
  check 'state root only' [ "$(stat -c %a "$FAKE/state/state.json")" = 600 ]
  check 'folder root only' [ "$(stat -c %a "$FAKE/state")" = 700 ]
  keep first-run
}

test_fifteen_apps() {
  world 15
  app_down news
  change '(.sites[] | select(.h == "maps.example.com")).e = 9'
  run "$T21"
  check 'all apps' [ "$(jq -r '[.. | strings | select(contains("*Apps*"))][0]' "$FAKE/sent.json" | grep -cE '^(🟢|🔴)')" = 16 ]
  check 'rest of the websites' has '5 other websites:'
  check 'errors of a website outside the top 10' has '*maps.example.com* had 9 server errors (5xx)'
  check 'limits' within_limits
  keep fifteen-apps
}

test_stopped_on_purpose() {
  app_down blog
  change '(.services[] | select(.name == "app-blog-x1y2z3")).want = 0'
  run "$T21"
  check 'grey dot' has '⚪ *blog* stopped'
  check 'no alert' color "$GREEN"
  forget
  run "$T21" --check
  check 'check is silent' silent
}

test_web_analytics() {
  change '.rum = true | (.sites[] | select(.h == "shop.example.com")).web = 321'
  run "$T21"
  check 'Web Analytics number is used' has '   321 shop.example.com'
  check 'source is named' has 'Visits from Web Analytics where it is on'
}

test_hostile_input() {
  change '.pages = [{count: 9, dimensions: {clientRequestHTTPHost: "shop.example.com", clientRequestPath: "/<!channel>```&\u202e*x*$(id)"}},
      {count: 8, dimensions: {clientRequestHTTPHost: "shop.example.com", clientRequestPath: ("/" + ("a" * 5000))}}]
    | (.dokploy_apps[] | select(.id == "id-api")).name = "<!here> *api* `x`"
    | .sites += [{h: "<!channel>.example.com", v: 9999, r: 1, b: 1, e: 99}]'
  run "$T21"
  check 'sent' [ -e "$FAKE/sent.json" ]
  check 'no live mention' hasnt '<!'
  check 'escaped' has '&lt;!channel&gt;'
  check 'no stray code fence' hasnt "channel&gt;\`"
  check 'direction override removed' hasnt $'\u202e'
  check 'limits' within_limits
}

# --- Tests: settings and sending ---------------------------------------------

test_env_file() {
  chmod 644 "$PROJECT/.env"
  run "$T21"
  check 'readable file refused' [ $? -ne 0 ]
  check 'says why' grep -q 'other users can access' "$FAKE/err"
  chmod 600 "$PROJECT/.env"
  printf 'REPORT_NAME=$(touch %s/executed)`touch %s/executed`\n' "$FAKE" "$FAKE" >>"$PROJECT/.env"
  run "$T21"
  check 'never executed' [ ! -e "$FAKE/executed" ]
  printf 'DOKPLOY_API_URL=http://203.0.113.9:3000\n' >>"$PROJECT/.env"
  run "$T21"
  check 'plain http to another host refused' [ $? -ne 0 ]
}

test_no_secrets() {
  printf '500\n500\n500\n' >"$FAKE/slack_codes"
  run "$T21"
  run "$T21" --dry-run
  cat "$FAKE/out" >>"$FAKE/err"
  change '.cf = "403"'
  run "$T21"
  cat "$FAKE/curl_args" "$FAKE/docker_calls" "$FAKE/sent.json" "$FAKE/state/"*.json >>"$FAKE/err"
  check 'nothing leaked' [ "$(grep -cE 'cf-fake-token|dokploy-fake-key|fakefakefake|must-not-show' "$FAKE/err")" = 0 ]
}

test_any_folder() {
  # As systemd starts it: from / and with a full path
  (cd / && run "$T21")
  check 'from the root folder' has 'Test server'
  forget
  (cd "$PROJECT" && SERVER_REPORT_NOW=$T21 bash report.sh >"$FAKE/out" 2>"$FAKE/err")
  check 'from its own folder' has 'Test server'
  forget
  # The .env next to a symlink is not the right one
  mkdir -p "$FAKE/links"
  printf 'REPORT_NAME=Wrong one\n' >"$FAKE/links/.env"
  chmod 600 "$FAKE/links/.env"
  ln -s "$PROJECT/report.sh" "$FAKE/links/one"
  ln -s one "$FAKE/links/two"
  (cd "$FAKE/links" && SERVER_REPORT_NOW=$T21 bash two >"$FAKE/out" 2>"$FAKE/err")
  check 'through two symlinks' has 'Test server'
  forget
  ln -s "$PROJECT" "$FAKE/folder"
  (cd "$FAKE" && SERVER_REPORT_NOW=$T21 bash folder/report.sh >"$FAKE/out" 2>"$FAKE/err")
  check 'through a symlinked folder' has 'Test server'
}

test_no_env_file() {
  rm "$PROJECT/.env"
  run "$T21"
  check 'missing file is an error' [ $? -ne 0 ]
  check 'says what to do' grep -qF "$PROJECT/.env is missing. Run install.sh first." "$FAKE/err"
  printf 'x\n' >"$FAKE/elsewhere"
  ln -s "$FAKE/elsewhere" "$PROJECT/.env"
  run "$T21"
  check 'symlink refused' grep -q 'must be a normal file' "$FAKE/err"
}

test_dry_run() {
  run "$T21" --dry-run
  check 'valid JSON on stdout' jq -e '.attachments[0].blocks' "$FAKE/out" >/dev/null
  check 'nothing sent' silent
  check 'nothing saved' [ ! -e "$FAKE/state/state.json" ]
}

test_slack_retry() {
  printf '500\n000\n' >"$FAKE/slack_codes"
  run "$T21"
  check 'third try works' [ $? -eq 0 ]
  forget
  printf '404\n404\n404\n' >"$FAKE/slack_codes"
  run $((T21 + 3 * HOUR))
  check 'error exit' [ $? -ne 0 ]
  check 'message for journalctl' grep -q 'could not be sent' "$FAKE/err"
  check 'state not saved' jq -e '.blocks | length == 1' "$FAKE/state/state.json" >/dev/null
}

test_connected() {
  local before
  run "$T21"
  run "$T21" --check
  before=$(cat "$FAKE/state/"*.json | cksum)
  forget
  run $((T21 + 60)) --test
  check 'exit code' [ $? -eq 0 ]
  check 'title' has '✅ *Test server is connected*'
  check 'cloudflare' has '🟢 Cloudflare answered (1 website)'
  check 'docker' has '🟢 Docker answered'
  check 'dokploy' has '🟢 Dokploy answered'
  check 'server' has '🟢 Server answered'
  check 'next report' has 'Next report: Thu 31 Dec, 12:00 AM (UTC)'
  check 'one message' [ "$(wc -l <"$FAKE/sent_to")" = 1 ]
  check 'saved numbers and problem history unchanged' [ "$before" = "$(cat "$FAKE/state/"*.json | cksum)" ]
  keep test-message
  change '.dokploy_down = true | .docker_down = true | .cf = "403"'
  run $((T21 + 60)) --test
  check 'refused' has '🔴 Cloudflare did not answer: access refused (HTTP 403)'
  check 'no answer' has '🔴 Dokploy did not answer: no answer'
  check 'yellow' color "$YELLOW"
  check 'still unchanged' [ "$before" = "$(cat "$FAKE/state/"*.json | cksum)" ]
}

test_connected_two_webhooks() {
  printf 'SLACK_ALERT_WEBHOOK_URL=https://hooks.slack.com/services/FAKE/ALERT/fakefakefake\n' >>"$PROJECT/.env"
  run "$T21" --test
  check 'both tested' [ "$(grep -oE 'MAIN|ALERT' "$FAKE/sent_to" | tr '\n' ' ')" = 'MAIN ALERT ' ]
  check 'says which channel' has 'Problems come to this channel.'
  check 'no state made' [ -z "$(find "$FAKE/state" -name '*.json')" ]
  forget
  printf '404\n404\n404\n' >"$FAKE/slack_codes"
  run "$T21" --test
  check 'one bad webhook is an error' [ $? -ne 0 ]
  check 'names the setting' grep -q 'did not get through with SLACK_WEBHOOK_URL' "$FAKE/err"
  check 'the other is still tested' grep -q ALERT "$FAKE/sent_to"
  check 'no address in the log' [ "$(grep -c fakefakefake "$FAKE/err")" = 0 ]
}

test_missing_settings() {
  run "$T21" --missing
  check 'nothing missing' [ ! -s "$FAKE/out" ]
  set_env SLACK_WEBHOOK_URL=YOUR_SLACK_WEBHOOK_URL CF_API_TOKEN=YOUR_CLOUDFLARE_API_TOKEN
  run "$T21" --missing
  check 'placeholder counts as missing' [ "$(cat "$FAKE/out")" = SLACK_WEBHOOK_URL ]
  run "$T21" --skipped
  check 'optional part listed' [ "$(cat "$FAKE/out")" = CF_API_TOKEN ]
  check 'never started by systemd' [ "$(cat "$HERE"/*.service.in "$HERE"/*.timer.in | grep -c -- --test)" = 0 ]
}

test_schedule() {
  run "$T21" --schedule
  check 'default times' [ "$(cat "$FAKE/out")" = $'*-*-* 00,03,06,09,12,15,18,21:00:00 UTC\n*-*-* *:00:00 UTC' ]
  check 'no note when hours and window match' [ ! -s "$FAKE/err" ]
  set_env 'REPORT_HOURS=21, 09,9' TIMEZONE=Europe/Berlin
  run "$T21" --schedule
  check 'sorted, no repeats, own timezone' grep -qxF '*-*-* 09,21:00:00 Europe/Berlin' "$FAKE/out"
  check 'note about the gap' grep -q 'in no full report' "$FAKE/err"
  set_env REPORT_WINDOW_HOURS=24
  run "$T21" --schedule
  check 'note about the overlap' grep -q 'counted in two' "$FAKE/err"
}

test_bad_values() {
  local bad
  cp "$PROJECT/.env" "$FAKE/good"
  for bad in TIMEZONE=Mars/Base TIMEZONE=../../etc/passwd 'TIMEZONE=UTC; id' REPORT_HOURS=24 REPORT_HOURS=9-21 \
    REPORT_HOURS=9,,21 'REPORT_HOURS=$(id)' DAILY_TOTAL_HOUR=8 REPORT_WINDOW_HOURS=0 REPORT_WINDOW_HOURS=25 \
    CHECK_WINDOW_HOURS=x MAX_DISK_PERCENT=100 MIN_FREE_MEMORY_MB=1GB MAX_5XX_ERRORS=-1; do
    cp "$FAKE/good" "$PROJECT/.env"
    set_env "$bad"
    run "$T21" --schedule
    check "refused: $bad" [ $? -ne 0 ]
    check "names the setting: $bad" grep -q "ERROR: ${bad%%=*}" "$FAKE/err"
  done
}

test_defaults() {
  printf 'SLACK_WEBHOOK_URL=https://hooks.slack.com/services/FAKE/MAIN/fakefakefake\n' >"$PROJECT/.env"
  run "$T21"
  check 'one setting is enough' [ $? -eq 0 ]
  check 'default name' has 'Server report'
  check 'default period' has '6:00 PM to 9:00 PM'
  : >"$PROJECT/.env"
  run "$T21"
  check 'no webhook is an error' grep -q 'SLACK_WEBHOOK_URL is required' "$FAKE/err"
}

test_optional_parts() {
  set_env CF_API_TOKEN= DOKPLOY_API_KEY=YOUR_DOKPLOY_API_KEY
  change '(.sites[] | select(.h == "shop.example.com")).e = 50'
  run "$T21"
  check 'exit code' [ $? -eq 0 ]
  check 'green' color "$GREEN"
  check 'no Cloudflare section' hasnt '*Cloudflare*'
  check 'no missing data' hasnt 'missing'
  check 'no deploy numbers' hasnt 'deploys'
  check 'apps still listed' has '*app-shop-x1y2z3* · 90 MB'
  check 'neither was called' [ "$(grep -cv hooks.slack "$FAKE/urls")" = 0 ]
  forget
  run "$T21" --check
  run $((T21 + HOUR)) --check
  run $((T21 + 2 * HOUR)) --check
  check 'check stays silent' silent
  run "$T21" --test
  check 'test says so' has '⚪ Cloudflare is not set up'
  check 'test is green' color "$GREEN"
}

test_part_removed_later() {
  change '(.sites[] | select(.h == "shop.example.com")).e = 50'
  run "$T21" --check
  check 'problem posted' has '*shop.example.com* had 50'
  forget
  set_env CF_API_TOKEN=
  run $((T21 + HOUR)) --check
  check 'not called fixed' silent
}

test_timezone() {
  # 5 hours 45 minutes ahead of UTC: 9 PM there is 15:15 UTC
  local t=$((T21 - 20700))
  set_env TIMEZONE=Asia/Kathmandu
  run "$t"
  check 'report on local time' has '6:00 PM to 9:00 PM'
  check 'daily line' has 'Last 24 hours'
  run "$t" --test
  check 'next report' has 'Next report: Thu 31 Dec, 12:00 AM (Asia/Kathmandu)'
  app_down api
  run $((t + 60)) --check
  check 'check on the local hour' has '8:00 PM to 9:00 PM'
}

test_summer_time() {
  # Berlin skips 2 to 3 AM on 28 March 2027. 9 AM is 07:00 UTC that day and
  # 08:00 UTC the day before, 23 hours earlier.
  local t=1806217200
  set_env TIMEZONE=Europe/Berlin
  run $((t - 23 * HOUR))
  change '(.sites[] | .v) *= 2'
  run "$t"
  check 'right hour' has 'Sun 28 Mar 2027, 9:00 AM'
  check 'compared with 9 AM yesterday' has '▲ 100%'
  # 2 AM does not exist that day, and systemd runs nothing then.
  set_env REPORT_HOURS=2 REPORT_WINDOW_HOURS=24
  run $((t - 23 * HOUR)) --test
  check 'skipped hour is not promised' has 'Next report: Mon 29 Mar, 2:00 AM'
  run "$t"
  check 'last real report hour' has 'Sat 27 Mar 2027, 2:00 AM'
  # On 31 October 2027 the clock shows 2 AM twice, first at 00:00 UTC.
  run 1824940805
  check 'repeated hour' has 'Sun 31 Oct 2027, 2:00 AM'
}

test_windows() {
  set_env REPORT_HOURS=9,21 REPORT_WINDOW_HOURS=12 CHECK_WINDOW_HOURS=6
  run $((T21 + 2 * HOUR))
  check 'last report hour, 12 hours back' has $'Last 12 hours, 9:00 AM to 9:00 PM'
  app_down api
  run "$T21" --check
  check 'check looks back 6 hours' has 'Last 6 hours, 3:00 PM to 9:00 PM'
  set_env REPORT_WINDOW_HOURS=24
  run "$T21"
  check 'no 24-hour line in a 24-hour report' hasnt 'Last 24 hours:'
}

test_limits() {
  set_env MAX_DISK_PERCENT=60 MIN_FREE_MEMORY_MB=6000 MAX_5XX_ERRORS=2
  change '(.sites[] | select(.h == "shop.example.com")).e = 3'
  run "$T21"
  check 'disk' has 'Disk / is 62% full'
  check 'memory' has 'of memory is available'
  check 'errors' has 'had 3 server errors'
  set_env MAX_DISK_PERCENT=62 MIN_FREE_MEMORY_MB=100 MAX_5XX_ERRORS=3
  run $((T21 + 3 * HOUR))
  check 'at the limit is fine' color "$GREEN"
}

test_compose_restarts() {
  change '.containers += [{id: "k1", name: "/cms-web-1", created: "2026-12-01T00:00:00Z", state: "running", exit: 0, error: "",
    health: null, restarts: 7, policy: "always", mem: 50, labels: {"com.docker.compose.project": "cms"}}]'
  run "$T21"
  check 'unknown on the first run' has $'*cms* · 50 MB · deploys 0/0\n'
  change '(.containers[] | select(.id == "k1")).restarts = 9'
  run $((T21 + 3 * HOUR))
  check 'only the new ones' has '*cms* · 50 MB · deploys 0/0 · 2 restarts'
  run "$T21" --check
  change '(.containers[] | select(.id == "k1")).restarts = 13'
  run $((T21 + HOUR)) --check
  run $((T21 + HOUR)) --check --dry-run
  check 'crash loop in the check' has '*cms* keeps restarting'
}

test_lock() {
  local pid
  mkdir -p "$FAKE/state"
  (exec 9>"$FAKE/state/lock"; flock 9; /usr/bin/sleep 3) &
  pid=$!
  /usr/bin/sleep 0.5
  run "$T21" --check &
  /usr/bin/sleep 1
  check 'waits' [ ! -e "$FAKE/state/check-state.json" ]
  wait "$pid"
  wait
  check 'then runs' [ -e "$FAKE/state/check-state.json" ]
}

# --- Tests: hourly check -----------------------------------------------------

test_check_nothing_wrong() {
  run "$T21" --check
  check 'exit code' [ $? -eq 0 ]
  check 'silent' silent
  check 'own state file' [ -e "$FAKE/state/check-state.json" ]
  check 'full state untouched' [ ! -e "$FAKE/state/state.json" ]
}

test_check_lifecycle() {
  local i
  run "$T21" --check
  app_down api
  run $((T21 + HOUR)) --check
  check 'new problem is posted' has '🔴 *api* is down'
  check 'red' color "$RED"
  check 'covers one hour' has '9:00 PM to 10:00 PM'
  keep check-new-problem
  forget
  for i in 2 3 4 5 6; do
    run $((T21 + i * HOUR)) --check
  done
  check 'silent while it stays the same' silent
  run $((T21 + 7 * HOUR)) --check
  check 'reminder after 6 hours' has 'Still not fixed'
  check 'how long' has '(for 6 hours)'
  keep check-reminder
  forget
  world 4
  run $((T21 + 8 * HOUR)) --check
  check 'fixed is posted' has '🟢 *api* is running again'
  check 'green' color "$GREEN"
  keep check-fixed
  forget
  run $((T21 + 9 * HOUR)) --check
  check 'fixed is posted once' silent
}

test_check_source() {
  app_down api
  run "$T21" --check
  forget
  change '.dokploy_down = true | .docker_down = true'
  run $((T21 + HOUR)) --check
  check 'first failure is silent' silent
  run $((T21 + HOUR)) --check
  check 'the same hour again does not count' silent
  run $((T21 + 2 * HOUR)) --check
  check 'second failure is posted' has '*Dokploy* is not answering'
  check 'open problem is not called fixed' hasnt 'running again'
  forget
  run $((T21 + 3 * HOUR)) --check
  check 'posted once' silent
  change '.dokploy_down = false | .docker_down = false'
  run $((T21 + 4 * HOUR)) --check
  check 'answers again' has '*Dokploy* is answering again'
  check 'api still down' hasnt '*api* is running again'
}

test_check_deploy() {
  run "$T21" --check
  change --argjson t "$T21" '.deploys += [{name: "blog", key: "app-blog-x1y2z3", status: "error", at: ($t + 600 | todate)}]'
  run $((T21 + HOUR)) --check
  check 'failed deploy' has '*blog*: the last deploy failed'
  forget
  run $((T21 + 2 * HOUR)) --check
  check 'not fixed by time passing' silent
  change --argjson t "$T21" '.deploys += [{name: "blog", key: "app-blog-x1y2z3", status: "done", at: ($t + 8000 | todate)}]'
  run $((T21 + 3 * HOUR)) --check
  check 'fixed by a good deploy' has '*blog* deployed fine again'
}

test_check_limits() {
  meminfo 900000
  change '.disk = 81 | (.sites[] | select(.h == "shop.example.com")).e = 6 | (.sites[] | select(.h == "api.example.com")).e = 5'
  run "$T21" --check
  check 'memory' has 'of memory is available'
  check 'disk' has 'Disk / is 81% full'
  check 'more than 5 errors' has '*shop.example.com* had 6 server errors'
  check 'exactly 5 is fine' hasnt 'api.example.com'
  check 'yellow' color "$YELLOW"
}

test_check_webhooks() {
  printf 'SLACK_ALERT_WEBHOOK_URL=https://hooks.slack.com/services/FAKE/ALERT/fakefakefake\n' >>"$PROJECT/.env"
  app_down api
  run "$T21" --check
  check 'alerts go to the second webhook' grep -q ALERT "$FAKE/sent_to"
  forget
  run "$T21"
  check 'full report goes to the first' grep -q MAIN "$FAKE/sent_to"
}

test_restarting() {
  change --argjson t "$T21" '(.services[] | select(.name == "app-api-x1y2z3")).run = 0
    | .tasks = [range(3) | {service: "s-api", state: "failed", at: ($t - 100 * (. + 1) | todate)}]
    | (.containers[] | select(.id == "c0")).health = "unhealthy"'
  run "$T21"
  check 'crash loop' has '*api* keeps restarting'
  check 'unhealthy' has '*shop* is unhealthy'
}

test_other_server() {
  change '.dokploy_apps += [{type: "application", id: "id-far", name: "far", key: "app-far", status: "done", server: "srv2"},
    {type: "application", id: "id-gone", name: "gone", key: "app-gone", status: "done"}]'
  run "$T21"
  check 'app on another server is left out' hasnt '*far*'
  check 'app missing here is down' has '*gone* is down'
}

# --- Tests: Compose and Swarm apps --------------------------------------------

test_compose_up() {
  compose_app 'done' '[{service: "web"}, {service: "db", mem: 50, health: "healthy"}]'
  both
  check 'green, once, memory added up' full has '🟢 *board* · 150 MB · deploys 0/0'
  check 'one row' [ "$(jq -r '.. | strings' "$FAKE/full.json" | grep -c '\*board\*')" = 1 ]
  check 'no problem' full color "$GREEN"
  check 'check is silent' hourly silent
}

test_compose_new_container() {
  compose_app 'done' '[{created: "2026-12-30T19:00:00Z", restarts: 1}]'
  run "$T21"
  check 'restarts of a container made in this period are known' has '🟢 *board* · 100 MB · deploys 0/0 · 1 restart'
}

test_compose_no_health_check() {
  compose_app 'done' '[{}]'
  both
  check 'running' full has '🟢 *board* · 100 MB'
  check 'check is silent' hourly silent
  check 'never reads container environments' [ -z "$(grep -E 'Config[^.]|\.Env|json \.\}' "$FAKE/docker_calls")" ]
}

test_compose_partly_up() {
  compose_app 'done' '[{service: "web"}, {service: "db"}, {service: "jobs", state: "exited", exit: 1, finished: "2026-12-30T20:00:00Z"}]'
  both
  check 'yellow row' full has '🟡 *board* 2 of 3 up · 200 MB'
  check 'yellow problem' full has '🟡 *board* is only partly up (2 of 3)'
  check 'yellow bar' full color "$YELLOW"
  check 'same in the check' hourly has '🟡 *board* is only partly up (2 of 3)'
  check 'yellow check' hourly color "$YELLOW"
  forget
  run $((T21 + HOUR)) --check
  check 'not repeated' silent
  change '(.containers[] | select(.id | startswith("k-"))) |= (.state = "exited" | .exit = 1 | .finished = "2026-12-30T22:30:00Z")'
  run $((T21 + 2 * HOUR)) --check
  check 'fully down is new' has '🔴 *board* is down'
}

test_compose_unhealthy() {
  compose_app 'done' '[{service: "web", health: "unhealthy"}, {service: "db"}]'
  both
  check 'does not count as up' full has '🟡 *board* 1 of 2 up'
  change '(.containers[] | select(.id == "k-db-1")).state = "restarting"'
  both
  check 'none up' full has '🔴 *board* restarting'
}

test_compose_down() {
  compose_app 'done' '[{service: "web", state: "exited", exit: 137, finished: "2026-12-30T20:00:00Z"},
    {service: "db", state: "exited", exit: 0, policy: "no", finished: "2026-12-30T20:00:00Z"}]'
  both
  check 'red row' full has '🔴 *board* down'
  check 'red problem' full has '🔴 *board* is down'
  check 'red bar' full color "$RED"
  check 'same in the check' hourly has '🔴 *board* is down'
}

test_compose_never_started() {
  compose_app 'done' '[{service: "web", state: "created", error: "port is already allocated", policy: "no"}, {service: "db", created: "2026-12-30T10:00:03Z"}]'
  both
  check 'counts as not up' full has '🟡 *board* 1 of 2 up'
}

test_compose_leftovers() {
  # A renamed service, a replaced container, a one-off command and a finished job
  compose_app 'done' '[{service: "web"},
    {service: "old-web", state: "exited", exit: 137, created: "2026-12-20T10:00:00Z", finished: "2026-12-30T09:59:58Z"},
    {service: "web", id: "k-before", state: "exited", exit: 137, created: "2026-12-20T10:00:00Z", finished: "2026-12-30T10:00:02Z"},
    {service: "shell", state: "exited", exit: 1, finished: "2026-12-30T11:00:00Z", labels: {"com.docker.compose.oneoff": "True"}},
    {service: "migrate", state: "exited", policy: "no", finished: "2026-12-30T10:00:05Z"}]'
  both
  check 'green' full has '🟢 *board* · 100 MB'
  check 'no problem' full color "$GREEN"
  check 'check is silent' hourly silent
}

test_compose_copies() {
  # The second copy is newer, but that does not make the first one a leftover.
  compose_app 'done' '[{number: 1, state: "exited", exit: 1, finished: "2026-12-30T20:00:00Z"},
    {number: 2, created: "2026-12-30T10:00:02Z"}]'
  both
  check 'copy that crashed counts' full has '🟡 *board* 1 of 2 up'
}

test_compose_stopped() {
  local down='[{state: "exited", exit: 1, policy: "no", finished: "2026-12-30T20:00:00Z"}]'
  compose_app idle "$down"
  both
  check 'grey' full has '⚪ *board* stopped'
  check 'no alert' full color "$GREEN"
  check 'check is silent' hourly silent
}

test_compose_without_dokploy() {
  set_env DOKPLOY_API_KEY=
  compose_app 'done' '[{state: "exited", exit: 137, finished: "2026-12-30T20:00:00Z"}]'
  both
  check 'policy says stopped on purpose' full has '⚪ *board-a1b2c3* stopped'
  change '(.containers[] | select(.id == "k-web-1")).policy = "no"'
  both
  check 'policy says crashed' full has '🔴 *board-a1b2c3* down'
}

test_compose_dokploy_outage() {
  compose_app 'done' '[{state: "exited", exit: 137, finished: "2026-12-30T20:00:00Z"}]'
  run "$T21" --check
  check 'down' has '*board* is down'
  forget
  change '.dokploy_down = true'
  run $((T21 + HOUR)) --check
  check 'not called fixed while Dokploy is silent' silent
}

test_compose_label_only() {
  # A container with a similar name, but from another project
  compose_app 'done' '[{project: "other", name: "/board-a1b2c3-web-1"}, {project: "other", service: "two", name: "/board-a1b2c3"}]'
  both
  check 'name does not count' full has '🔴 *board* is down'
  check 'other project has its own row' full has '🟢 *other* · 200 MB'
}

test_unreadable_container() {
  compose_app 'done' '[{service: "web", broken: true}]'
  both
  check 'not called down' full hasnt '*board* is down'
  check 'unknown' full has '⚪ *board* status unknown'
  check 'says so' full has 'Docker data is incomplete: 1 container could not be read'
  check 'yellow' full color "$YELLOW"
  check 'check waits for a second time' hourly silent
  run $((T21 + HOUR)) --check
  check 'then reports it' has '*Docker* data is incomplete: 1 container could not be read'
  check 'still not down' hasnt '*board*'
  forget
  run "$T21" --test
  check 'test message says so' has '1 container could not be read'
}

test_vanished_container() {
  change '.containers += [{id: "gone1", gone: true, name: "/x", state: "running", labels: {}}]'
  both
  check 'not a problem' full color "$GREEN"
  check 'check is silent' hourly silent
}

test_swarm_app() {
  both
  check 'up' full has '🟢 *shop* · 90 MB'
  check 'check is silent' hourly silent
  change '(.services[] | select(.name == "app-shop-x1y2z3")) |= (.run = 2 | .want = 3)'
  both
  check 'some copies' full has '🟡 *shop* 2 of 3 up'
  check 'some copies in the check' hourly has '🟡 *shop* is only partly up (2 of 3)'
  app_down shop
  both
  check 'down' full has '🔴 *shop* is down'
  check 'down in the check' hourly has '🔴 *shop* is down'
}

test_dokploy_part_down() {
  change '.services += [{id: "s-dp", name: "dokploy-postgres", labels: {}, run: 0, want: 1, update: null}]'
  both
  check 'Dokploy itself stays red' full has '🔴 *Dokploy* is down (1 of 2 parts)'
}

# --- Run them all, a few at a time -------------------------------------------

CORES=$(nproc)
mapfile -t TESTS < <(declare -F | sed -n 's/^declare -f test_//p')
for t in "${TESTS[@]}"; do
  while (($(jobs -rp | wc -l) >= CORES)); do wait -n; done
  (setup "$t"; "test_$t"; touch "$FAKE/finished") &
done
wait

bad=0
for t in "${TESTS[@]}"; do
  if [[ -e $ROOT/$t/finished && ! -s $ROOT/$t/failed ]]; then
    printf 'ok   %s\n' "${t//_/ }"
  else
    bad=$((bad + 1))
    printf 'FAIL %s\n' "${t//_/ }"
    cat "$ROOT/$t/failed"
    tail -n 3 "$ROOT/$t/err" 2>/dev/null | sed 's/^/     log: /'
  fi
done
printf '%d tests, %d failed\n' "${#TESTS[@]}" "$bad"
((bad == 0))
