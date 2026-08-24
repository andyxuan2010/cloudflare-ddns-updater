#!/usr/bin/env bash

# Cloudflare DDNS Updater
# Version: 1.2.0
# Purpose:
#   Keep Cloudflare DNS A records synchronized with the current public IPv4
#   address for one or more base names across configured zones.
# Features:
#   - Safe environment/config-file based configuration with precedence rules.
#   - Cloudflare API updates with retries, timeouts, and response validation.
#   - IPv4 discovery with multiple public services and automatic fallback.
#   - Configurable file or syslog logging with severity filtering.
# Maintainer: Andy Xuan@CCOE
#
# Change History:
#   2026-08-23 - v1.2.0 - Added multiple public IPv4 services with fallback
#                         and strengthened input and network validation.
#   2026-08-23 - v1.1.0 - Improved configuration and reliability; added
#                         configurable file/syslog logging and log levels.
#   2024-07-08 - v1.0.0 - Initial Cloudflare DDNS updater implementation.
#
# MIT License
#
# Copyright (c) 2026 Andy Xuan
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

set -Eeuo pipefail

# Configuration is supplied through the environment or the optional local
# .updatedns.conf file. Environment variables take precedence. CF_ZONE_IDS is
# a comma-separated list.
#
#   export CF_API_TOKEN='...'
#   export CF_ZONE_IDS='zone-id-1,zone-id-2'
#   ./updatedns.sh host1 host2

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd -P)"
readonly CONFIG_FILE="${CF_CONFIG_FILE:-${SCRIPT_DIR}/.updatedns.conf}"
readonly DEFAULT_LOG_FILE="${SCRIPT_DIR}/${SCRIPT_NAME%.sh}.log"
readonly CF_API_BASE_URL="${CF_API_BASE_URL:-https://api.cloudflare.com/client/v4}"
readonly -a IP_SERVICE_URLS=(
  'https://api4.ipify.org'
  'https://ifconfig.me/ip'
  'https://ipv4.icanhazip.com'
)
readonly CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-10}"
readonly CURL_MAX_TIME="${CURL_MAX_TIME:-30}"

TTL="${CF_TTL:-120}"
PROXIED="${CF_PROXIED:-false}"
LOG_DESTINATION="${CF_LOG_FILE:-${DEFAULT_LOG_FILE}}"
LOG_LEVEL="${CF_LOG_LEVEL:-INFO}"
LOG_LEVEL_VALUE=20

usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} <BASE_NAME1> [<BASE_NAME2> ...]

Update Cloudflare A records for each base name in each configured zone.

Configuration sources:
  CF_API_TOKEN  Cloudflare API token with DNS edit permission
  CF_ZONE_IDS   Comma-separated Cloudflare zone IDs

  These can be provided as environment variables or in ${CONFIG_FILE}.
  Environment variables take precedence over values in the config file.

Config file format:
  CF_API_TOKEN='your-api-token'
  CF_ZONE_IDS='zone-id-1,zone-id-2'
  CF_LOG_FILE='${DEFAULT_LOG_FILE}'
  CF_LOG_LEVEL='INFO'

  The file is optional, must contain simple KEY=value lines, and is never
  sourced as shell code. Keep it private; on Linux use: chmod 600 "${CONFIG_FILE}"

Optional environment variables:
  CF_TTL              DNS TTL in seconds (default: 120)
  CF_PROXIED          Whether records should be proxied (default: false)
  CF_LOG_FILE         Log file path, or "syslog" (default: ${DEFAULT_LOG_FILE})
  CF_LOG_LEVEL        Minimum level: DEBUG, INFO, WARNING, ERROR, CRITICAL
                      (default: INFO)
  CF_API_BASE_URL     Cloudflare API base URL
  CURL_CONNECT_TIMEOUT curl connection timeout in seconds (default: 10)
  CURL_MAX_TIME        curl request timeout in seconds (default: 30)

