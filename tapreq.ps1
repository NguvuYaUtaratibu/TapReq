#Requires -Version 5.1
<#
.SYNOPSIS
    TapReq - a lightweight HTTP request tester living in the Windows system tray.
    Fire requests with one click from the taskbar corner without opening a browser window.

.DESCRIPTION
    The tray icon stays resident. Left-click pops up a compact panel (clicking anywhere outside
    dismisses it), or press the global hotkey Ctrl+Alt+G.
    Clicking a row sends an HTTP request; requests run in a background runspace pool,
    so the UI never freezes. Response bodies are intentionally not displayed - only the
    status code and elapsed time are reported, on each row and in a summary strip.

.PARAMETER SendOnce
    CLI mode: send a single request by name (fuzzy match) or index and exit,
    printing a JSON result for scripting.

.PARAMETER ConfigPath
    Path to the config file. Defaults to config.json next to this script.

.PARAMETER SelfTest
    Load the config, build the UI objects, print SELFTEST OK and exit
    (no window shown, no tray icon left behind).

.NOTES
    See config.example.json for the config format (GET/POST/PUT/DELETE, custom
    headers and body). For daily use, run start-hidden.vbs (no console window).
    The tray context menu toggles "Start with Windows".
    The whole folder is portable - move or copy it anywhere and paths adapt.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [string]$SendOnce = '',
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

#------------------------------------------------------------
# Paths
#------------------------------------------------------------
$appDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($ConfigPath)) { $ConfigPath = Join-Path $appDir 'config.json' }
$vbsPath = Join-Path $appDir 'start-hidden.vbs'
$startupDir = [Environment]::GetFolderPath('Startup')
$lnkPath = Join-Path $startupDir 'TapReq.lnk'

#------------------------------------------------------------
# Request core (a self-contained script block, shared by the synchronous path and the background runspace path)
#   Returns an object with: ok / status / statusText / error / elapsedMs / url / method
#------------------------------------------------------------
$script:RequestCore = {
    param(
        [string]$Url,
        [string]$Method = 'GET',
        [string]$Body = '',
        $Headers = $null,
        [int]$TimeoutSec = 10,
        $CancelSlot = $null
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $out = [pscustomobject]@{
        ok = $false; status = 0; statusText = ''; error = ''
        elapsedMs = 0; url = $Url; method = $Method; cancelled = $false
    }
    if ($Method -notmatch '^(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)$') { $Method = 'GET'; $out.method = 'GET' }

    # Fallback: "localhost" can resolve to ::1 while the service only listens on IPv4 - retry once with 127.0.0.1
    $targets = New-Object 'System.Collections.Generic.List[string]'
    [void]$targets.Add($Url)
    if ($Url -match '(?i)^https?://localhost(:|/|$)') {
        [void]$targets.Add(($Url -replace '(?i)^http://localhost', 'http://127.0.0.1' -replace '(?i)^https://localhost', 'https://127.0.0.1'))
    }

    $lastErr = ''
    foreach ($t in $targets) {
        if ($CancelSlot -ne $null -and $CancelSlot.Cancelled) { $out.cancelled = $true; break }
        $req = $null
        try {
            if ($t -like 'https://*') {
                # This is a debugging tool, so accept self-signed certificates and do not stall on TLS validation
                [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
            }
            # HttpWebRequest (instead of Invoke-WebRequest) lets the UI thread Abort() an in-flight request
            $req = [System.Net.HttpWebRequest]::Create($t)
            # Publish the request immediately so Abort can reach it even right after launch
            if ($CancelSlot -ne $null) {
                $CancelSlot.Req = $req
                if ($CancelSlot.Cancelled) { $req.Abort(); $out.cancelled = $true; break }
            }
            $req.Method = $Method
            $req.Timeout = [Math]::Max(1, $TimeoutSec) * 1000
            $req.ReadWriteTimeout = [Math]::Max(1, $TimeoutSec) * 1000
            $req.UserAgent = 'TapReq/1.0'
            $req.AllowAutoRedirect = $true
            $req.KeepAlive = $false
            if ($Headers -is [System.Collections.IDictionary] -and $Headers.Count -gt 0) {
                foreach ($hk in $Headers.Keys) {
                    $hv = [string]$Headers[$hk]
                    if ($hk -ieq 'User-Agent') { $req.UserAgent = $hv }
                    elseif ($hk -ieq 'Host' -or $hk -ieq 'Content-Length' -or $hk -ieq 'Connection') { continue }
                    else { try { $req.Headers.Add([string]$hk, $hv) } catch { } }
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($Body)) {
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
                $req.ContentLength = $bytes.Length
                $rs = $req.GetRequestStream()
                try { $rs.Write($bytes, 0, $bytes.Length) } finally { try { $rs.Close() } catch { } }
            }
            $resp = $req.GetResponse()
            $out.ok = $true
            $out.status = [int]$resp.StatusCode
            $out.statusText = [string]$resp.StatusDescription
            $out.url = $t
            try { $resp.Close() } catch { }
            $lastErr = ''
            break
        } catch {
            if ($CancelSlot -ne $null -and $CancelSlot.Cancelled) { $out.cancelled = $true; break }
            # PS 5.1 wraps WebException in MethodInvocationException - check both layers
            $wex = $_.Exception -as [System.Net.WebException]
            if ($wex -eq $null -and $_.Exception.InnerException -ne $null) {
                $wex = $_.Exception.InnerException -as [System.Net.WebException]
            }
            if ($wex -ne $null -and $wex.Status -eq [System.Net.WebExceptionStatus]::RequestAborted) {
                $out.cancelled = $true
                break
            }
            $lastErr = $_.Exception.Message
            $respEx = $null
            try { if ($wex -ne $null) { $respEx = $wex.Response } } catch { $respEx = $null }
            if ($respEx -ne $null -and $respEx.StatusCode) {
                # The server answered but the HTTP layer failed (404/500, ...) - a meaningful status code, no need to try another address
                $out.status = [int]$respEx.StatusCode
                $out.statusText = [string]$respEx.StatusDescription
                $out.url = $t
                $lastErr = "HTTP $([int]$respEx.StatusCode)"
                try { $respEx.Close() } catch { }
                break
            }
            # Connection level error (refused / timeout / DNS) -> try the next candidate address
        } finally {
            if ($CancelSlot -ne $null) { $CancelSlot.Req = $null }
        }
    }
    if ($out.cancelled) { $out.error = 'CANCELLED' } else { $out.error = $lastErr }
    $out.elapsedMs = [int]$sw.Elapsed.TotalMilliseconds
    $out
}

#------------------------------------------------------------
# Configuration
#------------------------------------------------------------
$script:DefaultConfigJson = @'
{
  "version": 2,
  "hotkey": "Ctrl+Alt+G",
  "timeoutSec": 10,
  "tabs": [
    {
      "name": "httpbin.org",
      "color": "#E8F1FF",
      "items": [
        {
          "name": "GET /get",
          "method": "GET",
          "url": "https://httpbin.org/get",
          "body": "",
          "headers": {},
          "params": [
            { "key": "source", "value": "tapreq", "hot": true, "options": ["tapreq", "cli", "test"] }
          ]
        },
        {
          "name": "GET /status",
          "method": "GET",
          "url": "https://httpbin.org/status",
          "body": "",
          "headers": {},
          "params": [
            { "key": "code", "value": "200", "hot": true, "options": ["200", "204", "404", "500"] }
          ]
        },
        {
          "name": "POST /post",
          "method": "POST",
          "url": "https://httpbin.org/post",
          "body": "{\"hello\":\"tapreq\"}",
          "headers": { "Content-Type": "application/json" },
          "params": []
        }
      ]
    },
    {
      "name": "jsonplaceholder.typicode.com",
      "color": "#EAF7EE",
      "items": [
        {
          "name": "List posts",
          "method": "GET",
          "url": "https://jsonplaceholder.typicode.com/posts",
          "body": "",
          "headers": {},
          "params": [
            { "key": "userId", "value": "1", "hot": true, "options": ["1", "2", "3"] }
          ]
        },
        {
          "name": "Get post by id",
          "method": "GET",
          "url": "https://jsonplaceholder.typicode.com/posts/1",
          "body": "",
          "headers": {},
          "params": []
        }
      ]
    },
    {
      "name": "localhost:3000",
      "color": "#FFF3E6",
      "items": [
        {
          "name": "Local health",
          "method": "GET",
          "url": "/health",
          "body": "",
          "headers": {},
          "params": [
            { "key": "verbose", "value": "1", "hot": true, "options": ["0", "1"] }
          ]
        }
      ]
    },
    {
      "name": "postman-echo.com",
      "color": "#F3E8FF",
      "items": [
        {
          "name": "Echo GET",
          "method": "GET",
          "url": "https://postman-echo.com/get",
          "body": "",
          "headers": {},
          "params": [
            { "key": "foo", "value": "bar", "hot": true, "options": ["bar", "tapreq", "demo"] }
          ]
        },
        {
          "name": "Echo POST",
          "method": "POST",
          "url": "https://postman-echo.com/post",
          "body": "{\"from\":\"tapreq\"}",
          "headers": { "Content-Type": "application/json" },
          "params": []
        }
      ]
    },
    {
      "name": "dummyjson.com",
      "color": "#FDE8E8",
      "items": [
        {
          "name": "List products",
          "method": "GET",
          "url": "https://dummyjson.com/products",
          "body": "",
          "headers": {},
          "params": [
            { "key": "limit", "value": "10", "hot": true, "options": ["5", "10", "20"] }
          ]
        },
        {
          "name": "Create product",
          "method": "POST",
          "url": "https://dummyjson.com/products/add",
          "body": "{\"title\":\"TapReq\"}",
          "headers": { "Content-Type": "application/json" },
          "params": []
        }
      ]
    },
    {
      "name": "api.github.com",
      "color": "#E8FBFB",
      "items": [
        {
          "name": "Zen",
          "method": "GET",
          "url": "https://api.github.com/zen",
          "body": "",
          "headers": {},
          "params": []
        },
        {
          "name": "Get repo",
          "method": "GET",
          "url": "https://api.github.com/repos/octocat/Hello-World",
          "body": "",
          "headers": {},
          "params": []
        }
      ]
    }
  ]
}
'@

# Limits for "Add URL" and the tab colour palette (7 sockets is the capacity of the slanted strip)
$script:tabPalette = @('#E8F1FF', '#EAF7EE', '#FFF3E6', '#F3E8FF', '#FDE8E8', '#E8FBFB', '#FCE8F3')
$script:maxAddUrlLength = 2048   # total URL length cap: keeps out oversized parameters such as base64 images
$script:maxSockets = 7           # socket tab cap

function Get-AppConfig {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
                # First run, or the config went missing: write the built-in default so the tool recovers on its own
        Set-Content -LiteralPath $Path -Value $script:DefaultConfigJson -Encoding UTF8
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        $cfg = $raw | ConvertFrom-Json
    } catch {
                throw "Failed to parse the config file ($Path): $($_.Exception.Message)"
    }
        if ($null -eq $cfg) { throw "The config file is empty: $Path" }

    # Fill in the defaults
    if (-not $cfg.PSObject.Properties['timeoutSec'] -or -not $cfg.timeoutSec) {
        Add-Member -InputObject $cfg -NotePropertyName timeoutSec -NotePropertyValue 10 -Force
    }
    if (-not $cfg.PSObject.Properties['hotkey'] -or -not $cfg.hotkey) {
        Add-Member -InputObject $cfg -NotePropertyName hotkey -NotePropertyValue 'Ctrl+Alt+G' -Force
    }

    $palette = $script:tabPalette

        # v1 -> v2 migration: flat items are grouped automatically by the socket (host:port) of their URL
    if ((-not $cfg.PSObject.Properties['tabs'] -or $null -eq $cfg.tabs) -and
        ($cfg.PSObject.Properties['items'] -and $cfg.items)) {
        $buckets = @{}
        $order = New-Object 'System.Collections.Generic.List[string]'
        foreach ($it in @($cfg.items)) {
                        $sock = 'Other'
            if ([string]$it.url -match '(?i)^https?://([^/?#]+)') { $sock = $Matches[1] }
            if (-not $buckets.ContainsKey($sock)) {
                $buckets[$sock] = New-Object System.Collections.ArrayList
                [void]$order.Add($sock)
            }
            [void]$buckets[$sock].Add($it)
        }
        $migrated = New-Object System.Collections.ArrayList
        $mi = 0
        foreach ($sock in $order) {
            [void]$migrated.Add([pscustomobject]@{
                name  = $sock
                color = $palette[$mi % $palette.Count]
                items = @($buckets[$sock])
            })
            $mi++
        }
        Add-Member -InputObject $cfg -NotePropertyName tabs -NotePropertyValue @($migrated) -Force
    }
    if (-not $cfg.PSObject.Properties['tabs'] -or $null -eq $cfg.tabs) {
        Add-Member -InputObject $cfg -NotePropertyName tabs -NotePropertyValue @() -Force
    }

        # Normalise: tab name and colour, item defaults, headers hashtable
    $ti = 0
    foreach ($tab in @($cfg.tabs)) {
        if (-not $tab.PSObject.Properties['name'] -or -not $tab.name) {
                        Add-Member -InputObject $tab -NotePropertyName name -NotePropertyValue ('Socket ' + ($ti + 1)) -Force
        }
        $colorOk = ($tab.PSObject.Properties['color'] -and ([string]$tab.color -match '^#[0-9A-Fa-f]{6}$'))
        if (-not $colorOk) {
            Add-Member -InputObject $tab -NotePropertyName color -NotePropertyValue $palette[$ti % $palette.Count] -Force
        }
        if (-not $tab.PSObject.Properties['items'] -or $null -eq $tab.items) {
            Add-Member -InputObject $tab -NotePropertyName items -NotePropertyValue @() -Force
        }
        foreach ($it in @($tab.items)) {
            if (-not $it.PSObject.Properties['method'] -or -not $it.method) {
                Add-Member -InputObject $it -NotePropertyName method -NotePropertyValue 'GET' -Force
            }
            if (-not $it.PSObject.Properties['body']) {
                Add-Member -InputObject $it -NotePropertyName body -NotePropertyValue '' -Force
            }
            $ht = @{}
            if ($it.PSObject.Properties['headers'] -and $it.headers) {
                foreach ($pr in $it.headers.PSObject.Properties) { $ht[[string]$pr.Name] = [string]$pr.Value }
            }
            Add-Member -InputObject $it -NotePropertyName headers -NotePropertyValue $ht -Force

                        # Split the URL into a base and query params. Explicit params win, otherwise the query string is parsed (legacy configs)
            $urlStr = [string]$it.url
            $baseStr = $urlStr
            $queryStr = ''
            $qi = $urlStr.IndexOf('?')
            if ($qi -ge 0) { $baseStr = $urlStr.Substring(0, $qi); $queryStr = $urlStr.Substring($qi + 1) }
            $plist = New-Object System.Collections.ArrayList
            if ($it.PSObject.Properties['params'] -and $null -ne $it.params) {
                foreach ($pp in @($it.params)) {
                    if ($null -eq $pp) { continue }
                    $pkey = ''
                    if ($pp.PSObject.Properties['key']) { $pkey = [string]$pp.key }
                    $pval = ''
                    if ($pp.PSObject.Properties['value']) { $pval = [string]$pp.value }
                    $pen = $true
                    if ($pp.PSObject.Properties['enabled']) { $pen = [bool]$pp.enabled }
                    $phot = $false
                    if ($pp.PSObject.Properties['hot']) { $phot = [bool]$pp.hot }
                    $popts = @()
                    if ($pp.PSObject.Properties['options'] -and $pp.options) {
                        $popts = @($pp.options | ForEach-Object { [string]$_ })
                    }
                    [void]$plist.Add([pscustomobject]@{ key = $pkey; value = $pval; enabled = $pen; hot = $phot; options = $popts })
                }
            } elseif ($queryStr -ne '') {
                foreach ($pair in (ConvertFrom-QueryString -Query $queryStr)) {
                    [void]$plist.Add([pscustomobject]@{ key = [string]$pair.key; value = [string]$pair.value; enabled = $true; hot = $false; options = @() })
                }
            }
            Add-Member -InputObject $it -NotePropertyName base -NotePropertyValue $baseStr -Force
            Add-Member -InputObject $it -NotePropertyName params -NotePropertyValue @($plist.ToArray()) -Force
            Add-Member -InputObject $it -NotePropertyName socket -NotePropertyValue ([string]$tab.name) -Force
            Add-Member -InputObject $it -NotePropertyName id -NotePropertyValue ([string]$tab.name + '|' + [string]$it.name) -Force
        }
        $ti++
    }
    $cfg
}

#------------------------------------------------------------
# URL parameter model
#   item.base   = the base URL without the query string (the scheme may be omitted, it may be a bare path)
#   item.params = @( @{key,value,enabled,hot,options} ... )
#   item.socket = the owning socket (the tab name, e.g. localhost:3000 / api.example.com)
#   On send the query string is rebuilt from the enabled params (Get-ItemUrl); values are appended verbatim
#   Scheme inference: domain sockets and hosts default to https, localhost / IP / host:port to http;
#            an explicit scheme is kept as-is, and a bare path (/x) is attached to its socket
#   Params with hot=true show up as chips on the row for quick editing
#------------------------------------------------------------
function Get-SocketDefaultScheme {
    param([string]$Socket)
    $h = [string]$Socket
        # Strip :port (only when the last segment is numeric); IPv6 and other multi-colon hosts are left alone
    if ($h -match '^(?<host>[^:]+):(?<port>\d+)$') { $h = $Matches['host'] }
        # Multi-label domains (api.example.com, alphabetic TLD) -> https; localhost / IP / single-label host -> http
    if ($h -match '^(?=.{1,253}$)([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$') {
        return 'https'
    }
    return 'http'
}

function Resolve-ItemBase {
    param($Item)
    $base = ''
    if ($Item.PSObject.Properties['base'] -and $Item.base) { $base = [string]$Item.base }
    if ([string]::IsNullOrEmpty($base) -and $Item.PSObject.Properties['url'] -and $Item.url) {
        $base = [string]$Item.url
    }
    if ([string]::IsNullOrEmpty($base)) { return '' }
        # A scheme that is already present is kept as-is (an explicit http:// is not rewritten to https)
    if ($base -match '^[a-zA-Z][a-zA-Z0-9+.\-]*://') { return $base }
    $socket = ''
    if ($Item.PSObject.Properties['socket'] -and $Item.socket) { $socket = [string]$Item.socket }
        # A bare path (/foo) -> attached to the socket that owns it
    if ($base.StartsWith('/')) {
        if ($socket -eq '') { return $base }
        return ((Get-SocketDefaultScheme $socket) + '://' + $socket + $base)
    }
        # host[:port]/path without a scheme -> infer the scheme from the host type (domain -> https, otherwise http)
    $hostPart = $base
    if ($base -match '^([^/?#]+)') { $hostPart = $Matches[1] }
    return ((Get-SocketDefaultScheme $hostPart) + '://' + $base)
}
function ConvertFrom-QueryString {
    param([string]$Query)
    $list = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrEmpty($Query)) { return , @() }
    foreach ($pair in ($Query -split '&')) {
        if ($pair.Length -eq 0) { continue }
        $eq = $pair.IndexOf('=')
        if ($eq -ge 0) {
            $k = $pair.Substring(0, $eq); $v = $pair.Substring($eq + 1)
        } else {
            $k = $pair; $v = ''
        }
        [void]$list.Add([pscustomobject]@{ key = $k; value = $v })
    }
    , @($list.ToArray())
}

function ConvertTo-QueryString {
    param($Params)
    $pairs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($p in @($Params)) {
        if ($null -eq $p) { continue }
        $k = [string]$p.key
        if ([string]::IsNullOrWhiteSpace($k)) { continue }
        $en = $true
        if ($p.PSObject.Properties['enabled']) { $en = [bool]$p.enabled }
        if (-not $en) { continue }
        [void]$pairs.Add($k + '=' + [string]$p.value)
    }
    if ($pairs.Count -eq 0) { return '' }
    return ($pairs -join '&')
}

function Get-ItemUrl {
    param($Item)
    # Scheme inference and base URL resolution (domain -> https, bare path -> socket) all funnel through here
    $base = Resolve-ItemBase -Item $Item
    $q = ConvertTo-QueryString -Params $Item.params
    if ($q -eq '') { return $base }
    if ($base -match '\?') { return $base + '&' + $q }
    return $base + '?' + $q
}

#------------------------------------------------------------
# Add URL (paste and store): validation + duplicate check + socket merge
#   plan = read only pre-check result (shown live in the dialog and tested directly by SelfTest)
#   Only Add-UrlItemToConfig really changes the config object
#------------------------------------------------------------
function ConvertTo-DedupeKey {
    param([string]$Url)
    # Dedupe key: base only (query string / fragment ignored), scheme filled in, host lower cased, default port dropped, trailing slash trimmed
    $u = [string]$Url
    $u = $u.Trim()
    if ($u -eq '') { return '' }
    $scheme = ''
    $rest = $u
    if ($u -match '^(?i)([a-z][a-z0-9+.\-]*)://(.*)$') {
        $scheme = $Matches[1].ToLower()
        $rest = $Matches[2]
    }
    $rest = ($rest -split '#')[0]
    $authority = $rest
    $path = ''
    $cut = $rest.IndexOfAny([char[]]@('/', '?'))
    if ($cut -ge 0) {
        $authority = $rest.Substring(0, $cut)
        $path = $rest.Substring($cut)
    }
    $qi = $path.IndexOf('?')
    if ($qi -ge 0) { $path = $path.Substring(0, $qi) }
    if ($scheme -eq '') { $scheme = Get-SocketDefaultScheme $authority }
    $hostPart = $authority
    $port = ''
    if ($authority -match '^(?<h>\[[^\]]+\]|[^:]+):(?<p>\d+)$') {
        $hostPart = $Matches['h']; $port = $Matches['p']
    }
    $hostPart = $hostPart.ToLower()
    if (($scheme -eq 'http' -and $port -eq '80') -or ($scheme -eq 'https' -and $port -eq '443')) { $port = '' }
    $path = $path.TrimEnd('/')
    $key = $scheme + '://' + $hostPart
    if ($port -ne '') { $key += ':' + $port }
    $key += $path
    return $key
}

function Get-AddUrlPlan {
    param([string]$RawUrl, $Config)
    $plan = [pscustomobject]@{
        ok = $false; error = ''; rawLength = 0
        base = ''; socket = ''; name = ''; params = @()
        tabMode = ''; tabIndex = -1; tabName = ''; dedupeKey = ''
    }
    $u = ''
    if ($RawUrl -ne $null) { $u = [string]$RawUrl }
    $u = $u.Trim()
    $plan.rawLength = $u.Length
    if ($u -eq '') { $plan.error = 'Paste a URL'; return $plan }
    if ($u -match '\s') { $plan.error = 'The URL must not contain spaces or line breaks'; return $plan }
    if ($u.Length -gt $script:maxAddUrlLength) {
        $plan.error = ('URL is too long (' + $u.Length + ' / ' + $script:maxAddUrlLength + ' chars) - looks like an oversized parameter such as base64, rejected')
        return $plan
    }
    # Scheme: only http / https are accepted; when omitted it is inferred with the socket rules
    $scheme = ''
    $rest = $u
    if ($u -match '^(?i)([a-z][a-z0-9+.\-]*)://') {
        $scheme = $Matches[1].ToLower()
        if ($scheme -ne 'http' -and $scheme -ne 'https') {
            $plan.error = 'Only http / https links are supported'
            return $plan
        }
        $rest = $u.Substring($Matches[0].Length)
    }
    $rest = ($rest -split '#')[0]
    $authority = $rest
    $tail = ''
    $cut = $rest.IndexOfAny([char[]]@('/', '?'))
    if ($cut -ge 0) { $authority = $rest.Substring(0, $cut); $tail = $rest.Substring($cut) }
    $path = $tail
    $query = ''
    $qi = $tail.IndexOf('?')
    if ($qi -ge 0) { $path = $tail.Substring(0, $qi); $query = $tail.Substring($qi + 1) }
    if ($authority -eq '') { $plan.error = 'Missing host / socket'; return $plan }
    $mHost = [regex]::Match($authority, '^(?<h>\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9](?:[A-Za-z0-9._\-]*[A-Za-z0-9])?)(?::(?<p>\d{1,5}))?$')
    if (-not $mHost.Success) { $plan.error = 'Invalid host or port: ' + $authority; return $plan }
    $socketHost = $mHost.Groups['h'].Value.ToLower()
    $portStr = ''
    if ($mHost.Groups['p'].Success) {
        $pn = [int]$mHost.Groups['p'].Value
        if ($pn -lt 1 -or $pn -gt 65535) { $plan.error = 'Port out of range: ' + $mHost.Groups['p'].Value; return $plan }
        if (-not (($scheme -eq 'http' -and $pn -eq 80) -or ($scheme -eq 'https' -and $pn -eq 443))) { $portStr = [string]$pn }
    }
    $socket = $socketHost
    if ($portStr -ne '') { $socket += ':' + $portStr }
    if ($scheme -ne '') { $base = $scheme + '://' + $socket + $path } else { $base = $socket + $path }

    # Dedupe key: the same base means the same endpoint, even when the parameters differ
    $key = ConvertTo-DedupeKey -Url $base
    $plan.dedupeKey = $key
    $tabs = @($Config.tabs)
    foreach ($tab in $tabs) {
        foreach ($it in @($tab.items)) {
            if ($null -eq $it) { continue }
            $itBase = ''
            if ($it.PSObject.Properties['base'] -and $it.base) { $itBase = [string]$it.base }
            elseif ($it.PSObject.Properties['url'] -and $it.url) { $itBase = [string]$it.url }
            if ($itBase -eq '') { continue }
            $itKey = ConvertTo-DedupeKey -Url (Resolve-ItemBase -Item $it)
            if ($itKey -eq $key) {
                $plan.error = ('Already configured: [' + [string]$tab.name + '] ' + [string]$it.name + ' (only the parameters differ - edit the parameters of the existing row instead)')
                return $plan
            }
        }
    }

    # Socket merge: join an existing tab, or create a new one (subject to the cap)
    $foundIdx = -1
    for ($i = 0; $i -lt $tabs.Count; $i++) {
        if ([string]$tabs[$i].name -ieq $socket) { $foundIdx = $i; break }
    }
    if ($foundIdx -ge 0) {
        $plan.tabMode = 'existing'; $plan.tabIndex = $foundIdx; $plan.tabName = [string]$tabs[$foundIdx].name
    } else {
        if ($tabs.Count -ge $script:maxSockets) {
            $plan.error = ('Already ' + $tabs.Count + ' sockets (the cap is ' + $script:maxSockets + ') - cannot create another tab')
            return $plan
        }
        $plan.tabMode = 'new'; $plan.tabIndex = -1; $plan.tabName = $socket
    }

    # Name: last path segment; host name when empty / root path; duplicates in the same tab get (2)(3)...
    $nm = ''
    $seg = $path.TrimEnd('/')
    if ($seg -match '([^/]+)$') { $nm = $Matches[1] }
    if ($nm -eq '') { $nm = $socketHost }
    try { $nm = [System.Uri]::UnescapeDataString($nm) } catch { }
    if ($nm.Length -gt 36) { $nm = $nm.Substring(0, 36) }
    $taken = @{}
    if ($foundIdx -ge 0) {
        foreach ($it2 in @($tabs[$foundIdx].items)) {
            if ($null -ne $it2) { $taken[([string]$it2.name).ToLower()] = $true }
        }
    }
    $cand = $nm; $suffix = 2
    while ($taken.ContainsKey($cand.ToLower())) { $cand = $nm + ' (' + $suffix + ')'; $suffix++ }

    $plist = @()
    if ($query -ne '') {
        foreach ($pair in (ConvertFrom-QueryString -Query $query)) {
            $plist += [pscustomobject]@{ key = [string]$pair.key; value = [string]$pair.value; enabled = $true; hot = $false; options = @() }
        }
    }
    $plan.ok = $true
    $plan.base = $base
    $plan.socket = $socket
    $plan.name = $cand
    $plan.params = $plist
    return $plan
}

function Add-UrlItemToConfig {
    param($Config, $Plan)
    if ($null -eq $Plan -or -not $Plan.ok) { return $null }
    $item = [pscustomobject]@{
        name = [string]$Plan.name
        method = 'GET'
        url = [string]$Plan.base
        body = ''
        headers = @{}
        params = @($Plan.params)
        base = [string]$Plan.base
        socket = [string]$Plan.socket
        id = ([string]$Plan.socket + '|' + [string]$Plan.name)
    }
    $tabs = @($Config.tabs)
    if ($Plan.tabMode -eq 'existing' -and $Plan.tabIndex -ge 0 -and $Plan.tabIndex -lt $tabs.Count) {
        $tab = $tabs[$Plan.tabIndex]
        $items = @($tab.items)
        $items += $item
        Add-Member -InputObject $tab -NotePropertyName items -NotePropertyValue $items -Force
        return $tab
    }
    # New tab: take the first colour of the palette that is not in use yet
    $used = @{}
    foreach ($t in $tabs) {
        if ($t.PSObject.Properties['color']) { $used[([string]$t.color).ToUpper()] = $true }
    }
    $color = $script:tabPalette[$tabs.Count % $script:tabPalette.Count]
    foreach ($c in $script:tabPalette) {
        if (-not $used.ContainsKey($c.ToUpper())) { $color = $c; break }
    }
    $newTab = [pscustomobject][ordered]@{
        name = [string]$Plan.socket
        color = [string]$color
        items = @($item)
    }
    $tabs += $newTab
    Add-Member -InputObject $Config -NotePropertyName tabs -NotePropertyValue @($tabs) -Force
    return $newTab
}

#------------------------------------------------------------
# Parameter history (history.json): the most recent value per key, so the editor dropdown picks it instantly
#------------------------------------------------------------
$script:historyPath = Join-Path $appDir 'history.json'
$script:history = @{}

function Load-ParamHistory {
    $script:history = @{}
    if (-not (Test-Path -LiteralPath $script:historyPath)) { return }
    try {
        $h = Get-Content -LiteralPath $script:historyPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($h) {
            foreach ($pr in $h.PSObject.Properties) {
                $script:history[[string]$pr.Name] = @($pr.Value | ForEach-Object { [string]$_ })
            }
        }
    } catch { }
}

function Save-ParamHistory {
    try {
        $obj = @{}
        foreach ($k in $script:history.Keys) { $obj[[string]$k] = @($script:history[$k]) }
        ConvertTo-Json -InputObject ([pscustomobject]$obj) -Depth 5 |
            Set-Content -LiteralPath $script:historyPath -Encoding UTF8
    } catch { }
}

function Get-ParamHistory {
    param($Item, [string]$ParamKey)
    $k = ([string]$Item.id) + '|' + $ParamKey
    if ($script:history.ContainsKey($k)) { return , @($script:history[$k]) }
    , @()
}

function Add-ParamHistory {
    param($Item, [string]$ParamKey, [string]$Value, [switch]$NoSave)
    if ([string]::IsNullOrWhiteSpace($ParamKey) -or [string]::IsNullOrEmpty($Value)) { return }
    $k = ([string]$Item.id) + '|' + $ParamKey
    $list = New-Object 'System.Collections.Generic.List[string]'
    [void]$list.Add($Value)
    if ($script:history.ContainsKey($k)) {
        foreach ($old in @($script:history[$k])) {
            if ($old -ne $Value -and $list.Count -lt 8) { [void]$list.Add([string]$old) }
        }
    }
    $script:history[$k] = $list.ToArray()
    if (-not $NoSave) { Save-ParamHistory }
}

Load-ParamHistory

#------------------------------------------------------------
# Save the config ("save as new default" writes back to config.json; the base and the params become the new default)
#------------------------------------------------------------
function Save-Config {
    $tabsOut = @()
    foreach ($tab in @($script:cfg.tabs)) {
        $itemsOut = @()
        foreach ($it in @($tab.items)) {
            $paramsOut = @()
            foreach ($p in @($it.params)) {
                $pk = [string]$p.key
                if ([string]::IsNullOrWhiteSpace($pk)) { continue }
                $po = [ordered]@{ key = $pk; value = [string]$p.value }
                if ($p.hot) { $po['hot'] = $true }
                if (-not $p.enabled) { $po['enabled'] = $false }
                if (@($p.options).Count -gt 0) { $po['options'] = @($p.options) }
                $paramsOut += [pscustomobject]$po
            }
            $hdrs = [ordered]@{}
            foreach ($hk in @($it.headers.Keys)) { $hdrs[[string]$hk] = [string]$it.headers[$hk] }
            $itemsOut += [pscustomobject][ordered]@{
                name    = [string]$it.name
                method  = [string]$it.method
                url     = [string]$it.base
                body    = [string]$it.body
                headers = [pscustomobject]$hdrs
                params  = @($paramsOut)
            }
        }
        $tabsOut += [pscustomobject][ordered]@{
            name  = [string]$tab.name
            color = [string]$tab.color
            items = @($itemsOut)
        }
    }
    $out = [pscustomobject][ordered]@{
        version    = 2
        hotkey     = [string]$script:cfg.hotkey
        timeoutSec = [int]$script:cfg.timeoutSec
        tabs       = @($tabsOut)
    }
    ConvertTo-Json -InputObject $out -Depth 10 | Set-Content -LiteralPath $ConfigPath -Encoding UTF8
}

# Remove an item from the tab collection; drop the tab as well when it becomes empty (a pure function, so the self test can exercise it)
function Remove-ItemFromTabs {
    param($Tabs, $Item)
    $newTabs = @()
    foreach ($t in @($Tabs)) {
        $keep = @()
        foreach ($i in @($t.items)) {
            if ($i -ne $Item) { $keep += $i }
        }
        $t.items = $keep
        if (@($keep).Count -gt 0) { $newTabs += $t }
    }
    return , @($newTabs)
}

# '#RRGGBB' -> System.Drawing.Color (must be called after Add-Type)
function ConvertTo-DrawingColor {
    param([string]$Hex, [System.Drawing.Color]$Fallback)
    if ($Hex -match '^#([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})$') {
        return [System.Drawing.Color]::FromArgb(255,
            [Convert]::ToInt32($Matches[1], 16),
            [Convert]::ToInt32($Matches[2], 16),
            [Convert]::ToInt32($Matches[3], 16))
    }
    return $Fallback
}

#------------------------------------------------------------
# Hotkey parsing: 'Ctrl+Alt+G' -> an array of virtual key codes
#------------------------------------------------------------
function Convert-HotkeyToVk {
    param([string]$Hotkey)
    $map = @{
        'Ctrl' = 0x11; 'Control' = 0x11; 'Alt' = 0x12; 'Shift' = 0x10
        'Win' = 0x5B; 'Space' = 0x20; 'Tab' = 0x09; 'Esc' = 0x1B
    }
    $keys = New-Object 'System.Collections.Generic.List[int]'
    foreach ($part in ($Hotkey -split '\+')) {
        $p = $part.Trim()
        if ($p.Length -eq 0) { continue }
        if ($map.ContainsKey($p)) { [void]$keys.Add([int]$map[$p]) }
        elseif ($p.Length -eq 1) { [void]$keys.Add([int][char]$p.ToUpper()) }
        elseif ($p -match '^[Ff](\d{1,2})$') {
            $n = [int]$Matches[1]
            if ($n -ge 1 -and $n -le 12) { [void]$keys.Add(0x70 + $n - 1) }
        } else { return $null }
    }
    if ($keys.Count -lt 2) { return $null }
    , $keys.ToArray()
}

#------------------------------------------------------------
# CLI mode: -SendOnce (never enters the UI)
#------------------------------------------------------------
if (-not [string]::IsNullOrWhiteSpace($SendOnce)) {
    $cfg = Get-AppConfig -Path $ConfigPath
    $flat = New-Object System.Collections.ArrayList
    foreach ($t in @($cfg.tabs)) { foreach ($it in @($t.items)) { [void]$flat.Add($it) } }
    $itemList = @($flat)
    $picked = $null
    if ($SendOnce -match '^\d+$') {
        $idx = [int]$SendOnce
        if ($idx -ge 0 -and $idx -lt $itemList.Count) { $picked = $itemList[$idx] }
    } else {
        $exact = @($itemList | Where-Object { $_.name -eq $SendOnce })
        if ($exact.Count -gt 0) { $picked = $exact[0] }
        else {
            $fuzzy = @($itemList | Where-Object { $_.name -like "*$SendOnce*" })
            if ($fuzzy.Count -gt 0) { $picked = $fuzzy[0] }
        }
    }
    if ($null -eq $picked) {
                Write-Output ('{"ok":false,"error":"No matching item: ' + ($SendOnce -replace '"', '\"') + '"}')
        exit 2
    }
    $sendUrl = Get-ItemUrl -Item $picked
    $res = & $script:RequestCore -Url $sendUrl -Method $picked.method -Body ([string]$picked.body) -Headers $picked.headers -TimeoutSec ([int]$cfg.timeoutSec)
    $res | ConvertTo-Json -Compress
    if ($res.ok) { exit 0 } else { exit 1 }
}

#------------------------------------------------------------
# Assemblies & P/Invoke
#------------------------------------------------------------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

Add-Type -MemberDefinition @'
[DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
'@ -Name NativeKey -Namespace TrayUtil -ErrorAction SilentlyContinue

$script:colors = @{
    Hover   = [System.Drawing.Color]::FromArgb(234, 242, 255)
    Busy    = [System.Drawing.Color]::FromArgb(255, 249, 230)
    Ok      = [System.Drawing.Color]::FromArgb(232, 248, 236)
    Err     = [System.Drawing.Color]::FromArgb(253, 236, 236)
    Header  = [System.Drawing.Color]::FromArgb(240, 242, 245)
    Gray    = [System.Drawing.Color]::FromArgb(120, 128, 140)
    Green   = [System.Drawing.Color]::FromArgb(34, 160, 82)
    Red     = [System.Drawing.Color]::FromArgb(214, 69, 69)
    Orange  = [System.Drawing.Color]::FromArgb(218, 145, 30)
    Line    = [System.Drawing.Color]::FromArgb(228, 231, 236)
}
$script:fontMain = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$script:fontBold = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
$script:fontSmall = New-Object System.Drawing.Font('Microsoft YaHei UI', 8)
$script:fontTiny = New-Object System.Drawing.Font('Microsoft YaHei UI', 8, [System.Drawing.FontStyle]::Bold)

#------------------------------------------------------------
# Tray icon (drawn at runtime, so there is no external .ico dependency)
# A blue rounded square with a white 45 degree chain link, so it does not look like a media player triangle
#------------------------------------------------------------
function New-TrayIcon {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = 'AntiAlias'
        $g.Clear([System.Drawing.Color]::Transparent)
        $s = 1.0

                # blue rounded-square background
        $bg = New-Object System.Drawing.Drawing2D.GraphicsPath
        $r = 7.0
        $x = 2.0; $y = 2.0; $w = 28.0; $h = 28.0
        $bg.AddArc($x, $y, $r * 2, $r * 2, 180, 90)
        $bg.AddArc($x + $w - $r * 2, $y, $r * 2, $r * 2, 270, 90)
        $bg.AddArc($x + $w - $r * 2, $y + $h - $r * 2, $r * 2, $r * 2, 0, 90)
        $bg.AddArc($x, $y + $h - $r * 2, $r * 2, $r * 2, 90, 90)
        $bg.CloseFigure()
        $brush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 36, 110, 220))
        $g.FillPath($brush, $bg)

                # white chain: two interlocking 45 degree capsule rings
        $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::White, [float](3.0 * $s))
        $pen.StartCap = 'Round'
        $pen.EndCap = 'Round'
        $pen.LineJoin = 'Round'

        $g.TranslateTransform(16 * $s, 16 * $s)
        $g.RotateTransform(-45)

        foreach ($dx in @((-5.2 * $s), (5.2 * $s))) {
            $link = New-Object System.Drawing.Drawing2D.GraphicsPath
            $lx = $dx - 6.5 * $s; $ly = -3.6 * $s; $lw = 13 * $s; $lh = 7.2 * $s; $lr = 3.6 * $s
            $link.AddArc($lx, $ly, $lr * 2, $lr * 2, 180, 90)
            $link.AddArc($lx + $lw - $lr * 2, $ly, $lr * 2, $lr * 2, 270, 90)
            $link.AddArc($lx + $lw - $lr * 2, $ly + $lh - $lr * 2, $lr * 2, $lr * 2, 0, 90)
            $link.AddArc($lx, $ly + $lh - $lr * 2, $lr * 2, $lr * 2, 90, 90)
            $link.CloseFigure()
            $g.DrawPath($pen, $link)
        }
        $g.ResetTransform()
    } finally { $g.Dispose() }
    $icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
    return $icon
}

