<#
.SYNOPSIS
    Processes candidate application records through the SWYNEX candidate & recruiter
    workflow state machine and runs the automated validation test suite.
.DESCRIPTION
    Zero-dependency Windows PowerShell 5.1 script.
    - Reads original practice-data.csv without modifying it.
    - Validates records against schema and RBAC rules in workflow/candidate-recruiter-workflow.json.
    - Never silently replaces missing or non-conforming field values.
    - Emits working outputs (CSV, JSON, audit summary) and validation evidence (CSV + log).
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$WorkflowPath = Join-Path $RepoRoot "workflow\candidate-recruiter-workflow.json"
$PracticeCsvPath = Join-Path $RepoRoot "data\original\practice-data.csv"
$SyntheticEdgeCsvPath = Join-Path $RepoRoot "data\synthetic\synthetic-edge-cases.csv"
$SyntheticTransitionJsonPath = Join-Path $RepoRoot "data\synthetic\synthetic-transition-tests.json"
$OutputDir = Join-Path $RepoRoot "output"
$ValidationDir = Join-Path $RepoRoot "validation"

New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
New-Item -ItemType Directory -Path $ValidationDir -Force | Out-Null

$Workflow = Get-Content -Path $WorkflowPath -Raw | ConvertFrom-Json

function Test-IsoDateTime {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $false
    }
    # Require strict ISO-8601 date or date-time format (YYYY-MM-DD or YYYY-MM-DDTHH:mm:ss...)
    if ($Value -notmatch '^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})?)?$') {
        return $false
    }
    try {
        [void][DateTimeOffset]::Parse($Value, [System.Globalization.CultureInfo]::InvariantCulture)
        return $true
    }
    catch {
        return $false
    }
}

function Get-AllowedTransitionsForActor {
    param(
        [string]$FromState,
        [string]$ActorRole,
        [object]$WorkflowDef
    )
    if ([string]::IsNullOrWhiteSpace($FromState) -or [string]::IsNullOrWhiteSpace($ActorRole)) {
        return @()
    }
    $matches = @()
    foreach ($tr in $WorkflowDef.transitions) {
        if ($tr.from_state -eq $FromState -and ($tr.allowed_actors -contains $ActorRole)) {
            $matches += "$($tr.from_state)->$($tr.to_state) ($($tr.action))"
        }
    }
    return $matches
}

function Test-TransitionPermission {
    param(
        [string]$FromState,
        [string]$ToState,
        [string]$ActorRole,
        [string]$Reason,
        [object]$WorkflowDef
    )
    if ($ActorRole -eq "viewer") {
        return [PSCustomObject]@{
            allowed = $false
            transition_id = $null
            reason = "Denied: viewer role is read-only across all states."
        }
    }
    if ($FromState -eq "closed" -and $ToState -eq "pending") {
        return [PSCustomObject]@{
            allowed = $false
            transition_id = $null
            reason = "Denied: prohibited transition closed -> pending."
        }
    }
    $matched = $WorkflowDef.transitions | Where-Object {
        $_.from_state -eq $FromState -and $_.to_state -eq $ToState
    } | Select-Object -First 1

    if (-not $matched) {
        return [PSCustomObject]@{
            allowed = $false
            transition_id = $null
            reason = "Denied: no transition defined for '$FromState' -> '$ToState'."
        }
    }
    if (-not ($matched.allowed_actors -contains $ActorRole)) {
        return [PSCustomObject]@{
            allowed = $false
            transition_id = $matched.transition_id
            reason = "Denied: actor '$ActorRole' lacks permission for $($matched.transition_id) ($FromState -> $ToState)."
        }
    }
    if ($matched.requires_reason -and [string]::IsNullOrWhiteSpace($Reason)) {
        return [PSCustomObject]@{
            allowed = $false
            transition_id = $matched.transition_id
            reason = "Denied: $($matched.transition_id) requires a non-empty audit reason."
        }
    }
    return [PSCustomObject]@{
        allowed = $true
        transition_id = $matched.transition_id
        reason = "Allowed: $($matched.transition_id) ($($matched.action)) permitted for '$ActorRole'."
    }
}

