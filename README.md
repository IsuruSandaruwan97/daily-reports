# server-report

A small script that posts the state of your server and websites to Slack. It runs
directly on an Ubuntu server through systemd, outside Docker, so it still reports
when Docker or Dokploy is down.

There is one script with two modes:

- **Full report** at the hours you choose, every 3 hours by default: visits and
  errors per website, apps, memory, disk and more. ▲ and ▼ compare with the same
  hours yesterday. The last report of the day adds the totals of 24 hours.
- **Hourly check** that only posts when a problem is new, still there after
  6 hours, or fixed. It is silent when everything is fine.

It only reads. It never changes anything in Cloudflare, Docker or Dokploy.

## What you need

- An Ubuntu server with systemd, and root access to it
- Docker on that server, for the app list
- A Slack workspace where you can add an incoming webhook
- Optional: websites behind Cloudflare. The Free plan is enough
- Optional: [Dokploy](https://dokploy.com), for deploy numbers and app names

You never have to edit the code. Every setting is in one `.env` file, and the parts
you do not set up are simply left out. Everything runs from the project folder, so
nothing is copied to other places except four small systemd files.

## 1. Create the keys

### Slack webhook (required)

1. Open <https://api.slack.com/apps> and create an app, from scratch.
2. Open **Incoming Webhooks** and switch them on.
3. Choose **Add New Webhook to Workspace**, pick a channel and copy the address.

If problems should go to a different channel, add a second webhook for it.

### Cloudflare API token (optional)

In the Cloudflare dashboard, open **My Profile > API Tokens > Create Token >
Create Custom Token**. Add these permissions, all **Read**:

| Scope | Permission | Used for |
| --- | --- | --- |
| Zone | Zone | listing your websites |
| Zone | DNS | telling real hostnames from random ones |
| Zone | Analytics | traffic, errors, cache, countries, pages, threats |
| Account | Account Analytics | Web Analytics visits |
| Account | Account Settings | listing your Web Analytics sites |

Choose your account under Account Resources, and the zones you want in the report
under Zone Resources. Every zone the token can read is included. Without the two
account permissions the report still works, but uses edge traffic for visits.

### Dokploy API key (optional)

In Dokploy, open **Settings > Profile > API Keys > Add API key** and choose
**Read-only** under Permissions. If the form offers a rate limit, leave it off:
each run makes about 10 requests, plus one per app.

The script was written against Dokploy v0.32.1. Older versions may lack the
Read-only type or some of the lists it reads.

## 2. Put the project on the server

Use `/root/server-report`, or another folder that only root can change. The timers
run these files as root, so `install.sh` stops if another user could change the
folder or any folder above it. That rules out places like `/home/someuser`.

Either clone it on the server, as root:

```bash
git clone YOUR_REPOSITORY_URL /root/server-report
```

Or copy it from your computer. Replace `YOUR_VPS_IP` with the address of your server
and run this in the project folder. It works the same in PowerShell on Windows and
in a terminal on Mac or Linux:

```bash
ssh root@YOUR_VPS_IP "mkdir -p /root/server-report"
scp report.sh install.sh uninstall.sh README.md .env.example .gitignore server-report.service.in server-report.timer.in server-check.service.in server-check.timer.in root@YOUR_VPS_IP:/root/server-report/
```

## 3. Install

On the server, as root:

```bash
cd /root/server-report
bash install.sh   # sets up the timers and creates .env
nano .env         # fill in the webhook, keys and times
bash install.sh   # applies the times and sends a test message
```

The test message lists what answered and when the next report comes. If it does
not arrive, `install.sh` says why.

`install.sh` is safe to run again and never overwrites your `.env`. The only thing
it downloads is `jq`, from Ubuntu's own packages.

| What | Where |
| --- | --- |
| Code | the project folder |
| Settings and secrets | `.env` in the project folder (root only, chmod 600) |
| Saved numbers, full report | `/var/lib/server-report/state.json` |
| Saved numbers, hourly check | `/var/lib/server-report/check-state.json` |
| Services and timers | `server-report.*` and `server-check.*` in `/etc/systemd/system` |

The folder name may have letters, digits, spaces and `. _ - + @`.

## Settings

All settings are plain `KEY=value` lines in `.env` in the project folder. Only the
webhook is required. A value still containing `YOUR_` counts as empty. The script
refuses to run if anyone but root can read the file. `.gitignore` keeps it out of git.

| Setting | Default | Meaning |
| --- | --- | --- |
| `SLACK_WEBHOOK_URL` | required | Where full reports go |
| `SLACK_ALERT_WEBHOOK_URL` | same as above | Where the hourly check posts |
| `REPORT_NAME` | `Server report` | Title of every message |
| `TIMEZONE` | `UTC` | A name from `timedatectl list-timezones`, such as `Europe/Berlin` |
| `REPORT_HOURS` | every 3 hours | Hours of the full report, such as `9,21` |
| `REPORT_WINDOW_HOURS` | `3` | Hours each full report covers, 1 to 24 |
| `CHECK_WINDOW_HOURS` | `1` | Hours the hourly check looks back, 1 to 24 |
| `DAILY_TOTAL_HOUR` | last report hour | Which report also shows the last 24 hours |
| `MAX_DISK_PERCENT` | `80` | Warn when a disk is fuller than this |
| `MIN_FREE_MEMORY_MB` | `1024` | Warn when less memory is available |
| `MAX_5XX_ERRORS` | `5` | Warn when a website has more server errors |
| `CF_API_TOKEN` | empty | Empty: no Cloudflare section |
| `DOKPLOY_API_KEY` | empty | Empty: no deploy numbers, and apps get their Docker names |
| `DOKPLOY_API_URL` | `http://localhost:3000` | Plain http works for localhost only |
| `DOKPLOY_BUTTON_URL` | empty | Button link, https only. Empty: no button |
| `CLOUDFLARE_BUTTON_URL` | empty | Button link, https only. Empty: no button |
| `IGNORE_HOSTS`, `IGNORE_APPS` | empty | Comma-separated. `*.example.com` covers all its subdomains |

After changing `TIMEZONE`, `REPORT_HOURS` or `REPORT_WINDOW_HOURS`, run
`install.sh` again. The timers cannot read `.env`, so `install.sh` writes them. Other settings work from the next run.

`REPORT_HOURS` and `REPORT_WINDOW_HOURS` belong together. For reports at 9 AM and
9 PM that leave no gaps, use `REPORT_HOURS=9,21` and `REPORT_WINDOW_HOURS=12`.
`install.sh` tells you when they leave gaps or overlap.

## Try it

Run these as root in the project folder. They also work from anywhere else with the
full path, such as `bash /root/server-report/report.sh --test`.

Test message, to see if everything is connected. A second webhook is tested too. It
runs only when you start it or run `install.sh`, and does not touch saved numbers:

```bash
bash report.sh --test
```

Dry run. It collects real data and prints the message, but sends and saves nothing:

```bash
bash report.sh --dry-run
bash report.sh --check --dry-run
```

Paste the JSON into Slack's [Block Kit Builder](https://app.slack.com/block-kit-builder)
to preview it. The hourly check prints "nothing to post" when all is well.

Real run, which posts to Slack exactly as the timers do:

```bash
systemctl start server-report.service
systemctl start server-check.service
```

A full report always ends at the last report hour. With the default hours, one
started at 10:20 AM covers 6 AM to 9 AM.

## Check on it

```bash
systemctl list-timers 'server-*'                   # next and last run times
systemctl status server-report.timer server-check.timer
journalctl -u server-report -u server-check -n 50  # logs of both modes
journalctl -u server-check -f                      # follow the hourly check
```

If Slack does not accept a message, the script tries twice more, then stops with
an error. You see it in `journalctl` and in `systemctl --failed`.

## Update, move and remove

**Update:** run `git pull` in the project folder, or copy the files again as in
step 2. The next run uses the new code. Then run `bash install.sh` once, in case the
service files changed. Settings and saved numbers stay. It sends the test message
at the end.

**Move:** you can move or rename the project folder. The timers then still point to
the old place and fail, so run `bash install.sh` again in the new one:

```bash
mv /root/server-report /root/my-reports
bash /root/my-reports/install.sh
```

**Coming from an older version** that lived in `/opt/server-report`: just run the new
`install.sh`. It copies your settings from `/root/.server-report.env` if the project
folder has no `.env` yet, then removes the old copy and tells you what it did. If
the project folder already has different settings, the old settings file stays and
you decide what to do with it.

**Remove:**

```bash
bash uninstall.sh          # keeps the folder, settings and saved numbers
bash uninstall.sh --purge  # deletes the settings and saved numbers too
```

Then delete the project folder, and the webhook, token and API key in Slack,
Cloudflare and Dokploy.

## When it warns

- An app is down, only partly up, unhealthy, or restarted 3 or more times in the
  period
- A deploy failed. The hourly check calls it fixed only after a later good deploy
- A website had more server errors (5xx) than `MAX_5XX_ERRORS` in the period
- A disk is fuller than `MAX_DISK_PERCENT`, or less memory than
  `MIN_FREE_MEMORY_MB` is available
- Cloudflare, Docker or Dokploy did not answer. The full report says so right
  away, the hourly check after 2 failed checks in a row

Red is for apps and deploys, yellow for apps that are partly up and for the rest.
The full report and the hourly check use the same rules:

| Dot | App |
| --- | --- |
| 🟢 | Every container is up |
| 🟡 | Only some are up, shown as "2 of 3 up", or a Swarm update is running |
| 🔴 | None are up, or a part of Dokploy itself is down |
| ⚪ | Stopped on purpose, or its status could not be read. No warning |

- Unhealthy containers and containers that keep restarting do not count as up.
- A Compose app is one row with the memory of all its containers. They are found by
  the label `com.docker.compose.project`, never by their name.
- Left out are stopped containers from earlier deploys, `docker compose run`
  commands, and jobs that finished without an error.
- An app from Dokploy counts as stopped on purpose when you stopped it in Dokploy.
  After `docker stop` in a terminal it shows as down. Without Dokploy's answer, the
  restart policy decides: Docker restarts a crashed container with `always` or
  `unless-stopped`, so one that stays stopped was stopped by someone.

While a source is not answering, its open problems stay
open and are never reported as fixed.

## Where the numbers come from

- **Visits** come from Cloudflare Web Analytics for each website that sent Web
  Analytics data in the last 7 days, without bots. For all others they come from
  edge traffic, which also counts bots. The message says which one was used. The
  two count differently, so they are never compared with each other.
- **Requests, data, errors, cache, countries, pages** come from
  `httpRequestsAdaptiveGroups`, end-user traffic only.
- **Threats blocked** are firewall events with the action "block" from
  `firewallEventsAdaptive`. A `+` means Cloudflare's row limit was reached.
- **Cache hit rate** is the share of requests answered as hit, stale, updating or
  revalidated.
- **`~` before a number** means Cloudflare sampled the traffic and the number is
  its estimate.
- **Websites** are Dokploy domains, Traefik `Host()` labels, and proxied DNS
  records that are not wildcards. Other hostnames are left out everywhere,
  including the totals.
- **Restarts** are container restarts plus Swarm tasks that ended and were replaced.

## What it cannot show

- **Unknown bots.** The Free plan only marks bots that Cloudflare has verified, so
  only those are left out of the top pages. Bot scores need a paid plan.
- **Unique visitors.** Not included. Visits are not the same as people.
- **The last moments of a period.** Cloudflare may deliver some data late. Traffic
  from the last minutes before a report can be missing from it.
- **More than 10 deploys per app.** Dokploy keeps only the last 10. A `+` marks
  counts that may be higher.
- **Some restart counts outside Swarm.** They are counted from a saved number at
  the start of the period. It is missing on the first run, after a missed run, and
  when the report hours leave gaps or overlap.
- **A report in an hour that summer time skips.** If the clock jumps from 2 to 3 AM,
  a report set for 2 AM is not sent that day.
- **One-off containers.** A container started by hand without a restart policy is
  not listed after it stops, so a crash there gives no warning.
- **Apps on other Dokploy servers.** Only this server is covered.

Cloudflare does not publish the exact time range the Free plan allows per request.
The script asks for your limit on every run and splits its requests to fit.

## Security

- Secrets reach `curl` through stdin, so they never show in the process list. They
  are not printed or logged.
- `.env` is read as text and never executed.
- `install.sh` stops if anyone but root could change the files that run as root.
- Saved numbers, the lock and temp files can be read by root only.
- Everything uses https with certificate checks, except Dokploy on localhost.
- The services can write to `/var/lib/server-report` only. They see the project
  folder, but nothing else in `/root` or `/home`.
- Access to the Docker socket is as powerful as root, and systemd cannot narrow
  that. The script only uses Docker's read commands: `ps`, `info`, `inspect`,
  `stats`, `service ls`, `service inspect` and `service ps`.

## Tests

`test.sh` uses made-up data and fake `curl` and `docker` commands. It needs Linux
or WSL with `jq`, and no root:

```bash
bash test.sh
bash test.sh --keep test-output   # also saves the message JSON files
shellcheck *.sh
```
