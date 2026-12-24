import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveVaultFormat
import CloudDriveCrypto

/// Identical multi-file, nested directory and encrypted content contract for every backend.
func runStandardProtocolDeepProbe(name: String, client: any StorageClient, peer: any StorageClient, localRoot: URL, remoteRoot: String) async -> Int {
    var failures = 0
    func check(_ label: String, _ action: () async throws -> Bool) async {
        do {
            if try await action() { print("PROTOCOL PASS \(name) \(label)") }
            else { failures += 1; print("PROTOCOL FAIL \(name) \(label)") }
        } catch {
            failures += 1
            print("PROTOCOL FAIL \(name) \(label) status=\((error as? StorageError)?.statusCode ?? 0) detail=\(error.localizedDescription)")
        }
    }
    let root = remoteRoot + "/tree"
    let names = ["中文 空格.txt","a # percent%.bin","folder/子目录/图像.bin","folder/子目录/empty.txt","folder/第二份.txt","other/large.dat"]
    var payloads: [(String, URL, Data)] = []
    for (i,path) in names.enumerated() {
        let bytes = i == 3 ? Data() : Data((0..<(i == 5 ? 1_100_013 : 64+i*127)).map { UInt8(($0+i)%251) })
        let local = localRoot.appendingPathComponent("deep-\(name)-\(i)")
        do { try bytes.write(to: local); payloads.append((path,local,bytes)) }
        catch { failures += 1; print("PROTOCOL FAIL \(name) prepare local fixtures"); return failures }
    }
    let folders = ["/folder","/folder/子目录","/other","/空目录"]
    await check("nested mkdir and empty folder listing") {
        try await client.createDirectory(path: root)
        for folder in folders { try await client.createDirectory(path: root + folder) }
        return try await peer.listDirectory(path: root + "/空目录").isEmpty
    }
    await check("six files two independent clients upload") {
        // Independent network sessions, sequential pairs in each session, two
        // writers can operate at once without conflating paths or revisions.
        let result = await withTaskGroup(of: Bool.self) { group in
            for (i, writer) in [client, peer].enumerated() {
                group.addTask {
                    do {
                        for (index, item) in payloads.enumerated() where index % 2 == i {
                            guard try await writer.uploadFile(localURL: item.1, to: root + "/" + item.0, mode: .createIfAbsent, progress: {_ in}) != nil else { return false }
                        }
                        return true
                    } catch { print("PROTOCOL DETAIL \(name) batch upload \(error.localizedDescription)"); return false }
                }
            }
            var ok = true
            for await value in group { ok = ok && value }
            return ok
        }
        return result
    }
    await check("multi folder listing exact names sizes and revisions") {
        let top = Set(try await peer.listDirectory(path: root).map(\.displayName))
        guard top == Set(["中文 空格.txt","a # percent%.bin","folder","other","空目录"]) else { return false }
        let nested = try await peer.listDirectory(path: root + "/folder/子目录")
        guard Set(nested.map(\.displayName)) == Set(["图像.bin","empty.txt"]) else { return false }
        for item in payloads {
            guard let resource = try await peer.currentResource(path: root + "/" + item.0), !resource.isDirectory,
                  resource.contentLength == item.2.count, let tag = resource.etag,
                  (try? StorageContentVerification.mutationETag(tag, required: true)) != nil else { return false }
        }
        return true
    }
    await check("all six independent downloads exact including zero-size and >1MB") {
        for (index,item) in payloads.enumerated() {
            let out = localRoot.appendingPathComponent("deep-out-\(name)-\(index)")
            guard let probe = try await peer.remoteFileProbe(path: root + "/" + item.0), let etag = probe.etag,
                  try await peer.downloadFile(path: root + "/" + item.0, to: out, expectedETag: etag, maximumBytes: probe.size, progress: {_ in}) == etag,
                  try Data(contentsOf: out) == item.2 else { return false }
        }
        return true
    }
    await check("middle and tail range exact across large object") {
        let item = payloads[5]
        guard let tag = try await peer.remoteFileProbe(path: root + "/" + item.0)?.etag else { return false }
        let a = try await peer.downloadRange(path: root + "/" + item.0, range: 65533...65560, expectedETag: tag)
        let b = try await peer.downloadRange(path: root + "/" + item.0, range: Int64(item.2.count-19)...Int64(item.2.count-1), expectedETag: tag)
        return a == item.2.subdata(in: 65533..<65561) && b == item.2.suffix(19)
    }
    await check("missing exact object returns absent, failed read preserves destination") {
        let missing = root + "/folder/缺失.dat"
        guard try await !peer.exists(path: missing), try await peer.currentResource(path: missing) == nil else { return false }
        let out = localRoot.appendingPathComponent("deep-missing-\(name)")
        try Data("untouched".utf8).write(to: out)
        do { try await peer.downloadFile(path: missing, to: out, progress: {_ in}); return false }
        catch { return try Data(contentsOf: out) == Data("untouched".utf8) }
    }
    await check("negative content proof") {
        try await peer.verifyUploadedContent(localURL: payloads[1].1, remotePath: root + "/" + payloads[0].0) == nil
    }
    let copied = remoteRoot + "/copied-tree"
    await check("whole nested directory copy and all six exact reads") {
        _ = try await client.copy(from: root, to: copied, expectedETag: nil)
        for (index,item) in payloads.enumerated() {
            let out = localRoot.appendingPathComponent("deep-copy-\(name)-\(index)")
            try await peer.downloadFile(path: copied + "/" + item.0, to: out, progress: {_ in})
            guard try Data(contentsOf: out) == item.2 else { return false }
        }
        return try await peer.listDirectory(path: copied + "/空目录").isEmpty
    }
    await check("duplicate whole directory copy blocked") {
        do { _ = try await peer.copy(from: root, to: copied, expectedETag: nil); return false }
        catch { return (error as? StorageError)?.statusCode == 412 }
    }
    let moved = remoteRoot + "/moved-tree"
    await check("whole directory move all content remains intact") {
        _ = try await client.moveWithRevision(from: copied, to: moved, expectedETag: nil)
        guard try await !peer.exists(path: copied), try await peer.exists(path: moved) else { return false }
        for (index,item) in payloads.enumerated() {
            let out = localRoot.appendingPathComponent("deep-move-\(name)-\(index)")
            try await peer.downloadFile(path: moved + "/" + item.0, to: out, progress: {_ in})
            guard try Data(contentsOf: out) == item.2 else { return false }
        }
        return true
    }
    await check("whole multi-level directory delete, other tree preserved") {
        try await client.delete(path: moved, expectedETag: nil)
        guard try await !peer.exists(path: moved) else { return false }
        return try await peer.exists(path: root + "/" + payloads[0].0)
    }
    if ["FTP", "FTPS"].contains(name) {
        await check("ambiguous 550: deleted directory yields proved absence, denied existing directory does not") {
            do {
                _ = try await peer.listDirectoryPhysicalMetadata(path: moved)
                return false
            } catch StorageError.notFound { }
            let denied = remoteRoot + "/cd-reject-list-fixture"
            // MKD can commit but its post-create CWD verification is denied.
            // Independently prove the directory exists before the negative test.
            do { try await client.createDirectory(path: denied) }
            catch let error as StorageError { guard error.statusCode == 550 else { throw error } }
            guard try await peer.currentResource(path: denied)?.isDirectory == true else { return false }
            do { _ = try await peer.listDirectoryPhysicalMetadata(path: denied); return false }
            catch let error as StorageError {
                guard error.statusCode == 550 else { return false }
            }
            return try await peer.currentResource(path: denied)?.isDirectory == true
        }
    }
    await check("multi-file individual conditional deletes and parent cleanup") {
        for item in payloads {
            let remote = root + "/" + item.0
            guard let tag = try await peer.remoteFileProbe(path: remote)?.etag else { return false }
            try await client.delete(path: remote, expectedETag: tag)
            guard try await !peer.exists(path: remote) else { return false }
        }
        for folder in folders.reversed() { try await client.delete(path: root + folder, expectedETag: nil) }
        try await client.delete(path: root, expectedETag: nil)
        return try await !peer.exists(path: root)
    }

    // Multi-level encrypted content through independent format and transport instances.
    do {
        let key = try VFSEncryption().generateMasterKey().0
        let vault = remoteRoot + "/deep-vault"
        let writer = CryptomatorFormat(masterkey: key, storageClient: client, basePath: vault)
        let reader = CryptomatorFormat(masterkey: key, storageClient: peer, basePath: vault)
        var dir: VirtualFileItem?, child: VirtualFileItem?
        let encryptedNames = ["照片 中文.jpg","a # percent%.txt","零字节","长文件-" + String(repeating: "中文", count: 70) + ".bin"]
        await check("encrypted nested directory creation") {
            try await client.createDirectory(path: vault)
            try await client.createDirectory(path: vault + "/d")
            try await client.createDirectory(path: writer.getDirPath(dirId: Data()))
            dir = try await writer.createDirectory(name: "一级目录", parentDirId: Data())
            guard let dir else { return false }
            child = try await writer.createDirectory(name: "二级目录", parentDirId: writer.dirIdData(from: dir.id))
            let roots = try await reader.listDirectory(dirId: Data())
            let nested = try await reader.listDirectory(dirId: writer.dirIdData(from: dir.id))
            return roots.contains {$0.name == "一级目录" && $0.isDirectory} && nested.contains {$0.name == "二级目录" && $0.isDirectory}
        }
        await check("encrypted multi-file upload incl zero-length and shortened name") {
            guard let child else { return false }
            let parent = writer.dirIdData(from: child.id)
            for (index, encryptedName) in encryptedNames.enumerated() {
                let payload = payloads[index == 2 ? 3 : index == 3 ? 5 : index]
                _ = try await writer.uploadFile(localURL: payload.1, name: encryptedName, parentDirId: parent, mode: .createIfAbsent)
            }
            let entries = try await reader.listDirectory(dirId: parent)
            return Set(entries.map(\.name)) == Set(encryptedNames)
        }
        await check("encrypted multi-file independent decrypt and ciphertext check") {
            guard let child else { return false }
            let parent = writer.dirIdData(from: child.id)
            let entries = try await reader.listDirectory(dirId: parent)
            for (i, encryptedName) in encryptedNames.enumerated() {
                let payload = payloads[i == 2 ? 3 : i == 3 ? 5 : i]
                guard let entry = entries.first(where: {$0.name == encryptedName}), let remote = entry.remotePath else { return false }
                let out = localRoot.appendingPathComponent("deep-decrypted-\(name)-\(i)")
                _ = try await reader.downloadFile(remotePath: remote, to: out)
                guard try Data(contentsOf: out) == payload.2 else { return false }
            }
            return true
        }
        await check("phased ordinary/shortened file migration across independent clients") {
            guard let dir,let child,client.supportsManagedFileMovePhases else { return false }
            let shortA="move-short-a.bin",shortB="move-short-b.bin"
            let longA="move-"+String(repeating:"甲",count:76)+".bin"
            let longB="move-"+String(repeating:"乙",count:76)+".bin"
            // Four layout combinations, cross-directory name encryption, small
            // and >1MB ciphertext. Each source and destination is verified by
            // a distinct authenticated transport session.
            let cases=[(shortA,shortB,child.id,dir.id),(shortA,longA,child.id,dir.id),
                (longA,shortB,child.id,dir.id),(longA,longB,child.id,dir.id)]
            for (i,test) in cases.enumerated() {
                let (old,new,from,to)=test,payload=payloads[i==3 ? 5 : 0]
                let uploaded=try await writer.uploadFile(localURL:payload.1,name:old,parentDirId:writer.dirIdData(from:from),mode:.createIfAbsent)
                guard let path=uploaded.remotePath,let tag=try await peer.remoteFileProbe(path:path)?.etag else{return false}
                let operationId=UUID().uuidString
                let retainedURL=try CryptomatorFormat.prepareManagedMoveCiphertextDirectory(
                    root:localRoot.appendingPathComponent("managed-payloads-\(name)",isDirectory:true),operationId:operationId)
                let proof=try await writer.captureManagedFileMoveProof(oldName:old,oldParentId:from,
                    expectedSourcePath:path,expectedSourceETag:tag,newName:new,newParentId:to,retainedCiphertextURL:retainedURL)
                guard let retained=proof.retainedCiphertextSnapshot,try writer.verifyManagedMoveCiphertextSnapshot(retained) else{return false}
                let plan=try writer.makeManagedFileMovePlan(operationId:operationId,proof:proof)
                let receipt=try await writer.reserveManagedFileMovePlan(plan)
                // Verify marker from the second client, and reject a second
                // operation trying to claim the same source.
                let secondId=UUID().uuidString
                // Reusing another operation's retained witness is itself
                // rejected. Build a genuinely independent pinned witness to
                // test the remote competing-plan exclusion next.
                var wrongOwnerRejected=false
                do{_=try reader.makeManagedFileMovePlan(operationId:secondId,proof:proof)}catch{wrongOwnerRejected=true}
                guard wrongOwnerRejected else{return false}
                let secondURL=try CryptomatorFormat.prepareManagedMoveCiphertextDirectory(
                    root:localRoot.appendingPathComponent("managed-payloads-\(name)",isDirectory:true),operationId:secondId)
                let secondProof=try await reader.captureManagedFileMoveProof(oldName:old,oldParentId:from,
                    expectedSourcePath:path,expectedSourceETag:tag,newName:new,newParentId:to,retainedCiphertextURL:secondURL)
                guard let secondRetained=secondProof.retainedCiphertextSnapshot,
                      secondRetained.path != retained.path,secondRetained.sha256==retained.sha256,
                      try reader.verifyManagedMoveCiphertextSnapshot(secondRetained) else{return false}
                let secondPlan=try reader.makeManagedFileMovePlan(operationId:secondId,proof:secondProof)
                var rejected=false
                do{_=try await reader.reserveManagedFileMovePlan(secondPlan)}catch{rejected=true}
                guard rejected else{return false}
                // Competing candidate was never accepted; its independent
                // local snapshot can be released, not the original one.
                try reader.releaseManagedMoveCiphertextSnapshot(secondRetained)
                try await writer.reserveManagedMoveTargetWrapper(receipt)
                let nameTag=try await writer.publishManagedMoveTargetName(receipt)
                let contentTag=try await writer.publishManagedMoveTargetContent(receipt,targetNameETag:nameTag)
                guard try await peer.exists(path:path),
                      try await reader.verifyManagedMoveTarget(receipt,targetNameETag:nameTag,targetContentETag:contentTag) else{return false}
                try await writer.deleteManagedMoveSourceContents(receipt,targetNameETag:nameTag,targetContentETag:contentTag)
                try await writer.cleanupManagedMoveSource(receipt,allowSidecarDelete:true)
                try await writer.finishManagedMovePlan(receipt,targetNameETag:nameTag,targetContentETag:contentTag)
                guard try writer.verifyManagedMoveCiphertextSnapshot(retained) else{return false}
                try writer.releaseManagedMoveCiphertextSnapshot(retained)
                guard !FileManager.default.fileExists(atPath:retained.path) else{return false}
                let destination=proof.target.contentPath
                guard try await peer.currentResource(path:path)==nil,
                      try await reader.listDirectory(dirId:reader.dirIdData(from:from)).allSatisfy({$0.name != old}),
                      try await reader.listDirectory(dirId:reader.dirIdData(from:to)).contains(where:{$0.name==new}) else{return false}
                if let wrapper=proof.source.wrapperPath, try await peer.currentResource(path:wrapper) != nil{return false}
                let out=localRoot.appendingPathComponent("deep-managed-move-\(name)-\(i)")
                _=try await reader.downloadFile(remotePath:destination,to:out)
                guard try Data(contentsOf:out)==payload.2 else{return false}
                try await writer.deleteItem(remotePath:destination,dirIdData:nil,expectedETag:contentTag)
                guard try await peer.currentResource(path:destination)==nil else{return false}
            }
            return true
        }
        await check("encrypted individual file deletion incl shortened names") {
            guard let child else { return false }
            let parent = writer.dirIdData(from: child.id)
            let entries = try await reader.listDirectory(dirId: parent)
            // Leave one file for the subsequent populated-directory deletion.
            for item in entries where item.name != encryptedNames[0] {
                guard let remote = item.remotePath, let revision = try await peer.remoteFileProbe(path: remote)?.etag else { return false }
                try await writer.deleteItem(remotePath: remote, dirIdData: nil, expectedETag: revision)
                guard try await !peer.exists(path: remote) else { return false }
            }
            return try await reader.listDirectory(dirId: parent).map(\.name) == [encryptedNames[0]]
        }
        await check("encrypted populated nested directory deletion independent read") {
            guard let dir, let child, let childRemote = child.remotePath, let dirRemote = dir.remotePath else { return false }
            try await writer.deleteItem(remotePath: childRemote, dirIdData: writer.dirIdData(from: child.id))
            guard try await reader.listDirectory(dirId: writer.dirIdData(from: dir.id)).isEmpty else { return false }
            try await writer.deleteItem(remotePath: dirRemote, dirIdData: writer.dirIdData(from: dir.id))
            return try await reader.listDirectory(dirId: Data()).isEmpty
        }
    } catch { failures += 1; print("PROTOCOL FAIL \(name) encrypted test setup \(error.localizedDescription)") }
    return failures
}