function Invoke-ValidateAndMapRecord {
    param(
        [object]$Record,
        [object]$WorkflowDef
    )
    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]

    $appId = [string]$Record.application_id
    $role = [string]$Record.role
    $status = [string]$Record.status
    $submittedDate = [string]$Record.submitted_date
    $reviewerRole = [string]$Record.reviewer_role

    # Required field checks (do not silently replace missing values)
    if ([string]::IsNullOrWhiteSpace($appId)) {
        $errors.Add("Missing required field: application_id")
    } elseif ($appId -notmatch '^(APPLICATION|SYNTH)-[0-9]{4}$') {
        $errors.Add("Constraint violation: application_id '$appId' does not match ^(APPLICATION|SYNTH)-[0-9]{4}$")
    }

    $validRoles = @("requester", "agent", "owner")
    if ([string]::IsNullOrWhiteSpace($role)) {
        $errors.Add("Missing required field: role")
    } elseif ($validRoles -notcontains $role) {
        $errors.Add("Constraint violation: role '$role' not in [$($validRoles -join ', ')]")
    }

    $validStatuses = @("pending", "open", "closed")
    if ([string]::IsNullOrWhiteSpace($status)) {
        $errors.Add("Missing required field: status")
    } elseif ($validStatuses -notcontains $status) {
        $errors.Add("Constraint violation: status '$status' not in [$($validStatuses -join ', ')]")
    }

    $isIsoDate = $false
    if ([string]::IsNullOrWhiteSpace($submittedDate)) {
        $errors.Add("Missing required field: submitted_date")
    } else {
        $isIsoDate = Test-IsoDateTime -Value $submittedDate
        if (-not $isIsoDate) {
            $warnings.Add("submitted_date '$submittedDate' is a non-ISO placeholder; preserved verbatim per data-dictionary rule.")
        }
    }

    $validReviewerRoles = @("recruiter", "viewer")
    if ([string]::IsNullOrWhiteSpace($reviewerRole)) {
        $errors.Add("Missing required field: reviewer_role")
    } elseif ($validReviewerRoles -notcontains $reviewerRole) {
        $errors.Add("Constraint violation: reviewer_role '$reviewerRole' not in [$($validReviewerRoles -join ', ')]")
    }

    $candidateState = "INVALID"
    $recruiterState = "INVALID"
    if ($validStatuses -contains $status) {
        $stateInfo = $WorkflowDef.states.$status
        $candidateState = $stateInfo.candidate_state
        $recruiterState = $stateInfo.recruiter_state
    }

    $submitterTransitions = @()
    $reviewerTransitions = @()
    if ($errors.Count -eq 0) {
        $submitterTransitions = Get-AllowedTransitionsForActor -FromState $status -ActorRole $role -WorkflowDef $WorkflowDef
        $reviewerTransitions = Get-AllowedTransitionsForActor -FromState $status -ActorRole $reviewerRole -WorkflowDef $WorkflowDef
    }

    $requiresRecruiter = ($status -ne "closed" -and $reviewerRole -eq "viewer" -and $errors.Count -eq 0)

    $validationStatus = if ($errors.Count -gt 0) {
        "INVALID"
    } elseif ($warnings.Count -gt 0) {
        "VALID_WITH_DATE_FORMAT_WARNING"
    } else {
        "VALID"
    }

    $notesList = @()
    if ($errors.Count -gt 0) { $notesList += $errors }
    if ($warnings.Count -gt 0) { $notesList += $warnings }
    $notes = if ($notesList.Count -gt 0) { $notesList -join "; " } else { "All schema and ISO date checks passed." }

    return [PSCustomObject]@{
        application_id                = $appId
        role                          = $role
        status                        = $status
        submitted_date                = $submittedDate
        reviewer_role                 = $reviewerRole
        candidate_state               = $candidateState
        recruiter_state               = $recruiterState
        submitted_date_is_iso         = $isIsoDate
        validation_status             = $validationStatus
        validation_notes              = $notes
        submitter_allowed_transitions = $submitterTransitions
        reviewer_allowed_transitions  = $reviewerTransitions
        requires_recruiter_assignment = $requiresRecruiter
    }
}

# 1. Process original practice-data.csv -> working output
$practiceRows = @(Import-Csv -Path $PracticeCsvPath)
$workingRecords = @($practiceRows | ForEach-Object { Invoke-ValidateAndMapRecord -Record $_ -WorkflowDef $Workflow })

$csvOutputRecords = $workingRecords | ForEach-Object {
    [PSCustomObject]@{
        application_id                = $_.application_id
        role                          = $_.role
        status                        = $_.status
        submitted_date                = $_.submitted_date
        reviewer_role                 = $_.reviewer_role
        candidate_state               = $_.candidate_state
        recruiter_state               = $_.recruiter_state
        submitted_date_is_iso         = $_.submitted_date_is_iso
        validation_status             = $_.validation_status
        validation_notes              = $_.validation_notes
        submitter_allowed_transitions = ($_.submitter_allowed_transitions -join " | ")
        reviewer_allowed_transitions  = ($_.reviewer_allowed_transitions -join " | ")
        requires_recruiter_assignment = $_.requires_recruiter_assignment
    }
}

