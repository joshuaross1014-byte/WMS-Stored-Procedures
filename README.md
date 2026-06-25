# WMS Stored Procedures

A selection of T-SQL stored procedures I authored or significantly extended in a
production **Warehouse Management System** (HighJump / Körber Advantage, SQL Server
backend). These power automated wave planning, wave release, order import, picking,
and shipment reconciliation for a high-volume grocery distribution operation.

The WMS ships with a large library of vendor base procedures (`usp_*`). The work
below is a mix of **net-new logic I designed** and **targeted extensions to base
procedures** to meet operational requirements. Each file's header comments mark the
exact lines that are mine.

---

## Contents

| Procedure | Type | What it does | My contribution |
|-----------|------|--------------|-----------------|
| [`usp_PkBestQtyFEFO`](usp_PkBestQtyFEFO.sql) | Picking | Selects the best pick location for an item using **FEFO** (First-Expired-First-Out) within efficient pick. | Designed the picking selection logic: expiration-date control, soonest-expiration sourcing, serial-control bypass, "fulfill-in-one" preference with greatest-available fallback, and lower-level location preference. |
| [`usp_job_autowave_orders_grocery`](usp_job_autowave_orders_grocery.sql) | Wave planning | Auto-waves sales orders for non-protein departments, split by ship-to and channel (CROSS, RTC, WH, etc.). | **Second-run merge** — re-runs append new orders to an existing open (N/H) wave for the same group instead of creating duplicates, scoped to the grocery domain. Added a per-order **release-race guard**. |
| [`usp_job_autowave_orders_produce`](usp_job_autowave_orders_produce.sql) | Wave planning | Auto-waves Produce-only orders (channels P, PWH, MARKET, DNP); MARKET collapses all ship-tos into one wave. | Second-run merge + release-race guard for the produce domain (Produce line present, no Meat/Seafoods). |
| [`usp_job_autowave_orders_meat`](usp_job_autowave_orders_meat.sql) | Wave planning | Auto-waves Meat/Seafoods orders (owns mixed-protein orders), split by ship-to. | Second-run merge + release-race guard for the meat/seafoods domain. |
| [`usp_job_autorelease_waves_produce`](usp_job_autorelease_waves_produce.sql) | Wave release | Automatically releases qualifying unreleased Produce waves, excluding MARKET/DNP. | **Full rewrite**: per-order Produce qualifier, audit logging to `t_autorelease_log`, combined channel filtering (comment scan + wave-id suffix), Sales-Orders type filter, single-pass aggregation, one-deadlock-retry per wave, and a configurable kill switch. |
| [`usp_al_import_order`](usp_al_import_order.sql) | Order import | Vendor base procedure that moves orders from host interface tables into WMS base order tables. | **Extension**: cross-warehouse duplicate hardening — `sp_getapplock` to serialize concurrent batch imports, exception logging to `t_exception_log`, and a post-merge second-pass cleanup as defense-in-depth. |
| [`usp_rcpt_ship_reconcile`](usp_rcpt_ship_reconcile.sql) | Receiving | Vendor base procedure that reconciles inbound shipments and auto-closes fully-received POs. | **Extension**: a `BOL_REQ`-gated check that blocks reconciliation until a Bill of Lading image has been uploaded for the shipment. |

---

## Patterns worth noting

- **Idempotent scheduled jobs** — the autowave procedures are designed to be re-run
  safely on a schedule. The second-run merge keys each run's order groups against
  existing open waves (by promised date, channel, ship-to, and department domain)
  so a second pass *adds to* waves rather than fragmenting the workload into
  duplicates.

- **Concurrency safety** — wave-id seed allocation is serialized with
  `sp_getapplock`, with seed-collision retry loops, and a release-race guard that
  detects when a target wave was released by the autorelease job mid-attach and
  spins up a fresh wave for the remaining orders instead of failing the run.

- **Operational kill switches** — automation procedures gate on `t_whse_control`
  rows (e.g. `AUTOWAVE_ENABLE`, `AUTOREL_PROD_ENABLE`, `BOL_REQ`) so behavior can
  be toggled per warehouse without redeploying code.

- **Auditability** — the rewritten autorelease procedure writes START / per-wave /
  SUMMARY rows to an audit table every run, so the job's activity is traceable even
  when nothing qualifies.

---

> Table and column names reflect the HighJump/Körber Advantage schema. These files
> are shared as work samples; vendor base-procedure boilerplate remains the property
> of its respective owner.
