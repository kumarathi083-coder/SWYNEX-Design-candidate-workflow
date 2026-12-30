# QA Report — Simulated Recruitment Portal (Task 04)

> **Curriculum V2 / Task 04 — Test and Deploy Demo**  
> **Deploy Gate:** `READY_FOR_DEMO` (**11 / 11** synthetic QA cases passed; **6 / 6** validation groups passed)

## 1. Scope
Pre-deployment QA verifying **invalid state transitions**, **unauthorized RBAC access**, **missing/empty inputs**, **constraint violations**, and **mandatory audit-reason guards** against the preceding Task 03 baseline (`25` synthetic records).

## 2. Test Group Summary (`T01`–`T06`)

| Group | Check | Cases | Result |
| :--- | :--- | :--- | :--- |
| `T01` | Normal input (baseline list & filter) | `QA-01` | **PASS** |
| `T02` | Missing or empty input | `QA-02`, `QA-03` | **PASS** |
| `T03` | Constraint violation (`status=archived`) | `QA-04` | **PASS** |
| `T04` | Invalid state transitions (`closed->pending`, `open->open`) | `QA-05`, `QA-06` | **PASS** |
| `T05` | Unauthorized access (`viewer`, `requester` self-approval, `agent` close) | `QA-07`, `QA-08`, `QA-09` | **PASS** |
| `T06` | Mandatory audit reason guard (`closed->open` without/with reason) | `QA-10`, `QA-11` | **PASS** |

## 3. Evidence Files
- Raw summary JSON: [qa/qa-summary.json](qa-summary.json)
- Validation table: [validation/validation-results.csv](../validation/validation-results.csv)
- Timestamped execution log: [validation/test-evidence.log](../validation/test-evidence.log)
- Post-QA working output: [output/working-output.json](../output/working-output.json) & [output/working-output.csv](../output/working-output.csv)

## 4. Limitations & Demo Notes
- Local sandbox deployment (`http://localhost:8083/`) uses an in-memory store (resets on restart) and synthetic records only.
- Non-ISO `submitted_date` placeholders (`Submitted Date 1`..`5`) from `practice-data.csv` are preserved verbatim.
