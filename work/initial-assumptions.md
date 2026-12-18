# Initial Work File & Input Assumptions

> **Project:** Simulated Recruitment Portal — Design Candidate Workflow (Curriculum V2 / Task 01)  
> **Stage:** Pre-transformation audit recorded before generating working output.  
> **Source Files Audited:** `data/original/practice-data.csv`, `data/original/mock-input.json`, `data/original/data-dictionary.csv`

---

## 1. Input Inventory & Observed Distributions

| Field | Data Dictionary Unit / Rule | Observed Values in `practice-data.csv` (24 records) | Missing / Null Values |
| :--- | :--- | :--- | :--- |
| `application_id` | Synthetic identifier; preserve as text | `APPLICATION-0001` through `APPLICATION-0024` (24 unique values) | 0 |
| `role` | Role; fictional practice value | `owner` (10), `agent` (8), `requester` (6) | 0 |
| `status` | Status; fictional practice value | `pending` (10), `open` (9), `closed` (5) | 0 |
| `submitted_date` | ISO date/time | `Submitted Date 1`..`Submitted Date 5` (placeholder strings) | 0 |
| `reviewer_role` | Reviewer role; fictional practice value | `recruiter` (15), `viewer` (9) | 0 |

`data/original/mock-input.json` contains the identical 24 records in JSON array form.

---

## 2. Recorded Input Assumptions (Before Any Changes)

1. **Synthetic Data Only:** All identifiers (`APPLICATION-0001`..`APPLICATION-0024`) and role/status labels are fictional practice inputs. No real candidate PII, credentials, or production systems are used.
2. **Preserve Identifiers as Text:** `application_id` must always be handled as a zero-padded string matching `^(APPLICATION|SYNTH)-[0-9]{4}$` and never cast to integers.
3. **Do Not Silently Replace Missing or Non-Conforming Values:**
   - `data-dictionary.csv` defines `submitted_date` as `ISO date/time`, yet all 24 supplied records use placeholder text (`Submitted Date 1`..`Submitted Date 5`).
   - Rather than fabricating fake timestamps or mutating the raw field, the workflow processor preserves `submitted_date` verbatim, evaluates ISO-8601 conformance via `submitted_date_is_iso` (`true`/`false`), and records `VALID_WITH_DATE_FORMAT_WARNING` when a non-ISO placeholder appears.
   - Any truly missing/empty required field in test inputs is kept empty/null and marked `INVALID` (never auto-filled).
4. **Role Semantics in the Recruitment Portal:**
   - **Submitter-side (`role`):**
     - `requester` = Candidate / Applicant submitting their own application.
     - `agent` = Sourcing / Recruiting Agent submitting on behalf of a candidate.
     - `owner` = Hiring Manager / Application Owner managing the requisition.
   - **Reviewer-side (`reviewer_role`):**
     - `recruiter` = Talent Acquisition Screener / Recruiter authorized to advance, hold, or close applications.
     - `viewer` = Read-only observer / auditor with zero state mutation permissions.
5. **Actionability Observation on Practice Data:**
   - Records in `pending` or `open` state that have `reviewer_role = viewer` cannot be advanced by their currently assigned reviewer; they are flagged `requires_recruiter_assignment = true` in the working output until a `recruiter` or `owner` acts.

---

## 3. Explanation of Planned Changes (Original → Working Output)

The original file `data/original/practice-data.csv` is kept **100% unmodified**. The workflow processor (`scripts/run-workflow.ps1`) produces enriched working outputs (`output/working-output.csv` and `output/working-output.json`) by:
1. Validating all 5 raw columns against `schema/candidate-application.schema.json`.
2. Mapping `status` to dual **Candidate State** and **Recruiter State** labels from `workflow/candidate-recruiter-workflow.json`.
3. Computing `submitter_allowed_transitions` and `reviewer_allowed_transitions` from the RBAC transition permission matrix.
4. Flagging `submitted_date_is_iso` and `requires_recruiter_assignment` without altering any original field values.
