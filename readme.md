## Cloudflare DDNS updater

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

The script updates the A record for each base name in each configured zone if
the public IPv4 address has changed. For example, `router` updates
`router.example1.com` and `router.example2.com` when both zones are listed in
`CF_ZONE_IDS`. Use `@` as the base name to update the zone apex record.

The default DNS TTL is 120 seconds and records are not proxied. These can be
changed with `CF_TTL` and `CF_PROXIED`. See `./updatedns.sh --help` for all
available settings.

Logging defaults to `updatedns.log` in the same directory as `updatedns.sh`.
Set `CF_LOG_FILE` to use another file, or set it to `syslog` to send messages
through the system logger. `CF_LOG_LEVEL` sets the minimum level to record and
accepts `DEBUG`, `INFO`, `WARNING`, `ERROR`, or `CRITICAL` (default: `INFO`).
For example:

```sh
CF_LOG_FILE='/var/log/cloudflare-ddns.log' CF_LOG_LEVEL='WARNING' \
  ./updatedns.sh router nas

# Or configure the same settings in .updatedns.conf:
CF_LOG_FILE='syslog'
CF_LOG_LEVEL='INFO'
```

This is a homemade way to replace no-ip.com DDNS and avoid its two-week renewal
notice.

Cloudflare can host dns and email and simple website permanently free, with many addon services like CDN/WAF etc.