#------------------------------------------------------------
# Load the configuration
#------------------------------------------------------------
function Reload-Config {
    $script:cfg = Get-AppConfig -Path $ConfigPath
    $script:hotkeyVks = Convert-HotkeyToVk -Hotkey ([string]$script:cfg.hotkey)
    if ($null -eq $script:hotkeyVks) {
                $script:hotkeyVks = @(0x11, 0x12, 0x47)  # fallback: Ctrl+Alt+G
    }
}

Reload-Config

#------------------------------------------------------------
# CLI self test: a quick validation entry point next to -SendOnce (it builds the UI objects and then exits)
#------------------------------------------------------------
#   (-SelfTest is evaluated once the UI has been built; here we only make sure that the config loads)
if ($SelfTest) {
    Write-Output ("CONFIG: " + $ConfigPath)
    Write-Output ("TABS  : " + (@($script:cfg.tabs).Count))
    foreach ($t in @($script:cfg.tabs)) {
        Write-Output ("  - [{0}] {1} ({2} items)" -f $t.name, $t.color, @($t.items).Count)
    }
    Write-Output ("HOTKEY: " + $script:cfg.hotkey)
}

#------------------------------------------------------------
# Background request runspace pool + status polling
#------------------------------------------------------------
$script:pool = [runspacefactory]::CreateRunspacePool(1, 8)
$script:pool.Open()
$script:pending = New-Object System.Collections.ArrayList   # @{PS;Handle;Row;Item}
$script:busyRows = New-Object System.Collections.ArrayList
$script:rows = New-Object System.Collections.ArrayList

function Start-ItemRequest {
    param($Row)
    if ($script:busyRows -contains $Row) { return }
    $tag = $Row.Tag
    [void]$script:busyRows.Add($Row)
    $Row.BackColor = $script:colors.Busy
    $tag.status.Text = '...'
    $tag.status.ForeColor = $script:colors.Orange
    try {
        $finalUrl = Get-ItemUrl -Item $tag.item
        foreach ($p in @($tag.item.params)) {
            if ($p.enabled -and -not [string]::IsNullOrWhiteSpace([string]$p.key)) {
                Add-ParamHistory -Item $tag.item -ParamKey ([string]$p.key) -Value ([string]$p.value) -NoSave
            }
        }
        Save-ParamHistory
        $ps = [powershell]::Create()
        $ps.RunspacePool = $script:pool
        $slot = @{ Req = $null; Cancelled = $false }
        [void]$ps.AddScript($script:RequestCore).
            AddArgument([string]$finalUrl).
            AddArgument([string]$tag.item.method).
            AddArgument([string]$tag.item.body).
            AddArgument($tag.item.headers).
            AddArgument([int]$script:cfg.timeoutSec).
            AddArgument($slot)
        $handle = $ps.BeginInvoke()
        [void]$script:pending.Add([pscustomobject]@{
            PS = $ps; Handle = $handle; Row = $Row; Item = $tag.item; Url = $finalUrl
            CancelSlot = $slot; CancelledAt = $null
        })
        if ($script:btnAbort -ne $null) { $script:btnAbort.Enabled = ($script:pending.Count -gt 0) }
        if ($script:statusLabel -ne $null) {
            $script:statusLabel.Text = ('Sending... ' + $tag.item.method + ' ' + $finalUrl)
            $script:statusLabel.ForeColor = $script:colors.Orange
        }
    } catch {
        $script:busyRows.Remove($Row)
        $Row.BackColor = $script:colors.Err
        $tag.status.Text = 'ERR'
        $tag.status.ForeColor = $script:colors.Red
    }
}

