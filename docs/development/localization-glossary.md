# CloudDrive localization terminology and security review

Use language-specific native macOS terminology, not word-for-word substitution. Every new locale needs a consistent glossary, contextual review, exact format-argument checks, real application/Finder checks, and explicit security-copy review. Raw server errors, original file names, storage protocol names, operation identifiers, hashes and vault format file names must not be rewritten.

| English concept | Simplified Chinese baseline | Meaning / translation constraints |
|---|---|---|
| Vault | 保险库 / 加密库 | A Cryptomator-compatible encrypted vault; distinguish from a storage provider |
| Plaintext direct mapping | 明文直连 | Unencrypted direct remote mapping, not an encrypted vault |
| Master password | 主密码 | Unlocks vault; distinguish from remote account password |
| Masterkey / recovery key | 主密钥 / 恢复密钥 | Cryptographic material, not ordinary login credential |
| Mount / unmount | 挂载 / 卸载 | Mounting a Finder File Provider domain; unmount does not delete remote data |
| Sync / pending upload | 同步 / 等待上传 | A queued or in-flight operation is not yet verified as committed |
| Keep Downloaded / Remove Download | 保留下载 / 移除下载 | macOS materialization/eviction only; removal of download must never imply remote deletion |
| Move to Trash / Delete Permanently | 移到废纸篓 / 永久删除 | Use the platform's localized term; clearly distinguish recoverable vs irreversible storage behavior |
| Remote revision / proof required | 远端版本 / 结果待核验 | Unknown network outcome is not success, do not imply deletion or upload was reissued |
| Credential / authorization | 凭据 / 授权 | Differentiate login authentication from access rights and encryption |
| Conflict copy / restore | 冲突副本 / 恢复 | Existing objects and pending newer generations remain distinct |
| Read-only / source / destination | 只读 / 源 / 目标 | Do not imply writes are allowed when transfer protection is active |

For variants, use official Apple system terms where available (e.g. Finder Trash/Bin, Keep Downloaded). Locale-specific terminology can differ but must be stable across all app and Finder views. Do not translate literal data, acronyms, HTTP/SQLite/SHA identifiers, URLs, protocol options or printf placeholders. Keep warning action verbs and consequence conditions explicit. Review sensitive strings in their source view, not just as individual dictionary values.

Quality gates: key coverage, nonempty resources, positional format parity, CLDR cardinal categories, no untranslated placeholders represented as release-ready; screenshot/actual native UI review at typical and smallest window sizes, including right-to-left and long labels. AI contextual review is not native human review. Record both separately; a localized string being syntactically valid is not sufficient to publish it.
