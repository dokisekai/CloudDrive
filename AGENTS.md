# CloudDrive contributor guidance

- Work on a separate branch; preserve the Cryptomator format and actual Finder/File Provider contracts.
- No production account credentials, OAuth tokens, private keys, local user files, or live data in commits or test fixtures.
- Use Xcode Run for iterative Mac testing. Use isolated synthetic fixtures and explicit opt-in for destructive Finder tests.
- See docs/testing/README.md and docs/development/xcode-live-development-and-finder-testing.md.
- Keep provider capability declarations truthful and do not weaken system signing/upgrade checks.