# Client-side abort: Abort() the underlying connection and update the UI immediately;
# stopping the pipeline is deferred to pollTimer so the click never blocks the UI thread.
function Cancel-PendingRequests {
    param($OnlyRow = $null)
    $n = 0
    foreach ($job in @($script:pending)) {
        if ($OnlyRow -ne $null -and $job.Row -ne $OnlyRow) { continue }
        if ($job.CancelSlot -ne $null) {
            $job.CancelSlot.Cancelled = $true
            try { if ($job.CancelSlot.Req -ne $null) { $job.CancelSlot.Req.Abort() } } catch { }
        }
        $job.CancelledAt = [DateTime]::UtcNow
        # Optimistic update: show "Aborted" on click instead of waiting for the pipeline to unwind
        $tag = $job.Row.Tag
        $script:busyRows.Remove($job.Row)
        $job.Row.BackColor = $script:colors.Busy
        $tag.status.Text = 'Aborted'
        $tag.status.ForeColor = $script:colors.Orange
        $script:flashTimer.Start()
        $n++
    }
    $active = @($script:pending | Where-Object { $_.CancelSlot -eq $null -or -not $_.CancelSlot.Cancelled }).Count
    if ($script:btnAbort -ne $null) { $script:btnAbort.Enabled = ($active -gt 0) }
    if ($n -gt 0 -and $script:statusLabel -ne $null) {
        $script:statusLabel.Text = (' Aborted ' + $n + ' in-flight request(s)')
        $script:statusLabel.ForeColor = $script:colors.Orange
    }
    return $n
}

function Update-RowResult {
    param($Row, $Res)
    $tag = $Row.Tag
    $script:busyRows.Remove($Row)
    if ($Res.cancelled) {
        $Row.BackColor = $script:colors.Busy
        $tag.status.Text = 'Aborted'
        $tag.status.ForeColor = $script:colors.Orange
    } elseif ($Res.ok) {
        $Row.BackColor = $script:colors.Ok
        $tag.status.Text = [string]$Res.status
        $tag.status.ForeColor = $script:colors.Green
    } elseif ($Res.status -gt 0) {
        $Row.BackColor = $script:colors.Err
        $tag.status.Text = [string]$Res.status
        $tag.status.ForeColor = $script:colors.Red
    } else {
        $Row.BackColor = $script:colors.Err
        $tag.status.Text = 'ERR'
        $tag.status.ForeColor = $script:colors.Red
    }
    # restore the normal background colour after 0.8 seconds
    $script:flashTimer.Start()
    if ($script:statusLabel -ne $null) {
        if ($Res.cancelled) {
            $script:statusLabel.Text = ('Aborted ' + $Res.method + ' ' + $Res.url)
            $script:statusLabel.ForeColor = $script:colors.Orange
            return
        }
        $summary = '{0} {1} -> {2}' -f $Res.method, $Res.url, $Res.status
        if ($Res.ok) { $summary += ' ' + $Res.statusText }
        $summary += '  ' + $Res.elapsedMs + 'ms'
        if (-not $Res.ok -and $Res.error) { $summary += '  ' + $Res.error }
        $script:statusLabel.Text = $summary
        $script:statusLabel.ForeColor = $(if ($Res.ok) { $script:colors.Green } else { $script:colors.Red })
    }
}

$script:pollTimer = New-Object System.Windows.Forms.Timer
$script:pollTimer.Interval = 60
$script:pollTimer.Add_Tick({
    if ($script:pending.Count -eq 0) {
        if ($script:btnAbort -ne $null -and $script:btnAbort.Enabled) { $script:btnAbort.Enabled = $false }
        return
    }
    $doneList = New-Object System.Collections.ArrayList
    foreach ($job in @($script:pending)) {
        if (-not $job.Handle.IsCompleted) {
            # Fallback: only Stop() the pipeline if Abort did not unwind it within 150ms
            if ($job.CancelSlot -ne $null -and $job.CancelSlot.Cancelled -and $job.CancelledAt -ne $null) {
                if (([DateTime]::UtcNow - $job.CancelledAt).TotalMilliseconds -gt 150) {
                    try { $job.PS.Stop() } catch { }
                }
            }
            continue
        }
        [void]$doneList.Add($job)
        $res = $null
        if ($job.CancelSlot -ne $null -and $job.CancelSlot.Cancelled) {
            # Ignore pipeline-stop exceptions for aborted requests and report a clean cancellation
            $res = [pscustomobject]@{
                ok = $false; status = 0; statusText = ''; error = 'CANCELLED'; elapsedMs = 0
                url = $job.Url; method = $job.Item.method; cancelled = $true
            }
        } else {
            try {
                $res = $job.PS.EndInvoke($job.Handle) | Select-Object -First 1
            } catch {
                $res = [pscustomobject]@{
                    ok = $false; status = 0; statusText = ''
                    error = $_.Exception.Message; elapsedMs = 0
                    url = $job.Url; method = $job.Item.method; cancelled = $false
                }
            }
        }
        try { $job.PS.Dispose() } catch { }
        try { Update-RowResult -Row $job.Row -Res $res } catch { }
    }
    foreach ($job in $doneList) { [void]$script:pending.Remove($job) }
    if ($script:btnAbort -ne $null) { $script:btnAbort.Enabled = ($script:pending.Count -gt 0) }
})
$script:pollTimer.Start()

# Background colour flash timer
$script:flashTimer = New-Object System.Windows.Forms.Timer
$script:flashTimer.Interval = 800
$script:flashTimer.Add_Tick({
    $script:flashTimer.Stop()
    foreach ($row in @($script:rows)) {
        if ($script:busyRows -contains $row) { continue }
        if ($row.BackColor -ne [System.Drawing.Color]::White) {
            $row.BackColor = [System.Drawing.Color]::White
        }
    }
})

#------------------------------------------------------------
# Hotkey polling (GetAsyncKeyState, it does not steal the global hotkey registration)
#------------------------------------------------------------
$script:hotkeyDown = $false
$script:keyTimer = New-Object System.Windows.Forms.Timer
$script:keyTimer.Interval = 120
$script:keyTimer.Add_Tick({
    $allDown = $true
    foreach ($vk in $script:hotkeyVks) {
        $state = [TrayUtil.NativeKey]::GetAsyncKeyState($vk)
        if (($state -band 0x8000) -eq 0) { $allDown = $false; break }
    }
    if ($allDown -and -not $script:hotkeyDown) {
        try { Toggle-Popup } catch { }
    }
    $script:hotkeyDown = $allDown
})

#------------------------------------------------------------
# Show the panel
#------------------------------------------------------------
$script:popup = New-Object System.Windows.Forms.Form
$popup = $script:popup
$popup.Text = 'TapReq'
$popup.FormBorderStyle = 'FixedSingle'
$popup.MaximizeBox = $false
$popup.MinimizeBox = $false
$popup.ShowInTaskbar = $false
$popup.TopMost = $true
$popup.StartPosition = 'Manual'
$popup.BackColor = [System.Drawing.Color]::White
$popup.Font = $script:fontMain
$popup.AutoScaleMode = 'None'
$panelW = 380
$popup.ClientSize = New-Object System.Drawing.Size($panelW, 520)

# Anti-flicker
try {
    $prop = $popup.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance')
    if ($prop) { $prop.SetValue($popup, $true) }
} catch { }

# Header
$head = New-Object System.Windows.Forms.Panel
$head.Dock = 'Top'
$head.Height = 42
$head.BackColor = [System.Drawing.Color]::FromArgb(36, 110, 220)
$popup.Controls.Add($head)

$titleLbl = New-Object System.Windows.Forms.Label
$titleLbl.Text = '  TapReq'
$titleLbl.ForeColor = [System.Drawing.Color]::White
$titleLbl.Font = $script:fontBold
$titleLbl.Dock = 'Left'
$titleLbl.Width = 176
$titleLbl.TextAlign = 'MiddleLeft'
$head.Controls.Add($titleLbl)

function New-HeadButton([string]$text, [int]$x) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Size = New-Object System.Drawing.Size(58, 26)
    $b.Location = New-Object System.Drawing.Point($x, 8)
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 0
    $b.BackColor = [System.Drawing.Color]::FromArgb(72, 136, 230)
    $b.ForeColor = [System.Drawing.Color]::White
    $b.Font = $script:fontSmall
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    return $b
}
# Enabled only while requests are in flight: aborts all pending requests
# (clicking a busy row aborts just that row)
$script:btnAbort = New-HeadButton 'Abort' ($panelW - 194)
$script:btnAbort.BackColor = [System.Drawing.Color]::FromArgb(205, 74, 74)
$script:btnAbort.Enabled = $false
$btnCfg = New-HeadButton 'Config' ($panelW - 132)
$btnReload = New-HeadButton 'Reload' ($panelW - 70)
$head.Controls.Add($script:btnAbort)
$head.Controls.Add($btnCfg)
$head.Controls.Add($btnReload)

# Filter box
$filterBox = New-Object System.Windows.Forms.TextBox
$filterBox.Location = New-Object System.Drawing.Point(12, 50)
$filterBox.Size = New-Object System.Drawing.Size(($panelW - 24 - 76), 24)
$filterBox.Font = $script:fontMain
$popup.Controls.Add($filterBox)

# Add URL: paste a URL to store it in the config (joins an existing socket / creates a new tab)
$btnAddUrl = New-Object System.Windows.Forms.Button
$btnAddUrl.Text = '+ Add'
$btnAddUrl.Location = New-Object System.Drawing.Point(($panelW - 12 - 70), 50)
$btnAddUrl.Size = New-Object System.Drawing.Size(70, 24)
$btnAddUrl.FlatStyle = 'Flat'
$btnAddUrl.FlatAppearance.BorderSize = 0
$btnAddUrl.BackColor = [System.Drawing.Color]::FromArgb(72, 136, 230)
$btnAddUrl.ForeColor = [System.Drawing.Color]::White
$btnAddUrl.Font = $script:fontSmall
$btnAddUrl.Cursor = [System.Windows.Forms.Cursors]::Hand
$popup.Controls.Add($btnAddUrl)

# Status line (a thin strip below the filter box)
$script:statusLabel = New-Object System.Windows.Forms.Label
$statusLabel = $script:statusLabel
$statusLabel.Location = New-Object System.Drawing.Point(8, 78)
$statusLabel.Size = New-Object System.Drawing.Size(($panelW - 16), 22)
$statusLabel.TextAlign = 'MiddleLeft'
$statusLabel.Font = $script:fontSmall
$statusLabel.ForeColor = $script:colors.Gray
$statusLabel.Text = ' Ready - click a row to send - press ' + $script:cfg.hotkey + ' to open the panel'
$statusLabel.BorderStyle = 'FixedSingle'
$popup.Controls.Add($statusLabel)

# Socket tabs: a custom drawn "slanted" tab strip, like the angled labels on a chart x axis - everything stays on one row and never wraps
#   A WinForms TabControl only offers rectangular tabs, so the labels are rotated by hand and the slots are hit tested
#   The page area is a Panel that holds the rows; only the page of the current socket is visible
$script:pageHost = New-Object System.Windows.Forms.Panel
$script:pageHost.Location = New-Object System.Drawing.Point(8, 102)
$script:pageHost.Size = New-Object System.Drawing.Size(($panelW - 16), 300)
$script:pageHost.BackColor = [System.Drawing.Color]::White
$popup.Controls.Add($script:pageHost)

$script:tabStrip = New-Object System.Windows.Forms.Panel
$script:tabStrip.Location = New-Object System.Drawing.Point(8, 402)
$script:tabStrip.Size = New-Object System.Drawing.Size(($panelW - 16), 100)
$script:tabStrip.BackColor = [System.Drawing.Color]::White
$script:tabStrip.Cursor = [System.Windows.Forms.Cursors]::Hand
$popup.Controls.Add($script:tabStrip)

$script:pages = New-Object System.Collections.ArrayList   # @{ page; flow; name; color }
$script:selIndex = 0
$script:tabHover = -1
$script:tabSlots = @()          # slanted label layout (filled by Update-TabStripLayout)
$script:tabStripH = 100         # strip height (measured from the rotated bounding box of the longest label)
$script:slantAngle = 75.0       # slant angle (counter-clockwise; at 75 degrees a label is 46px wide, which fits ~7 sockets)
$script:tabMode = 'slant'       # 'flat' = conventional horizontal tabs (when they fit in one row); 'slant' = rotated tabs
$script:flatTabH = 30           # height of the conventional horizontal tab strip

#------------------------------------------------------------
# Tab strip layout (adaptive):
#   Measure every label at its natural horizontal width. If all tabs fit on a single row inside the strip width,
#   draw conventional horizontal tabs (height 30px). Only when they would overflow onto a second row do we switch
#   to the slanted single-row strip (height = rotated bounding box of the longest label).
#------------------------------------------------------------
function Update-TabStripLayout {
    $script:tabSlots = @()
    $items = @($script:pages)
    $n = $items.Count
    if ($n -eq 0) { $script:tabStripH = 28; $script:tabMode = 'flat'; return }
    $stripW = $panelW - 16
    $fnt = $script:fontSmall

    # Measure natural horizontal widths first - this decides which mode we use
    $measured = @()
    foreach ($it in $items) {
        $sz = [System.Windows.Forms.TextRenderer]::MeasureText([string]$it.name, $fnt)
        $tw = [float]($sz.Width + 3)
        $th = [float]$sz.Height
        if ($tw -lt 10) { $tw = [float]10 }
        # 24px on the left (padding + colour chip) + 10px breathing room on the right
        $natW = [int][Math]::Max(48, [Math]::Ceiling($tw) + 34)
        $measured += , @{ name = [string]$it.name; tw = $tw; th = $th; natW = $natW; color = $it.color }
    }

    $flatPadX = 4
    $flatAvail = $stripW - 2 * $flatPadX
    $natSum = 0
    foreach ($m in $measured) { $natSum += $m.natW }

    if ($natSum -le $flatAvail) {
        $script:tabMode = 'flat'
        $script:tabStripH = $script:flatTabH
        $x = $flatPadX
        for ($i = 0; $i -lt $n; $i++) {
            $m = $measured[$i]
            $tx = $x + 24
            $ty = [int][Math]::Floor(($script:flatTabH - $m.th) / 2)
            $script:tabSlots += , @{
                index = $i; name = $m.name; textW = $m.tw; textH = $m.th
                ax = $tx; ay = $ty; textX = $tx; textY = $ty
                bboxW = [float]$m.natW; bboxH = [float]$script:flatTabH
                bboxTop = [float]0; bboxBottom = [float]$script:tabStripH
                slotX = $x; slotW = $m.natW
                color = $m.color
            }
            $x += $m.natW
        }
        return
    }

    # Conventional tabs would wrap to a second row -> use the slanted single-row layout
    $script:tabMode = 'slant'
    $ang = $script:slantAngle
    $rad = $ang * [Math]::PI / 180.0
    $cos = [float][Math]::Cos($rad)
    $sin = [float][Math]::Sin($rad)
    $padX = 8; $padTop = 10; $padBottom = 6
    $slotW = [int][Math]::Floor(($stripW - 2 * $padX) / $n)
    if ($slotW -lt 36) { $slotW = 36 }
    $maxH = [float]0
    for ($i = 0; $i -lt $n; $i++) {
        $m = $measured[$i]
        $tw = $m.tw; $th = $m.th
        # Bounding box after the rotation (counter-clockwise: the text runs up to the right, the anchor is the top left of the text box)
        $bboxW = $tw * $cos + $th * $sin
        $bboxH = $tw * $sin + $th * $cos
        if ($bboxH -gt $maxH) { $maxH = $bboxH }
        $slotLeft = $padX + $i * $slotW
        $off = ($slotW - $bboxW) / 2
        if ($off -lt 2) { $off = [float]2 }
        $ax = [float]($slotLeft + $off)
        $ay = [float]($padTop + $tw * $sin)
        $script:tabSlots += , @{
            index = $i; name = $m.name; textW = $tw; textH = $th
            ax = $ax; ay = $ay; textX = $ax; textY = $ay
            bboxW = $bboxW; bboxH = $bboxH
            bboxTop = [float]($padTop); bboxBottom = [float]($ay + $th * $cos)
            slotX = $slotLeft; slotW = $slotW
            color = $m.color
        }
    }
    $h = [int][Math]::Ceiling($maxH) + $padTop + $padBottom
    if ($h -lt 30) { $h = 30 }
    $script:tabStripH = $h
}

#------------------------------------------------------------
# Strip painting: branches on $script:tabMode (flat horizontal tabs vs slanted tabs).
#   In both modes the active slot uses the socket's own background colour so it merges with the page above it.
#   NOTE: this is a shared script block - do NOT use GetNewClosure (an empty module scope makes $script: lookups return $null)
#------------------------------------------------------------
$script:tabStripPaint = {
    param($s, $e)
    try {
        $g = $e.Graphics
        $g.SmoothingMode = 'AntiAlias'
        $g.Clear([System.Drawing.Color]::White)
        $slots = @($script:tabSlots)
        $h = $s.ClientSize.Height
        $linePen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(255, 220, 220, 220), [float]1)
        $g.DrawLine($linePen, 0, 0, $s.ClientSize.Width, 0)

        if ($script:tabMode -eq 'flat') {
            # Conventional horizontal tabs
            $sepPen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(255, 215, 215, 215), [float]1)
            for ($k = 1; $k -lt $slots.Count; $k++) {
                # Skip dividers that touch the active tab so it visually merges with its page
                if ($slots[$k].index -ne $script:selIndex -and $slots[$k - 1].index -ne $script:selIndex) {
                    $sx = [int]$slots[$k].slotX
                    $g.DrawLine($sepPen, $sx, 7, $sx, ($h - 7))
                }
            }
            $linePen.Dispose()
            $sepPen.Dispose()
            foreach ($t in $slots) {
                $active = ($t.index -eq $script:selIndex)
                $hover = ($t.index -eq $script:tabHover)
                if ($active -or $hover) {
                    $bgc = if ($active) { $t.color } else { [System.Drawing.Color]::FromArgb(255, 245, 245, 245) }
                    $bgBrush = [System.Drawing.SolidBrush]::new($bgc)
                    $y0 = if ($active) { 0 } else { 1 }
                    $g.FillRectangle($bgBrush, [int]$t.slotX, $y0, [int]$t.slotW, ($h - $y0))
                    $bgBrush.Dispose()
                }
                $fnt = if ($active) { $script:fontTiny } else { $script:fontSmall }
                $txtCol = if ($active) { [System.Drawing.Color]::FromArgb(255, 30, 30, 30) } else { [System.Drawing.Color]::FromArgb(255, 100, 100, 100) }
                $tBrush = [System.Drawing.SolidBrush]::new($txtCol)
                $c = $t.color
                $mk = [System.Drawing.Color]::FromArgb(255, [Math]::Max(0, [int]($c.R * 0.55)), [Math]::Max(0, [int]($c.G * 0.55)), [Math]::Max(0, [int]($c.B * 0.55)))
                $mkBrush = [System.Drawing.SolidBrush]::new($mk)
                $g.FillRectangle($mkBrush, ([int]$t.slotX + 10), [int]($t.textY + ($t.textH / 2) - 3), 8, 6)
                $g.DrawString($t.name, $fnt, $tBrush, [float]$t.textX, [float]$t.textY)
                $tBrush.Dispose()
                $mkBrush.Dispose()
            }
            return
        }

        # Slanted tabs (counter-clockwise, text runs up to the right)
        foreach ($t in $slots) {
            $active = ($t.index -eq $script:selIndex)
            $hover = ($t.index -eq $script:tabHover)
            if ($active -or $hover) {
                $bgc = if ($active) { $t.color } else { [System.Drawing.Color]::FromArgb(255, 245, 245, 245) }
                $bgBrush = [System.Drawing.SolidBrush]::new($bgc)
                $y0 = if ($active) { 0 } else { 1 }
                $g.FillRectangle($bgBrush, [int]$t.slotX, $y0, [int]$t.slotW, ($h - $y0))
                $bgBrush.Dispose()
            }
            $fnt = if ($active) { $script:fontTiny } else { $script:fontSmall }
            $txtCol = if ($active) { [System.Drawing.Color]::FromArgb(255, 30, 30, 30) } else { [System.Drawing.Color]::FromArgb(255, 110, 110, 110) }
            $tBrush = [System.Drawing.SolidBrush]::new($txtCol)
            $g.TranslateTransform($t.ax, $t.ay)
            $g.RotateTransform([float](0 - $script:slantAngle))
            $g.DrawString($t.name, $fnt, $tBrush, [float]0, [float]0)
            $g.ResetTransform()
            $c = $t.color
            $mk = [System.Drawing.Color]::FromArgb(255, [Math]::Max(0, [int]($c.R * 0.55)), [Math]::Max(0, [int]($c.G * 0.55)), [Math]::Max(0, [int]($c.B * 0.55)))
            $mkBrush = [System.Drawing.SolidBrush]::new($mk)
            $g.FillRectangle($mkBrush, [int]($t.ax - 6), [int]($t.ay + 1), 8, 5)
            $tBrush.Dispose()
            $mkBrush.Dispose()
        }
        $linePen.Dispose()
    } catch { }
}

function Get-TabAtX {
    param([int]$X)
    foreach ($t in @($script:tabSlots)) {
        if ($X -ge $t.slotX -and $X -lt ($t.slotX + $t.slotW)) { return $t.index }
    }
    return -1
}

$script:tabStripClick = {
    param($s, $e)
    try {
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        $idx = Get-TabAtX $e.X
        if ($idx -ge 0 -and $idx -ne $script:selIndex) { Select-Tab $idx }
    } catch { }
}
$script:tabStripMove = {
    param($s, $e)
    try {
        $idx = Get-TabAtX $e.X
        if ($idx -ne $script:tabHover) { $script:tabHover = $idx; $s.Invalidate() }
    } catch { }
}
$script:tabStripLeave = {
    param($s, $e)
    try { $script:tabHover = -1; $s.Invalidate() } catch { }
}
$script:tabStrip.Add_Paint($script:tabStripPaint)
$script:tabStrip.Add_MouseClick($script:tabStripClick)
$script:tabStrip.Add_MouseMove($script:tabStripMove)
$script:tabStrip.Add_MouseLeave($script:tabStripLeave)

