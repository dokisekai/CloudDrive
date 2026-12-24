#!/usr/bin/env python3
"""Export static CloudDrive localization resources for local reviewer workflows."""
import argparse
import csv
import json
import pathlib
import plistlib
import re
import sys
from collections import Counter

ROOT_ROLES = {
    "shared": "Sources/CloudDriveSupport/Localization",
    "app": "Sources/CloudDrive",
    "provider": "Sources/CloudDriveFileProvider",
    "quick": "Sources/CloudDriveQuickAction",
}
NATIVE_FILES = {
    "app": ("InfoPlist.strings",),
    "provider": ("InfoPlist.strings", "Localizable.strings"),
    "quick": ("InfoPlist.strings", "Localizable.strings"),
}
STRINGS = re.compile(r'^("(?:\\.|[^"\\])*")\s*=\s*("(?:\\.|[^"\\])*");', re.M)
PH = re.compile(r"%#@[\w]+@|%(?:\d+\$)?(?:[-+0#]*\d*(?:\.\d+)?)?(?:ll|l|z)?[@diufFeEgGxXosc]|%%")
RISK = re.compile(r"delet|remov|trash|erase|cancel|password|credential|keychain|master.?key|recover|backup|encrypt|decrypt|conflict|overwrite|verification|verify|retry|blocked|read.only|permission|direct mount|exclu|ignore sync", re.I)
SEC = {
    "URL": re.compile(r'(?:https?|smb|ftps?|nfs|s3|webdavs?)://[^\s<>"\']+', re.I),
    "email": re.compile(r'\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b', re.I),
    "secret-like": re.compile(r'(?:AKIA[A-Z0-9]{16}|gh[pousr]_[A-Za-z0-9]{25,}|sk-[A-Za-z0-9_-]{20,}|-----BEGIN [A-Z ]+PRIVATE KEY-----|(?:password|secret|token|api[_-]?key)\s*[:=]\s*[A-Za-z0-9_.+/=-]{12,})', re.I),
    "user-path": re.compile(r'/(?:Users|home)/[^/\s]+(?:/[^\s]+)?'),
    "private-network": re.compile(r'\b(?:10(?:\.\d{1,3}){3}|192\.168(?:\.\d{1,3}){2}|172\.(?:1[6-9]|2\d|3[01])(?:\.\d{1,3}){2}|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])(?:\.\d{1,3}){2})\b'),
}
HEAD = [
    "locale", "priority", "category", "role", "file", "key", "plural_category",
    "english_source", "candidate", "source_placeholders", "candidate_placeholders",
    "format_check", "inspection_flags", "review_status", "reviewed_text", "reviewer_notes"
]

def strings(path):
    rows = STRINGS.findall(path.read_text(encoding="utf-8"))
    result = {json.loads(k): json.loads(v) for k, v in rows}
    if len(rows) != len(result):
        raise ValueError(f"Duplicate keys: {path}")
    if not result:
        raise ValueError(f"No strings parsed: {path}")
    return result

def path_for(repo, role, locale, filename):
    p = repo / ROOT_ROLES[role] / (locale + ".lproj") / filename
    # No linked or external resources. Only known static catalogs.
    if p.resolve() != p.absolute() or not p.is_file():
        raise ValueError(f"Missing or symlinked resource: {p}")
    return p

def classify(role, key, source, plural=False):
    if RISK.search(key + " " + source):
        return "P0", "safety_or_recovery"
    if role != "shared":
        return "P1", "native_finder_or_app"
    if plural:
        return "P1", "plural"
    if re.search(r"error|failed|network|status|pending|progress", key + " " + source, re.I):
        return "P1", "status_or_error"
    return "P2", "general_ui"

def make_row(locale, role, filename, key, source, candidate, form=""):
    ph1, ph2 = PH.findall(source), PH.findall(candidate)
    priority, category = classify(role, key, source, bool(form))
    flags = [label for label, regex in SEC.items() if regex.search(source + "\n" + candidate)]
    result = dict(zip(HEAD, (
        locale, priority, category, role, filename, key, form,
        source, candidate, " ".join(ph1), " ".join(ph2),
        "OK" if Counter(ph1) == Counter(ph2) else "CHECK", ";".join(flags),
        "", "", ""
    )))
    return result

def pair_rows(repo, loc, role, filename):
    source = strings(path_for(repo, role, "en", filename))
    candidate = strings(path_for(repo, role, loc, filename))
    if set(source) != set(candidate):
        raise ValueError(f"Key parity failed: {loc} {role}/{filename}")
    return [make_row(loc, role, filename, k, v, candidate[k]) for k, v in source.items()]

