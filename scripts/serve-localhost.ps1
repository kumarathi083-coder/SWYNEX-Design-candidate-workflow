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
$QaSummaryPath = Join-Path $RepoRoot "qa\qa-summary.json"
$IndexHtmlPath = Join-Path $RepoRoot "web\index.html"

if (-not (Test-Path $RecordsPath)) {
    & (Join-Path $PSScriptRoot "run-workflow.ps1") | Out-Null
}

$Workflow = Get-Content -Path $WorkflowPath -Raw | ConvertFrom-Json

# In-memory store initialized from working-output.json (preserves original files)
$Store = New-Object System.Collections.Generic.List[object]
$initialRecords = Get-Content -Path $RecordsPath -Raw -Encoding UTF8 | ConvertFrom-Json
foreach ($item in $initialRecords) {
    $Store.Add([PSCustomObject]@{
        application_id                = [string]$item.application_id
        role                          = [string]$item.role
        status                        = [string]$item.status
        submitted_date                = [string]$item.submitted_date
        reviewer_role                 = [string]$item.reviewer_role
        candidate_state               = [string]$item.candidate_state
        recruiter_state               = [string]$item.recruiter_state
        submitted_date_is_iso         = [bool]$item.submitted_date_is_iso
        validation_status             = [string]$item.validation_status
        validation_notes              = [string]$item.validation_notes
        submitter_allowed_transitions = @($item.submitter_allowed_transitions)
        reviewer_allowed_transitions  = @($item.reviewer_allowed_transitions)
        requires_recruiter_assignment = [bool]$item.requires_recruiter_assignment
        status_history                = @(
            [PSCustomObject]@{
                from_status   = $null
                to_status     = [string]$item.status
                actor_role    = [string]$item.role
                reason        = "Loaded from practice-data.csv"
                timestamp_utc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            }
        )
    })
}

