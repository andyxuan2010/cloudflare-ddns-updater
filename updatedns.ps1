#requires -Version 5.1

# Cloudflare DDNS Updater (PowerShell)
# Version: 1.2.0
# Purpose:
#   Keep Cloudflare DNS A records synchronized with the current public IPv4
#   address for one or more base names across configured zones on Windows.
# Features:
#   - Safe environment/config-file based configuration with precedence rules.
#   - Cloudflare API updates with retries, timeouts, and response validation.
#   - IPv4 discovery with multiple public services and automatic fallback.
#   - Configurable file or UDP syslog logging with severity filtering.
# Maintainer: Andy Xuan@CCOE
#
# Change History:
#   2026-08-23 - v1.2.0 - Added multiple public IPv4 services with fallback
#                         and strengthened network validation.
#   2026-08-23 - v1.1.0 - Added the Windows PowerShell implementation with
#                         logging, retries, validation, and configuration parity.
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

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string[]]$BaseName,

    [Alias('h')]
    [switch]$Help,

    [switch]$Version
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ScriptName = Split-Path -Leaf $PSCommandPath
$script:ScriptDirectory = Split-Path -Parent $PSCommandPath
$script:ScriptVersion = '1.2.0'
$script:DefaultLogFile = Join-Path $script:ScriptDirectory (
    "{0}.log" -f [IO.Path]::GetFileNameWithoutExtension($script:ScriptName)
)
$script:ConfigFile = if ([string]::IsNullOrEmpty($env:CF_CONFIG_FILE)) {
    Join-Path $script:ScriptDirectory '.updatedns.conf'
} else {
    $env:CF_CONFIG_FILE
}
$script:ApiBaseUrl = if ([string]::IsNullOrEmpty($env:CF_API_BASE_URL)) {
    'https://api.cloudflare.com/client/v4'
} else {
    $env:CF_API_BASE_URL
}
$script:IpServiceUrls = @(
    'https://api4.ipify.org'
    'https://ifconfig.me/ip'
    'https://ipv4.icanhazip.com'
)
$script:ConnectTimeoutText = if ([string]::IsNullOrEmpty($env:CURL_CONNECT_TIMEOUT)) {
    '10'
} else {
    $env:CURL_CONNECT_TIMEOUT
}
$script:MaxTimeText = if ([string]::IsNullOrEmpty($env:CURL_MAX_TIME)) {
    '30'
} else {
    $env:CURL_MAX_TIME
}
$script:LogDestination = if ([string]::IsNullOrEmpty($env:CF_LOG_FILE)) {
    $script:DefaultLogFile
} else {
    $env:CF_LOG_FILE
}
$script:LogLevel = if ([string]::IsNullOrEmpty($env:CF_LOG_LEVEL)) {
    'INFO'
} else {
    $env:CF_LOG_LEVEL
}
$script:LogLevelValue = 20
$script:SyslogHost = if ([string]::IsNullOrEmpty($env:CF_SYSLOG_HOST)) {
    '127.0.0.1'
} else {
    $env:CF_SYSLOG_HOST
}
$script:SyslogPort = 514
$script:EnvironmentValues = @{}
$script:ConfigValues = @{}
$script:UpdatedCount = 0
$script:UnchangedCount = 0

function Get-EnvironmentValue {
    param([Parameter(Mandatory)][string]$Name)

    $value = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrEmpty($value)) {
        return $null
    }

    return $value
}

function Get-EffectiveSetting {
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][string]$DefaultValue
    )

    if ($script:EnvironmentValues.ContainsKey($Name)) {
        return $script:EnvironmentValues[$Name]
    }

    if ($script:ConfigValues.ContainsKey($Name)) {
        return $script:ConfigValues[$Name]
    }

    return $DefaultValue
}

function ConvertFrom-ConfigValue {
    param(
        [Parameter(Mandatory)][string]$Value,
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][int]$LineNumber
    )

    if ($Value.StartsWith("'")) {
        if (-not $Value.EndsWith("'")) {
            throw "Unclosed quote at ${ConfigPath}:${LineNumber}"
        }

        return $Value.Substring(1, $Value.Length - 2)
    }

    if ($Value.StartsWith('"')) {
        if (-not $Value.EndsWith('"')) {
            throw "Unclosed quote at ${ConfigPath}:${LineNumber}"
        }

        return $Value.Substring(1, $Value.Length - 2)
    }

    if ($Value -match '\s') {
        throw "Whitespace in config values must be quoted at ${ConfigPath}:${LineNumber}"
    }

    return $Value
}

