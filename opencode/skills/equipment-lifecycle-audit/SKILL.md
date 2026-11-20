---
name: Equipment Lifecycle Audit
description: Use when the user has a CSV inventory of network/IT equipment with brand (MARCA), model (MODELO) and firmware columns and wants a CSV report classifying each device's lifecycle status (EOL/EOS/ACTIVE), IPv6 support (YES/NO/PARTIAL), and a recommended replacement model.
---

# Equipment Lifecycle Audit

Turn a CSV inventory of equipment into a CSV report that flags End-of-Life /
End-of-Sale devices, IPv6 support, and a replacement recommendation — the same
way an auditor would. Research happens once per *unique* model, not per row.

## Output contract (the only thing the user sees)

Prepend three columns to the original CSV, preserving every original column:

| Column | Allowed values | Meaning |
| --- | --- | --- |
| `STATUS` | `EOL` / `EOS` / `ACTIVE` | `EOL` = End of Life / End of Support; `EOS` = End of Sale / discontinued; `ACTIVE` = still sold & supported |
| `IPV6` | `YES` / `NO` / `PARTIAL` | `PARTIAL` = passes IPv6 but no IPv6 management, or vendor-claimed but unverified |
| `REEMPLAZO_RECOMENDADO` | free text or empty | Empty when STATUS is `ACTIVE` **and** IPV6 is not `NO`. Otherwise a concrete model. |

Write the output as a real CSV (Python `csv` module) with `utf-8-sig` and
`newline=""`, so embedded commas/quotes/accents survive.

## Workflow

1. **Read the input CSV** and identify the columns. Use fuzzy matching for the
   three required columns and keep all others intact:
   - brand: `MARCA`, `BRAND`, `FABRICANTE`, `VENDOR`, `MANUFACTURER`
   - model: `MODELO`, `MODEL`, `MODELO_EQUIPO`
   - firmware: `FIRMWARE`, `VERSION`, `FW`
   If the file has none of these, ask the user which column is which before
   proceeding.

2. **Group unique models by vendor** (brand + model, whitespace-insensitive).

3. **Research each group in parallel** with subagents (one per vendor or a few
   vendors). Give each subagent the exact model strings and firmware seen, and
   this return contract — a JSON array inside a single ```json fence, no files:

   ```text
   For each model return: {"brand","model","status","ipv6","replacement","note"}
   - status: EOL | EOS | ACTIVE  (verify on the vendor's official EOL page; UNKNOWN -> use "EOS" only if clearly discontinued, else ask)
   - ipv6: YES | NO | PARTIAL. Unmanaged L2 switches pass IPv6 transparently -> YES (note "L2 transparent"). 802.11n-era consumer routers usually NO.
   - replacement: bare model line ONLY (no brand) if you know one, else "".
   - note: one short line + URL. Never fabricate a date.
   ```
   `PARTIAL` is the honest bucket when a source is ambiguous — do not guess YES.

4. **Assemble** with the bundled script:
   ```bash
   python3 scripts/assemble_report.py equipos.csv --research findings.json \
       --out equipos_rev.csv [--brand Ubiquiti]
   ```
   - `--brand <name>`: brand to prefix each replacement with. **If the user
     names a manufacturer, use it. If not, the script prefixes the device's
     own brand, producing a same-brand replacement by default.**
   - A research entry that already carries a full brand+model replacement is
     left untouched (no double-prefixing).

5. **Verify** before declaring done: row count = input rows + 1 header, column
   count = original + 3, and spot-check the trickiest row (embedded quotes).

## Edge cases

- `MODELO == "NA"` or blank: key by brand only; research the brand/family.
- Duplicate rows share the same verdict — resolve once, apply to all.
- STATUS `ACTIVE` + IPV6 `YES` -> replacement stays empty.
- STATUS `EOL`/`EOS` or IPV6 `NO` -> replacement must be non-empty.

## Common mistakes

- Researching per-row instead of per-unique-model (wastes calls, inconsistent).
- Fabricating an EOL year the vendor never published — use UNKNOWN/blank.
- Writing a hand-rolled CSV that breaks on `"WEB SMART"` or accented names.
- Double-prefixing the brand when research already includes it.