$workingCsvPath = Join-Path $OutputDir "working-output.csv"
$workingJsonPath = Join-Path $OutputDir "working-output.json"
$auditJsonPath = Join-Path $OutputDir "audit-summary.json"

$csvOutputRecords | Export-Csv -Path $workingCsvPath -NoTypeInformation -Encoding UTF8
$workingRecords | ConvertTo-Json -Depth 6 | Set-Content -Path $workingJsonPath -Encoding UTF8

$auditSummary = [PSCustomObject]@{
    generated_at_utc                = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    source_file                     = "data/original/practice-data.csv"
    total_records                   = $workingRecords.Count
    valid_strict_count              = @($workingRecords | Where-Object { $_.validation_status -eq "VALID" }).Count
    valid_with_date_warning_count   = @($workingRecords | Where-Object { $_.validation_status -eq "VALID_WITH_DATE_FORMAT_WARNING" }).Count
    invalid_count                   = @($workingRecords | Where-Object { $_.validation_status -eq "INVALID" }).Count
    requires_recruiter_assignment   = @($workingRecords | Where-Object { $_.requires_recruiter_assignment -eq $true }).Count
    status_breakdown                = @($workingRecords | Group-Object status | ForEach-Object { [PSCustomObject]@{ status = $_.Name; count = $_.Count } })
    candidate_state_breakdown       = @($workingRecords | Group-Object candidate_state | ForEach-Object { [PSCustomObject]@{ candidate_state = $_.Name; count = $_.Count } })
    recruiter_state_breakdown       = @($workingRecords | Group-Object recruiter_state | ForEach-Object { [PSCustomObject]@{ recruiter_state = $_.Name; count = $_.Count } })
}
$auditSummary | ConvertTo-Json -Depth 5 | Set-Content -Path $auditJsonPath -Encoding UTF8

# 2. Run automated validation suite (T01 - T05)
$syntheticEdgeRows = @(Import-Csv -Path $SyntheticEdgeCsvPath)
$syntheticMapped = @($syntheticEdgeRows | ForEach-Object { Invoke-ValidateAndMapRecord -Record $_ -WorkflowDef $Workflow })
$transitionTests = Get-Content -Path $SyntheticTransitionJsonPath -Raw | ConvertFrom-Json

$logLines = New-Object System.Collections.Generic.List[string]
$logLines.Add("=== SWYNEX Candidate Workflow Validation Evidence Log ===")
$logLines.Add("Run Timestamp (UTC): $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))")
$logLines.Add("PowerShell Version: $($PSVersionTable.PSVersion)")
$logLines.Add("")

$validationResults = New-Object System.Collections.Generic.List[object]

# T01: Normal input
$t01Synth = $syntheticMapped | Where-Object { $_.application_id -eq "SYNTH-0001" } | Select-Object -First 1
$t01Pass = ($t01Synth.validation_status -eq "VALID") -and ($t01Synth.candidate_state -eq "SUBMITTED_AWAITING_SCREENING") -and ($t01Synth.recruiter_state -eq "INTAKE_TRIAGE") -and ($auditSummary.total_records -eq 24) -and ($auditSummary.invalid_count -eq 0)
$t01Expected = "SYNTH-0001 passes with VALID + ISO date true + mapped states; 24 practice records have 0 INVALID rows."
$t01Observed = "SYNTH-0001 status=$($t01Synth.validation_status), candidate_state=$($t01Synth.candidate_state), recruiter_state=$($t01Synth.recruiter_state); practice-data total=$($auditSummary.total_records), invalid=$($auditSummary.invalid_count), date_warning=$($auditSummary.valid_with_date_warning_count)."
$validationResults.Add([PSCustomObject]@{
    test_id   = "T01"
    test_case = "Normal input"
    expected  = $t01Expected
    observed  = $t01Observed
    pass_fail = if ($t01Pass) { "PASS" } else { "FAIL" }
    evidence  = "output/working-output.csv; output/audit-summary.json; validation/test-evidence.log [T01]"
})
$logLines.Add("[T01] Normal input -> $(if ($t01Pass) { 'PASS' } else { 'FAIL' })")
$logLines.Add("  Expected: $t01Expected")
$logLines.Add("  Observed: $t01Observed")
$logLines.Add("")