function Read-ConfigFile {
    param([Parameter(Mandatory)][string]$ConfigPath)

    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        return
    }

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "Config path is not a regular file: ${ConfigPath}"
    }

    $lineNumber = 0
    foreach ($rawLine in Get-Content -LiteralPath $ConfigPath) {
        $lineNumber++
        $line = $rawLine.Trim()

        if ([string]::IsNullOrEmpty($line) -or $line.StartsWith('#')) {
            continue
        }

        if ($line -notmatch '^(CF_API_TOKEN|CF_ZONE_IDS|CF_LOG_FILE|CF_LOG_LEVEL)\s*=\s*(.*)$') {
            throw "Invalid config entry at ${ConfigPath}:${LineNumber}; expected a supported KEY=value entry"
        }

        $key = $Matches[1]
        $value = ConvertFrom-ConfigValue -Value $Matches[2] -ConfigPath $ConfigPath -LineNumber $LineNumber

        if (-not $script:ConfigValues.ContainsKey($key)) {
            $script:ConfigValues[$key] = $value
        }
    }
}

function Get-LogLevelValue {
    param([Parameter(Mandatory)][string]$Level)

    switch ($Level.ToUpperInvariant()) {
        'DEBUG' { return 10 }
        'INFO' { return 20 }
        'WARNING' { return 30 }
        'WARN' { return 30 }
        'ERROR' { return 40 }
        'CRITICAL' { return 50 }
        'FATAL' { return 50 }
        default { return $null }
    }
}

function Get-SyslogSeverity {
    param([Parameter(Mandatory)][string]$Level)

    switch ($Level.ToUpperInvariant()) {
        'DEBUG' { return 7 }
        'INFO' { return 6 }
        'WARNING' { return 4 }
        'WARN' { return 4 }
        'ERROR' { return 3 }
        'CRITICAL' { return 2 }
        'FATAL' { return 2 }
        default { throw "Unsupported syslog level: ${Level}" }
    }
}