function Test-IsoDateString {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    if ($Value -notmatch '^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})?)?$') { return $false }
    try { [void][DateTimeOffset]::Parse($Value, [System.Globalization.CultureInfo]::InvariantCulture); return $true }
    catch { return $false }
}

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
                $json = ConvertTo-Json -InputObject @($Store.ToArray()) -Depth 8
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json" -Body $json
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/health") {
                $health = [PSCustomObject]@{
                    service      = "SWYNEX Recruitment Portal (Task 01 + Task 02 Integrated)"
                    status       = "ok"
                    record_count = $Store.Count
                } | ConvertTo-Json
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json" -Body $health
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/applications") {
                $st = [string]$req.QueryString["status"]
                $rl = [string]$req.QueryString["role"]
                $rv = [string]$req.QueryString["reviewer_role"]
                $q  = ([string]$req.QueryString["search"]).Trim().ToLowerInvariant()
                if (-not [string]::IsNullOrWhiteSpace($st) -and (@("pending","open","closed") -notcontains $st)) {
                    Send-Response -Response $res -StatusCode 400 -ContentType "application/json" -Body ([PSCustomObject]@{ error = "Invalid status filter '$st': must be pending, open, or closed." } | ConvertTo-Json)
                    continue
                }
                if (-not [string]::IsNullOrWhiteSpace($rl) -and (@("owner","agent","requester") -notcontains $rl)) {
                    Send-Response -Response $res -StatusCode 400 -ContentType "application/json" -Body ([PSCustomObject]@{ error = "Invalid role filter '$rl'." } | ConvertTo-Json)
                    continue
                }
                if (-not [string]::IsNullOrWhiteSpace($rv) -and (@("recruiter","viewer") -notcontains $rv)) {
                    Send-Response -Response $res -StatusCode 400 -ContentType "application/json" -Body ([PSCustomObject]@{ error = "Invalid reviewer_role filter '$rv'." } | ConvertTo-Json)
                    continue
                }
                $items = @($Store.ToArray())
                if (-not [string]::IsNullOrWhiteSpace($st)) { $items = @($items | Where-Object { $_.status -eq $st }) }
                if (-not [string]::IsNullOrWhiteSpace($rl)) { $items = @($items | Where-Object { $_.role -eq $rl }) }
                if (-not [string]::IsNullOrWhiteSpace($rv)) { $items = @($items | Where-Object { $_.reviewer_role -eq $rv }) }
                if (-not [string]::IsNullOrWhiteSpace($q))  { $items = @($items | Where-Object { $_.application_id.ToLowerInvariant().Contains($q) }) }
                $body = [PSCustomObject]@{ count = $items.Count; data = @($items) } | ConvertTo-Json -Depth 8
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json" -Body $body
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -match '^/api/applications/([^/]+)$') {
                $targetId = $Matches[1]
                $rec = $Store | Where-Object { $_.application_id -eq $targetId } | Select-Object -First 1
                if (-not $rec) {
                    Send-Response -Response $res -StatusCode 404 -ContentType "application/json" -Body (@{ error = "Application '$targetId' not found" } | ConvertTo-Json)
                } else {
                    Send-Response -Response $res -StatusCode 200 -ContentType "application/json" -Body (@{ data = $rec } | ConvertTo-Json -Depth 8)
                }
            }
            elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/applications") {
                $reader = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
                $rawBody = $reader.ReadToEnd()
                if ([string]::IsNullOrWhiteSpace($rawBody)) {
                    Send-Response -Response $res -StatusCode 400 -ContentType "application/json" -Body '{"error":"Empty request body"}'
                    continue
                }
                $p = $rawBody | ConvertFrom-Json
                $errs = New-Object System.Collections.Generic.List[string]
                $appId = if ($p.PSObject.Properties["application_id"]) { [string]$p.application_id } else { "" }
                $role = if ($p.PSObject.Properties["role"]) { [string]$p.role } else { "" }
                $status = if ($p.PSObject.Properties["status"]) { [string]$p.status } else { "" }
                $submittedDate = if ($p.PSObject.Properties["submitted_date"]) { [string]$p.submitted_date } else { "" }
                $reviewerRole = if ($p.PSObject.Properties["reviewer_role"]) { [string]$p.reviewer_role } else { "" }
                if ($appId -notmatch '^(APPLICATION|SYNTH)-[0-9]{4}$') { $errs.Add("Invalid application_id '$appId' (expected APPLICATION-#### or SYNTH-####)") }
                if (@("requester","agent","owner") -notcontains $role) { $errs.Add("Invalid role '$role'") }
                if (@("pending","open","closed") -notcontains $status) { $errs.Add("Invalid status '$status'") }
                if ([string]::IsNullOrWhiteSpace($submittedDate)) { $errs.Add("Missing required field: submitted_date") }
                if (@("recruiter","viewer") -notcontains $reviewerRole) { $errs.Add("Invalid reviewer_role '$reviewerRole'") }
                if ($errs.Count -gt 0) {
                    Send-Response -Response $res -StatusCode 400 -ContentType "application/json" -Body ([PSCustomObject]@{ error = "Validation failed"; details = @($errs) } | ConvertTo-Json -Depth 4)
                    continue
                }
                if ($Store | Where-Object { $_.application_id -eq $appId } | Select-Object -First 1) {
                    Send-Response -Response $res -StatusCode 409 -ContentType "application/json" -Body ([PSCustomObject]@{ error = "Duplicate application_id '$appId'" } | ConvertTo-Json)
                    continue
                }
                $isIso = Test-IsoDateString -Value $submittedDate
                $stInfo = $Workflow.states.$status
                $newRec = [PSCustomObject]@{
                    application_id                = $appId
                    role                          = $role
                    status                        = $status
                    submitted_date                = $submittedDate
                    reviewer_role                 = $reviewerRole
                    candidate_state               = [string]$stInfo.candidate_state
                    recruiter_state               = [string]$stInfo.recruiter_state
                    submitted_date_is_iso         = $isIso
                    validation_status             = if ($isIso) { "VALID" } else { "VALID_WITH_DATE_FORMAT_WARNING" }
                    validation_notes              = if ($isIso) { "All schema and ISO date checks passed." } else { "Non-ISO submitted_date preserved verbatim." }
                    submitter_allowed_transitions = @()
                    reviewer_allowed_transitions  = @()
                    requires_recruiter_assignment = ($status -ne "closed" -and $reviewerRole -eq "viewer")
                    status_history                = @(
                        [PSCustomObject]@{
                            from_status   = $null
                            to_status     = $status
                            actor_role    = $role
                            reason        = "Created via POST /api/applications"
                            timestamp_utc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                        }
                    )
                }
                $Store.Add($newRec)
                Send-Response -Response $res -StatusCode 201 -ContentType "application/json" -Body ([PSCustomObject]@{ message = "Application created"; data = $newRec } | ConvertTo-Json -Depth 8)
            }
            elseif ($req.HttpMethod -eq "PATCH" -and $path -match '^/api/applications/([^/]+)/status$') {
                $targetId = $Matches[1]
                $rec = $Store | Where-Object { $_.application_id -eq $targetId } | Select-Object -First 1
                if (-not $rec) {
                    Send-Response -Response $res -StatusCode 404 -ContentType "application/json" -Body ([PSCustomObject]@{ error = "Application '$targetId' not found" } | ConvertTo-Json)
                    continue
                }
                $reader = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
                $rawBody = $reader.ReadToEnd()
                $payload = $rawBody | ConvertFrom-Json
                $newStatus = [string]$payload.status
                $actorRole = [string]$payload.actor_role
                $reason = if ($payload.PSObject.Properties["reason"]) { [string]$payload.reason } else { "" }
                $decision = Test-ApiTransition -FromState $rec.status -ToState $newStatus -ActorRole $actorRole -Reason $reason
                if (-not $decision.allowed) {
                    $code = if ($decision.reason -match "requires a non-empty audit reason" -or $decision.reason -match "already in") { 400 } else { 403 }
                    Send-Response -Response $res -StatusCode $code -ContentType "application/json" -Body ([PSCustomObject]@{ error = $decision.reason } | ConvertTo-Json)
                    continue
                }
                $fromStatus = $rec.status
                $rec.status = $newStatus
                $rec.candidate_state = [string]$decision.updated_state.candidate_state
                $rec.recruiter_state = [string]$decision.updated_state.recruiter_state
                $rec.requires_recruiter_assignment = ($newStatus -ne "closed" -and $rec.reviewer_role -eq "viewer")
                $entry = [PSCustomObject]@{
                    from_status   = $fromStatus
                    to_status     = $newStatus
                    actor_role    = $actorRole
                    reason        = $reason
                    timestamp_utc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                }
                $rec.status_history = @($rec.status_history) + @($entry)
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json" -Body ([PSCustomObject]@{ message = "Status updated: $fromStatus -> $newStatus"; transition = $entry; data = $rec } | ConvertTo-Json -Depth 8)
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
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/qa-summary" -and (Test-Path $QaSummaryPath)) {
                $json = Get-Content -Path $QaSummaryPath -Raw -Encoding UTF8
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
