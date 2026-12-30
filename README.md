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

You never have to edit the code. Every setting is in one file, and the parts you
do not set up are simply left out.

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

## 2. Copy the files to the server

Replace `YOUR_VPS_IP` with the address of your server and run this in the folder
with these files. It works the same in PowerShell on Windows and in a terminal on
Mac or Linux:

```bash
ssh root@YOUR_VPS_IP "mkdir -p /root/server-report-src"
scp report.sh install.sh uninstall.sh README.md .env.example server-report.service server-report.timer.in server-check.service server-check.timer.in root@YOUR_VPS_IP:/root/server-report-src/
```

## 3. Install

On the server, as root:

```bash
bash /root/server-report-src/install.sh   # installs, and creates the settings file
nano /root/.server-report.env             # fill in the webhook, keys and times
bash /opt/server-report/install.sh        # applies the times, sends a test message
```

The test message lists what answered and when the next report comes. If it does
not arrive, `install.sh` says why.

`install.sh` is safe to run again and never overwrites your settings. The only
thing it downloads is `jq`, from Ubuntu's own packages.

| What | Where |
| --- | --- |
| Code | `/opt/server-report` |
| Settings and secrets | `/root/.server-report.env` (root only, chmod 600) |
| Saved numbers, full report | `/var/lib/server-report/state.json` |
| Saved numbers, hourly check | `/var/lib/server-report/check-state.json` |
| Timers | `/etc/systemd/system/server-report.timer` and `server-check.timer` |

## Settings

All settings are plain `KEY=value` lines in `/root/.server-report.env`. Only the
webhook is required. A value still containing `YOUR_` counts as empty. The script
refuses to run if anyone but root can read the file.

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
`/opt/server-report/install.sh` again. The timers cannot read the settings file, so
`install.sh` writes them. Other settings work from the next run.

`REPORT_HOURS` and `REPORT_WINDOW_HOURS` belong together. For reports at 9 AM and
9 PM that leave no gaps, use `REPORT_HOURS=9,21` and `REPORT_WINDOW_HOURS=12`.
`install.sh` tells you when they leave gaps or overlap.

## Try it

Test message, to see if everything is connected. A second webhook is tested too. It
runs only when you start it or run `install.sh`, and does not touch saved numbers:

```bash
/opt/server-report/report.sh --test
```

Dry run. It collects real data and prints the message, but sends and saves nothing:

```bash
/opt/server-report/report.sh --dry-run
/opt/server-report/report.sh --check --dry-run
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

## Update and remove

**Update:** copy the files again as in step 2, then run
`bash /root/server-report-src/install.sh`. Settings and saved numbers stay. It sends
the test message once at the end.

**Remove:**

```bash
bash /opt/server-report/uninstall.sh          # keeps settings and saved numbers
bash /opt/server-report/uninstall.sh --purge  # deletes those too
```

Then delete `/root/server-report-src`, and the webhook, token and API key in Slack,
Cloudflare and Dokploy.

## When it warns

- An app is down, unhealthy, or restarted 3 or more times in the period
- A deploy failed. The hourly check calls it fixed only after a later good deploy
- A website had more server errors (5xx) than `MAX_5XX_ERRORS` in the period
- A disk is fuller than `MAX_DISK_PERCENT`, or less memory than
  `MIN_FREE_MEMORY_MB` is available
- Cloudflare, Docker or Dokploy did not answer. The full report says so right
  away, the hourly check after 2 failed checks in a row

Red is for apps and deploys, yellow for the rest. Apps you stopped on purpose get
a grey dot and no warning. While a source is not answering, its open problems stay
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
- The settings file is read as text and never executed.
- Saved numbers, the lock and temp files can be read by root only.
- Everything uses https with certificate checks, except Dokploy on localhost.
- The services can write to `/var/lib/server-report` only, and see nothing of
  `/root` except the settings file.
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