function Send-SyslogMessage {
    param(
        [Parameter(Mandatory)][string]$Level,
        [Parameter(Mandatory)][string]$Timestamp,
        [Parameter(Mandatory)][string]$Message
    )

    $priority = 8 + (Get-SyslogSeverity -Level $Level)
    $hostname = if ([string]::IsNullOrEmpty($env:COMPUTERNAME)) { '-' } else { $env:COMPUTERNAME }
    $safeMessage = $Message -replace '[\r\n]+', ' '
    $payload = '<{0}>1 {1} {2} {3} - - - {4}' -f `
        $priority, $Timestamp, $hostname, $script:ScriptName, $safeMessage
    $bytes = [Text.Encoding]::UTF8.GetBytes($payload)
    $udpClient = $null

    try {
        $udpClient = New-Object System.Net.Sockets.UdpClient
        [void]$udpClient.Send($bytes, $bytes.Length, $script:SyslogHost, $script:SyslogPort)
    } finally {
        if ($null -ne $udpClient) {
            $udpClient.Dispose()
        }
    }
}

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )

    $normalizedLevel = $Level.ToUpperInvariant()
    $levelValue = Get-LogLevelValue -Level $normalizedLevel
    if ($null -eq $levelValue) {
        throw "Invalid log level: ${Level}"
    }

    if ($levelValue -lt $script:LogLevelValue) {
        return
    }

    $timestamp = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    try {
        if ($script:LogDestination.ToLowerInvariant() -eq 'syslog') {
            Send-SyslogMessage -Level $normalizedLevel -Timestamp $timestamp -Message $Message
        } else {
            $line = '{0} [{1}] {2}' -f $timestamp, $normalizedLevel, $Message
            Add-Content -LiteralPath $script:LogDestination -Value $line -Encoding UTF8
        }
    } catch {
        [Console]::Error.WriteLine("{0}: unable to write log: {1}" -f $script:ScriptName, $_.Exception.Message)
        throw
    }
}

function Initialize-Logging {
    $normalizedLevel = $script:LogLevel.ToUpperInvariant()
    switch ($normalizedLevel) {
        'WARN' { $normalizedLevel = 'WARNING' }
        'FATAL' { $normalizedLevel = 'CRITICAL' }
    }

    $levelValue = Get-LogLevelValue -Level $normalizedLevel
    if ($null -eq $levelValue) {
        throw 'CF_LOG_LEVEL must be DEBUG, INFO, WARNING, ERROR, or CRITICAL'
    }

    $script:LogLevel = $normalizedLevel
    $script:LogLevelValue = $levelValue

    if ($script:LogDestination.ToLowerInvariant() -eq 'syslog') {
        if ([string]::IsNullOrWhiteSpace($script:SyslogHost)) {
            throw 'CF_SYSLOG_HOST must not be empty'
        }

        $portText = if ([string]::IsNullOrEmpty($env:CF_SYSLOG_PORT)) { '514' } else { $env:CF_SYSLOG_PORT }
        if ($portText -notmatch '^\d+$' -or [int64]$portText -lt 1 -or [int64]$portText -gt 65535) {
            throw 'CF_SYSLOG_PORT must be an integer between 1 and 65535'
        }

        $script:SyslogPort = [int]$portText
        return
    }

    if ([string]::IsNullOrEmpty($script:LogDestination)) {
        throw 'CF_LOG_FILE must not be empty'
    }

    $parentDirectory = Split-Path -Parent $script:LogDestination
    if ([string]::IsNullOrEmpty($parentDirectory)) {
        $parentDirectory = (Get-Location).Path
    }

    if (-not (Test-Path -LiteralPath $parentDirectory -PathType Container)) {
        throw "Log directory does not exist: ${parentDirectory}"
    }

    $fileStream = $null
    try {
        $fileStream = [IO.File]::Open($script:LogDestination, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write)
    } finally {
        if ($null -ne $fileStream) {
            $fileStream.Dispose()
        }
    }
}

function Show-Usage {
    $usage = @"
Usage: .\updatedns.ps1 <BASE_NAME1> [<BASE_NAME2> ...]

Update Cloudflare A records for each base name in each configured zone.

Configuration sources:
  CF_API_TOKEN  Cloudflare API token with DNS edit permission
  CF_ZONE_IDS   Comma-separated Cloudflare zone IDs

  These can be provided as environment variables or in $($script:ConfigFile).
  Environment variables take precedence over values in the config file.

Config file format:
  CF_API_TOKEN='your-api-token'
  CF_ZONE_IDS='zone-id-1,zone-id-2'
  CF_LOG_FILE='$($script:DefaultLogFile)'
  CF_LOG_LEVEL='INFO'

  The file is optional, must contain simple KEY=value lines, and is never
  executed as PowerShell code.

Optional environment variables:
  CF_TTL               DNS TTL in seconds (default: 120)
  CF_PROXIED           Whether records should be proxied (default: false)
  CF_LOG_FILE          Log file path, or "syslog" (default: $($script:DefaultLogFile))
  CF_LOG_LEVEL         Minimum level: DEBUG, INFO, WARNING, ERROR, CRITICAL
                       (default: INFO)
  CF_SYSLOG_HOST       UDP syslog destination (default: $($script:SyslogHost))
  CF_SYSLOG_PORT       UDP syslog port (default: 514)
  CF_API_BASE_URL      Cloudflare API base URL
  CURL_CONNECT_TIMEOUT HTTP connection timeout in seconds (default: 10)
  CURL_MAX_TIME        HTTP request timeout in seconds (default: 30)

Examples:
  # Append INFO and higher messages to $($script:DefaultLogFile):
  `$env:CF_API_TOKEN='...'; `$env:CF_ZONE_IDS='zone-id-1,zone-id-2'
  .\updatedns.ps1 router nas

  # Write DEBUG and higher messages to a specific file:
  `$env:CF_LOG_FILE='C:\Logs\cloudflare-ddns.log'; `$env:CF_LOG_LEVEL='DEBUG'
  .\updatedns.ps1 router nas

  # Send INFO and higher messages to a syslog receiver:
  `$env:CF_LOG_FILE='syslog'; `$env:CF_SYSLOG_HOST='192.0.2.10'
  .\updatedns.ps1 router nas
"@
    [Console]::Out.WriteLine($usage)
}

function Show-Version {
    [Console]::Out.WriteLine(("{0} version {1}" -f $script:ScriptName, $script:ScriptVersion))
}

function Test-IPv4 {
    param([Parameter(Mandatory)][string]$Address)

    if ($Address -notmatch '^([0-9]{1,3}\.){3}[0-9]{1,3}$') {
        return $false
    }

    foreach ($octet in $Address.Split('.')) {
        if ([int]$octet -gt 255) {
            return $false
        }
    }

    return $true
}

function Invoke-RestMethodWithRetry {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][ValidateSet('GET', 'PUT')][string]$Method,
        [hashtable]$Headers,
        [AllowNull()][string]$Body
    )

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $parameters = @{
                Uri         = $Uri
                Method      = $Method
                TimeoutSec  = [int]$script:MaxTimeText
                ErrorAction = 'Stop'
            }

            if ($null -ne $Headers) {
                $parameters.Headers = $Headers
            }

            if ($null -ne $Body) {
                $parameters.ContentType = 'application/json'
                $parameters.Body = $Body
            }

            return Invoke-RestMethod @parameters
        } catch {
            if ($attempt -eq 3) {
                throw
            }

            Start-Sleep -Seconds 1
        }
    }
}

function Get-ExceptionDetail {
    param([Parameter(Mandatory)][System.Exception]$Exception)

    $errorDetailsProperty = $Exception.PSObject.Properties['ErrorDetails']
    $errorDetails = if ($null -ne $errorDetailsProperty) { $errorDetailsProperty.Value } else { $null }
    $rawErrorMessage = if ($null -ne $errorDetails) { [string]$errorDetails.Message } else { $null }

    if (-not [string]::IsNullOrEmpty($rawErrorMessage)) {
        try {
            $errorPayload = $rawErrorMessage | ConvertFrom-Json
            $messages = @($errorPayload.errors | ForEach-Object { $_.message } | Where-Object { $_ })
            if ($messages.Count -gt 0) {
                return ($messages -join '; ')
            }
        } catch {
            return $rawErrorMessage
        }
    }

    return if ([string]::IsNullOrEmpty($Exception.Message)) { 'unknown error' } else { $Exception.Message }
}

function Invoke-CloudflareRequest {
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'PUT')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][string]$Body
    )

    $requestUri = "{0}{1}" -f $script:ApiBaseUrl.TrimEnd('/'), $Path
    $headers = @{ Authorization = "Bearer $script:ApiToken" }
    Write-Log -Level DEBUG -Message ("Cloudflare API request: {0} {1}" -f $Method, $Path)

    try {
        $response = Invoke-RestMethodWithRetry -Uri $requestUri -Method $Method -Headers $headers -Body $Body
    } catch {
        $detail = Get-ExceptionDetail -Exception $_.Exception
        throw "Cloudflare API request failed: ${Method} ${Path} (${detail})"
    }

    if ($null -eq $response -or $response.success -ne $true) {
        $detail = if ($null -ne $response) {
            $messages = @($response.errors | ForEach-Object { $_.message } | Where-Object { $_ })
            if ($messages.Count -gt 0) { $messages -join '; ' } else { 'unknown Cloudflare API error' }
        } else {
            'empty Cloudflare API response'
        }

        throw "Cloudflare API request failed: ${Method} ${Path} (${detail})"
    }

    return $response
}

function Get-PublicIp {
    $lastError = $null

    foreach ($serviceUrl in $script:IpServiceUrls) {
        Write-Log -Level DEBUG -Message "Requesting the current public IPv4 address from ${serviceUrl}"

        try {
            $ip = Invoke-RestMethodWithRetry -Uri $serviceUrl -Method GET
            $ip = ([string]$ip).Trim()

            if (Test-IPv4 -Address $ip) {
                Write-Log -Level DEBUG -Message "Public IPv4 address obtained from ${serviceUrl}"
                return $ip
            }

            $lastError = 'The service returned an invalid IPv4 address'
            Write-Log -Level WARNING -Message "Public IPv4 service returned an invalid address: ${serviceUrl}"
        } catch {
            $lastError = $_.Exception.Message
            Write-Log -Level WARNING -Message "Public IPv4 service failed: ${serviceUrl} ($lastError)"
        }
    }

    throw "Unable to determine the public IPv4 address from all configured services. Last error: ${lastError}"
}

function Get-ZoneName {
    param([Parameter(Mandatory)][string]$ZoneId)

    $response = Invoke-CloudflareRequest -Method GET -Path "/zones/$([Uri]::EscapeDataString($ZoneId))"
    $domainName = [string]$response.result.name
    if ([string]::IsNullOrEmpty($domainName)) {
        throw "Cloudflare returned no domain name for zone ${ZoneId}"
    }

    return $domainName
}

function Get-DnsRecord {
    param(
        [Parameter(Mandatory)][string]$ZoneId,
        [Parameter(Mandatory)][string]$Fqdn
    )

    $encodedName = [Uri]::EscapeDataString($Fqdn)
    $path = "/zones/$([Uri]::EscapeDataString($ZoneId))/dns_records?type=A&name=$encodedName"
    $response = Invoke-CloudflareRequest -Method GET -Path $path
    $records = @($response.result)

    if ($records.Count -eq 0 -or $null -eq $records[0]) {
        throw "No A record found for ${Fqdn} in zone ${ZoneId}"
    }

    if ($records.Count -gt 1) {
        throw "Multiple A records found for ${Fqdn} in zone ${ZoneId}; refusing to choose one"
    }

    return $records[0]
}

function Update-DnsRecord {
    param(
        [Parameter(Mandatory)][string]$ZoneId,
        [Parameter(Mandatory)][string]$DomainName,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$PublicIp
    )

    $fqdn = if ($Name -eq '@') { $DomainName } else { "${Name}.${DomainName}" }
    Write-Log -Level INFO -Message "Checking ${fqdn} in zone ${ZoneId}"
    $record = Get-DnsRecord -ZoneId $ZoneId -Fqdn $fqdn

    $recordId = [string]$record.id
    if ([string]::IsNullOrEmpty($recordId)) {
        throw "DNS record ${fqdn} has no record ID"
    }

    $existingIp = [string]$record.content
    if ([string]::IsNullOrEmpty($existingIp)) {
        throw "DNS record ${fqdn} has no content"
    }

    if ($PublicIp -eq $existingIp) {
        Write-Log -Level INFO -Message "${fqdn} already points to ${PublicIp}; no update needed"
        $script:UnchangedCount++
        return
    }

    $payload = [ordered]@{
        type    = 'A'
        name    = $fqdn
        content = $PublicIp
        ttl     = $script:Ttl
        proxied = $script:Proxied
    } | ConvertTo-Json -Compress

    Write-Log -Level INFO -Message "Updating ${fqdn}: ${existingIp} -> ${PublicIp}"
    $path = "/zones/$([Uri]::EscapeDataString($ZoneId))/dns_records/$([Uri]::EscapeDataString($recordId))"
    [void](Invoke-CloudflareRequest -Method PUT -Path $path -Body $payload)
    Write-Log -Level INFO -Message "Updated ${fqdn} successfully"
    $script:UpdatedCount++
}

function Initialize-Settings {
    foreach ($key in @('CF_API_TOKEN', 'CF_ZONE_IDS', 'CF_LOG_FILE', 'CF_LOG_LEVEL')) {
        $environmentValue = Get-EnvironmentValue -Name $key
        if ($null -ne $environmentValue) {
            $script:EnvironmentValues[$key] = $environmentValue
        }
    }

    Read-ConfigFile -ConfigPath $script:ConfigFile
    $script:ApiToken = Get-EffectiveSetting -Name 'CF_API_TOKEN' -DefaultValue $null
    $script:ZoneIdText = Get-EffectiveSetting -Name 'CF_ZONE_IDS' -DefaultValue $null
    $script:TtlText = if ([string]::IsNullOrEmpty($env:CF_TTL)) { '120' } else { $env:CF_TTL }
    $script:ProxiedText = if ([string]::IsNullOrEmpty($env:CF_PROXIED)) { 'false' } else { $env:CF_PROXIED }
    $script:LogDestination = Get-EffectiveSetting -Name 'CF_LOG_FILE' -DefaultValue $script:DefaultLogFile
    $script:LogLevel = Get-EffectiveSetting -Name 'CF_LOG_LEVEL' -DefaultValue 'INFO'
}

function Validate-Configuration {
    if ([string]::IsNullOrEmpty($script:ApiToken)) {
        throw 'CF_API_TOKEN is not set'
    }

    if ([string]::IsNullOrEmpty($script:ZoneIdText)) {
        throw 'CF_ZONE_IDS is not set'
    }

    if ($script:TtlText -notmatch '^\d+$' -or [int64]$script:TtlText -le 0) {
        throw 'CF_TTL must be a positive integer'
    }

    $script:Ttl = [int64]$script:TtlText
    switch ($script:ProxiedText.ToLowerInvariant()) {
        'true' { $script:Proxied = $true }
        'false' { $script:Proxied = $false }
        default { throw 'CF_PROXIED must be true or false' }
    }

    if ($script:ConnectTimeoutText -notmatch '^\d+$' -or [int64]$script:ConnectTimeoutText -le 0) {
        throw 'CURL_CONNECT_TIMEOUT must be a positive integer'
    }

    if ($script:MaxTimeText -notmatch '^\d+$' -or [int64]$script:MaxTimeText -le 0) {
        throw 'CURL_MAX_TIME must be a positive integer'
    }

    $script:ZoneIds = @($script:ZoneIdText -split ',')
    if ($script:ZoneIds.Count -eq 0) {
        throw 'CF_ZONE_IDS does not contain any zone IDs'
    }

    foreach ($zoneId in $script:ZoneIds) {
        if ([string]::IsNullOrEmpty($zoneId) -or $zoneId -match '\s') {
            throw 'CF_ZONE_IDS contains an invalid zone ID'
        }
    }
}

function Validate-BaseNames {
    param([Parameter(Mandatory)][string[]]$Names)

    foreach ($name in $Names) {
        if ([string]::IsNullOrEmpty($name)) {
            throw 'Base names must not be empty'
        }

        if ($name.StartsWith('-')) {
            throw "Base names must not start with '-': ${name}"
        }

        if ($name -match '\s') {
            throw "Base names must not contain whitespace: ${name}"
        }
    }
}

function Invoke-Main {
    $names = @($BaseName | Where-Object { $null -ne $_ })
    if ($Help -or ($names.Count -eq 1 -and $names[0] -in @('-h', '--help'))) {
        Show-Usage
        return 0
    }

    if ($Version -or ($names.Count -eq 1 -and $names[0] -in @('-v', '--version'))) {
        Show-Version
        return 0
    }

    if ($names.Count -eq 0) {
        Show-Usage
        return 64
    }

    Validate-BaseNames -Names $names
    Initialize-Settings
    Initialize-Logging
    Validate-Configuration

    $publicIp = Get-PublicIp
    Write-Log -Level INFO -Message "Current public IPv4 address: ${publicIp}"
    $failedCount = 0

    foreach ($zoneId in $script:ZoneIds) {
        try {
            $domainName = Get-ZoneName -ZoneId $zoneId
        } catch {
            Write-Log -Level ERROR -Message $_.Exception.Message
            $failedCount++
            continue
        }

        Write-Log -Level INFO -Message "Using zone ${zoneId} (${domainName})"
        foreach ($name in $names) {
            try {
                Update-DnsRecord -ZoneId $zoneId -DomainName $domainName -Name $name -PublicIp $publicIp
            } catch {
                Write-Log -Level ERROR -Message $_.Exception.Message
                $failedCount++
            }
        }
    }

    Write-Log -Level INFO -Message ("Summary: {0} updated, {1} unchanged, {2} failed" -f `
        $script:UpdatedCount, $script:UnchangedCount, $failedCount)

    return [int]($failedCount -gt 0)
}

try {
    $exitCode = Invoke-Main
    exit $exitCode
} catch {
    try {
        Write-Log -Level ERROR -Message $_.Exception.Message
    } catch {
        [Console]::Error.WriteLine("{0}: {1}" -f $script:ScriptName, $_.Exception.Message)
    }

    exit 1
}