Examples:
  # Append INFO and higher messages to ${DEFAULT_LOG_FILE}:
  CF_API_TOKEN='...' CF_ZONE_IDS='zone-id-1,zone-id-2' \\
    ${SCRIPT_NAME} router nas

  # Write DEBUG and higher messages to a specific file:
  CF_LOG_FILE='/var/log/cloudflare-ddns.log' CF_LOG_LEVEL='DEBUG' \\
    ${SCRIPT_NAME} router nas

  # Send INFO and higher messages to syslog (requires logger):
  CF_LOG_FILE='syslog' CF_LOG_LEVEL='INFO' \\
    ${SCRIPT_NAME} router nas
EOF
}

log_level_value() {
  case "${1^^}" in
    DEBUG) printf '10' ;;
    INFO) printf '20' ;;
    WARNING|WARN) printf '30' ;;
    ERROR) printf '40' ;;
    CRITICAL|FATAL) printf '50' ;;
    *) return 1 ;;
  esac
}

syslog_priority() {
  case "${1^^}" in
    DEBUG) printf 'debug' ;;
    INFO) printf 'info' ;;
    WARNING|WARN) printf 'warning' ;;
    ERROR) printf 'err' ;;
    CRITICAL|FATAL) printf 'crit' ;;
    *) return 1 ;;
  esac
}

log() {
  local level="$1"
  local message
  local timestamp
  local level_value
  local priority
  shift

  level="${level^^}"
  level_value=$(log_level_value "$level") || {
    printf '%s: invalid log level: %s\n' "$SCRIPT_NAME" "$level" >&2
    return 1
  }

  if ((level_value < LOG_LEVEL_VALUE)); then
    return 0
  fi

  message="$*"
  timestamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

  if [[ "${LOG_DESTINATION,,}" == 'syslog' ]]; then
    priority=$(syslog_priority "$level") || return 1
    if ! logger --tag "$SCRIPT_NAME" --priority "user.${priority}" -- "${timestamp} [${level}] ${message}"; then
      printf '%s: unable to write to syslog\n' "$SCRIPT_NAME" >&2
      return 1
    fi
  elif ! printf '%s [%s] %s\n' "$timestamp" "$level" "$message" >>"$LOG_DESTINATION"; then
    printf '%s: unable to write to log file: %s\n' "$SCRIPT_NAME" "$LOG_DESTINATION" >&2
    return 1
  fi
}

log_error() {
  log ERROR "$*"
}

validate_logging_configuration() {
  case "${LOG_LEVEL^^}" in
    DEBUG|INFO|WARNING|ERROR|CRITICAL) ;;
    WARN) LOG_LEVEL='WARNING' ;;
    FATAL) LOG_LEVEL='CRITICAL' ;;
    *) die "CF_LOG_LEVEL must be DEBUG, INFO, WARNING, ERROR, or CRITICAL" ;;
  esac

  LOG_LEVEL_VALUE=$(log_level_value "$LOG_LEVEL")

  if [[ "${LOG_DESTINATION,,}" == 'syslog' ]]; then
    command -v logger >/dev/null 2>&1 || {
      printf '%s: CF_LOG_FILE=syslog requires the logger command\n' "$SCRIPT_NAME" >&2
      exit 1
    }
  else
    [[ -n "$LOG_DESTINATION" ]] || die "CF_LOG_FILE must not be empty"
    if ! : >>"$LOG_DESTINATION"; then
      printf '%s: cannot open log file: %s\n' "$SCRIPT_NAME" "$LOG_DESTINATION" >&2
      exit 1
    fi
  fi
}