# T02: Missing or empty input
$t02MissingRole = $syntheticMapped | Where-Object { $_.application_id -eq "SYNTH-0002" } | Select-Object -First 1
$t02MissingDate = $syntheticMapped | Where-Object { $_.application_id -eq "SYNTH-0003" } | Select-Object -First 1
$emptyBatch = @()
$emptyBatchOutput = @($emptyBatch | ForEach-Object { Invoke-ValidateAndMapRecord -Record $_ -WorkflowDef $Workflow })
$t02Pass = ($t02MissingRole.validation_status -eq "INVALID") -and ([string]::IsNullOrEmpty($t02MissingRole.role)) -and ($t02MissingDate.validation_status -eq "INVALID") -and ([string]::IsNullOrEmpty($t02MissingDate.submitted_date)) -and ($emptyBatchOutput.Count -eq 0)
$t02Expected = "Missing role (SYNTH-0002) and missing submitted_date (SYNTH-0003) flagged INVALID without silent replacement; empty dataset returns 0 records."
$t02Observed = "SYNTH-0002 status=$($t02MissingRole.validation_status) role='' notes='$($t02MissingRole.validation_notes)'; SYNTH-0003 status=$($t02MissingDate.validation_status) submitted_date='' notes='$($t02MissingDate.validation_notes)'; empty batch count=$($emptyBatchOutput.Count)."
$validationResults.Add([PSCustomObject]@{
    test_id   = "T02"
    test_case = "Missing or empty input"
    expected  = $t02Expected
    observed  = $t02Observed
    pass_fail = if ($t02Pass) { "PASS" } else { "FAIL" }
    evidence  = "data/synthetic/synthetic-edge-cases.csv; validation/test-evidence.log [T02]"
})
$logLines.Add("[T02] Missing or empty input -> $(if ($t02Pass) { 'PASS' } else { 'FAIL' })")
$logLines.Add("  Expected: $t02Expected")
$logLines.Add("  Observed: $t02Observed")
$logLines.Add("")

# T03: Constraint violation
$t03BadStatus = $syntheticMapped | Where-Object { $_.application_id -eq "SYNTH-0004" } | Select-Object -First 1
$t03BadReviewer = $syntheticMapped | Where-Object { $_.application_id -eq "SYNTH-0005" } | Select-Object -First 1
$t03BadId = $syntheticMapped | Where-Object { $_.application_id -eq "bad-id" } | Select-Object -First 1
$t03Pass = ($t03BadStatus.validation_status -eq "INVALID") -and ($t03BadReviewer.validation_status -eq "INVALID") -and ($t03BadId.validation_status -eq "INVALID")
$t03Expected = "Invalid status ('archived'), invalid reviewer_role ('admin'), and invalid application_id ('bad-id') all rejected as INVALID."
$t03Observed = "SYNTH-0004=$($t03BadStatus.validation_status) ($($t03BadStatus.validation_notes)); SYNTH-0005=$($t03BadReviewer.validation_status) ($($t03BadReviewer.validation_notes)); bad-id=$($t03BadId.validation_status) ($($t03BadId.validation_notes))."
$validationResults.Add([PSCustomObject]@{
    test_id   = "T03"
    test_case = "Constraint violation"
    expected  = $t03Expected
    observed  = $t03Observed
    pass_fail = if ($t03Pass) { "PASS" } else { "FAIL" }
    evidence  = "data/synthetic/synthetic-edge-cases.csv; validation/test-evidence.log [T03]"
})
$logLines.Add("[T03] Constraint violation -> $(if ($t03Pass) { 'PASS' } else { 'FAIL' })")
$logLines.Add("  Expected: $t03Expected")
$logLines.Add("  Observed: $t03Observed")
$logLines.Add("")

