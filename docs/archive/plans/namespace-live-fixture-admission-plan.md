# Build 31 fixture-only namespace admission

Status: proposed, not active in production. No installation authorization
implied by this design.

- Keep the test runner's existing opt-in environment switches only for its
  testing entry points; require DEBUG + CloudDriveTestsRunner in test helpers.
- All product admissions use `isEnabled(forVaultId:)`; nil, malformed UUID,
  and identifiers outside the exact allowlist return false.
- Build 31 defines `CLOUDDRIVE_LIVE_FIXTURE_ADMISSION` for every product target
  compiling the Contracts module. The five independently verified fixture
  UUIDs are compiled constants in that module. No vault name, runtime
  environment override, writable defaults, display labels or wildcard grants
  fixture admission. Require exactly five distinct canonical UUIDs. A build
  without this explicit condition grants none.
- File-slot and directory-move admissions share the exact same fixture set;
  test runner may still exercise independent switches. No startup mutation
  or recovery changes for other vaults. Recovery of already accepted journal
  operations never asks the admission gate.
- Existing product callsites: EncryptedVFSProvider (provider vaultId),
  VirtualFileSystem+Operations (current vaultId + exact active provider),
  FileProvider+ReparentItem/ModifyItem/AcceptCreatedFile (currentVaultIdentifier
  after unlock), ContentView (verified selected vault.id), and
  SyncService+FileMoveAcceptance/FileDeleteAcceptance/DirectoryCreateAcceptance/
  DirectoryMoveAcceptance/DirectoryDeleteAcceptance (service vaultId, with
  activeVFS identity proven where admission accesses it). Replace all product
  uses of process-wide isEnabled. Test runners keep their process-only query.
- Confirm signed host app and signed extension both contain the same compiled
  policy. Record exact UUID set and build hash privately in the acceptance
  evidence. Test exact five UUIDs, case canonicalization, nil, malformed and
  random unrelated UUID, plus DEBUG runner opt-in / no opt-in. No runtime
  environment toggles may grant release admission.
- Build 31 runs the five actual isolated fixture libraries only. After
  successful full gates and explicit rollout decision, build 32 can choose
  default-on under a distinct build policy; rerun all gates using that exact
  build. Until then all real user vaults remain on old admission behavior.

## Implemented verification

The build-time manifest switch is `CLOUDDRIVE_BUILD_LIVE_FIXTURE_ADMISSION=1`.
It adds a Release-only Swift define to the Contracts package target, shared
by both the host and File Provider. Use a fresh DerivedData directory for the
isolated signed build and check the Contracts Swift compile invocation actually
contains `-D CLOUDDRIVE_LIVE_FIXTURE_ADMISSION`. Do not bake the environment
switch into normal build/package scripts. For ordinary builds omit it.

Run `./scripts/test-namespace-admission-policy.sh` for standalone optimized
normal/fixture Release policy probes and DEBUG test-runner combinations; it
also verifies the two Package.swift manifest configurations. The probe runs
real compiled Swift code, including intentionally polluted runtime environment,
alternating fixture and unrelated vault identities, nil/invalid names/UUIDs,
and strict canonical UUID membership. It does not access any vault data or
start the app.

The File Provider mutation gate now uses the mounted VFS identity matched to
its own domain and current provider before selecting either route. The app's
file browser already requires matching current VFS + provider. Sync mutation
acceptance independently verifies vault identity. Recovery and durable replay
do not consult the new admission gate. A wrong-vault provider regression is
included in the actual namespace fixture.
