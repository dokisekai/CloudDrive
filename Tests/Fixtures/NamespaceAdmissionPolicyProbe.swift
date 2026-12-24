import Foundation

@main
struct NamespaceAdmissionPolicyProbe {
    static func main() {
        let fixtureIDs = [
            "19C05077-4BB0-4968-9256-F7E703421AB5",
            "7A39038B-F6BE-4C47-81BC-EA69ECE0A1D6",
            "A439BC6B-E139-4297-8C32-EC39C3EF7394",
            "92C30583-A633-428D-936F-A90355EBAD88",
            "AEB5B690-59AA-4281-945A-08A1BC35674C",
            "46BCB1CC-1172-4614-AA74-149A39820C01",
            "5DC750DE-08CC-4E30-9413-7E1A7FEAA6F7",
            "31FCAAE9-FE8B-40AE-9C0E-9890B7D8ECFC",
            "E322CBDB-C53B-4213-964A-2881A0080185",
            "6D18D95B-F841-4D19-8985-EA9168F67055",
            "C752982D-F7E9-4E33-80D1-CC735638925A",
            "E8CA6A52-0F4A-4E71-BA5B-FD085367383F",
            "2648DD5B-779D-4E4E-859C-9BE09321AB2E"
        ]
        let otherIDs:[String?] = [nil,"","not-a-vault","CD-Live-WebDAV","00000000-0000-0000-0000-000000000000","19C05077-4BB0-4968-9256-F7E703421AB6","\(fixtureIDs[0]) ","{\(fixtureIDs[0])}"]
        let preview = CommandLine.arguments.contains("--fixture-release")
        let production = CommandLine.arguments.contains("--production-release")
        precondition(VaultTrashFeature.isProductionReleaseCompiled == production)
        let ordinary = "9AAB1B28-2B9F-4F74-AF31-32127F0401D3"
        for id in [ordinary, ordinary.lowercased()] {
            precondition(VaultTrashFeature.isEnabled(forVaultId: id, qualifiedEncryptedStorage: true) == production)
            precondition(!VaultTrashFeature.isEnabled(forVaultId: id))
            precondition(FileSlotTimelineFeature.isEnabled(forVaultId:id, qualifiedEncryptedStorage: true) == (production || CommandLine.arguments.contains("--debug-file")))
            precondition(DirectoryMoveFeature.isEnabled(forVaultId:id, qualifiedEncryptedStorage: true) == (production || CommandLine.arguments.contains("--debug-directory")))
        }
        for id in [nil, "", "not-a-vault", "00000000-0000-0000-0000-000000000000", ordinary + " "] {
            precondition(!VaultTrashFeature.isProductionEnabled(forVaultId: id, qualifiedEncryptedStorage: true))
        }
        let debugFile = CommandLine.arguments.contains("--debug-file")
        let debugDir = CommandLine.arguments.contains("--debug-directory")
        precondition(FileSlotTimelineFeature.isLiveFixtureAdmissionCompiled==preview)
        precondition(FileSlotTimelineFeature.isEnabled==debugFile)
        precondition(DirectoryMoveFeature.isEnabled==debugDir)
        precondition(Set(fixtureIDs).count==13)
        for id in fixtureIDs.flatMap({[$0,$0.lowercased()]}) {
            precondition(FileSlotTimelineFeature.isLiveFixtureVault(id))
            precondition(FileSlotTimelineFeature.isEnabled(forVaultId:id)==(preview || debugFile))
            precondition(DirectoryMoveFeature.isEnabled(forVaultId:id)==(preview || debugDir))
        }
        for id in otherIDs {
            precondition(!FileSlotTimelineFeature.isLiveFixtureVault(id))
            precondition(FileSlotTimelineFeature.isEnabled(forVaultId:id)==(debugFile && !(id ?? "").isEmpty))
            precondition(DirectoryMoveFeature.isEnabled(forVaultId:id)==(debugDir && !(id ?? "").isEmpty))
        }
        // Verify repeated same-process policy calls for two different mounted
        // vault identities: permissions cannot bleed from a previous fixture.
        for id in fixtureIDs {
            precondition(FileSlotTimelineFeature.isEnabled(forVaultId:id)==(preview || debugFile))
            precondition(FileSlotTimelineFeature.isEnabled(forVaultId:otherIDs[4])==debugFile)
            precondition(DirectoryMoveFeature.isEnabled(forVaultId:id)==(preview || debugDir))
            precondition(DirectoryMoveFeature.isEnabled(forVaultId:otherIDs[4])==debugDir)
        }
        print("NAMESPACE ADMISSION POLICY PASS preview=\(preview) debugFile=\(debugFile) debugDirectory=\(debugDir)")
    }
}