# T04: Role transition permission checks (TR-TEST-01, TR-TEST-02, TR-TEST-03)
$tr01 = $transitionTests | Where-Object { $_.test_id -eq "TR-TEST-01" }
$tr02 = $transitionTests | Where-Object { $_.test_id -eq "TR-TEST-02" }
$tr03 = $transitionTests | Where-Object { $_.test_id -eq "TR-TEST-03" }
$res01 = Test-TransitionPermission -FromState $tr01.from_state -ToState $tr01.to_state -ActorRole $tr01.actor_role -Reason $tr01.reason -WorkflowDef $Workflow
$res02 = Test-TransitionPermission -FromState $tr02.from_state -ToState $tr02.to_state -ActorRole $tr02.actor_role -Reason $tr02.reason -WorkflowDef $Workflow
$res03 = Test-TransitionPermission -FromState $tr03.from_state -ToState $tr03.to_state -ActorRole $tr03.actor_role -Reason $tr03.reason -WorkflowDef $Workflow
$t04Pass = ($res01.allowed -eq $tr01.expected_allowed) -and ($res02.allowed -eq $tr02.expected_allowed) -and ($res03.allowed -eq $tr03.expected_allowed)
$t04Expected = "recruiter pending->open allowed (true); viewer pending->open denied (false); requester pending->open denied (false)."
$t04Observed = "TR-TEST-01 allowed=$($res01.allowed) ($($res01.reason)); TR-TEST-02 allowed=$($res02.allowed) ($($res02.reason)); TR-TEST-03 allowed=$($res03.allowed) ($($res03.reason))."
$validationResults.Add([PSCustomObject]@{
    test_id   = "T04"
    test_case = "Role transition permissions (RBAC)"
    expected  = $t04Expected
    observed  = $t04Observed
    pass_fail = if ($t04Pass) { "PASS" } else { "FAIL" }
    evidence  = "data/synthetic/synthetic-transition-tests.json; validation/test-evidence.log [T04]"
})
$logLines.Add("[T04] Role transition permissions (RBAC) -> $(if ($t04Pass) { 'PASS' } else { 'FAIL' })")
$logLines.Add("  Expected: $t04Expected")
$logLines.Add("  Observed: $t04Observed")
$logLines.Add("")

# T05: Prohibited state transition and audit-reason guard (TR-TEST-04, TR-TEST-05, TR-TEST-06)
$tr04 = $transitionTests | Where-Object { $_.test_id -eq "TR-TEST-04" }
$tr05 = $transitionTests | Where-Object { $_.test_id -eq "TR-TEST-05" }
$tr06 = $transitionTests | Where-Object { $_.test_id -eq "TR-TEST-06" }
$res04 = Test-TransitionPermission -FromState $tr04.from_state -ToState $tr04.to_state -ActorRole $tr04.actor_role -Reason $tr04.reason -WorkflowDef $Workflow
$res05 = Test-TransitionPermission -FromState $tr05.from_state -ToState $tr05.to_state -ActorRole $tr05.actor_role -Reason $tr05.reason -WorkflowDef $Workflow
$res06 = Test-TransitionPermission -FromState $tr06.from_state -ToState $tr06.to_state -ActorRole $tr06.actor_role -Reason $tr06.reason -WorkflowDef $Workflow
$t05Pass = ($res04.allowed -eq $tr04.expected_allowed) -and ($res05.allowed -eq $tr05.expected_allowed) -and ($res06.allowed -eq $tr06.expected_allowed)
$t05Expected = "closed->pending denied (false); owner closed->open without reason denied (false); owner closed->open with reason allowed (true)."
$t05Observed = "TR-TEST-04 allowed=$($res04.allowed) ($($res04.reason)); TR-TEST-05 allowed=$($res05.allowed) ($($res05.reason)); TR-TEST-06 allowed=$($res06.allowed) ($($res06.reason))."
$validationResults.Add([PSCustomObject]@{
    test_id   = "T05"
    test_case = "Prohibited state transition and audit guard"
    expected  = $t05Expected
    observed  = $t05Observed
    pass_fail = if ($t05Pass) { "PASS" } else { "FAIL" }
    evidence  = "data/synthetic/synthetic-transition-tests.json; validation/test-evidence.log [T05]"
})
$logLines.Add("[T05] Prohibited state transition and audit guard -> $(if ($t05Pass) { 'PASS' } else { 'FAIL' })")
$logLines.Add("  Expected: $t05Expected")
$logLines.Add("  Observed: $t05Observed")
$logLines.Add("")

$validationCsvPath = Join-Path $ValidationDir "validation-results.csv"
$evidenceLogPath = Join-Path $ValidationDir "test-evidence.log"

$validationResults | Export-Csv -Path $validationCsvPath -NoTypeInformation -Encoding UTF8
$logLines | Set-Content -Path $evidenceLogPath -Encoding UTF8

# Print summary to stdout
Write-Output "Processed $($workingRecords.Count) practice records -> output/working-output.csv & output/working-output.json"
$validationResults | Format-Table test_id, test_case, pass_fail -AutoSize

$failedCount = @($validationResults | Where-Object { $_.pass_fail -ne "PASS" }).Count
if ($failedCount -gt 0) {
    throw "$failedCount validation test(s) failed."
}