def plural_rows(repo, loc, cats):
    filename = "Localizable.stringsdict"
    source = plistlib.loads(path_for(repo, "shared", "en", filename).read_bytes())
    candidate = plistlib.loads(path_for(repo, "shared", loc, filename).read_bytes())
    if set(source) != set(candidate): raise ValueError(f"Plural family mismatch: {loc}")
    out = []
    for key, family in candidate.items():
        cnt = family["count"]
        src = source[key]["count"]
        forms = set(cnt) - {"NSStringFormatSpecTypeKey", "NSStringFormatValueTypeKey"}
        if forms != set(cats): raise ValueError(f"Plural category mismatch: {loc} {key}")
        if family["NSStringLocalizedFormatKey"] != source[key]["NSStringLocalizedFormatKey"] or any(cnt[k] != src[k] for k in ("NSStringFormatSpecTypeKey", "NSStringFormatValueTypeKey")):
            raise ValueError(f"Plural shape mismatch: {loc} {key}")
        for form in cats:
            row = make_row(loc, "shared", filename, key, src.get(form, src["other"]), cnt[form], form)
            out.append(row)
    return out

def excel_safe(value):
    # Prefix leading formula metacharacters (including after whitespace).
    # JSONL is the lossless canonical record, CSV is review convenience.
    if value.lstrip().startswith(("=", "+", "-", "@")) or value.startswith(("\t", "\r", "\n")):
        return "'" + value
    return value

def emit(out, basename, rows):
    with (out / (basename + ".jsonl")).open("x", encoding="utf-8") as f:
        for row in rows: f.write(json.dumps(row, ensure_ascii=False) + "\n")
    with (out / (basename + ".csv")).open("x", encoding="utf-8-sig", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=HEAD)
        writer.writeheader()
        for row in rows: writer.writerow({k: excel_safe(v) for k,v in row.items()})

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--repo", required=True, type=pathlib.Path)
    ap.add_argument("--output", required=True, type=pathlib.Path, help="New local directory (must not exist)")
    ap.add_argument("locales", nargs="+", help="Exact locale identifiers from localization-plan.json")
    args = ap.parse_args()
    repo = args.repo.resolve()
    plan = json.loads((repo / "docs/development/localization-plan.json").read_text())
    approved = {x["locale"]: x["cardinalPluralCategories"] for x in plan["locales"]}
    if len(set(args.locales)) != len(args.locales):
        ap.error("duplicate locale")
    for loc in args.locales:
        if loc not in approved or not re.fullmatch(r"[A-Za-z0-9-]+", loc):
            ap.error(f"unknown locale: {loc}")
    if args.output.exists(): ap.error("output already exists")
    if args.output.is_symlink(): ap.error("output is a symlink")
    rows = []
    summary = {"schema_version": 1, "files": {"review": "static locale rows without flagged patterns", "inspection": "LOCAL ONLY: rows needing sensitive-content inspection"}, "locales": {}}
    for loc in args.locales:
        group = pair_rows(repo, loc, "shared", "Localizable.strings")
        nshared = len(group)
        for role, filenames in NATIVE_FILES.items():
            for filename in filenames:
                group.extend(pair_rows(repo, loc, role, filename))
        nnative = len(group) - nshared
        pl = plural_rows(repo, loc, approved[loc])
        group.extend(pl)
        flags = sum(bool(x["inspection_flags"]) for x in group)
        mismatch = sum(x["format_check"] != "OK" for x in group)
        summary["locales"][loc] = {"shared": nshared, "native_occurrences": nnative, "plural_forms": len(pl), "plural_families": len({x["key"] for x in pl}), "priority_P0": sum(x["priority"]=="P0" for x in group), "inspection_rows": flags, "placeholder_mismatches": mismatch}
        rows.extend(group)
    if any(x["format_check"] != "OK" for x in rows):
        print("WARNING: placeholder discrepancy; resolve before importing reviewed work.", file=sys.stderr)
    rows.sort(key=lambda x: (x["locale"],x["priority"],x["role"],x["key"],x["plural_category"]))
    args.output.mkdir(parents=False, mode=0o700)
    emit(args.output,"review",[x for x in rows if not x["inspection_flags"]])
    emit(args.output,"inspection-local-only",[x for x in rows if x["inspection_flags"]])
    (args.output/"manifest.json").write_text(json.dumps(summary,ensure_ascii=False,indent=2)+"\n",encoding="utf-8")
    print(json.dumps(summary["locales"],ensure_ascii=False,indent=2))
    print("LOCAL ONLY. Inspect all rows and review the inspection partition before external sharing.")
if __name__ == "__main__":
    main()
