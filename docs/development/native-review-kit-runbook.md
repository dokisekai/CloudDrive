# Native-language review kit (local only)
This is a local export workflow, not a translation service. The exported files are
**not approved for external delivery**. No network requests, translator contact,
source code, logs, SQLite files, keychain records or account data are accessed.

## Export
From the CloudDrive repository root:
```sh
python3 scripts/export-native-review-kit.py \
  --repo . --output .build/native-review-de-fr de fr
```
Use exact BCP 47 locales from docs/development/localization-plan.json. Output
must be a new directory. Run after integrating an accepted language revision;
the script reads current static catalogs, never intermediate AI patch maps.

* review.csv: UTF-8 BOM reviewer worksheet, sorted by locale and priority.
* review.jsonl: lossless canonical source/translation pairs.
* inspection-local-only.csv / .jsonl: segregated rows flagged for possible
  URLs, emails, secrets, personal paths or private network addresses.
  Inspect and sanitize each one before deciding whether to disclose it.
* manifest.json: counts, placeholder mismatches and flagged row totals.

The pattern scan is intentionally conservative and is **not** a privacy or
secret certification. Even review.csv requires manual content approval before
sharing. Some examples, public product URLs and protocol labels will match.
CSV cells that might execute spreadsheet formulas are prefixed with an
apostrophe; JSONL preserves the exact original. Do not share repository
directories or any runtime records. Give each qualified reviewer only the
approved target language rows they need.

## Human review
Use a native speaker experienced with macOS/Finder, encryption and file sync.
First review P0 security/recovery/destructive messages, then P1 Finder labels,
errors/status, plurals, and P2 remaining UI. Read English source and the actual
candidate together; keep key/role/file/plural category unchanged. Set the
review status to APPROVED, CORRECTED, QUESTION or NEEDS_CONTEXT. For CORRECTED,
enter full replacement text in reviewed_text and explain any semantic concerns
in reviewer_notes. Leave original candidate unmodified. Preserve identifiers,
format placeholders, paths and protocol names exactly; do not translate user
file names. Regional localizations should use the appropriate local terms,
not just generic grammar. For meaningful differences between encryption,
TLS, local cache, cloud deletion, and task-record removal, preserve the
distinction and do not imply guaranteed privacy/recovery.

The importer is deliberately not implemented. Maintainers should compare
each approved correction to the current catalog and review any upstream
changes, verify format and CLDR forms, confirm exact native menu titles,
then run local compile and language-switching/Finder visual tests. Security
warnings warrant a second reviewer or security-domain specialist. A successful
export or AI review is not a native-speaker approval or GUI test.

## Integration gate
Record locale, reviewer qualification/approval, review date, source revision,
P0/P1/P2 counts and open questions. Never publish private translator identity
or the local kit without explicit approval. Do not import or release until
keys, placeholders, plurals, bundle packaging, layout overflow and RTL
(where applicable) are validated.
