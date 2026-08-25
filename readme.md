## Cloudflare DDNS updater

Both updater scripts are version 1.2.0 and use the same update and fallback
behavior.

### Prerequisites

#### Cloudflare account
#### Cloudflare API token

Create a token with DNS edit permission for the zones you want to update. Keep
the token out of source control. You can provide it through `CF_API_TOKEN` or
the local fallback config file described below.

#### Cloudflare zone IDs and DNS records

The script can be run any home linux based VM as a scheduled crontab job.

```sh
export CF_API_TOKEN='your-api-token'
export CF_ZONE_IDS='zone-id-1,zone-id-2'

./updatedns.sh <BASE_NAME1> [<BASE_NAME2> ...]
```

The command accepts one or more base names. For example, this updates the
`router` and `nas` records in every configured zone:

```sh
./updatedns.sh router nas
```

As a fallback, create `.updatedns.conf` in the same directory as
`updatedns.sh`:

```ini
CF_API_TOKEN='your-api-token'
CF_ZONE_IDS='zone-id-1,zone-id-2'
```

Environment variables take precedence over values in `.updatedns.conf`, so
either value can be overridden independently. The file is ignored by Git; on
Linux, protect it with `chmod 600 .updatedns.conf`. Set `CF_CONFIG_FILE` to
use a different config-file path.

The script discovers the public IPv4 address using `api4.ipify.org`, with
`ifconfig.me/ip` and `ipv4.icanhazip.com` as automatic fallbacks. It updates
the A record for each base name in each configured zone only if the public IPv4
address has changed. For example, `router` updates
`router.example1.com` and `router.example2.com` when both zones are listed in
`CF_ZONE_IDS`. Use `@` as the base name to update the zone apex record.

The public-IP services are tried in order. Each response must be a valid IPv4
address; request failures and invalid responses are logged and the next
service is tried. If all services fail, the run exits without changing DNS.
Before any DNS update, the current A record is read and compared with the
discovered address. If they match, no PUT request is sent.

The default DNS TTL is 120 seconds and records are not proxied. These can be
changed with `CF_TTL` and `CF_PROXIED`. See `./updatedns.sh --help` for all
available settings.

Logging defaults to `updatedns.log` in the same directory as `updatedns.sh`.
Set `CF_LOG_FILE` to use another file, or set it to `syslog` to send messages
through the system logger. The parent directory of a custom log file must
already exist and be writable. Syslog mode requires the `logger` command.

`CF_LOG_LEVEL` sets the minimum level to record, so `ERROR` records errors and
critical messages but omits informational messages. It accepts `DEBUG`, `INFO`,
`WARNING`, `ERROR`, or `CRITICAL` (default: `INFO`). For example:

To configure logging in `.updatedns.conf`, add the following optional lines:

```ini
CF_LOG_FILE='syslog'
CF_LOG_LEVEL='INFO'
```

```sh
# Use the default log file:
./updatedns.sh router nas

# Use a custom log file and include debug messages:
CF_LOG_FILE='/var/log/cloudflare-ddns.log' CF_LOG_LEVEL='DEBUG' \
  ./updatedns.sh router nas

# Send logs to syslog:
CF_LOG_FILE='syslog' CF_LOG_LEVEL='INFO' \
  ./updatedns.sh router nas

# Or put those settings in .updatedns.conf and run normally:
./updatedns.sh router nas
```

Run `./updatedns.sh --help` to see the complete command usage and all
configuration variables.

### Windows PowerShell

`updatedns.ps1` provides the same DDNS update workflow for Windows PowerShell
5.1 or PowerShell 7. Run it from PowerShell with one or more base names:

```powershell
$env:CF_API_TOKEN = 'your-api-token'
$env:CF_ZONE_IDS = 'zone-id-1,zone-id-2'
.\updatedns.ps1 router nas
```

It uses the same `.updatedns.conf` format, environment-variable precedence,
default `updatedns.log` location, public-IP fallback services, no-change check,
and `CF_LOG_LEVEL` values as the Bash script. Custom log files use
`CF_LOG_FILE`; syslog mode sends RFC 5424 UDP messages to `CF_SYSLOG_HOST` and
`CF_SYSLOG_PORT` (defaults: `127.0.0.1` and `514`). For example:

```powershell
$env:CF_LOG_FILE = 'C:\Logs\cloudflare-ddns.log'
$env:CF_LOG_LEVEL = 'DEBUG'
.\updatedns.ps1 router nas

# Or send logs to a syslog receiver:
$env:CF_LOG_FILE = 'syslog'
$env:CF_SYSLOG_HOST = '192.0.2.10'
.\updatedns.ps1 router nas
```

Use `.\updatedns.ps1 --help` for complete PowerShell command usage and
`.\updatedns.ps1 --version` to display the script version.

If Windows execution policy blocks local scripts, use a process-scoped bypass
for the current session or invocation:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\updatedns.ps1 router nas

# Alternatively:
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\updatedns.ps1 router nas
```

This is a homemade way to replace no-ip.com DDNS and avoid its two-week renewal
notice.

Cloudflare can host dns and email and simple website permanently free, with many addon services like CDN/WAF etc.

## Pipeline and usage summary

GitHub Actions is used only to publish the documentation page on pushes to
`main`; it never runs the DNS updater or receives Cloudflare credentials. The
runtime pipeline is the scheduled Bash or PowerShell command described above:
discover the public IPv4 address, compare the current A record, and update only
when the address changed.

For a first run, use `DRY_RUN` or a test zone, verify `CF_ZONE_IDS` and record
names, then schedule `updatedns.sh` with cron or `updatedns.ps1` with Task
Scheduler. Keep `.updatedns.conf` and logs outside source control.
