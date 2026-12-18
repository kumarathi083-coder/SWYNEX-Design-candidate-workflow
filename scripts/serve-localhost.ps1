<#
.SYNOPSIS
    Starts a local HTTP server for the SWYNEX Candidate & Recruiter Workflow Portal.
.DESCRIPTION
    Uses built-in .NET System.Net.HttpListener in Windows PowerShell 5.1 (zero external dependencies).
    Serves web/index.html and JSON API endpoints on http://localhost:<Port>/.
#>
param(
    [int]$Port = 8080
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$WorkflowPath = Join-Path $RepoRoot "workflow\candidate-recruiter-workflow.json"
$RecordsPath = Join-Path $RepoRoot "output\working-output.json"
$AuditPath = Join-Path $RepoRoot "output\audit-summary.json"
$ValidationCsvPath = Join-Path $RepoRoot "validation\validation-results.csv"
$IndexHtmlPath = Join-Path $RepoRoot "web\index.html"

if (-not (Test-Path $RecordsPath)) {
    & (Join-Path $PSScriptRoot "run-workflow.ps1") | Out-Null
}

$Workflow = Get-Content -Path $WorkflowPath -Raw | ConvertFrom-Json

function Test-ApiTransition {
    param(
        [string]$FromState,
        [string]$ToState,
        [string]$ActorRole,
        [string]$Reason
    )
    if ($ActorRole -eq "viewer") {
        return [PSCustomObject]@{ allowed = $false; transition_id = $null; reason = "Denied: viewer role is read-only across all states." }
    }
    if ($FromState -eq "closed" -and $ToState -eq "pending") {
        return [PSCustomObject]@{ allowed = $false; transition_id = $null; reason = "Denied: prohibited transition closed -> pending." }
    }
    if ($FromState -eq $ToState) {
        return [PSCustomObject]@{ allowed = $false; transition_id = $null; reason = "Denied: application is already in '$FromState'." }
    }
    $matched = $Workflow.transitions | Where-Object {
        $_.from_state -eq $FromState -and $_.to_state -eq $ToState
    } | Select-Object -First 1
    if (-not $matched) {
        return [PSCustomObject]@{ allowed = $false; transition_id = $null; reason = "Denied: no transition defined for '$FromState' -> '$ToState'." }
    }
    if (-not ($matched.allowed_actors -contains $ActorRole)) {
        return [PSCustomObject]@{ allowed = $false; transition_id = $matched.transition_id; reason = "Denied: actor '$ActorRole' lacks permission for $($matched.transition_id) ($FromState -> $ToState)." }
    }
    if ($matched.requires_reason -and [string]::IsNullOrWhiteSpace($Reason)) {
        return [PSCustomObject]@{ allowed = $false; transition_id = $matched.transition_id; reason = "Denied: $($matched.transition_id) requires a non-empty audit reason." }
    }
    return [PSCustomObject]@{
        allowed = $true
        transition_id = $matched.transition_id
        reason = "Allowed: $($matched.transition_id) ($($matched.action)) permitted for '$ActorRole'."
        updated_state = $Workflow.states.$ToState
    }
}

function Send-Response {
    param(
        [System.Net.HttpListenerResponse]$Response,
        [int]$StatusCode,
        [string]$ContentType,
        [string]$Body
    )
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $Response.StatusCode = $StatusCode
    $Response.ContentType = "$ContentType; charset=utf-8"
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Response.OutputStream.Close()
}

$Prefix = "http://localhost:$Port/"
$Listener = New-Object System.Net.HttpListener
$Listener.Prefixes.Add($Prefix)
$Listener.Start()

Write-Output "SWYNEX Candidate Workflow Portal running at $Prefix"
Write-Output "Press Ctrl+C to stop the server."

try {
    while ($Listener.IsListening) {
        $context = $Listener.GetContext()
        $req = $context.Request
        $res = $context.Response
        $path = $req.Url.AbsolutePath

        try {
            if ($req.HttpMethod -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
                $html = Get-Content -Path $IndexHtmlPath -Raw -Encoding UTF8
                Send-Response -Response $res -StatusCode 200 -ContentType "text/html" -Body $html
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/workflow") {
                $json = Get-Content -Path $WorkflowPath -Raw -Encoding UTF8
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json" -Body $json
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/records") {
                $json = Get-Content -Path $RecordsPath -Raw -Encoding UTF8
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json" -Body $json
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/audit") {
                $json = Get-Content -Path $AuditPath -Raw -Encoding UTF8
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json" -Body $json
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/validation") {
                $rows = @(Import-Csv -Path $ValidationCsvPath)
                $json = $rows | ConvertTo-Json -Depth 4
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json" -Body $json
            }
            elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/transition") {
                $reader = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
                $rawBody = $reader.ReadToEnd()
                $payload = $rawBody | ConvertFrom-Json
                $decision = Test-ApiTransition -FromState ([string]$payload.from_state) -ToState ([string]$payload.to_state) -ActorRole ([string]$payload.actor_role) -Reason ([string]$payload.reason)
                $status = if ($decision.allowed) { 200 } else { 403 }
                Send-Response -Response $res -StatusCode $status -ContentType "application/json" -Body ($decision | ConvertTo-Json -Depth 4)
            }
            else {
                Send-Response -Response $res -StatusCode 404 -ContentType "application/json" -Body '{"error":"Not found"}'
            }
        }
        catch {
            $errJson = ([PSCustomObject]@{ error = $_.Exception.Message }) | ConvertTo-Json
            Send-Response -Response $res -StatusCode 500 -ContentType "application/json" -Body $errJson
        }
    }
}
finally {
    $Listener.Stop()
    $Listener.Close()
}
