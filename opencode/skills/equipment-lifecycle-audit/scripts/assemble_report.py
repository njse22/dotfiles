#!/usr/bin/env python3
"""Assemble an equipment lifecycle report CSV.

Reads an inventory CSV (with brand/model/firmware columns) and a research
findings JSON, and writes a CSV that prepends STATUS, IPV6 and
REEMPLAZO_RECOMENDADO to the original columns.

Usage:
  python3 assemble_report.py INVENTORY.csv --research findings.json \
      --out equipos_rev.csv [--brand Ubiquiti]

findings.json: a JSON array (or {"findings": [...]}) of:
  {"brand","model","status","ipv6","replacement","note"}
  - status: EOL | EOS | ACTIVE
  - ipv6:   YES | NO | PARTIAL
  - replacement: bare model line (brand omitted) or a full "Brand Model".

--brand <name>: brand to prefix bare replacement lines with. Default: the
device's own brand (same-brand replacement). Full "Brand Model" replacements
are never re-prefixed.
"""
import argparse
import csv
import json
import sys

BRAND_KEYS = ("marca", "brand", "fabricante", "vendor", "manufacturer")
MODEL_KEYS = ("modelo", "model", "modelo_equipo")
FW_KEYS = ("firmware", "version", "fw")
STATUS_OK = {"EOL", "EOS", "ACTIVE"}
IPV6_OK = {"YES", "NO", "PARTIAL"}


def norm(s):
    return " ".join((s or "").replace("\xa0", " ").split()).upper()


def find_col(header, keys):
    for key in keys:
        for i, h in enumerate(header):
            if norm(h) == key.upper():
                return i
    return None


def load_research(path):
    with open(path, encoding="utf-8-sig") as f:
        data = json.load(f)
    if isinstance(data, dict) and "findings" in data:
        data = data["findings"]
    table = {}
    model_only = {}
    for item in data:
        brand = norm(item.get("brand"))
        model = norm(item.get("model"))
        key = (brand, model) if model and model != "NA" else (brand, None)
        table[key] = item
        if model and model != "NA":
            # track model-only fallback; ambiguous models (same model, >1
            # brand) are dropped so they are never guessed
            if model in model_only:
                model_only[model] = None
            else:
                model_only[model] = item
    return table, model_only


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("inventory")
    ap.add_argument("--research", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--brand", default=None)
    args = ap.parse_args()

    with open(args.inventory, newline="", encoding="utf-8-sig") as f:
        rows = list(csv.reader(f))
    if not rows:
        sys.exit("empty inventory")
    header, data = rows[0], rows[1:]

    bcol = find_col(header, BRAND_KEYS)
    mcol = find_col(header, MODEL_KEYS)
    # firmware column is optional for assembly; only warn if absent
    if bcol is None or mcol is None:
        sys.exit("could not find brand/model columns in header: %s" % header)

    table, model_only = load_research(args.research)
    default_brand = args.brand

    out_header = ["STATUS", "IPV6", "REEMPLAZO_RECOMENDADO"] + header
    out = [out_header]
    unmapped = set()

    for row in data:
        brand = norm(row[bcol])
        model = norm(row[mcol])
        key = (brand, model) if model and model != "NA" else (brand, None)
        item = table.get(key) or table.get((brand, None))
        if item is None and model and model != "NA":
            # brand spelling varies ("UBIQUITI /UNIFI" vs "UNIFI"); fall back
            # to model-only when that model is unambiguous in the findings
            item = model_only.get(model)
        if item is None:
            unmapped.add((brand, model))
            continue

        status = norm(item.get("status"))
        ipv6 = norm(item.get("ipv6"))
        if status not in STATUS_OK:
            sys.exit("bad status %r for %s" % (status, key))
        if ipv6 not in IPV6_OK:
            sys.exit("bad ipv6 %r for %s" % (ipv6, key))

        repl = (item.get("replacement") or "").strip()
        # bare line: prefix the chosen brand (user's --brand, else the
        # device's own brand so the default is a same-brand replacement)
        if repl:
            repl = (default_brand or brand) + " " + repl
        # no replacement needed when active and IPv6-capable
        if status == "ACTIVE" and ipv6 != "NO":
            repl = ""

        out.append([status, ipv6, repl] + row)

    if unmapped:
        print("UNMAPPED (brand,model):", sorted(unmapped), file=sys.stderr)
        sys.exit(1)

    with open(args.out, "w", newline="", encoding="utf-8-sig") as f:
        csv.writer(f).writerows(out)

    print("Wrote %d data rows -> %s" % (len(out) - 1, args.out))


if __name__ == "__main__":
    main()
