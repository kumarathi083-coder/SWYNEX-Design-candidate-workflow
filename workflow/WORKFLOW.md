# Candidate & Recruiter Workflow Specification

This document defines the candidate and recruiter state machine, role-based transition permissions, and the original-to-output processing pipeline for the simulated recruitment portal.

---

## 1. Candidate & Recruiter State Mapping

| Core `status` | Candidate Portal State (`candidate_state`) | Recruiter ATS State (`recruiter_state`) | Terminal? | Portal Sub-States |
| :--- | :--- | :--- | :--- | :--- |
| `pending` | `SUBMITTED_AWAITING_SCREENING` | `INTAKE_TRIAGE` | No | `SUBMITTED`, `AWAITING_TRIAGE` |
| `open` | `UNDER_ACTIVE_EVALUATION` | `ACTIVE_PIPELINE` | No | `SCREENING`, `INTERVIEWING`, `OFFER_EXTENDED` |
| `closed` | `APPLICATION_CLOSED` | `DECISION_ARCHIVED` | Yes* | `HIRED`, `REJECTED`, `WITHDRAWN` |

*\*`closed` is terminal for candidates (`requester`), `agent`, `recruiter`, and `viewer`; only `owner` may execute an exceptional reopen (`closed -> open`) with a mandatory audit reason.*

---

## 2. State Transition Diagram

```mermaid
stateDiagram-v2
    [*] --> pending : TR-01 SUBMIT_APPLICATION\n[requester, agent, owner]

    pending --> open : TR-02 ADVANCE_TO_ACTIVE_PIPELINE\n[recruiter, owner]
    pending --> closed : TR-03 REJECT_OR_WITHDRAW_PENDING\n[requester, agent, owner, recruiter]

    open --> pending : TR-04 RETURN_TO_PENDING_HOLD\n[recruiter, owner | reason required]
    open --> closed : TR-05 FINALIZE_OR_WITHDRAW_OPEN\n[requester, owner, recruiter]

    closed --> open : TR-06 REOPEN_CLOSED_APPLICATION\n[owner only | reason required]
    closed --> [*]

    note right of pending
        Candidate: SUBMITTED_AWAITING_SCREENING
        Recruiter: INTAKE_TRIAGE
    end note

    note right of open
        Candidate: UNDER_ACTIVE_EVALUATION
        Recruiter: ACTIVE_PIPELINE
    end note

    note right of closed
        Candidate: APPLICATION_CLOSED
        Recruiter: DECISION_ARCHIVED
        viewer has 0 transition permissions
    end note
```

---

## 3. Transition Permission Matrix (RBAC)

| Transition ID | From → To | Action | `requester` (Candidate) | `agent` (Sourcer) | `owner` (Hiring Mgr) | `recruiter` (Reviewer) | `viewer` (Observer) | Guard / Audit Rule |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `TR-01` | `null -> pending` | `SUBMIT_APPLICATION` | Allow | Allow | Allow | Deny | Deny | All 5 input fields non-empty; ID preserved as text |
| `TR-02` | `pending -> open` | `ADVANCE_TO_ACTIVE_PIPELINE` | Deny | Deny | Allow | Allow | Deny | Candidates/agents cannot self-approve into active pipeline |
| `TR-03` | `pending -> closed` | `REJECT_OR_WITHDRAW_PENDING` | Allow (withdraw) | Allow (withdraw) | Allow | Allow (reject) | Deny | Viewer cannot withdraw or reject |
| `TR-04` | `open -> pending` | `RETURN_TO_PENDING_HOLD` | Deny | Deny | Allow | Allow | Deny | Requires non-empty `reason` |
| `TR-05` | `open -> closed` | `FINALIZE_OR_WITHDRAW_OPEN` | Allow (withdraw) | Deny | Allow | Allow | Deny | Agent cannot unilaterally close an active evaluation |
| `TR-06` | `closed -> open` | `REOPEN_CLOSED_APPLICATION` | Deny | Deny | Allow | Deny | Deny | Owner-only exceptional reopen; requires non-empty `reason` |
| *Prohibited* | `closed -> pending` | — | Deny | Deny | Deny | Deny | Deny | Closed applications cannot bypass active review to pending |

---

## 4. Original-to-Output Workflow

```mermaid
flowchart LR
    A["Original Inputs\n(practice-data.csv,\ndata-dictionary.csv)"] --> B["Schema & Constraint Check\n(candidate-application.schema.json)"]
    W["Workflow Rules & RBAC\n(candidate-recruiter-workflow.json)"] --> C["State & Permission Mapper\n(scripts/run-workflow.ps1)"]
    B --> C
    C --> D["Working Output\n(output/working-output.csv & .json,\noutput/audit-summary.json)"]
    E["Synthetic Edge & Transition Cases\n(data/synthetic/*)"] --> F["Automated Validation Suite\n(T01-T05)"]
    W --> F
    F --> G["Validation Evidence\n(validation/validation-results.csv,\nvalidation/test-evidence.log)"]
```