die() {
  log_error "$*"
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

load_config_file() {
  local config_file="$1"
  local line
  local line_number=0
  local key
  local value

  [[ -e "$config_file" ]] || return 0
  [[ -f "$config_file" ]] || die "Config path is not a regular file: ${config_file}"

  while IFS= read -r line || [[ -n "$line" ]]; do
    line_number=$((line_number + 1))
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"

    [[ -z "$line" || "${line:0:1}" == '#' ]] && continue

    if [[ "$line" =~ ^(CF_API_TOKEN|CF_ZONE_IDS|CF_LOG_FILE|CF_LOG_LEVEL)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      value="${BASH_REMATCH[2]}"
    else
      die "Invalid config entry at ${config_file}:${line_number}; expected a supported KEY=value entry"
    fi

    if [[ "$value" == \'*\' ]]; then
      [[ "${value: -1}" == "'" ]] || die "Unclosed quote at ${config_file}:${line_number}"
      value="${value:1:${#value}-2}"
    elif [[ "$value" == \"*\" ]]; then
      [[ "${value: -1}" == '"' ]] || die "Unclosed quote at ${config_file}:${line_number}"
      value="${value:1:${#value}-2}"
    elif [[ "$value" == *[[:space:]]* ]]; then
      die "Whitespace in config values must be quoted at ${config_file}:${line_number}"
    fi

    if [[ "$key" == 'CF_API_TOKEN' && -z "${CF_API_TOKEN:-}" ]]; then
      CF_API_TOKEN="$value"
    elif [[ "$key" == 'CF_ZONE_IDS' && -z "${CF_ZONE_IDS:-}" ]]; then
      CF_ZONE_IDS="$value"
    elif [[ "$key" == 'CF_LOG_FILE' && -z "${CF_LOG_FILE:-}" ]]; then
      CF_LOG_FILE="$value"
    elif [[ "$key" == 'CF_LOG_LEVEL' && -z "${CF_LOG_LEVEL:-}" ]]; then
      CF_LOG_LEVEL="$value"
    fi
  done <"$config_file"
}

is_ipv4() {
  local ip="$1"
  local octet
  local -a octets

  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.' read -r -a octets <<<"$ip"

  for octet in "${octets[@]}"; do
    ((10#$octet <= 255)) || return 1
  done
}

api_error_message() {
  local payload="$1"
  local message

  message=$(jq -r '[.errors[]? | (.message // empty)] | join("; ")' <<<"$payload" 2>/dev/null) || message=""
  printf '%s' "${message:-unknown Cloudflare API error}"
}

# Make a Cloudflare API request and print the response body on success.
cf_api_request() {
  local method="$1"
  local path="$2"
  local response
  local body
  local http_status
  local curl_status=0
  local request_url="${CF_API_BASE_URL%/}${path}"

  shift 2

  log DEBUG "Cloudflare API request: ${method} ${path}"

  response=$(curl \
    --silent \
    --show-error \
    --location \
    --request "$method" \
    --header "Authorization: Bearer ${CF_API_TOKEN}" \
    --header 'Content-Type: application/json' \
    --connect-timeout "$CURL_CONNECT_TIMEOUT" \
    --max-time "$CURL_MAX_TIME" \
    --retry 3 \
    --retry-delay 1 \
    "$@" \
    --write-out $'\n%{http_code}' \
    "$request_url") || curl_status=$?

  if ((curl_status != 0)); then
    log_error "Cloudflare API request failed: ${method} ${path} (curl exit ${curl_status})"
    return 1
  fi

  http_status="${response##*$'\n'}"
  body="${response%$'\n'*}"

  if [[ ! "$http_status" =~ ^2[0-9]{2}$ ]]; then
    log_error "Cloudflare API request returned HTTP ${http_status}: ${method} ${path} ($(api_error_message "$body"))"
    return 1
  fi

  printf '%s' "$body"
}

get_public_ip() {
  local service_url
  local ip
  local raw_ip
  local curl_status

  for service_url in "${IP_SERVICE_URLS[@]}"; do
    log DEBUG "Requesting the current public IPv4 address from ${service_url}"
    curl_status=0

    raw_ip=$(curl \
      --fail \
      --silent \
      --show-error \
      --location \
      --connect-timeout "$CURL_CONNECT_TIMEOUT" \
      --max-time "$CURL_MAX_TIME" \
      --retry 3 \
      --retry-delay 1 \
      "$service_url") || curl_status=$?

    if ((curl_status != 0)); then
      log WARNING "Public IPv4 service failed: ${service_url} (curl exit ${curl_status})"
      continue
    fi

    ip="${raw_ip//$'\r'/}"
    ip="${ip//$'\n'/}"
    ip="${ip//$'\t'/}"
    ip="${ip// /}"

    if is_ipv4 "$ip"; then
      log DEBUG "Public IPv4 address obtained from ${service_url}"
      printf '%s' "$ip"
      return 0
    fi

    log WARNING "Public IPv4 service returned an invalid address: ${service_url}"
  done

  return 1
}

get_zone_name() {
  local zone_id="$1"
  local response
  local domain_name

  response=$(cf_api_request GET "/zones/${zone_id}") || return 1

  if ! jq -e '.success == true' >/dev/null <<<"$response"; then
    log_error "Cloudflare could not read zone ${zone_id}: $(api_error_message "$response")"
    return 1
  fi

  if ! domain_name=$(jq -er '.result.name // empty' <<<"$response"); then
    log_error "Cloudflare returned no domain name for zone ${zone_id}"
    return 1
  fi

  printf '%s' "$domain_name"
}

get_record() {
  local zone_id="$1"
  local fqdn="$2"
  local response
  local record_count

  response=$(cf_api_request GET "/zones/${zone_id}/dns_records" \
    --get \
    --data-urlencode 'type=A' \
    --data-urlencode "name=${fqdn}") || return 1

  if ! jq -e '.success == true' >/dev/null <<<"$response"; then
    log_error "Cloudflare could not read DNS record ${fqdn} in zone ${zone_id}: $(api_error_message "$response")"
    return 1
  fi

  if ! record_count=$(jq -er '(.result // []) | length' <<<"$response"); then
    log_error "Cloudflare returned an invalid DNS record response for ${fqdn} in zone ${zone_id}"
    return 1
  fi

  if ((record_count == 0)); then
    log_error "No A record found for ${fqdn} in zone ${zone_id}"
    return 1
  elif ((record_count > 1)); then
    log_error "Multiple A records found for ${fqdn} in zone ${zone_id}; refusing to choose one"
    return 1
  fi

  jq -ce '.result[0]' <<<"$response"
}

update_dns_record() {
  local zone_id="$1"
  local domain_name="$2"
  local base_name="$3"
  local public_ip="$4"
  local fqdn
  local record
  local record_id
  local existing_ip
  local payload
  local response

  if [[ "$base_name" == '@' ]]; then
    fqdn="$domain_name"
  else
    fqdn="${base_name}.${domain_name}"
  fi

  log INFO "Checking ${fqdn} in zone ${zone_id}"

  record=$(get_record "$zone_id" "$fqdn") || return 1

  if ! record_id=$(jq -er '.id // empty' <<<"$record"); then
    log_error "DNS record ${fqdn} has no record ID"
    return 1
  fi

  if ! existing_ip=$(jq -er '.content // empty' <<<"$record"); then
    log_error "DNS record ${fqdn} has no content"
    return 1
  fi

  if [[ "$public_ip" == "$existing_ip" ]]; then
    log INFO "${fqdn} already points to ${public_ip}; no update needed"
    unchanged_count=$((unchanged_count + 1))
    return 0
  fi

  if ! payload=$(jq -cn \
    --arg name "$fqdn" \
    --arg content "$public_ip" \
    --argjson ttl "$TTL" \
    --argjson proxied "$PROXIED" \
    '{type: "A", name: $name, content: $content, ttl: $ttl, proxied: $proxied}'); then
    log_error "Could not construct the update payload for ${fqdn}"
    return 1
  fi

  log INFO "Updating ${fqdn}: ${existing_ip} -> ${public_ip}"
  response=$(cf_api_request PUT "/zones/${zone_id}/dns_records/${record_id}" \
    --data "$payload") || return 1

  if ! jq -e '.success == true' >/dev/null <<<"$response"; then
    log_error "Cloudflare rejected the update for ${fqdn}: $(api_error_message "$response")"
    return 1
  fi

  log INFO "Updated ${fqdn} successfully"
  updated_count=$((updated_count + 1))
}

validate_configuration() {
  local zone_id

  [[ -n "${CF_API_TOKEN:-}" ]] || die "CF_API_TOKEN is not set"
  [[ -n "${CF_ZONE_IDS:-}" ]] || die "CF_ZONE_IDS is not set"

  [[ "$TTL" =~ ^[0-9]+$ ]] || die "CF_TTL must be a positive integer"
  ((TTL > 0)) || die "CF_TTL must be greater than zero"

  [[ "$CURL_CONNECT_TIMEOUT" =~ ^[0-9]+$ ]] || die "CURL_CONNECT_TIMEOUT must be a positive integer"
  ((CURL_CONNECT_TIMEOUT > 0)) || die "CURL_CONNECT_TIMEOUT must be greater than zero"

  [[ "$CURL_MAX_TIME" =~ ^[0-9]+$ ]] || die "CURL_MAX_TIME must be a positive integer"
  ((CURL_MAX_TIME > 0)) || die "CURL_MAX_TIME must be greater than zero"

  case "${PROXIED,,}" in
    true|false) PROXIED="${PROXIED,,}" ;;
    *) die "CF_PROXIED must be true or false" ;;
  esac

  IFS=',' read -r -a ZONE_IDS <<<"$CF_ZONE_IDS"
  (( ${#ZONE_IDS[@]} > 0 )) || die "CF_ZONE_IDS does not contain any zone IDs"

  for zone_id in "${ZONE_IDS[@]}"; do
    [[ -n "$zone_id" && "$zone_id" != *[[:space:]]* ]] || die "CF_ZONE_IDS contains an invalid zone ID"
  done
}

validate_arguments() {
  local base_name

  if (($# == 0)); then
    usage >&2
    exit 64
  fi

  if (($# == 1)) && [[ "$1" == '-h' || "$1" == '--help' ]]; then
    usage
    exit 0
  fi

  for base_name in "$@"; do
    [[ -n "$base_name" ]] || die "Base names must not be empty"
    [[ "$base_name" != -* ]] || die "Base names must not start with '-': ${base_name}"
    [[ "$base_name" != *[[:space:]]* ]] || die "Base names must not contain whitespace: ${base_name}"
  done
}

main() {
  local public_ip
  local zone_id
  local domain_name
  local base_name
  local failed_count=0
  updated_count=0
  unchanged_count=0

  validate_arguments "$@"
  load_config_file "$CONFIG_FILE"
  LOG_DESTINATION="${CF_LOG_FILE:-${DEFAULT_LOG_FILE}}"
  LOG_LEVEL="${CF_LOG_LEVEL:-INFO}"
  validate_logging_configuration
  validate_configuration
  require_command curl
  require_command jq

  if ! public_ip=$(get_public_ip); then
    die "Unable to determine the public IPv4 address from all configured services"
  fi
  log INFO "Current public IPv4 address: ${public_ip}"

  for zone_id in "${ZONE_IDS[@]}"; do
    if ! domain_name=$(get_zone_name "$zone_id"); then
      failed_count=$((failed_count + 1))
      continue
    fi

    log INFO "Using zone ${zone_id} (${domain_name})"

    for base_name in "$@"; do
      if ! update_dns_record "$zone_id" "$domain_name" "$base_name" "$public_ip"; then
        failed_count=$((failed_count + 1))
      fi
    done
  done

  log INFO "Summary: ${updated_count} updated, ${unchanged_count} unchanged, ${failed_count} failed"
  ((failed_count == 0)) || exit 1
}

main "$@"
