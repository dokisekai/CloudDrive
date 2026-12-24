# CloudDrive 1.2 release hardening

Follow-up to release-1.1-security-reliability-audit.md. Prior numbered findings and implementation:

1. WebDAV logical paths, canonical href mapping, exact scope and root mutation/ancestor guards. Ambiguous old queue entries are held for review after an explicit migration cutoff, not silently rewritten.
2. S3 and WebDAV redirects/origin checks; bounded response processing. Live synthetic S3 307 fixture confirmed the other origin received no upload.
3. Credential edit identity bound to configuration; endpoint/account changes require new credentials, checked before drive persistence. Failed persistence is reported and rolled back.
4. SecureEnvelope v2 randomized key protected in signed login Keychain ACL; v1 legacy read compatibility; accessed legacy credential rows use compare-and-swap re-encryption with record binding. An absent v2 key with existing marker is not silently regenerated. The independent signed sandbox ACL probe passed; lazy migration does not claim all unused rows have already migrated. Encrypted database integrity backups before install.
5. Remote mutation leases have durable owner journal and local recovery serialization. Unknown/incomplete ownership remains blocked for manual review, not blindly broken.
6. Strict S3 XML page, prefix, field and response limits; exact connection identity and path boundaries.
7. Metadata-only directory browse, exact target content proof and bounded reads. Non-native partial read uses one verified full snapshot per request. Cache presentation fixes documented separately. Long-running transfer stall/timeout bounded.
8. Vault registration/persistence and credential readiness checks; idempotent existing domain handling, never casually remove live domain.
9. Unique explicit storage read-write capability probe; checks create, stale/duplicate rejection, replace, move, cleanup. Does not run on ordinary health checks.
10. Overlapping same known namespace detection; aliases and cross-protocol overlaps cannot always be detected. Stored ambiguous WebDAV paths held rather than mutated.
11. Retry-After, origin-specific cooldown and bounded jitter; uncertain mutation outcomes distinguished from preflight errors; stale success must not clear another request's cooldown.
12. Loopback-only synthetic WebDAV capability route, strict bounded request parser and no unauthenticated legacy route.

App-defined logs converted to English, while external raw diagnostic text and filenames may retain original language. UI includes Chinese/English language preference and localized primary pages, status, progress and errors; no claim that third-party error strings are fully translated.

Verification: full reliability suite passed, six-protocol signed sandbox 303/303, WebDAV live regression 31/31, focused security boundaries and real loopback S3 cross-origin denial passed. Universal ARM64/x86_64 release app, embedded extension and native libraries verified, signed ZIP, installed 1.2 build 3. Live mounted WebDAV vault and repeated open of a known test file succeeded; preference language switch verified. Refer to release-1.2-finder-revision.md and finder-sync-state-root-cause-design.md for exact scope, result, backup/rollback and remaining design risks.