# Switch the socket page: show/hide the pages + follow the theme + relayout + repaint the slanted strip
function Select-Tab {
    param([int]$Index)
    $items = @($script:pages)
    if ($items.Count -eq 0) { return }
    if ($Index -lt 0 -or $Index -ge $items.Count) { $Index = 0 }
    $script:selIndex = $Index
    for ($i = 0; $i -lt $items.Count; $i++) {
        $vis = ($i -eq $Index)
        if ($items[$i].page.Visible -ne $vis) { $items[$i].page.Visible = $vis }
    }
    Update-TabTheme
    Fit-PopupToTab
    try { $script:tabStrip.Invalidate() } catch { }
}

#------------------------------------------------------------
# Row event handler (every row shares one script block, the sender is looked up to find the row container)
#   NOTE: do NOT use GetNewClosure - a closure binds the block to a fresh empty module, so
#     $script:colors / function lookups resolve to $null (that is exactly how the BackColor null crash happened)
#------------------------------------------------------------
$script:rowHoverIn = {
    param($s, $e)
    try {
        $row = $s
        if ($row -isnot [System.Windows.Forms.Panel]) { $row = $row.Parent }
        $row.BackColor = $script:colors.Hover
    } catch { }
}
$script:rowHoverOut = {
    param($s, $e)
    try {
        $row = $s
        if ($row -isnot [System.Windows.Forms.Panel]) { $row = $row.Parent }
                # Only reset when the row still shows the hover colour, so the green/red result colour after a click survives
        if ($row.BackColor -eq $script:colors.Hover) {
            $row.BackColor = [System.Drawing.Color]::White
        }
    } catch { }
}
$script:rowClick = {
    param($s, $e)
    try {
        $row = $s
        if ($row -isnot [System.Windows.Forms.Panel]) { $row = $row.Parent }
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
                        # Shift+click opens the parameter editor, a plain click sends right away
            # (or aborts that single request if the row is currently busy)
            $shift = ([System.Windows.Forms.Control]::ModifierKeys -band [System.Windows.Forms.Keys]::Shift) -ne 0
            if ($shift) { Show-ParamEditor -Row $row }
            elseif ($script:busyRows -contains $row) { [void](Cancel-PendingRequests -OnlyRow $row) }
            else { Start-ItemRequest -Row $row }
        } elseif ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right) {
            $script:contextRow = $row
            if ($script:rowMenu) { $script:rowMenu.Show([System.Windows.Forms.Cursor]::Position) }
        }
    } catch { }
}
# Pencil: open the parameter editor (the sender is the pencil label, its Parent is the row)
$script:pencilClick = {
    param($s, $e)
    try {
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            Show-ParamEditor -Row $s.Parent
        }
    } catch { }
}
# Bin: delete the item (written back to config.json after the confirmation; the tab goes too when it becomes empty)
$script:delClick = {
    param($s, $e)
    try {
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        $row = $s
        if ($row -isnot [System.Windows.Forms.Panel]) { $row = $row.Parent }
        $item = $row.Tag.item
        $owningTab = $null
        foreach ($t in @($script:cfg.tabs)) {
            foreach ($i in @($t.items)) {
                if ($i -eq $item) { $owningTab = $t; break }
            }
            if ($null -ne $owningTab) { break }
        }
                $msg = 'Delete "' + [string]$item.name + '"?' + "`n" + 'The change is written back to config.json.'
        if ($null -ne $owningTab -and @($owningTab.items).Count -le 1) {
                        $msg += "`n" + 'This is the last item of "' + [string]$owningTab.name + '", so the tab is removed as well.'
        }
        $ret = [System.Windows.Forms.MessageBox]::Show(
                        $msg, 'Confirm delete',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($ret -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        $script:cfg.tabs = Remove-ItemFromTabs -Tabs @($script:cfg.tabs) -Item $item
        Save-Config
        Build-Tabs
        if ($script:statusLabel -ne $null) {
                        $script:statusLabel.Text = (' Deleted: ' + [string]$item.name)
            $script:statusLabel.ForeColor = $script:colors.Gray
        }
    } catch { }
}
# Globe: open in the default browser (the full URL, with the current params and the inferred scheme)
$script:browserClick = {
    param($s, $e)
    try {
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        $row = $s
        if ($row -isnot [System.Windows.Forms.Panel]) { $row = $row.Parent }
        $u = Get-ItemUrl -Item $row.Tag.item
        Start-Process $u
        if ($script:statusLabel -ne $null) {
                        $script:statusLabel.Text = (' Opened in browser: ' + $u)
            $script:statusLabel.ForeColor = $script:colors.Gray
        }
    } catch { }
}
# Chip quick edit (one dialog for every case): clicking always opens the value picker - with options it
# lists the presets (click to fill it in, double click selects and sends), without options you can type a
# value directly; the bottom row is [Open in browser][Send][Cancel]. Shift+click opens the full editor.
# (The old "cycle to the next value and send it" was dropped: it sends a value you cannot see, and there is no chance to change your mind)
$script:chipClick = {
    param($s, $e)
    try {
        $info = $s.Tag
        $row = $info.row
        $param = $info.param
        $item = $row.Tag.item
        $shift = ([System.Windows.Forms.Control]::ModifierKeys -band [System.Windows.Forms.Keys]::Shift) -ne 0
        if ($shift) { Show-ParamEditor -Row $row; return }
        Show-ChipValueDialog -Item $item -Param $param -Row $row
    } catch { }
}

#------------------------------------------------------------
# The status line grows with its content: a wrapped GET URL used to be cut off by the fixed 22px height,
# so it now grows to the measured text height (1 to 3 lines) and the tab area moves down with it
#------------------------------------------------------------
function Fit-StatusLabel {
    try {
        $lbl = $script:statusLabel
        $w = $lbl.ClientSize.Width - 2
        if ($w -le 40) { $w = $panelW - 18 }
        $h = 22
        try {
            $sz = [System.Windows.Forms.TextRenderer]::MeasureText(
                [string]$lbl.Text, $lbl.Font,
                (New-Object System.Drawing.Size($w, 1000)),
                [System.Windows.Forms.TextFormatFlags]::WordBreak)
            $need = [int]$sz.Height + 6
            if ($need -gt $h) { $h = $need }
        } catch { }
                if ($h -gt 62) { $h = 62 }   # cap at roughly 3 lines
        if ($lbl.Height -ne $h) { $lbl.Height = $h }
                $top = 80 + $h   # status line y=78 + height + 2px gap
        if ($script:pageHost.Top -ne $top) { $script:pageHost.Top = $top }
    } catch { }
}

#------------------------------------------------------------
# Dynamic height: the form height follows the number of visible rows of the current page, everything is
# expanded and nothing scrolls; the bottom edge is locked while it changes, so the tab strip stays put and the mouse never has to move
#------------------------------------------------------------
# Current page content height under the filter term: returns @{ h; hAll; matched }
#   When the filter term is not empty and the current page has zero matches, h falls back to hAll
#   (keeps the form height, no collapse to a slit)
function Get-FitPageHeight {
    param($Flow, [string]$Q)
    $res = @{ h = 0; hAll = 0; matched = 0 }
    if ($null -eq $Flow) { return $res }
    $pad = $Flow.Padding.Top + $Flow.Padding.Bottom
    $hAll = $pad
    $h = $pad
    $matched = 0
    $empty = [string]::IsNullOrWhiteSpace($Q)
    # Count with the filter predicate (Control.Visible is not usable: before the window is shown, or on an inactive page, the effective visibility is always false)
    foreach ($r in $Flow.Controls) {
        if ($r -isnot [System.Windows.Forms.Panel]) { continue }
        $item = $r.Tag.item
        $rh = $r.Height + $r.Margin.Top + $r.Margin.Bottom
        $hAll += $rh
        if ($empty -or ($item.name -like "*$Q*") -or ((Get-ItemUrl -Item $item) -like "*$Q*")) {
            $h += $rh
            $matched++
        }
    }
    $res.hAll = $hAll
    $res.matched = $matched
    if (-not $empty -and $matched -eq 0) { $res.h = $hAll } else { $res.h = $h }
    return $res
}

function Fit-PopupToTab {
    try {
        Fit-StatusLabel   # the status line first adapts to its text, only then is topChrome accurate
        # Measure the real row content height (row height + margin + panel padding), do not trust a hard coded formula
        $q = ''
        try { $q = $filterBox.Text.Trim() } catch { }
        $contentH = 120
        $pagesArr = @($script:pages)
        if ($pagesArr.Count -gt 0 -and $script:selIndex -lt $pagesArr.Count) {
            $flow = $pagesArr[$script:selIndex].flow
            if ($flow) {
                $m = Get-FitPageHeight -Flow $flow -Q $q
                if ($m.h -gt 0) { $contentH = $m.h }
            }
        }
        $topChrome = 80 + $statusLabel.Height   # header 42 + filter box + status line (height adapts) + 2px
        # Slanted tab strip height measured for real (bounding box of the rotated labels), so long names never wrap ugly
        $tabStrip = 28
        try {
            Update-TabStripLayout
            if ($script:tabStripH -gt 0 -and $script:tabStripH -lt 200) { $tabStrip = $script:tabStripH }
        } catch { }
        $pagePadV = 4      # page Padding vertical (2+2)
        $hostMinH = 40     # minimum page area height (breathing room above and below a row)
        # Grow with the content, no fixed upper bound
        $needH = $topChrome + $pagePadV + $contentH + $tabStrip
        if ($needH -lt 190) { $needH = 190 }
        # When the page area is clamped to its minimum the form has to grow with it: otherwise the
        # slanted strip is pushed past the bottom edge of the form and a filter with zero matches
        # collapses the whole window, cutting the tabs off (the shrinking window bug)
        $hostH = $needH - $topChrome - $tabStrip
        if ($hostH -lt $hostMinH) {
            $hostH = $hostMinH
            $needH = $topChrome + $hostH + $tabStrip
        }
        # Safety clamp: the window height never exceeds the screen working area (no matter how much content there is)
        try {
            $maxH = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea.Height - 24
            if ($needH -gt $maxH) {
                $needH = $maxH
                $hostH = $needH - $topChrome - $tabStrip
                if ($hostH -lt $hostMinH) { $hostH = $hostMinH }
            }
        } catch { }
        $curH = $popup.ClientSize.Height
        if ($needH -ne $curH) {
            $bottomEdge = $popup.Location.Y + $popup.Height
            $popup.ClientSize = New-Object System.Drawing.Size($panelW, $needH)
            if ($popup.Visible) {
                $popup.Location = New-Object System.Drawing.Point($popup.Left, ($bottomEdge - $popup.Height))
            }
        }
        # Page area right below the status line, slanted strip flush with the window bottom: rows no longer share one control with the tab strip
        $script:pageHost.Height = $hostH
        $script:tabStrip.Top = $topChrome + $hostH
        $script:tabStrip.Height = $tabStrip
        # Measure once more after the layout: flow panel available height vs content height, fix the residual in place.
        # Handle creation / DPI scaling can differ from the layout built while hidden - the space between the
        # row list and the tab strip is exactly that kind of residual, so measure once more rather than leave a gap
        try {
            $pagesArr2 = @($script:pages)
            if ($pagesArr2.Count -gt 0 -and $script:selIndex -lt $pagesArr2.Count) {
                $c = $pagesArr2[$script:selIndex].flow
                if ($c) {
                    $popup.PerformLayout()
                    $need2 = (Get-FitPageHeight -Flow $c -Q $q).h
                    $delta = $need2 - $c.ClientSize.Height
                    if ($delta -ne 0) {
                        $needH += $delta
                        if ($needH -lt 190) { $needH = 190 }
                        $hostH = $needH - $topChrome - $tabStrip
                        if ($hostH -lt $hostMinH) {
                            $hostH = $hostMinH
                            $needH = $topChrome + $hostH + $tabStrip
                        }
                        $bottomEdge = $popup.Location.Y + $popup.Height
                        $popup.ClientSize = New-Object System.Drawing.Size($panelW, $needH)
                        $script:pageHost.Height = $hostH
                        $script:tabStrip.Top = $topChrome + $hostH
                        if ($popup.Visible) {
                            $popup.Location = New-Object System.Drawing.Point($popup.Left, ($bottomEdge - $popup.Height))
                        }
                    }
                }
            }
        } catch { }
    } catch { }
}

#------------------------------------------------------------
        # row list and the tab strip is exactly that kind of residual, so measure once more rather than leave a gap
#------------------------------------------------------------
function Update-TabTheme {
    try {
        $pagesArr = @($script:pages)
        if ($pagesArr.Count -eq 0 -or $script:selIndex -ge $pagesArr.Count) { return }
        $p = $pagesArr[$script:selIndex]
        $c = $p.color
        $popup.BackColor = $c
        # The theme follows the selected socket: the whole background changes (window / header / status bar)
        $head.BackColor = [System.Drawing.Color]::FromArgb(255, [int]($c.R * 0.5), [int]($c.G * 0.5), [int]($c.B * 0.5))
        $hb = $head.BackColor
        $lighter = [System.Drawing.Color]::FromArgb(255,
            [int]($hb.R + (255 - $hb.R) * 0.35),
            [int]($hb.G + (255 - $hb.G) * 0.35),
            [int]($hb.B + (255 - $hb.B) * 0.35))
        $btnCfg.BackColor = $lighter
        $btnReload.BackColor = $lighter
                $statusLabel.Text = ' Socket: ' + [string]$p.name + ' - click a row to send - press ' + $script:cfg.hotkey + ' to open'
        $statusLabel.ForeColor = $script:colors.Gray
    } catch { }
}

#------------------------------------------------------------
# Item editor (name + base URL + parameters; reached with Shift+click or the pencil button)
#   It edits a working copy; clicking Send (or Ctrl+Enter) commits to the item, and Save / Enter commits and writes config.json without sending.
#   Rename check: a duplicate name in the same socket, an empty name or >60 chars blocks saving live with a red hint.
#   NOTE: every event handler shares one script block and reads the state from FindForm().Tag - no closures
#------------------------------------------------------------
$script:fontPencil = New-Object System.Drawing.Font('Segoe UI Symbol', 9)

# Name validation: non-empty, length cap, no duplicate among sibling items in the same socket (ignores the item itself; trims spaces, case-insensitive)
function Test-EditorItemName {
    param($Item, [string]$Name)
    $nm = ([string]$Name).Trim()
    if ($nm -eq '') { return @{ ok = $false; msg = 'Name cannot be empty' } }
    if ($nm.Length -gt 60) { return @{ ok = $false; msg = 'Name is too long (max 60 characters)' } }
    # Prefer matching by object reference (exact); fall back to item.socket name if not found
    $ownerTab = $null
    foreach ($tab in @($script:cfg.tabs)) {
        foreach ($it in @($tab.items)) {
            if ([object]::ReferenceEquals($it, $Item)) { $ownerTab = $tab; break }
        }
        if ($ownerTab) { break }
    }
    if ($null -eq $ownerTab -and $Item.PSObject.Properties['socket'] -and $Item.socket) {
        foreach ($tab in @($script:cfg.tabs)) {
            if ([string]$tab.name -eq [string]$Item.socket) { $ownerTab = $tab; break }
        }
    }
    if ($ownerTab) {
        foreach ($sib in @($ownerTab.items)) {
            if ($null -eq $sib -or [object]::ReferenceEquals($sib, $Item)) { continue }
            $sibName = ([string]$sib.name).Trim()
            if ($sibName.Equals($nm, [System.StringComparison]::OrdinalIgnoreCase)) {
                return @{ ok = $false; msg = ('An item named "' + $nm + '" already exists in socket "' + [string]$ownerTab.name + '" - please choose another name') }
            }
        }
    }
    return @{ ok = $true; name = $nm; msg = '' }
}

function Update-RowParamDisplay {
    param($Row)
    try {
        $tag = $Row.Tag
        $item = $tag.item
        if ($tag.nameLbl) { $tag.nameLbl.Text = [string]$item.name }
        $tag.urlLbl.Text = Get-ItemUrl -Item $item
        if ($null -eq $tag.chips) { $tag.chips = New-Object System.Collections.ArrayList }
        foreach ($c in @($tag.chips)) { $Row.Controls.Remove($c); $c.Dispose() }
        $tag.chips.Clear()
        $hasChip = $false
        $cx = 10
        foreach ($p in @($item.params)) {
            if (-not $p.hot) { continue }
            $k = [string]$p.key
            if ([string]::IsNullOrWhiteSpace($k)) { continue }
            $txt = $k + '=' + [string]$p.value
            if ($txt.Length -gt 18) { $txt = $txt.Substring(0, 17) + [char]0x2026 }
            $sz = [System.Windows.Forms.TextRenderer]::MeasureText($txt, $script:fontSmall)
            $w = $sz.Width + 12
            if (($cx + $w) -gt ($Row.Width - 10)) { break }
            $chip = New-Object System.Windows.Forms.Label
            $chip.Text = $txt
            $chip.Location = New-Object System.Drawing.Point($cx, 44)
            $chip.Size = New-Object System.Drawing.Size($w, 20)
            $chip.Font = $script:fontSmall
            $chip.TextAlign = 'MiddleCenter'
            $chip.BackColor = [System.Drawing.Color]::FromArgb(232, 240, 252)
            $chip.ForeColor = [System.Drawing.Color]::FromArgb(36, 110, 220)
            $chip.BorderStyle = 'FixedSingle'
            $chip.Cursor = [System.Windows.Forms.Cursors]::Hand
            $chip.Tag = @{ row = $Row; param = $p }
            $chip.Add_MouseEnter($script:rowHoverIn)
            $chip.Add_MouseLeave($script:rowHoverOut)
            $chip.Add_MouseClick($script:chipClick)
            $Row.Controls.Add($chip)
            [void]$tag.chips.Add($chip)
            $cx += $w + 6
            $hasChip = $true
        }
        $rowH = 46
        if ($hasChip) { $rowH = 68 }
        if ($Row.Height -ne $rowH) { $Row.Height = $rowH }
    } catch { }
}

function Update-EditorPreview {
    param($Dlg)
    try {
        $st = $Dlg.Tag
        # Live name pre-check: empty / too long / duplicate in socket shows a red hint and disables Save / Send / Open in browser
        if ($st.nameBox) {
            $nc = Test-EditorItemName -Item $st.item -Name $st.nameBox.Text
            if (-not $nc.ok) {
                $st.previewLbl.Text = $nc.msg
                $st.previewLbl.ForeColor = $script:colors.Red
                if ($st.sendBtn) { $st.sendBtn.Enabled = $false }
                if ($st.openBtn) { $st.openBtn.Enabled = $false }
                if ($st.saveBtn) { $st.saveBtn.Enabled = $false }
                return
            }
            if ($st.sendBtn) { $st.sendBtn.Enabled = $true }
            if ($st.openBtn) { $st.openBtn.Enabled = $true }
            if ($st.saveBtn) { $st.saveBtn.Enabled = $true }
        }
        $pairs = New-Object 'System.Collections.Generic.List[string]'
        foreach ($rp in @($st.rowsPanel.Controls)) {
            $t = $rp.Tag
            if ($null -eq $t) { continue }
            $k = $t.keyBox.Text.Trim()
            if ($k -eq '' -or -not $t.enChk.Checked) { continue }
            [void]$pairs.Add($k + '=' + $t.valBox.Text)
        }
        $u = $st.baseBox.Text.Trim()
        try {
                        # The preview uses the same scheme inference as the real send (domain -> https, bare path -> socket)
            $sock = ''
            if ($st.item.PSObject.Properties['socket'] -and $st.item.socket) { $sock = [string]$st.item.socket }
            $u = Resolve-ItemBase -Item ([pscustomobject]@{ base = $u; socket = $sock })
        } catch { }
        if ($pairs.Count -gt 0) { $u = $u + '?' + ($pairs -join '&') }
                $st.previewLbl.Text = 'Will send: ' + $u
        $st.previewLbl.ForeColor = $script:colors.Gray
    } catch { }
}

function Add-EditorParamRow {
    param($Dlg, $ParamObj)
    $st = $Dlg.Tag
    $rp = New-Object System.Windows.Forms.Panel
    $rp.Size = New-Object System.Drawing.Size(380, 30)
    $rp.Location = New-Object System.Drawing.Point(4, (32 * @($st.rowsPanel.Controls).Count))

    $enChk = New-Object System.Windows.Forms.CheckBox
    $enChk.Location = New-Object System.Drawing.Point(4, 5)
    $enChk.Size = New-Object System.Drawing.Size(24, 22)
    $enChk.Checked = $true
    if ($ParamObj) { $enChk.Checked = [bool]$ParamObj.enabled }

    $keyBox = New-Object System.Windows.Forms.TextBox
    $keyBox.Location = New-Object System.Drawing.Point(32, 4)
    $keyBox.Size = New-Object System.Drawing.Size(110, 23)

    $valBox = New-Object System.Windows.Forms.ComboBox
    $valBox.Location = New-Object System.Drawing.Point(148, 4)
    $valBox.Size = New-Object System.Drawing.Size(178, 23)
    $valBox.DropDownStyle = 'DropDown'

    $delBtn = New-Object System.Windows.Forms.Button
    $delBtn.Text = [string][char]0x2715
    $delBtn.Location = New-Object System.Drawing.Point(332, 3)
    $delBtn.Size = New-Object System.Drawing.Size(32, 25)

    if ($ParamObj) {
        $keyBox.Text = [string]$ParamObj.key
        $valBox.Text = [string]$ParamObj.value
        $hist = Get-ParamHistory -Item $st.item -ParamKey ([string]$ParamObj.key)
        $seen = @{}
        foreach ($v in (@($hist) + @($ParamObj.options) + @([string]$ParamObj.value))) {
            $vs = [string]$v
            if ($vs -ne '' -and -not $seen.ContainsKey($vs)) { $seen[$vs] = $true; [void]$valBox.Items.Add($vs) }
        }
    }

    $rp.Tag = @{ keyBox = $keyBox; valBox = $valBox; enChk = $enChk; param = $ParamObj }
    $keyBox.Add_TextChanged($script:editorChanged)
    $valBox.Add_TextChanged($script:editorChanged)
    $enChk.Add_CheckedChanged($script:editorChanged)
    $delBtn.Add_Click($script:editorDelRow)
    $rp.Controls.Add($enChk)
    $rp.Controls.Add($keyBox)
    $rp.Controls.Add($valBox)
    $rp.Controls.Add($delBtn)
    $st.rowsPanel.Controls.Add($rp)
    return $rp
}

$script:editorChanged = {
    param($s, $e)
    try { Update-EditorPreview -Dlg $s.FindForm() } catch { }
}
$script:editorDelRow = {
    param($s, $e)
    try {
        $rp = $s.Parent
        $dlg = $s.FindForm()
        $dlg.Tag.rowsPanel.Controls.Remove($rp)
        $rp.Dispose()
        $i = 0
        foreach ($c in @($dlg.Tag.rowsPanel.Controls)) {
            $c.Location = New-Object System.Drawing.Point(4, (32 * $i))
            $i++
        }
        Update-EditorPreview -Dlg $dlg
    } catch { }
}
$script:editorAddRow = {
    param($s, $e)
    try {
        $dlg = $s.FindForm()
        Add-EditorParamRow -Dlg $dlg -ParamObj $null | Out-Null
        Update-EditorPreview -Dlg $dlg
    } catch { }
}
$script:editorSend = {
    param($s, $e)
    try { Invoke-EditorSend -Dlg $s.FindForm() -ForceSave $false } catch { }
}
$script:editorSaveOnly = {
    param($s, $e)
    try { Invoke-EditorSend -Dlg $s.FindForm() -ForceSave $false -SaveOnly $true } catch { }
}
$script:editorOpenBrowser = {
    param($s, $e)
    try { Invoke-EditorSend -Dlg $s.FindForm() -ForceSave $false -OpenBrowser $true } catch { }
}

function Invoke-EditorSend {
    param($Dlg, [bool]$ForceSave, [bool]$OpenBrowser = $false, [bool]$SaveOnly = $false)
    $st = $Dlg.Tag
    $item = $st.item
    $row = $st.row
    $nc = Test-EditorItemName -Item $item -Name $st.nameBox.Text
    if (-not $nc.ok) {
        $st.previewLbl.Text = $nc.msg
        $st.previewLbl.ForeColor = $script:colors.Red
        try { $st.nameBox.Focus() } catch { }
        return
    }
    $base = $st.baseBox.Text.Trim()
    if ($base -eq '') {
        $st.previewLbl.Text = 'The base URL cannot be empty'
        $st.previewLbl.ForeColor = $script:colors.Red
        return
    }
    $newParams = New-Object System.Collections.ArrayList
    foreach ($rp in @($st.rowsPanel.Controls)) {
        $t = $rp.Tag
        if ($null -eq $t) { continue }
        $k = $t.keyBox.Text.Trim()
        if ($k -eq '') { continue }
        $hot = $false; $opts = @()
        if ($t.param) { $hot = [bool]$t.param.hot; $opts = @($t.param.options) }
        [void]$newParams.Add([pscustomobject]@{
            key = $k; value = [string]$t.valBox.Text
            enabled = [bool]$t.enChk.Checked; hot = $hot; options = $opts
        })
    }
    $item.name = [string]$nc.name
    $item.base = $base
    $item.params = @($newParams.ToArray())
    if ($SaveOnly -or $ForceSave -or $st.saveChk.Checked) {
        try {
            Save-Config
        } catch {
            $st.previewLbl.Text = 'Failed to write config.json: ' + $_.Exception.Message
            $st.previewLbl.ForeColor = $script:colors.Red
            return
        }
    }
    $Dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $Dlg.Close()
    if ($null -ne $row) {
        Update-RowParamDisplay -Row $row
        try { Fit-PopupToTab } catch { }
        if ($SaveOnly) {
            # Save-only (Enter / Save button): writes config and refreshes the row label, never sends a request
            if ($script:statusLabel -ne $null) {
                $script:statusLabel.Text = (' Saved: ' + [string]$item.name)
                $script:statusLabel.ForeColor = $script:colors.Gray
            }
        } elseif ($OpenBrowser) {
            # Open in browser: commit the param values but do not send the request, hand it to the default browser
            $u = Get-ItemUrl -Item $item
            try { Start-Process $u } catch { }
            if ($script:statusLabel -ne $null) {
                $script:statusLabel.Text = (' Opened in browser: ' + $u)
                $script:statusLabel.ForeColor = $script:colors.Gray
            }
        } else {
            Start-ItemRequest -Row $row
        }
    }
}

function New-ParamEditorForm {
    param($Item, $Row)
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'Edit item - ' + [string]$Item.name
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterScreen'
    $dlg.TopMost = $true
    $dlg.Font = $script:fontMain
    $dlg.KeyPreview = $true
    $dlg.ClientSize = New-Object System.Drawing.Size(620, 462)

    $lblName = New-Object System.Windows.Forms.Label
    $lblName.Text = 'Name (must be unique within the same socket)'
    $lblName.Location = New-Object System.Drawing.Point(12, 10)
    $lblName.Size = New-Object System.Drawing.Size(596, 18)
    $lblName.Font = $script:fontSmall
    $lblName.ForeColor = $script:colors.Gray
    $dlg.Controls.Add($lblName)

    $nameBox = New-Object System.Windows.Forms.TextBox
    $nameBox.Location = New-Object System.Drawing.Point(12, 30)
    $nameBox.Size = New-Object System.Drawing.Size(596, 23)
    $nameBox.Text = [string]$Item.name

    $lblBase = New-Object System.Windows.Forms.Label
    $lblBase.Text = 'Base URL (the path can be edited; it is joined with the enabled params on send)'
    $lblBase.Location = New-Object System.Drawing.Point(12, 54)
    $lblBase.Size = New-Object System.Drawing.Size(596, 18)
    $lblBase.Font = $script:fontSmall
    $lblBase.ForeColor = $script:colors.Gray
    $dlg.Controls.Add($lblBase)

    $baseBox = New-Object System.Windows.Forms.TextBox
    $baseBox.Location = New-Object System.Drawing.Point(12, 74)
    $baseBox.Size = New-Object System.Drawing.Size(596, 23)
    $baseBox.Text = [string]$Item.base

    $rowsPanel = New-Object System.Windows.Forms.Panel
    $rowsPanel.Location = New-Object System.Drawing.Point(12, 104)
    $rowsPanel.Size = New-Object System.Drawing.Size(596, 216)
    $rowsPanel.AutoScroll = $true
    $rowsPanel.BorderStyle = 'FixedSingle'

    # English labels are wider than Chinese ones: leave generous single-line room (checked in SelfTest via MeasureText)
    $addBtn = New-Object System.Windows.Forms.Button
    $addBtn.Text = '+ Add parameter'
    $addBtn.Location = New-Object System.Drawing.Point(12, 328)
    $addBtn.Size = New-Object System.Drawing.Size(148, 28)

    $previewLbl = New-Object System.Windows.Forms.Label
    $previewLbl.Location = New-Object System.Drawing.Point(12, 362)
    $previewLbl.Size = New-Object System.Drawing.Size(596, 38)
    $previewLbl.Font = $script:fontSmall
    $previewLbl.ForeColor = $script:colors.Gray

    $saveChk = New-Object System.Windows.Forms.CheckBox
    $saveChk.Text = 'Write back to config.json on Send'
    $saveChk.Location = New-Object System.Drawing.Point(170, 330)
    $saveChk.Size = New-Object System.Drawing.Size(438, 24)

    $hintLbl = New-Object System.Windows.Forms.Label
    $hintLbl.Text = 'Enter = Save only'
    $hintLbl.Location = New-Object System.Drawing.Point(12, 409)
    $hintLbl.Size = New-Object System.Drawing.Size(120, 20)
    $hintLbl.Font = $script:fontSmall
    $hintLbl.ForeColor = $script:colors.Gray

    # Bottom button row: [Open in browser][Save][Send][Cancel] - Save persists without sending; only Send fires the request
    # Plain text on Open in browser: the globe glyph renders as a missing-character box under YaHei UI on some machines
    $openBtn = New-Object System.Windows.Forms.Button
    $openBtn.Text = 'Open in browser'
    $openBtn.Location = New-Object System.Drawing.Point(140, 404)
    $openBtn.Size = New-Object System.Drawing.Size(156, 30)

    $saveBtn = New-Object System.Windows.Forms.Button
    $saveBtn.Text = 'Save'
    $saveBtn.Location = New-Object System.Drawing.Point(304, 404)
    $saveBtn.Size = New-Object System.Drawing.Size(96, 30)

    $sendBtn = New-Object System.Windows.Forms.Button
    $sendBtn.Text = 'Send'
    $sendBtn.Location = New-Object System.Drawing.Point(408, 404)
    $sendBtn.Size = New-Object System.Drawing.Size(96, 30)

    $cancelBtn = New-Object System.Windows.Forms.Button
    $cancelBtn.Text = 'Cancel'
    $cancelBtn.Location = New-Object System.Drawing.Point(512, 404)
    $cancelBtn.Size = New-Object System.Drawing.Size(96, 30)

    $dlg.Tag = @{
        item = $Item; row = $Row
        nameBox = $nameBox
        baseBox = $baseBox; rowsPanel = $rowsPanel
        addBtn = $addBtn; hintLbl = $hintLbl
        previewLbl = $previewLbl; saveChk = $saveChk
        openBtn = $openBtn; saveBtn = $saveBtn; sendBtn = $sendBtn; cancelBtn = $cancelBtn
    }
    $dlg.Controls.Add($nameBox)
    $dlg.Controls.Add($baseBox)
    $dlg.Controls.Add($rowsPanel)
    $dlg.Controls.Add($addBtn)
    $dlg.Controls.Add($previewLbl)
    $dlg.Controls.Add($saveChk)
    $dlg.Controls.Add($hintLbl)
    $dlg.Controls.Add($openBtn)
    $dlg.Controls.Add($saveBtn)
    $dlg.Controls.Add($sendBtn)
    $dlg.Controls.Add($cancelBtn)
    # Enter maps to Save (writes config without sending), never to Send; Send requires an explicit click or Ctrl+Enter
    $dlg.AcceptButton = $saveBtn
    $dlg.CancelButton = $cancelBtn

    foreach ($p in @($Item.params)) {
        Add-EditorParamRow -Dlg $dlg -ParamObj $p | Out-Null
    }

    $nameBox.Add_TextChanged($script:editorChanged)
    $baseBox.Add_TextChanged($script:editorChanged)
    $addBtn.Add_Click($script:editorAddRow)
    $saveBtn.Add_Click($script:editorSaveOnly)
    $sendBtn.Add_Click($script:editorSend)
    $openBtn.Add_Click($script:editorOpenBrowser)
    $dlg.Add_KeyDown({
        param($s, $e)
        try {
            if ($e.Control -and $e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
                                # Ctrl+Enter = save as default and send
                Invoke-EditorSend -Dlg $s -ForceSave $true
                $e.SuppressKeyPress = $true
                $e.Handled = $true
            }
        } catch { }
    })

    Update-EditorPreview -Dlg $dlg
    return $dlg
}

function Show-ParamEditor {
    param($Row)
    if ($null -eq $Row) { return }
    $item = $Row.Tag.item
        $script:menuOpen = $true   # keep the popup visible when the panel Deactivate fires
    try {
        $dlg = New-ParamEditorForm -Item $item -Row $Row
        try { [void]$dlg.ShowDialog() } finally { $dlg.Dispose() }
    } finally { $script:menuOpen = $false }
}

#------------------------------------------------------------
# Unified chip value dialog: pick a preset or type a value + [Open in browser][Send][Cancel]
#------------------------------------------------------------
# The preview URL is built from the override value (the item is not touched, so you can edit and watch it live)
function Get-ItemUrlForValue {
    param($Item, $Key, $Value)
    $plist = New-Object System.Collections.ArrayList
    foreach ($p in @($Item.params)) {
        if ([string]$p.key -eq [string]$Key) {
            [void]$plist.Add([pscustomobject]@{
                key = [string]$p.key; value = [string]$Value; enabled = [bool]$p.enabled
            })
        } else {
            [void]$plist.Add($p)
        }
    }
    return (Get-ItemUrl -Item ([pscustomobject]@{
        base = [string]$Item.base; socket = [string]$Item.socket; params = @($plist.ToArray())
    }))
}

function Update-ChipDialog {
    param($Dlg)
    try {
        $st = $Dlg.Tag
        $val = [string]$st.combo.Text
        foreach ($r in @($st.optionRows)) {
            if ([string]$r.Tag.value -eq $val) {
                                $r.Text = ([string][char]0x2713 + ' ' + [string]$r.Tag.value)   # check mark, current value
                $r.BackColor = [System.Drawing.Color]::FromArgb(232, 240, 252)
                $r.Font = $script:fontBold
            } else {
                $r.Text = ('  ' + [string]$r.Tag.value)
                $r.BackColor = [System.Drawing.Color]::White
                $r.Font = $script:fontMain
            }
        }
                $st.previewLbl.Text = 'Will send: ' + (Get-ItemUrlForValue -Item $st.item -Key ([string]$st.param.key) -Value $val)
    } catch { }
}

function Invoke-ChipDialogAction {
    param($Dlg, [bool]$OpenBrowser)
    $st = $Dlg.Tag
    $val = [string]$st.combo.Text
    $st.param.value = $val
    Add-ParamHistory -Item $st.item -ParamKey ([string]$st.param.key) -Value $val
    $Dlg.Close()
    Update-RowParamDisplay -Row $st.row
    if ($OpenBrowser) {
        $u = Get-ItemUrl -Item $st.item
        try { Start-Process $u } catch { }
        if ($script:statusLabel -ne $null) {
                        $script:statusLabel.Text = (' Opened in browser: ' + $u)
            $script:statusLabel.ForeColor = $script:colors.Gray
        }
    } else {
        Start-ItemRequest -Row $st.row
    }
}

# Events inside the dialog: shared script block + FindForm().Tag (GetNewClosure is strictly forbidden here)
$script:chipDlgPick = {
    param($s, $e)
    try {
        $dlg = $s.FindForm()
        $dlg.Tag.combo.Text = [string]$s.Tag.value
        Update-ChipDialog -Dlg $dlg
    } catch { }
}
$script:chipDlgPickSend = {
    param($s, $e)
    try {
        $dlg = $s.FindForm()
        $dlg.Tag.combo.Text = [string]$s.Tag.value
        Invoke-ChipDialogAction -Dlg $dlg -OpenBrowser $false
    } catch { }
}
$script:chipDlgSend = {
    param($s, $e)
    try { Invoke-ChipDialogAction -Dlg $s.FindForm() -OpenBrowser $false } catch { }
}
$script:chipDlgOpen = {
    param($s, $e)
    try { Invoke-ChipDialogAction -Dlg $s.FindForm() -OpenBrowser $true } catch { }
}
$script:chipDlgChanged = {
    param($s, $e)
    try { Update-ChipDialog -Dlg $s.FindForm() } catch { }
}

function New-ChipValueDialog {
    param($Item, $Param, $Row)
    $opts = New-Object System.Collections.ArrayList
    foreach ($o in @($Param.options)) {
        $os = [string]$o
        if (-not [string]::IsNullOrWhiteSpace($os)) { [void]$opts.Add($os) }
    }
    $hasOpts = $opts.Count -gt 0

    $dlg = New-Object System.Windows.Forms.Form
        $dlg.Text = 'Edit parameter - ' + [string]$Param.key
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterScreen'
    $dlg.TopMost = $true
    $dlg.Font = $script:fontMain
    $dlg.KeyPreview = $true

    $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = 'Value of "' + [string]$Param.key + '" (pick a preset or type one)'
    $lbl.Location = New-Object System.Drawing.Point(12, 10)
    $lbl.Size = New-Object System.Drawing.Size(376, 18)
    $lbl.Font = $script:fontSmall
    $lbl.ForeColor = $script:colors.Gray
    $dlg.Controls.Add($lbl)

    $y = 32
    $optionRows = New-Object System.Collections.ArrayList
    if ($hasOpts) {
        $listH = [Math]::Min(($opts.Count * 26 + 4), 132)
        $listPanel = New-Object System.Windows.Forms.Panel
        $listPanel.Location = New-Object System.Drawing.Point(12, $y)
        $listPanel.Size = New-Object System.Drawing.Size(376, $listH)
        $listPanel.BorderStyle = 'FixedSingle'
        $listPanel.BackColor = [System.Drawing.Color]::White
        $listPanel.AutoScroll = ($opts.Count * 26 + 4) -gt 132
        $iy = 2
        foreach ($o in $opts) {
            $r = New-Object System.Windows.Forms.Label
            $r.Text = ('  ' + $o)
            $r.Location = New-Object System.Drawing.Point(2, $iy)
            $r.Size = New-Object System.Drawing.Size(368, 24)
            $r.TextAlign = 'MiddleLeft'
            $r.Cursor = [System.Windows.Forms.Cursors]::Hand
            $r.Tag = @{ value = $o }
            $r.Add_MouseClick($script:chipDlgPick)
            $r.Add_MouseDoubleClick($script:chipDlgPickSend)
            $listPanel.Controls.Add($r)
            [void]$optionRows.Add($r)
            $iy += 26
        }
        $dlg.Controls.Add($listPanel)
        $y += $listH + 8
    }

    $combo = New-Object System.Windows.Forms.ComboBox
    $combo.Location = New-Object System.Drawing.Point(12, $y)
    $combo.Size = New-Object System.Drawing.Size(376, 24)
    $combo.DropDownStyle = 'DropDown'
    $combo.Text = [string]$Param.value
    $seen = @{}
    $hist = Get-ParamHistory -Item $Item -ParamKey ([string]$Param.key)
    foreach ($v in (@($opts.ToArray()) + @($hist) + @([string]$Param.value))) {
        $vs = [string]$v
        if ($vs -ne '' -and -not $seen.ContainsKey($vs)) { $seen[$vs] = $true; [void]$combo.Items.Add($vs) }
    }
    $dlg.Controls.Add($combo)
    $y += 32

    $previewLbl = New-Object System.Windows.Forms.Label
    $previewLbl.Location = New-Object System.Drawing.Point(12, $y)
    $previewLbl.Size = New-Object System.Drawing.Size(376, 30)
    $previewLbl.Font = $script:fontSmall
    $previewLbl.ForeColor = $script:colors.Gray
    $dlg.Controls.Add($previewLbl)
    $y += 36

        # Button row: [Open in browser][Send][Cancel] - they never overlap (a SelfTest geometry assertion guards this)
    $openBtn = New-Object System.Windows.Forms.Button
        $openBtn.Text = ([Char]::ConvertFromUtf32(0x1F310) + ' Open in browser')
    $openBtn.Location = New-Object System.Drawing.Point(62, $y)
    $openBtn.Size = New-Object System.Drawing.Size(130, 30)

    $sendBtn = New-Object System.Windows.Forms.Button
        $sendBtn.Text = 'Send'
    $sendBtn.Location = New-Object System.Drawing.Point(200, $y)
    $sendBtn.Size = New-Object System.Drawing.Size(90, 30)

    $cancelBtn = New-Object System.Windows.Forms.Button
        $cancelBtn.Text = 'Cancel'
    $cancelBtn.Location = New-Object System.Drawing.Point(298, $y)
    $cancelBtn.Size = New-Object System.Drawing.Size(90, 30)

    $dlg.ClientSize = New-Object System.Drawing.Size(400, ($y + 42))

    $dlg.Tag = @{
        item = $Item; param = $Param; row = $Row
        combo = $combo; optionRows = $optionRows
        previewLbl = $previewLbl
        openBtn = $openBtn; sendBtn = $sendBtn; cancelBtn = $cancelBtn
    }
    $dlg.Controls.Add($openBtn)
    $dlg.Controls.Add($sendBtn)
    $dlg.Controls.Add($cancelBtn)
    $dlg.AcceptButton = $sendBtn
    $dlg.CancelButton = $cancelBtn

    $openBtn.Add_Click($script:chipDlgOpen)
    $sendBtn.Add_Click($script:chipDlgSend)
    $combo.Add_TextChanged($script:chipDlgChanged)

    Update-ChipDialog -Dlg $dlg
    return $dlg
}

function Show-ChipValueDialog {
    param($Item, $Param, $Row)
        $script:menuOpen = $true   # keep the popup visible when the panel Deactivate fires
    try {
        $dlg = New-ChipValueDialog -Item $Item -Param $Param -Row $Row
        try { [void]$dlg.ShowDialog() } finally { $dlg.Dispose() }
    } finally { $script:menuOpen = $false }
}

#------------------------------------------------------------
# Add URL dialog: paste a URL -> pre-check (length / duplicate / socket) -> write back to config.json
#   Shared script blocks + sender.FindForm() to reach the dialog (do not use GetNewClosure here either)
#------------------------------------------------------------
function Update-AddUrlDialog {
    param($Dlg)
    if ($null -eq $Dlg -or $null -eq $Dlg.Tag) { return }
    $tb = $Dlg.Tag.box
    $info = $Dlg.Tag.infoLbl
    $saveBtn = $Dlg.Tag.saveBtn
    $plan = Get-AddUrlPlan -RawUrl $tb.Text -Config $script:cfg
    $Dlg.Tag.plan = $plan
    $lenText = ([string]$plan.rawLength + ' / ' + [string]$script:maxAddUrlLength + ' chars')
    if (-not $plan.ok) {
        $info.ForeColor = $script:colors.Red
        if ($plan.rawLength -eq 0) {
            $info.Text = 'Paste a full URL, for example http://localhost:8080/api/run?x=1' + "`n" + 'Length: ' + $lenText
        } else {
            $info.Text = $plan.error + "`n" + 'Length: ' + $lenText
        }
        $saveBtn.Enabled = $false
        return
    }
    $tabCount = @($script:cfg.tabs).Count
    if ($plan.tabMode -eq 'existing') {
        $tabDesc = 'joins the existing tab [' + $plan.tabName + ']'
    } else {
        $tabDesc = 'new tab [' + $plan.tabName + '] (sockets ' + $tabCount + ' -> ' + ($tabCount + 1) + ' / ' + $script:maxSockets + ')'
    }
    $pCount = @($plan.params).Count
    $pDesc = 'none'
    if ($pCount -gt 0) {
        $keys = New-Object 'System.Collections.Generic.List[string]'
        foreach ($pp in @($plan.params)) { [void]$keys.Add([string]$pp.key) }
        $pDesc = $keys -join ', '
        if ($pDesc.Length -gt 76) { $pDesc = $pDesc.Substring(0, 76) + '...' }
    }
    $lines = @(
        'Method: GET - Name: ' + $plan.name,
        'Socket: ' + $plan.socket + ' -> ' + $tabDesc,
        'Params (' + $pCount + '): ' + $pDesc,
        'Length: ' + $lenText
    )
    $info.ForeColor = $script:colors.Green
    $info.Text = ($lines -join "`n")
    $saveBtn.Enabled = $true
}

function Invoke-AddUrlCommit {
    param($Dlg)
    if ($null -eq $Dlg -or $null -eq $Dlg.Tag) { return }
    $plan = Get-AddUrlPlan -RawUrl $Dlg.Tag.box.Text -Config $script:cfg
    $Dlg.Tag.plan = $plan
    if (-not $plan.ok) { Update-AddUrlDialog -Dlg $Dlg; return }
    try {
        $tab = Add-UrlItemToConfig -Config $script:cfg -Plan $plan
        if ($null -eq $tab) { return }
        Save-Config
    } catch {
        # Writing to disk failed: roll the in-memory config back
        try { Reload-Config } catch { }
        $Dlg.Tag.infoLbl.ForeColor = $script:colors.Red
        $Dlg.Tag.infoLbl.Text = 'Failed to write the config: ' + $_.Exception.Message
        return
    }
    $Dlg.Tag.addedSocket = [string]$plan.socket
    $Dlg.Tag.addedName = [string]$plan.name
    $Dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $Dlg.Close()
}

# Shared script blocks (never GetNewClosure)
$script:addUrlChanged = {
    param($s, $e)
    try {
        $dlg = $s.FindForm()
        if ($dlg -and $dlg.Tag -and $dlg.Tag.box) { Update-AddUrlDialog -Dlg $dlg }
    } catch { }
}
$script:addUrlSaveClick = {
    param($s, $e)
    try {
        $dlg = $s.FindForm()
        if ($dlg) { Invoke-AddUrlCommit -Dlg $dlg }
    } catch { }
}
$script:addUrlKeyDown = {
    param($s, $e)
    try {
        # A multiline text box swallows Enter, so Enter is handled here as "Add & save"
        if ($e.KeyCode -ne [System.Windows.Forms.Keys]::Enter) { return }
        $e.SuppressKeyPress = $true
        if ($s.Tag -and $s.Tag.saveBtn -and $s.Tag.saveBtn.Enabled) { Invoke-AddUrlCommit -Dlg $s }
    } catch { }
}

function New-AddUrlDialog {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'Add URL'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterScreen'
    $dlg.TopMost = $true
    $dlg.Font = $script:fontMain
    $dlg.ClientSize = New-Object System.Drawing.Size(420, 234)
    $dlg.KeyPreview = $true

    $hint = New-Object System.Windows.Forms.Label
    $hint.Text = 'Paste a URL (GET by default); it joins a socket tab automatically; duplicates / oversized URLs are rejected'
    $hint.Location = New-Object System.Drawing.Point(12, 10)
    $hint.Size = New-Object System.Drawing.Size(396, 18)
    $hint.Font = $script:fontSmall
    $hint.ForeColor = $script:colors.Gray
    $dlg.Controls.Add($hint)

    $box = New-Object System.Windows.Forms.TextBox
    $box.Location = New-Object System.Drawing.Point(12, 32)
    $box.Size = New-Object System.Drawing.Size(396, 58)
    $box.Multiline = $true
    $box.WordWrap = $false
    $box.ScrollBars = 'Vertical'
    $box.Font = $script:fontSmall
    $dlg.Controls.Add($box)

    $infoLbl = New-Object System.Windows.Forms.Label
    $infoLbl.Location = New-Object System.Drawing.Point(12, 98)
    $infoLbl.Size = New-Object System.Drawing.Size(396, 84)
    $infoLbl.Font = $script:fontSmall
    $infoLbl.BackColor = [System.Drawing.Color]::White
    $infoLbl.BorderStyle = 'FixedSingle'
    $infoLbl.Padding = New-Object System.Windows.Forms.Padding(6, 4, 6, 4)
    $dlg.Controls.Add($infoLbl)

    $saveBtn = New-Object System.Windows.Forms.Button
    $saveBtn.Text = 'Add & save'
    $saveBtn.Location = New-Object System.Drawing.Point(196, 192)
    $saveBtn.Size = New-Object System.Drawing.Size(110, 30)
    $saveBtn.Enabled = $false

    $cancelBtn = New-Object System.Windows.Forms.Button
    $cancelBtn.Text = 'Cancel'
    $cancelBtn.Location = New-Object System.Drawing.Point(318, 192)
    $cancelBtn.Size = New-Object System.Drawing.Size(90, 30)

    $dlg.Controls.Add($saveBtn)
    $dlg.Controls.Add($cancelBtn)
    $dlg.CancelButton = $cancelBtn

    $dlg.Tag = @{
        box = $box; infoLbl = $infoLbl; saveBtn = $saveBtn; cancelBtn = $cancelBtn
        plan = $null; addedSocket = ''; addedName = ''
    }
    $box.Add_TextChanged($script:addUrlChanged)
    $saveBtn.Add_Click($script:addUrlSaveClick)
    $dlg.Add_KeyDown($script:addUrlKeyDown)
    Update-AddUrlDialog -Dlg $dlg
    return $dlg
}

function Show-AddUrlDialog {
    $script:menuOpen = $true   # keep the popup visible when the panel Deactivate fires
    $dlg = $null
    $ok = $false
    $addedSocket = ''
    $addedName = ''
    try {
        $dlg = New-AddUrlDialog
        $dr = $dlg.ShowDialog()
        $ok = ($dr -eq [System.Windows.Forms.DialogResult]::OK)
        $addedSocket = [string]$dlg.Tag.addedSocket
        $addedName = [string]$dlg.Tag.addedName
    } finally {
        $script:menuOpen = $false
        if ($dlg -ne $null) { try { $dlg.Dispose() } catch { } }
    }
    if ($ok) {
        try {
            $allTabs = @($script:cfg.tabs)
            for ($i = 0; $i -lt $allTabs.Count; $i++) {
                if ([string]$allTabs[$i].name -ieq $addedSocket) { $script:selIndex = $i; break }
            }
            Build-Tabs
            if ($filterBox.Text -ne '') { $filterBox.Text = '' }
            $script:statusLabel.Text = (' Added: ' + $addedName + ' -> ' + $addedSocket + ' - ' + $allTabs.Count + ' sockets')
            $script:statusLabel.ForeColor = $script:colors.Green
        } catch { }
    }
}

#------------------------------------------------------------
# Row rendering: one page per socket, each page holds one flow layout list, the page background = the configured colour
#   The pages live in pageHost (only one page is shown at a time), the slanted strip only selects
#------------------------------------------------------------
function Build-Tabs {
    $script:rows.Clear()
    foreach ($old in @($script:pages)) {
        try { if ($old.page) { $script:pageHost.Controls.Remove($old.page); $old.page.Dispose() } } catch { }
    }
    $script:pages.Clear()
    $script:pageHost.Controls.Clear()
        # The row width fills the available width of the list exactly (page padding 4 + flow padding 8, horizontal)
    $rowW = $script:pageHost.ClientSize.Width - 4 - 8
    if ($rowW -lt 200) { $rowW = 300 }

    $tabs = @($script:cfg.tabs)

    if ($tabs.Count -eq 0) {
        $empty = New-Object System.Windows.Forms.Panel
        $empty.Dock = 'Fill'
        $empty.Padding = New-Object System.Windows.Forms.Padding(2)
        $empty.BackColor = [System.Drawing.Color]::White
        $hint = New-Object System.Windows.Forms.Label
                $hint.Text = "The config is empty`nUse the Config button in the top right corner to add a socket"
        $hint.TextAlign = 'MiddleCenter'
        $hint.Dock = 'Fill'
        $empty.Controls.Add($hint)
        $script:pageHost.Controls.Add($empty)
                [void]$script:pages.Add(@{ page = $empty; flow = $null; name = '(empty config)'; color = [System.Drawing.Color]::White })
    }

    foreach ($tab in $tabs) {
        $page = New-Object System.Windows.Forms.Panel
        $page.Dock = 'Fill'
        $page.Padding = New-Object System.Windows.Forms.Padding(2)
        $pageColor = ConvertTo-DrawingColor -Hex ([string]$tab.color) -Fallback ([System.Drawing.Color]::White)
        $page.BackColor = $pageColor

        $flow = New-Object System.Windows.Forms.FlowLayoutPanel
        $flow.Dock = 'Fill'
                $flow.AutoScroll = $false   # no scrolling: everything is expanded and the window grows with the content
        $flow.WrapContents = $false
        $flow.FlowDirection = 'TopDown'
        $flow.Padding = New-Object System.Windows.Forms.Padding(4, 4, 4, 4)
        $flow.BackColor = $pageColor
        $page.Controls.Add($flow)

        foreach ($item in @($tab.items)) {
            $row = New-Object System.Windows.Forms.Panel
            $row.Width = $rowW
            $row.Height = 46
            $row.BackColor = [System.Drawing.Color]::White
            $row.Cursor = [System.Windows.Forms.Cursors]::Hand
            $row.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 2)

            $nameLbl = New-Object System.Windows.Forms.Label
            $nameLbl.Text = [string]$item.name
            $nameLbl.Location = New-Object System.Drawing.Point(10, 4)
                        # The right edge of the label must stop before the button area (rowW-134) and keep a 4px gap - a transparent
                        # label paints the row background over the controls below it, and it clipped 2px off the left border of the pencil button
            $nameLbl.Size = New-Object System.Drawing.Size(($rowW - 148), 18)
            $nameLbl.Font = $script:fontBold
            $nameLbl.BackColor = [System.Drawing.Color]::Transparent

            $urlLbl = New-Object System.Windows.Forms.Label
                        $urlLbl.Text = ''   # filled by Update-RowParamDisplay (base + current params)
            $urlLbl.Location = New-Object System.Drawing.Point(10, 24)
            $urlLbl.Size = New-Object System.Drawing.Size(($rowW - 148), 16)
            $urlLbl.Font = $script:fontSmall
            $urlLbl.ForeColor = $script:colors.Gray
            $urlLbl.BackColor = [System.Drawing.Color]::Transparent
                        $urlLbl.AutoEllipsis = $true   # show an ellipsis when it is truncated instead of cutting half a character

            $statusLbl = New-Object System.Windows.Forms.Label
            $statusLbl.Name = 'status'
            $statusLbl.Text = '-'
            $statusLbl.Location = New-Object System.Drawing.Point(($rowW - 54), 14)
            $statusLbl.Size = New-Object System.Drawing.Size(46, 18)
            $statusLbl.Font = $script:fontTiny
            $statusLbl.ForeColor = $script:colors.Gray
            $statusLbl.TextAlign = 'MiddleRight'
            $statusLbl.BackColor = [System.Drawing.Color]::Transparent

                        # Pencil: parameter editing entry point (Shift+click on the row is an equivalent entry point)
                        # Small bordered button: FixedSingle border + solid white background, visible on both hover and result rows
            $pencilLbl = New-Object System.Windows.Forms.Label
            $pencilLbl.Text = [string][char]0x270E
            $pencilLbl.Location = New-Object System.Drawing.Point(($rowW - 108), 12)
            $pencilLbl.Size = New-Object System.Drawing.Size(24, 22)
            $pencilLbl.Font = $script:fontPencil
            $pencilLbl.ForeColor = [System.Drawing.Color]::DimGray
            $pencilLbl.TextAlign = 'MiddleCenter'
            $pencilLbl.BorderStyle = 'FixedSingle'
            $pencilLbl.BackColor = [System.Drawing.Color]::White
            $pencilLbl.Cursor = [System.Windows.Forms.Cursors]::Hand

                        # Bin: delete entry (written back to config.json after the confirmation; deleting the last item also deletes the tab)
            $delLbl = New-Object System.Windows.Forms.Label
            $delLbl.Text = [string][char]0x2715
            $delLbl.Location = New-Object System.Drawing.Point(($rowW - 134), 12)
            $delLbl.Size = New-Object System.Drawing.Size(24, 22)
            $delLbl.Font = $script:fontPencil
            $delLbl.ForeColor = [System.Drawing.Color]::Firebrick
            $delLbl.TextAlign = 'MiddleCenter'
            $delLbl.BorderStyle = 'FixedSingle'
            $delLbl.BackColor = [System.Drawing.Color]::White
            $delLbl.Cursor = [System.Windows.Forms.Cursors]::Hand

                        # Globe: open in the default browser (full URL = inferred scheme + current params)
                        # Three-button layout [Bin][Pencil][Globe][Status], 24px equal width + 2~4px gaps, only 4px is yielded to the status area
            $openLbl = New-Object System.Windows.Forms.Label
            $openLbl.Text = [System.Char]::ConvertFromUtf32(0x1F310)   # 🌐
            $openLbl.Location = New-Object System.Drawing.Point(($rowW - 82), 12)
            $openLbl.Size = New-Object System.Drawing.Size(24, 22)
            $openLbl.Font = New-Object System.Drawing.Font('Segoe UI Emoji', 8)
            $openLbl.ForeColor = [System.Drawing.Color]::DimGray
            $openLbl.TextAlign = 'MiddleCenter'
            $openLbl.BorderStyle = 'FixedSingle'
            $openLbl.BackColor = [System.Drawing.Color]::White
            $openLbl.Cursor = [System.Windows.Forms.Cursors]::Hand

            $row.Tag = @{
                item = $item; status = $statusLbl; urlLbl = $urlLbl; nameLbl = $nameLbl
                pencil = $pencilLbl; del = $delLbl; open = $openLbl
                chips = (New-Object System.Collections.ArrayList)
            }
            $row.Controls.Add($nameLbl)
            $row.Controls.Add($urlLbl)
            $row.Controls.Add($statusLbl)
            $row.Controls.Add($pencilLbl)
            $row.Controls.Add($delLbl)
            $row.Controls.Add($openLbl)
                        # Buttons brought to the front: transparent labels paint the row background over the borders of the controls underneath
            $pencilLbl.BringToFront()
            $delLbl.BringToFront()
            $openLbl.BringToFront()

                        # Event binding: shared handlers + the sender is looked up to find the row; labels are bound too so clicking anywhere works
            foreach ($c in @($row, $nameLbl, $urlLbl, $statusLbl)) {
                $c.Add_MouseEnter($script:rowHoverIn)
                $c.Add_MouseLeave($script:rowHoverOut)
                $c.Add_MouseClick($script:rowClick)
            }
            $pencilLbl.Add_MouseEnter($script:rowHoverIn)
            $pencilLbl.Add_MouseLeave($script:rowHoverOut)
            $pencilLbl.Add_MouseClick($script:pencilClick)
            $delLbl.Add_MouseEnter($script:rowHoverIn)
            $delLbl.Add_MouseLeave($script:rowHoverOut)
            $delLbl.Add_MouseClick($script:delClick)
            $openLbl.Add_MouseEnter($script:rowHoverIn)
            $openLbl.Add_MouseLeave($script:rowHoverOut)
            $openLbl.Add_MouseClick($script:browserClick)

                        # hot param chips + row height (46 without chips / 68 with chips)
            Update-RowParamDisplay -Row $row

            $flow.Controls.Add($row)
            [void]$script:rows.Add($row)
        }
        $script:pageHost.Controls.Add($page)
        [void]$script:pages.Add(@{ page = $page; flow = $flow; name = [string]$tab.name; color = $pageColor })
    }

        # Keep the current selection (if it goes out of range after a rebuild, fall back to 0), slanted layout follows the page count and names
    if ($script:selIndex -ge @($script:pages).Count) { $script:selIndex = 0 }
    Select-Tab $script:selIndex
}

# Relayout whenever the status text changes (send result / delete notice, ...): Fit includes Fit-StatusLabel
$statusLabel.Add_TextChanged({ try { Fit-PopupToTab } catch { } })
# Re-measure once more on each show: the layout after handle creation / DPI scaling can differ from the one built while hidden
$popup.Add_VisibleChanged({ if ($popup.Visible) { try { Fit-PopupToTab } catch { } } })
Build-Tabs

#------------------------------------------------------------
# Filtering
#------------------------------------------------------------
$filterBox.Add_TextChanged({
    $q = $filterBox.Text.Trim()
    foreach ($row in @($script:rows)) {
        $item = $row.Tag.item
        if ([string]::IsNullOrWhiteSpace($q)) {
            $row.Visible = $true
        } else {
            $row.Visible = ($item.name -like "*$q*") -or ((Get-ItemUrl -Item $item) -like "*$q*")
        }
    }
    Fit-PopupToTab
})

#------------------------------------------------------------
# Header button events
#------------------------------------------------------------
$script:btnAbort.Add_Click({
    [void](Cancel-PendingRequests)
})

$btnAddUrl.Add_Click({
    try { Show-AddUrlDialog } catch { }
})

$btnCfg.Add_Click({
    try {
        if (-not (Test-Path -LiteralPath $ConfigPath)) {
            Set-Content -LiteralPath $ConfigPath -Value $script:DefaultConfigJson -Encoding UTF8
        }
        Start-Process notepad.exe -ArgumentList ('"' + $ConfigPath + '"')
                $statusLabel.Text = ' After editing the config, click Reload to apply the changes'
    } catch {
                $statusLabel.Text = ' Failed to open the config: ' + $_.Exception.Message
    }
})

$btnReload.Add_Click({
    try {
        Reload-Config
        Build-Tabs
                $statusLabel.Text = ' Config reloaded - ' + (@($script:cfg.tabs).Count) + ' sockets - ' + $script:rows.Count + ' items'
        $statusLabel.ForeColor = $script:colors.Green
    } catch {
                $statusLabel.Text = ' Load failed: ' + $_.Exception.Message
        $statusLabel.ForeColor = $script:colors.Red
    }
})

# Hide when clicking outside; an open context menu does not count as deactivation
$script:menuOpen = $false
$popup.Add_Deactivate({
    if (-not $script:menuOpen) {
        try { $popup.Hide() } catch { }
    }
})
$popup.Add_FormClosing({
    param($s, $e)
    if ($e.CloseReason -eq 'UserClosing') {
        $e.Cancel = $true
        $popup.Hide()
    }
})

#------------------------------------------------------------
# Row context menu (copy URL / open in browser)
#------------------------------------------------------------
$script:rowMenu = New-Object System.Windows.Forms.ContextMenuStrip
$miCopy = New-Object System.Windows.Forms.ToolStripMenuItem('Copy URL')
$miOpen = New-Object System.Windows.Forms.ToolStripMenuItem('Open in browser')
$script:rowMenu.Items.Add($miCopy) | Out-Null
$script:rowMenu.Items.Add($miOpen) | Out-Null
$script:rowMenu.Add_Opening({ $script:menuOpen = $true })
$script:rowMenu.Add_Closed({ $script:menuOpen = $false })
$script:contextRow = $null

$miCopy.Add_Click({
    if ($script:contextRow) {
        try {
            $u = Get-ItemUrl -Item $script:contextRow.Tag.item
            [System.Windows.Forms.Clipboard]::SetText($u)
                        $statusLabel.Text = (' Copied: ' + $u)
        } catch { }
    }
})
$miOpen.Add_Click({
    if ($script:contextRow) {
        try { Start-Process (Get-ItemUrl -Item $script:contextRow.Tag.item) } catch { }
    }
})

# (The context menu is already handled by the shared $script:rowClick handler, no extra binding needed)

#------------------------------------------------------------
# Tray icon + main menu
#------------------------------------------------------------
$script:trayIcon = New-TrayIcon
$script:notify = New-Object System.Windows.Forms.NotifyIcon
$script:notify.Icon = $script:trayIcon
$script:notify.Text = 'TapReq (' + $script:cfg.hotkey + ')'
$script:notify.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpenP = New-Object System.Windows.Forms.ToolStripMenuItem('Open panel')
$miAddUrl = New-Object System.Windows.Forms.ToolStripMenuItem('Add URL...')
$miSendAll = New-Object System.Windows.Forms.ToolStripMenuItem('Send all')
$miReload = New-Object System.Windows.Forms.ToolStripMenuItem('Reload config')
$miEditCfg = New-Object System.Windows.Forms.ToolStripMenuItem('Edit config file')
$miAuto = New-Object System.Windows.Forms.ToolStripMenuItem('Start with Windows')
$miAuto.CheckOnClick = $true
$miSep = New-Object System.Windows.Forms.ToolStripSeparator
$miExit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit')
$menu.Items.Add($miOpenP) | Out-Null
$menu.Items.Add($miAddUrl) | Out-Null
$menu.Items.Add($miSendAll) | Out-Null
$menu.Items.Add($miReload) | Out-Null
$menu.Items.Add($miEditCfg) | Out-Null
$menu.Items.Add($miAuto) | Out-Null
$menu.Items.Add($miSep) | Out-Null
$menu.Items.Add($miExit) | Out-Null
$menu.Add_Opening({ $miAuto.Checked = (Test-Path -LiteralPath $lnkPath) })

$miOpenP.Add_Click({ try { Show-Popup } catch { } })
$miAddUrl.Add_Click({ try { Show-Popup; Show-AddUrlDialog } catch { } })
$miReload.Add_Click({
    try {
        Reload-Config
        Build-Tabs
    } catch { }
})
$miEditCfg.Add_Click({
    try { Start-Process notepad.exe -ArgumentList ('"' + $ConfigPath + '"') } catch { }
})
$miSendAll.Add_Click({
    foreach ($row in @($script:rows)) {
        Start-ItemRequest -Row $row
        Start-Sleep -Milliseconds 60
    }
    try { Show-Popup } catch { }
})
$miAuto.Add_Click({
    try {
        if ($miAuto.Checked) {
                        # Create a shortcut pointing to the VBS launcher (no console window)
            $wsh = New-Object -ComObject WScript.Shell
            $lnk = $wsh.CreateShortcut($lnkPath)
            $lnk.TargetPath = 'wscript.exe'
            $lnk.Arguments = '"' + $vbsPath + '"'
            $lnk.WorkingDirectory = $appDir
            $lnk.Description = 'URL Debug Tray'
            $lnk.Save()
                        $statusLabel.Text = ' Start with Windows enabled'
        } else {
            if (Test-Path -LiteralPath $lnkPath) { Remove-Item -LiteralPath $lnkPath -Force }
                        $statusLabel.Text = ' Start with Windows disabled'
        }
        try { Show-Popup } catch { }
    } catch {
                [System.Windows.Forms.MessageBox]::Show('Failed to set startup option: ' + $_.Exception.Message, 'TapReq')
    }
})
$miExit.Add_Click({
    $script:notify.Visible = $false
    try { $script:notify.Dispose() } catch { }
    try { $script:pool.Close() } catch { }
    [System.Windows.Forms.Application]::Exit()
})

$script:notify.ContextMenuStrip = $menu

# Left click opens the panel
$script:notify.Add_MouseClick({
    param($s, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        try { Toggle-Popup } catch { }
    }
})

#------------------------------------------------------------
# Show / hide
#------------------------------------------------------------
function Show-Popup {
    $wa = [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position).WorkingArea
    $popup.StartPosition = 'Manual'
    $x = $wa.Right - $popup.Width - 12
    $y = $wa.Bottom - $popup.Height - 12
    if ($x -lt 0) { $x = 0 }
    if ($y -lt 0) { $y = 0 }
    $popup.Location = New-Object System.Drawing.Point($x, $y)
    $popup.Show()
    $popup.Activate()
}

function Toggle-Popup {
    if ($popup.Visible) { $popup.Hide() } else { Show-Popup }
}

#------------------------------------------------------------
# SelfTest stops here: all objects have been built, so exit
#------------------------------------------------------------
if ($SelfTest) {
    Write-Output ("ROWS  : " + $script:rows.Count)
        # Event handler smoke test: really trigger hover/leave (guards against the GetNewClosure scope regression that caused the BackColor $null crash)
    $probe = $script:rows[0]
    $probeLbl = $null
    foreach ($cc in $probe.Controls) { if ($cc -is [System.Windows.Forms.Label]) { $probeLbl = $cc; break } }
    & $script:rowHoverIn $probe $null
    if ($probe.BackColor -ne $script:colors.Hover) { Write-Output 'HOVER : FAILED (panel sender)'; exit 1 }
    $probe.BackColor = [System.Drawing.Color]::White
    if ($probeLbl) {
        & $script:rowHoverIn $probeLbl $null
        if ($probe.BackColor -ne $script:colors.Hover) { Write-Output 'HOVER : FAILED (label sender)'; exit 1 }
    }
    $probe.BackColor = $script:colors.Ok
    & $script:rowHoverOut $probe $null
    if ($probe.BackColor -ne $script:colors.Ok) { Write-Output 'HOVEROUT : FAILED (result color not preserved)'; exit 1 }
    Write-Output 'HOVER : ok'
        # No scrollbars regression: every flow layout list must have AutoScroll=false, all content is expanded
    $scrollBad = $false
    foreach ($tp in @($script:pages)) {
        if ($tp.flow -and $tp.flow.AutoScroll) { $scrollBad = $true }
    }
    if ($scrollBad) { Write-Output 'SCROLL : FAILED (AutoScroll must be off)'; exit 1 }
    Write-Output 'SCROLL : ok'
    # Abort button assertion: must exist and start disabled (enabled only while requests are in flight)
    if ($script:btnAbort -eq $null -or $script:btnAbort.Enabled) { Write-Output 'CANCEL : FAILED (button should start disabled)'; exit 1 }
    Write-Output 'CANCEL : ok'
        # Slanted tab assertions: every label must fit on one row (each with its own slot, strip height covers the rotated bounding box)
    $slots = @($script:tabSlots)
    if ($slots.Count -ne @($script:pages).Count) {
        Write-Output ('SLANT : FAILED (slots ' + $slots.Count + ' != pages ' + @($script:pages).Count + ')'); exit 1
    }
    for ($si = 1; $si -lt $slots.Count; $si++) {
        if ($slots[$si].slotX -lt ($slots[$si - 1].slotX + $slots[$si - 1].slotW)) {
            Write-Output ('SLANT : FAILED (slot overlap at ' + $si + ')'); exit 1
        }
    }
    foreach ($sl in $slots) {
        if ($sl.bboxTop -lt -1 -or $sl.bboxBottom -gt ($script:tabStripH + 1)) {
            Write-Output ('SLANT : FAILED (label clipped: ' + $sl.name + ' bboxTop=' + [int]$sl.bboxTop + ' bboxBottom=' + [int]$sl.bboxBottom + ' stripH=' + $script:tabStripH + ')'); exit 1
        }
    }
        # Hit testing: clicking any slot must select the corresponding page
    foreach ($sl in $slots) {
        $hitX = $sl.slotX + [int]($sl.slotW / 2)
        $hit = Get-TabAtX $hitX
        if ($hit -ne $sl.index) { Write-Output ('SLANT : FAILED (hit test ' + $hit + ' != ' + $sl.index + ')'); exit 1 }
    }
    Write-Output ('SLANT  : ok (' + $slots.Count + ' tabs, mode=' + $script:tabMode + ', ' + [int]$script:slantAngle + 'deg, stripH=' + $script:tabStripH + 'px)')
    # Adaptive tab mode assertion: tabs that fit on one horizontal row use conventional flat tabs; wider sets switch to slanted tabs
    $savedPages = $script:pages
    $savedSel = $script:selIndex
    try {
        $script:pages = New-Object System.Collections.ArrayList
        [void]$script:pages.Add(@{ name = 'api.local'; color = [System.Drawing.Color]::FromArgb(255, 232, 241, 255) })
        [void]$script:pages.Add(@{ name = 'test.io'; color = [System.Drawing.Color]::FromArgb(255, 234, 247, 238) })
        Update-TabStripLayout
        if ($script:tabMode -ne 'flat') { Write-Output 'TABMODE : FAILED (2 short tabs should use conventional horizontal tabs)'; exit 1 }
        if ($script:tabStripH -ne $script:flatTabH) { Write-Output 'TABMODE : FAILED (flat strip height)'; exit 1 }
        $fs = @($script:tabSlots)
        if ($fs.Count -ne 2) { Write-Output 'TABMODE : FAILED (flat slot count)'; exit 1 }
        for ($ti = 0; $ti -lt $fs.Count; $ti++) {
            if ($fs[$ti].bboxTop -lt -1 -or $fs[$ti].bboxBottom -gt ($script:tabStripH + 1)) { Write-Output 'TABMODE : FAILED (flat bbox outside strip)'; exit 1 }
            $hitt = Get-TabAtX ($fs[$ti].slotX + [int]($fs[$ti].slotW / 2))
            if ($hitt -ne $ti) { Write-Output 'TABMODE : FAILED (flat hit test)'; exit 1 }
        }
        # A single long tab still fits horizontally -> stays conventional
        $script:pages.Clear()
        [void]$script:pages.Add(@{ name = 'jsonplaceholder.typicode.com'; color = [System.Drawing.Color]::FromArgb(255, 243, 232, 255) })
        Update-TabStripLayout
        if ($script:tabMode -ne 'flat') { Write-Output 'TABMODE : FAILED (1 long tab should still be flat)'; exit 1 }
        # Restore real pages and run Fit to make sure the strip is not pushed off the bottom
        $script:pages = $savedPages
        Update-TabStripLayout
        Fit-PopupToTab
        if ($script:tabStrip.Bottom -gt $popup.ClientSize.Height) { Write-Output 'TABMODE : FAILED (strip below window bottom after restore)'; exit 1 }
        # Seven long names cannot fit one horizontal row -> must switch to slanted
        $script:pages = New-Object System.Collections.ArrayList
        1..7 | ForEach-Object { [void]$script:pages.Add(@{ name = ('very-long-socket-name-example-' + $_ + '.example.com'); color = [System.Drawing.Color]::FromArgb(255, 232, 251, 251) }) }
        Update-TabStripLayout
        if ($script:tabMode -ne 'slant') { Write-Output 'TABMODE : FAILED (7 long tabs must switch to slant mode)'; exit 1 }
    } finally {
        $script:pages = $savedPages
        $script:selIndex = $savedSel
        Update-TabStripLayout
        Fit-PopupToTab
        try { $script:tabStrip.Invalidate() } catch { }
    }
    Write-Output ('TABMODE : ok (adaptive flat<->slant, current=' + $script:tabMode + ')')
        # Dynamic height smoke test: switching tabs with different content amounts should change the height
    if (@($script:pages).Count -ge 2) {
        Select-Tab 0
        $h1 = $popup.ClientSize.Height
        Select-Tab 1
        $h2 = $popup.ClientSize.Height
        if ($h1 -eq $h2) { Write-Output 'FIT : FAILED (height should follow tab content)'; exit 1 }
        Write-Output ('FIT   : tab0=' + $h1 + 'px tab1=' + $h2 + 'px')
    }
        # Exact fit assertion: the row content of every page must fit completely in its flow panel with almost no slack (slack <= 6px)
        # (Never clip a row when the strip gets taller, and never leave a gap either - this guards the "not fully expanded" regression)
    $slackList = @()
    for ($ti = 0; $ti -lt @($script:pages).Count; $ti++) {
        Select-Tab $ti
        $pg = @($script:pages)[$ti]
        $foundFlow = $false
        foreach ($c in @($pg.page.Controls)) {
            if ($c -isnot [System.Windows.Forms.FlowLayoutPanel]) { continue }
            $foundFlow = $true
            $need = $c.Padding.Top + $c.Padding.Bottom
            foreach ($r in $c.Controls) {
                if ($r -is [System.Windows.Forms.Panel]) { $need += $r.Height + $r.Margin.Top + $r.Margin.Bottom }
            }
            $slack = $c.ClientSize.Height - $need
            $slackList += ('tab' + $ti + '=' + $slack)
            if ($slack -lt 0) { Write-Output ('FITEXACT : FAILED (tab' + $ti + ' clipped ' + (-$slack) + 'px)'); exit 1 }
            if ($slack -gt 6) { Write-Output ('FITEXACT : FAILED (tab' + $ti + ' dead space ' + $slack + 'px)'); exit 1 }
        }
                if (-not $foundFlow -and ($pg.name -ne '(empty config)')) { Write-Output ('FITEXACT : FAILED (tab' + $ti + ' no flow panel)'); exit 1 }
    }
    Write-Output ('FITEXACT : ok (' + ($slackList -join ' ') + ')')
    # Filter with zero matches: the form must not shrink and the slanted strip must not be clipped off the bottom edge (regression guard for the shrinking window bug)
    if (@($script:pages).Count -ge 1) {
        Select-Tab 0
        Fit-PopupToTab
        $hBefore = $popup.ClientSize.Height
        $filterBox.Text = 'zzz_no_such_item_zzz'
        Fit-PopupToTab
        $hAfter = $popup.ClientSize.Height
        if ($hAfter -ne $hBefore) { Write-Output ('FILTER : FAILED (window resized on no-match: ' + $hBefore + ' -> ' + $hAfter + ')'); exit 1 }
        if ($script:tabStrip.Bottom -gt $popup.ClientSize.Height) { Write-Output ('FILTER : FAILED (tab strip clipped: ' + $script:tabStrip.Bottom + ' > ' + $popup.ClientSize.Height + ')'); exit 1 }
        $filterBox.Text = ''
        Fit-PopupToTab
        if ($popup.ClientSize.Height -ne $hBefore) { Write-Output ('FILTER : FAILED (height not restored: ' + $popup.ClientSize.Height + ' != ' + $hBefore + ')'); exit 1 }
        Write-Output ('FILTER : ok (no-match keeps ' + $hBefore + 'px)')
    }
        # ---- Parameter model assertions ----
        # 1) query parse / rebuild round trip (the comma idiom prevents unrolling of the function's return value; assign normally, do not wrap in @())
    $rt = ConvertFrom-QueryString -Query 'a=1&b=2&c='
    if (@($rt).Count -ne 3) { Write-Output 'PARAM : FAILED (parse count)'; exit 1 }
    if ($rt[2].key -ne 'c' -or $rt[2].value -ne '') { Write-Output 'PARAM : FAILED (empty value parse)'; exit 1 }
    $rebuilt = ConvertTo-QueryString -Params $rt
    if ($rebuilt -ne 'a=1&b=2&c=') { Write-Output ('PARAM : FAILED (rebuild: ' + $rebuilt + ')'); exit 1 }
        # 2) enabled-filter + URL construction
    $tItem = [pscustomobject]@{
        url = 'http://x/y?k=v'; base = 'http://x/y'
        params = @(
            [pscustomobject]@{ key = 'k'; value = 'v'; enabled = $true; hot = $false; options = @() },
            [pscustomobject]@{ key = 'off'; value = '9'; enabled = $false; hot = $false; options = @() }
        )
    }
    $built = Get-ItemUrl -Item $tItem
    if ($built -ne 'http://x/y?k=v') { Write-Output ('PARAM : FAILED (build: ' + $built + ')'); exit 1 }
        # 3) legacy config compatibility: a URL with a query string is split into params and round trips identically (a real temp v1 config via Get-AppConfig)
    $tmpCfg = Join-Path $env:TEMP ('udt_selftest_' + [guid]::NewGuid().ToString('N') + '.json')
    @'
{ "version": 2, "tabs": [ { "name": "t", "color": "#FFFFFF", "items": [ { "name": "legacy", "method": "GET", "url": "http://h:1/p?a=1&b=2", "body": "", "headers": {} } ] } ] }
'@ | Set-Content -LiteralPath $tmpCfg -Encoding UTF8
    try {
        $lcfg = Get-AppConfig -Path $tmpCfg
        $lit = @(@($lcfg.tabs)[0].items)[0]
        if (@($lit.params).Count -ne 2) { Write-Output 'PARAM : FAILED (legacy query not parsed)'; exit 1 }
        $lurl = Get-ItemUrl -Item $lit
        if ($lurl -ne 'http://h:1/p?a=1&b=2') { Write-Output ('PARAM : FAILED (legacy roundtrip: ' + $lurl + ')'); exit 1 }
    } finally {
        Remove-Item -LiteralPath $tmpCfg -Force -ErrorAction SilentlyContinue
    }
        # 3b) scheme inference: domain -> https; localhost / IP -> http; explicit scheme kept; bare path attached to socket
    $c1 = [pscustomobject]@{ base = 'httpbin.org/get'; params = @() }
    $u1 = Get-ItemUrl -Item $c1
    if ($u1 -ne 'https://httpbin.org/get') { Write-Output ('SCHEME : FAILED (domain got: ' + $u1 + ')'); exit 1 }
    $c2 = [pscustomobject]@{ base = 'localhost:3000/get'; params = @() }
    $u2 = Get-ItemUrl -Item $c2
    if ($u2 -ne 'http://localhost:3000/get') { Write-Output ('SCHEME : FAILED (localhost got: ' + $u2 + ')'); exit 1 }
    $c3 = [pscustomobject]@{ base = '127.0.0.1:8080/m'; params = @() }
    $u3 = Get-ItemUrl -Item $c3
    if ($u3 -ne 'http://127.0.0.1:8080/m') { Write-Output ('SCHEME : FAILED (ip got: ' + $u3 + ')'); exit 1 }
    $c4 = [pscustomobject]@{ base = '/status/200'; socket = 'httpbin.org'; params = @() }
    $u4 = Get-ItemUrl -Item $c4
    if ($u4 -ne 'https://httpbin.org/status/200') { Write-Output ('SCHEME : FAILED (path-on-domain got: ' + $u4 + ')'); exit 1 }
    $c5 = [pscustomobject]@{ base = '/health'; socket = '127.0.0.1:8080'; params = @() }
    $u5 = Get-ItemUrl -Item $c5
    if ($u5 -ne 'http://127.0.0.1:8080/health') { Write-Output ('SCHEME : FAILED (path-on-socket got: ' + $u5 + ')'); exit 1 }
    $c6 = [pscustomobject]@{ base = 'http://httpbin.org/x'; params = @() }
    $u6 = Get-ItemUrl -Item $c6
    if ($u6 -ne 'http://httpbin.org/x') { Write-Output ('SCHEME : FAILED (explicit http overridden: ' + $u6 + ')'); exit 1 }
    $c7 = [pscustomobject]@{ base = 'httpbin.org:8443/x'; params = @() }
    $u7 = Get-ItemUrl -Item $c7
    if ($u7 -ne 'https://httpbin.org:8443/x') { Write-Output ('SCHEME : FAILED (domain:port got: ' + $u7 + ')'); exit 1 }
    Write-Output 'SCHEME : ok'
        # 4) hot chip count matches the config
    $expectChips = 0
    foreach ($rr in $script:rows) {
        foreach ($p in @($rr.Tag.item.params)) { if ($p.hot -and -not [string]::IsNullOrWhiteSpace([string]$p.key)) { $expectChips++ } }
    }
    $gotChips = 0
    foreach ($rr in $script:rows) { $gotChips += @($rr.Tag.chips).Count }
    if ($gotChips -ne $expectChips) { Write-Output ('CHIP : FAILED (expect ' + $expectChips + ' got ' + $gotChips + ')'); exit 1 }
    Write-Output ('CHIP  : ok (' + $gotChips + ' hot chips)')
        # 5) parameter editor construction smoke test (without ShowDialog)
    $edRow = $null
    foreach ($rr in $script:rows) { if (@($rr.Tag.item.params).Count -gt 0) { $edRow = $rr; break } }
    if ($edRow) {
        $edlg = New-ParamEditorForm -Item $edRow.Tag.item -Row $edRow
        $nRows = @($edlg.Tag.rowsPanel.Controls).Count
        if ($nRows -ne @($edRow.Tag.item.params).Count) {
            Write-Output ('EDITOR : FAILED (rows ' + $nRows + ' != params ' + @($edRow.Tag.item.params).Count + ')'); exit 1
        }
                # Controls must not overlap: [Open in browser][Save][Send][Cancel] bottom chain + checkbox (next to Add parameter)
        if ($edlg.Tag.saveChk.Top -lt $edlg.Tag.rowsPanel.Bottom -or $edlg.Tag.saveChk.Right -gt ($edlg.ClientSize.Width - 12)) {
            Write-Output 'EDITOR : FAILED (saveChk misplaced)'; exit 1
        }
        if ($edlg.Tag.openBtn.Right -gt $edlg.Tag.saveBtn.Left) {
            Write-Output 'EDITOR : FAILED (openBtn overlaps saveBtn)'; exit 1
        }
        if ($edlg.Tag.saveBtn.Right -gt $edlg.Tag.sendBtn.Left) {
            Write-Output 'EDITOR : FAILED (saveBtn overlaps sendBtn)'; exit 1
        }
        if ($edlg.Tag.sendBtn.Right -gt $edlg.Tag.cancelBtn.Left) {
            Write-Output 'EDITOR : FAILED (sendBtn overlaps cancelBtn)'; exit 1
        }
        if ($edlg.Tag.openBtn.Text -notlike '*browser*') {
            Write-Output 'EDITOR : FAILED (editor missing browser button label)'; exit 1
        }
        if ($edlg.Tag.addBtn.Right -gt $edlg.Tag.saveChk.Left) {
            Write-Output 'EDITOR : FAILED (addBtn overlaps saveChk)'; exit 1
        }
        if ($edlg.Tag.hintLbl.Right -gt $edlg.Tag.openBtn.Left -or $edlg.Tag.cancelBtn.Right -gt ($edlg.ClientSize.Width - 12)) {
            Write-Output 'EDITOR : FAILED (bottom row exceeds dialog width or overlaps hintLbl)'; exit 1
        }
        # Single-line fit guard: English button/checkbox labels must never wrap or clip (pad covers button chrome + checkbox glyph)
        foreach ($fitPair in @(
            @($edlg.Tag.addBtn, 26), @($edlg.Tag.saveChk, 28), @($edlg.Tag.hintLbl, 8),
            @($edlg.Tag.openBtn, 26), @($edlg.Tag.saveBtn, 26), @($edlg.Tag.sendBtn, 26), @($edlg.Tag.cancelBtn, 26)
        )) {
            $fc = $fitPair[0]; $pad = [int]$fitPair[1]
            $msz = [System.Windows.Forms.TextRenderer]::MeasureText([string]$fc.Text, $fc.Font)
            if (($msz.Width + $pad) -gt $fc.Width -or $msz.Height -gt $fc.Height) {
                Write-Output ('EDITOR : FAILED (label wraps/clips: "' + $fc.Text + '" needs ' + ($msz.Width + $pad) + 'px, has ' + $fc.Width + 'px)'); exit 1
            }
        }
        # Enter must default to Save-only (never Send, so pressing Enter cannot fire a request by accident)
        if ($edlg.AcceptButton -ne $edlg.Tag.saveBtn -or $edlg.Tag.saveBtn.Text -ne 'Save') {
            Write-Output 'EDITOR : FAILED (Enter must trigger Save-only, not Send)'; exit 1
        }
        # Name box pre-filled with current name; unchanged own name must never be treated as duplicate
        if ($null -eq $edlg.Tag.nameBox -or $edlg.Tag.nameBox.Text -ne [string]$edRow.Tag.item.name) {
            Write-Output 'EDITOR : FAILED (nameBox missing or initial name mismatch)'; exit 1
        }
        if (-not ($edlg.Tag.nameBox.Bottom -le $edlg.Tag.baseBox.Top)) {
            Write-Output 'EDITOR : FAILED (nameBox overlaps baseBox)'; exit 1
        }
        Update-EditorPreview -Dlg $edlg
        if (-not $edlg.Tag.sendBtn.Enabled -or -not $edlg.Tag.saveBtn.Enabled) { Write-Output 'EDITOR : FAILED (unchanged own name must not be flagged as duplicate)'; exit 1 }
        $origName = [string]$edRow.Tag.item.name
        try {
            $ownerTab = $null
            foreach ($tb in @($script:cfg.tabs)) {
                foreach ($it in @($tb.items)) { if ([object]::ReferenceEquals($it, $edRow.Tag.item)) { $ownerTab = $tb; break } }
                if ($ownerTab) { break }
            }
            $sibName = $null
            if ($ownerTab) {
                foreach ($sib in @($ownerTab.items)) {
                    if (-not [object]::ReferenceEquals($sib, $edRow.Tag.item)) { $sibName = [string]$sib.name; break }
                }
            }
            if ($sibName) {
                $edlg.Tag.nameBox.Text = ('  ' + $sibName + '  ')   # trimmed sibling name must still be caught as duplicate
                Update-EditorPreview -Dlg $edlg
                if ($edlg.Tag.sendBtn.Enabled -or $edlg.Tag.openBtn.Enabled -or $edlg.Tag.saveBtn.Enabled) { Write-Output 'EDITOR : FAILED (duplicate name should disable save/send/open buttons)'; exit 1 }
                if ($edlg.Tag.previewLbl.ForeColor -ne $script:colors.Red) { Write-Output 'EDITOR : FAILED (duplicate name warning should be red)'; exit 1 }
                Invoke-EditorSend -Dlg $edlg -ForceSave $false -SaveOnly $true
                if ([string]$edRow.Tag.item.name -ne $origName) { Write-Output 'EDITOR : FAILED (duplicate rename leaked into item)'; exit 1 }
                if ($edlg.DialogResult -eq [System.Windows.Forms.DialogResult]::OK) { Write-Output 'EDITOR : FAILED (duplicate rename should not close dialog)'; exit 1 }
            }
            $edlg.Tag.nameBox.Text = '   '
            Update-EditorPreview -Dlg $edlg
            if ($edlg.Tag.saveBtn.Enabled -or $edlg.Tag.sendBtn.Enabled) { Write-Output 'EDITOR : FAILED (blank name must be rejected)'; exit 1 }
        } finally {
            $edRow.Tag.item.name = $origName
            Update-RowParamDisplay -Row $edRow
        }
        $edlg.Dispose()
        # Commit tests run on a fresh dialog (Invoke-EditorSend closes the dialog on success)
        $edlg2 = New-ParamEditorForm -Item $edRow.Tag.item -Row $edRow
        try {
            $edlg2.Tag.nameBox.Text = $origName + ' (test rename)'
            Update-EditorPreview -Dlg $edlg2
            if (-not $edlg2.Tag.saveBtn.Enabled) { Write-Output 'EDITOR : FAILED (unique new name should enable save)'; exit 1 }
            $edlg2.Tag.row = $null
            $edlg2.Tag.saveChk.Checked = $false
            Invoke-EditorSend -Dlg $edlg2 -ForceSave $false
            if ([string]$edRow.Tag.item.name -ne ($origName + ' (test rename)')) { Write-Output 'EDITOR : FAILED (valid rename did not commit to item)'; exit 1 }
            if ($edRow.Tag.nameLbl.Text -ne $origName) { Write-Output 'EDITOR : FAILED (selftest mutated live row label unexpectedly)'; exit 1 }
        } finally {
            $edRow.Tag.item.name = $origName
            $edlg2.Dispose()
        }
        # Save-only (Enter / Save button) with a real row: must persist and refresh the row label, and never fire a request (config restored byte-for-byte)
        $edlg3 = New-ParamEditorForm -Item $edRow.Tag.item -Row $edRow
        $cfgBackup = [System.IO.File]::ReadAllBytes($ConfigPath)
        $pendBefore = $script:pending.Count
        $busyBefore = $script:busyRows.Count
        $stTextBefore = $statusLabel.Text
        try {
            $edlg3.Tag.nameBox.Text = $origName + ' (save-only test)'
            Invoke-EditorSend -Dlg $edlg3 -ForceSave $false -SaveOnly $true
            if ($edRow.Tag.nameLbl.Text -ne ($origName + ' (save-only test)')) { Write-Output 'EDITOR : FAILED (SaveOnly did not refresh row name label)'; exit 1 }
            if ($script:pending.Count -ne $pendBefore -or $script:busyRows.Count -ne $busyBefore) { Write-Output 'EDITOR : FAILED (SaveOnly must never fire a request)'; exit 1 }
        } finally {
            [System.IO.File]::WriteAllBytes($ConfigPath, $cfgBackup)
            $statusLabel.Text = $stTextBefore
            $edRow.Tag.item.name = $origName
            Update-RowParamDisplay -Row $edRow
            $edlg3.Dispose()
        }
                # Pencil / Bin / Globe buttons must have borders, never overlap, never cover the status area; labels must not intrude into the button area
        foreach ($rr2 in @($script:rows)) {
            $t = $rr2.Tag
            $pc = $t.pencil; $db = $t.del; $ob = $t.open
            if ($pc -and $pc.BorderStyle -ne [System.Windows.Forms.BorderStyle]::FixedSingle) {
                Write-Output 'EDITOR : FAILED (pencil lost its frame)'; exit 1
            }
            if ($null -eq $db) { Write-Output 'EDITOR : FAILED (missing delete button)'; exit 1 }
            if ($db.BorderStyle -ne [System.Windows.Forms.BorderStyle]::FixedSingle) {
                Write-Output 'EDITOR : FAILED (delete button lost its frame)'; exit 1
            }
            if ($null -eq $ob) { Write-Output 'EDITOR : FAILED (missing browser button)'; exit 1 }
            if ($ob.BorderStyle -ne [System.Windows.Forms.BorderStyle]::FixedSingle) {
                Write-Output 'EDITOR : FAILED (browser button lost its frame)'; exit 1
            }
            if ($db.Right -gt $pc.Left) { Write-Output 'EDITOR : FAILED (del overlaps pencil)'; exit 1 }
            if ($pc.Right -gt $ob.Left) { Write-Output 'EDITOR : FAILED (pencil overlaps browser btn)'; exit 1 }
            if ($ob.Right -gt $t.status.Left) { Write-Output 'EDITOR : FAILED (browser btn overlaps status)'; exit 1 }
                        # Transparent labels paint the row background over the controls underneath - the label right edge must not pass the left edge of the button area
            $btnLeft = [Math]::Min($db.Left, [Math]::Min($pc.Left, $ob.Left))
            if ($t.nameLbl.Right -gt $btnLeft) {
                Write-Output ('EDITOR : FAILED (nameLbl covers button border: ' + $t.nameLbl.Right + ' > ' + $btnLeft + ')'); exit 1
            }
            if ($t.urlLbl.Right -gt $btnLeft) {
                Write-Output 'EDITOR : FAILED (urlLbl covers button border)'; exit 1
            }
        }
        Write-Output ('EDITOR: ok (' + $nRows + ' param rows, no overlap)')
                # 5b) unified chip value dialog construction: options produce a value list; [Open in browser] must sit next to Send without overlapping
        $chipRow = $null; $chipParam = $null
        foreach ($rr in $script:rows) {
            foreach ($p in @($rr.Tag.item.params)) {
                if ($p.hot -and @($p.options).Count -gt 0) { $chipRow = $rr; $chipParam = $p; break }
            }
            if ($chipRow) { break }
        }
        if ($chipRow) {
            $cdlg = New-ChipValueDialog -Item $chipRow.Tag.item -Param $chipParam -Row $chipRow
            $nOpts = 0
            foreach ($o in @($chipParam.options)) { if (-not [string]::IsNullOrWhiteSpace([string]$o)) { $nOpts++ } }
            $nList = @($cdlg.Tag.optionRows).Count
            if ($nList -ne $nOpts) {
                Write-Output ('CHIPDLG : FAILED (list rows ' + $nList + ' != options ' + $nOpts + ')'); exit 1
            }
                        if ($null -eq $cdlg.Tag.openBtn -or $cdlg.Tag.openBtn.Text -notlike '*browser*') {
                Write-Output 'CHIPDLG : FAILED (missing browser button)'; exit 1
            }
            if ($cdlg.Tag.openBtn.Right -gt $cdlg.Tag.sendBtn.Left) { Write-Output 'CHIPDLG : FAILED (open overlaps send)'; exit 1 }
            if ($cdlg.Tag.sendBtn.Right -gt $cdlg.Tag.cancelBtn.Left) { Write-Output 'CHIPDLG : FAILED (send overlaps cancel)'; exit 1 }
            if ($cdlg.AcceptButton -ne $cdlg.Tag.sendBtn) { Write-Output 'CHIPDLG : FAILED (Enter key != send)'; exit 1 }
                        if ([string]$cdlg.Tag.previewLbl.Text -notlike 'Will send:*') { Write-Output 'CHIPDLG : FAILED (no preview)'; exit 1 }
            $cdlg.Dispose()
        }
                # A chip without options: no value list, but the same three buttons
        $pRow = $null; $pParam = $null
        foreach ($rr in $script:rows) {
            foreach ($p in @($rr.Tag.item.params)) {
                if ($p.hot -and @($p.options).Count -eq 0) { $pRow = $rr; $pParam = $p; break }
            }
            if ($pRow) { break }
        }
        if ($pRow) {
            $cdlg2 = New-ChipValueDialog -Item $pRow.Tag.item -Param $pParam -Row $pRow
            if (@($cdlg2.Tag.optionRows).Count -ne 0) { Write-Output 'CHIPDLG : FAILED (no-options should have no list)'; exit 1 }
            if ($null -eq $cdlg2.Tag.openBtn) { Write-Output 'CHIPDLG : FAILED (no-options missing browser btn)'; exit 1 }
            $cdlg2.Dispose()
        }
        Write-Output 'CHIPDLG : ok'
                # 7) delete logic: item removal + empty tab removal (pure function test, does not touch the real config)
        $ia = [pscustomobject]@{ name = 'a' }
        $ib = [pscustomobject]@{ name = 'b' }
        $ic = [pscustomobject]@{ name = 'c' }
        $t1 = [pscustomobject]@{ name = 't1'; items = @($ia, $ib) }
        $t2 = [pscustomobject]@{ name = 't2'; items = @($ic) }
        $after = Remove-ItemFromTabs -Tabs @($t1, $t2) -Item $ic
        if (@($after).Count -ne 1) { Write-Output ('DELETE : FAILED (empty tab not removed, got ' + @($after).Count + ' tabs)'); exit 1 }
        if (@($after)[0].name -ne 't1') { Write-Output 'DELETE : FAILED (wrong tab kept)'; exit 1 }
        if (@(@($after)[0].items).Count -ne 2) { Write-Output 'DELETE : FAILED (wrong items kept)'; exit 1 }
        $after2 = Remove-ItemFromTabs -Tabs @(@($after)[0]) -Item $ia
        if (@(@($after2)[0].items).Count -ne 1) { Write-Output 'DELETE : FAILED (item not removed)'; exit 1 }
        if (@(@($after2)[0].items)[0].name -ne 'b') { Write-Output 'DELETE : FAILED (wrong item kept)'; exit 1 }
        $after3 = Remove-ItemFromTabs -Tabs @(@($after2)[0]) -Item $ib
        if (@($after3).Count -ne 0) { Write-Output 'DELETE : FAILED (last tab not removed)'; exit 1 }
        Write-Output 'DELETE : ok'
    }
        # 8) status line self sizing: wrapped text must grow the height (a GET URL used to be clipped by half a line), short text restores it
    $origStatus = $statusLabel.Text
    $statusLabel.Text = 'GET ' + ('http://example.com/' + ('seg/' * 30))
    Fit-PopupToTab
    $hWrap = $statusLabel.Height
    if ($hWrap -le 22) { Write-Output ('STATUS : FAILED (wrapped text not expanded: ' + $hWrap + ')'); exit 1 }
    if ($script:pageHost.Top -ne (80 + $hWrap)) {
        Write-Output ('STATUS : FAILED (pageHost.Top ' + $script:pageHost.Top + ' != ' + (80 + $hWrap) + ')'); exit 1
    }
    $statusLabel.Text = 'ok'
    Fit-PopupToTab
    if ($statusLabel.Height -ne 22) { Write-Output ('STATUS : FAILED (not collapsed: ' + $statusLabel.Height + ')'); exit 1 }
    $statusLabel.Text = $origStatus
    Fit-PopupToTab
    Write-Output ('STATUS : ok (wrap=' + $hWrap + 'px)')
    # 9) Add URL: length cap / duplicate detection (same endpoint, different parameters) / socket merge / 7 socket cap
    $fakeTabs = @(
        [pscustomobject]@{ name = 'localhost:8050'; color = '#E8F1FF'; items = @(
            [pscustomobject]@{ name = 'reload handler'; method = 'GET'; url = 'http://localhost:8050/handler_reload'; base = 'http://localhost:8050/handler_reload'; socket = 'localhost:8050'; params = @() }
        ) },
        [pscustomobject]@{ name = 'api.example.com'; color = '#E8FBFB'; items = @(
            [pscustomobject]@{ name = 'get'; method = 'GET'; url = 'api.example.com/x'; base = 'api.example.com/x'; socket = 'api.example.com'; params = @() },
            [pscustomobject]@{ name = 'items'; method = 'GET'; url = 'https://api.example.com/a/items'; base = 'https://api.example.com/a/items'; socket = 'api.example.com'; params = @() }
        ) }
    )
    $fakeCfg = [pscustomobject]@{ tabs = $fakeTabs }
    # 9a) an oversized URL (a base64 image parameter, say) must be rejected
    $longPlan = Get-AddUrlPlan -RawUrl ('https://httpbin.org/get?img=' + ('A' * 2100)) -Config $fakeCfg
    if ($longPlan.ok -or $longPlan.error -notlike '*too long*') { Write-Output ('ADDURL : FAILED (long URL not rejected: ' + $longPlan.error + ')'); exit 1 }
    # 9b) blank / space / non http scheme rejected
    if ((Get-AddUrlPlan -RawUrl '   ' -Config $fakeCfg).ok) { Write-Output 'ADDURL : FAILED (blank accepted)'; exit 1 }
    if ((Get-AddUrlPlan -RawUrl 'ftp://example.com/x' -Config $fakeCfg).ok) { Write-Output 'ADDURL : FAILED (ftp accepted)'; exit 1 }
    if ((Get-AddUrlPlan -RawUrl 'https://a.com/x y' -Config $fakeCfg).ok) { Write-Output 'ADDURL : FAILED (space accepted)'; exit 1 }
    # 9c) same base, different parameters -> duplicate error (also for existing rows without a scheme)
    $dupPlan = Get-AddUrlPlan -RawUrl 'http://localhost:8050/handler_reload?foo=bar' -Config $fakeCfg
    if ($dupPlan.ok -or $dupPlan.error -notlike '*Already configured*') { Write-Output ('ADDURL : FAILED (duplicate not caught: ' + $dupPlan.error + ')'); exit 1 }
    $dupPlan2 = Get-AddUrlPlan -RawUrl 'https://api.example.com/x?k=1' -Config $fakeCfg
    if ($dupPlan2.ok) { Write-Output 'ADDURL : FAILED (scheme-less base not deduped)'; exit 1 }
    # 9d) existing socket -> joins the existing tab; query split into params; GET by default; name from the last path segment
    $planExist = Get-AddUrlPlan -RawUrl 'http://localhost:8050/new_path?a=1&b=2' -Config $fakeCfg
    if (-not $planExist.ok) { Write-Output ('ADDURL : FAILED (existing socket plan: ' + $planExist.error + ')'); exit 1 }
    if ($planExist.tabMode -ne 'existing' -or $planExist.tabIndex -ne 0 -or $planExist.socket -ne 'localhost:8050') { Write-Output 'ADDURL : FAILED (existing socket match)'; exit 1 }
    if (@($planExist.params).Count -ne 2 -or $planExist.params[0].key -ne 'a' -or $planExist.params[0].value -ne '1') { Write-Output 'ADDURL : FAILED (param parse)'; exit 1 }
    if ($planExist.name -ne 'new_path') { Write-Output ('ADDURL : FAILED (name derive: ' + $planExist.name + ')'); exit 1 }
    # 9e) new socket -> new tab; host / scheme lower cased, default port dropped
    $planNew = Get-AddUrlPlan -RawUrl 'HTTPS://NEW.Example.com:443/v1/run?id=7' -Config $fakeCfg
    if (-not $planNew.ok -or $planNew.tabMode -ne 'new' -or $planNew.socket -ne 'new.example.com' -or $planNew.base -ne 'https://new.example.com/v1/run') {
        Write-Output ('ADDURL : FAILED (new socket: ' + $planNew.error + ' / ' + $planNew.base + ' / ' + $planNew.socket + ')'); exit 1
    }
    # 9f) duplicate name inside the same tab -> numbered suffix
    $planDupName = Get-AddUrlPlan -RawUrl 'https://api.example.com/b/items' -Config $fakeCfg
    if (-not $planDupName.ok -or $planDupName.name -ne 'items (2)') { Write-Output ('ADDURL : FAILED (name dedupe: ' + $planDupName.name + ')'); exit 1 }
    # 9g) 7 socket cap: a new socket is rejected, an existing socket still works
    $sevenTabs = @()
    for ($si2 = 1; $si2 -le 7; $si2++) {
        $sevenTabs += [pscustomobject]@{ name = ('host' + $si2 + '.test'); color = '#E8F1FF'; items = @() }
    }
    $sevenCfg = [pscustomobject]@{ tabs = $sevenTabs }
    $overPlan = Get-AddUrlPlan -RawUrl 'https://newhost.test/x' -Config $sevenCfg
    if ($overPlan.ok -or $overPlan.error -notlike '*cap*') { Write-Output ('ADDURL : FAILED (socket cap not enforced: ' + $overPlan.error + ')'); exit 1 }
    $inPlan = Get-AddUrlPlan -RawUrl 'https://host1.test/x' -Config $sevenCfg
    if (-not $inPlan.ok -or $inPlan.tabMode -ne 'existing') { Write-Output 'ADDURL : FAILED (existing socket should still work at cap)'; exit 1 }
    # 9h) write: append to an existing tab / create a new tab (fresh colour)
    $workCfg = [pscustomobject]@{ tabs = @(
        [pscustomobject]@{ name = 'localhost:8050'; color = '#E8F1FF'; items = @() }
    ) }
    $wPlan1 = Get-AddUrlPlan -RawUrl 'http://localhost:8050/api/ping?token=abc' -Config $workCfg
    $wTab1 = Add-UrlItemToConfig -Config $workCfg -Plan $wPlan1
    if (@($workCfg.tabs).Count -ne 1 -or @($wTab1.items).Count -ne 1) { Write-Output 'ADDURL : FAILED (append to existing tab)'; exit 1 }
    if (([string](@($wTab1.items)[0].method)) -ne 'GET') { Write-Output 'ADDURL : FAILED (new item must default to GET)'; exit 1 }
    if (@(@($wTab1.items)[0].params)[0].key -ne 'token' -or @(@($wTab1.items)[0].params)[0].value -ne 'abc') { Write-Output 'ADDURL : FAILED (params stored)'; exit 1 }
    $wPlan2 = Get-AddUrlPlan -RawUrl 'https://second.example/v2/deploy' -Config $workCfg
    $wTab2 = Add-UrlItemToConfig -Config $workCfg -Plan $wPlan2
    if (@($workCfg.tabs).Count -ne 2 -or ([string](@($workCfg.tabs)[1].name)) -ne 'second.example') { Write-Output 'ADDURL : FAILED (new tab not created)'; exit 1 }
    if ([string]$wTab2.color -notmatch '^#[0-9A-Fa-f]{6}$' -or [string]$wTab2.color -ieq '#E8F1FF') { Write-Output ('ADDURL : FAILED (new tab color: ' + $wTab2.color + ')'); exit 1 }
    if (@($script:tabPalette).Count -lt $script:maxSockets) { Write-Output 'ADDURL : FAILED (palette smaller than socket cap)'; exit 1 }
    # 9i) dialog: empty input disables save; a valid URL enables it; an oversized one disables it (swap in fakeCfg temporarily, the real config is untouched)
    $savedCfg = $script:cfg
    try {
        $script:cfg = $fakeCfg
        $adlg = New-AddUrlDialog
        if ($null -eq $adlg.Tag.box -or $adlg.Tag.saveBtn.Enabled) { Write-Output 'ADDURL : FAILED (dialog should start disabled)'; exit 1 }
        $adlg.Tag.box.Text = 'http://localhost:8050/added/ping?x=1'
        if (-not $adlg.Tag.saveBtn.Enabled) { Write-Output 'ADDURL : FAILED (dialog did not validate)'; exit 1 }
        $adlg.Tag.box.Text = 'https://httpbin.org/get?x=' + ('B' * 2100)
        if ($adlg.Tag.saveBtn.Enabled) { Write-Output 'ADDURL : FAILED (dialog allowed long URL)'; exit 1 }
        $adlg.Dispose()
    } finally {
        $script:cfg = $savedCfg
    }
    # 9j) entry button: present, inside the panel, does not overlap the filter box
    if ($null -eq $btnAddUrl) { Write-Output 'ADDURL : FAILED (missing add button)'; exit 1 }
    if ($btnAddUrl.Right -gt ($panelW - 4)) { Write-Output 'ADDURL : FAILED (add button overflows panel)'; exit 1 }
    if ($filterBox.Right -gt $btnAddUrl.Left) { Write-Output 'ADDURL : FAILED (filter box overlaps add button)'; exit 1 }
    Write-Output 'ADDURL : ok'
    Write-Output 'PARAM : ok'
    Write-Output "SELFTEST OK"
    try { $script:pool.Close() } catch { }
    exit 0
}

#------------------------------------------------------------
# Single instance (checked only in the resident tray mode)
#------------------------------------------------------------
$script:mutex = New-Object System.Threading.Mutex($false, 'Local\TapReq_SingleInstance_v1')
$script:mutexAcquired = $true
try {
    $script:mutexAcquired = $script:mutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
        # A lock left behind by a previous instance that crashed - this process has taken it over, this is a normal start
    $script:mutexAcquired = $true
}
if (-not $script:mutexAcquired) {
        Write-Output 'TapReq is already running (single-instance protection)'
    exit 0
}

# First-run notification
$script:notify.ShowBalloonTip(2500, 'TapReq', 'Ready - click the icon or press ' + $script:cfg.hotkey + ' to open the panel', [System.Windows.Forms.ToolTipIcon]::Info)

#------------------------------------------------------------
# Message loop
#------------------------------------------------------------
try {
    [System.Windows.Forms.Application]::Run()
} finally {
    try { $script:notify.Visible = $false; $script:notify.Dispose() } catch { }
    try { $script:pool.Close() } catch { }
    try { if ($script:mutex) { $script:mutex.ReleaseMutex() } } catch { }
}
