#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
suites=VaultSmoke,CryptoSecureTemp,PasswordErrorMapping,VaultLockUnlock,CryptomatorInterop,CryptomatorLongNameDeflatePadding,CryptomatorLegacyPaddingCleanup,VaultDirectoryStructure,CryptomatorRandomAccess,ManagedDirectoryCreationFormat,EncryptedUploadPipeline,RemoteDownloadResume,FetchProgress,FileOpenSyncStatus,CacheAndRulesSmoke
case "${1:-}" in
 --dry-run) printf 'scripts/test.sh --suite %s\n' "$suites"; exit 0;;
 "") ;;
 *) echo 'Usage: test-cryptolib-upgrade.sh [--dry-run]' >&2; exit 2;;
esac
exec bash scripts/test.sh --suite "$suites"
