import Foundation
import CloudDriveContracts

/// Parse structured S3 ListObjectsV2 XML rather than guessing from tag substrings.
/// Invalid records, wrong prefix, repeated keys, and partial snapshots fail closed.
private final class S3ListXML: NSObject, XMLParserDelegate {
    var stack: [String] = []
    var fields: [String: String] = [:]
    var entries: [(String, [String:String])] = []
    var current: [String:String]?
    var text = ""
    var sawRoot = false
    var invalid = false
    func parser(_ p: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String:String]) {
        guard stack.count < 32, namespaceURI == nil || namespaceURI == "" || namespaceURI == "http://s3.amazonaws.com/doc/2006-03-01/" else { invalid = true; p.abortParsing(); return }
        stack.append(name); text = ""
        if stack.count == 1 {
            guard name == "ListBucketResult" else { invalid=true;p.abortParsing();return }
            sawRoot=true
        } else if stack.count == 2 && (name == "Contents" || name == "CommonPrefixes") {
            current = [:]
        }
    }
    func parser(_ p: XMLParser, foundCharacters value: String) {
        guard text.utf8.count + value.utf8.count <= 1_048_576 else { invalid=true;p.abortParsing();return }
        text += value
    }
    func parser(_ p: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if stack.count == 3, let kind=stack.dropLast().last, kind == "Contents" || kind == "CommonPrefixes" {
            let keys = ["Key","Size","ETag","LastModified","Prefix"]
            if keys.contains(name) {
                guard current?[name] == nil else { invalid=true;p.abortParsing();return }
                current?[name] = text
            }
        }
        if stack.count == 2 {
            if name == "Contents" || name == "CommonPrefixes" {
                guard let current, entries.count < 10000 else { invalid=true;p.abortParsing();return }
                entries.append((name,current));self.current=nil
            } else if ["IsTruncated","NextContinuationToken","Prefix"].contains(name) {
                guard fields[name] == nil else { invalid=true;p.abortParsing();return }
                fields[name] = text
            }
        }
        _=stack.popLast();text=""
    }
}

extension S3StorageClient {
    struct ParsedS3Page {
        var resources: [StorageResource]
        var isTruncated: Bool
        var nextContinuationToken: String?
        var selfMarker: Bool
    }
    func parseS3Page(xmlData: Data, prefix: String) throws -> ParsedS3Page {
        try WebDAVXMLSafety.validate(xmlData)
        let parser = XMLParser(data: xmlData), state = S3ListXML()
        parser.shouldProcessNamespaces=true;parser.shouldResolveExternalEntities=false;parser.delegate=state
        guard parser.parse(), state.sawRoot, !state.invalid,
              let flag=state.fields["IsTruncated"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              ["true","false"].contains(flag),
              state.fields["Prefix"].map({$0 == prefix}) ?? true else { throw StorageError.invalidOperation }
        let token=state.fields["NextContinuationToken"]
        guard flag == "false" ? (token == nil || token == "") : (token?.isEmpty == false) else { throw StorageError.invalidOperation }
        let root=config.rootPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var results=[StorageResource](), seen=Set<String>(), marker=false
        for (kind, fields) in state.entries {
            let directory=kind == "CommonPrefixes"
            guard let key=fields[directory ? "Prefix" : "Key"], !key.isEmpty,
                  key.hasPrefix(prefix), !key.hasPrefix("/"), !key.contains("\\"), !key.unicodeScalars.contains(where:{$0.value < 32 || $0.value == 127}) else { throw StorageError.invalidOperation }
            let size: Int64
            if directory { size=0 }
            else {
                guard let raw=fields["Size"], let value=Int64(raw), value>=0 else { throw StorageError.invalidOperation }
                size=value
            }
            if key == prefix {
                guard !directory, key.hasSuffix("/"), size == 0, !marker else { throw StorageError.invalidOperation }
                marker=true;continue
            }
            var relative=String(key.dropFirst(prefix.count))
            if directory || key.hasSuffix("/") {
                guard relative.hasSuffix("/") else { throw StorageError.invalidOperation }
                relative.removeLast()
                if !directory { // directory markers may coexist with CommonPrefixes
                    guard size == 0, !relative.isEmpty, !relative.contains("/") else { throw StorageError.invalidOperation }
                    continue
                }
            }
            guard !relative.isEmpty, relative != ".", relative != "..", !relative.contains("/") else { throw StorageError.invalidOperation }
            let logical: String
            let canonical=prefix+relative
            if root.isEmpty { logical="/"+canonical }
            else {
                guard canonical.hasPrefix(root+"/") else { throw StorageError.invalidOperation }
                logical="/"+String(canonical.dropFirst(root.count+1))
            }
            guard seen.insert(logical).inserted else { throw StorageError.invalidOperation }
            let date=fields["LastModified"].flatMap{ISO8601DateFormatter().date(from:$0)}
            results.append(StorageResource(path:logical,displayName:relative,isDirectory:directory,contentLength:size,lastModified:date,etag:fields["ETag"]))
        }
        return ParsedS3Page(resources:results,isTruncated:flag=="true",nextContinuationToken:token,selfMarker:marker)
    }
    public func parseS3ListObjectsV2Page(xmlData: Data, prefix: String) throws -> (resources: [StorageResource], isTruncated: Bool, nextContinuationToken: String?) {
        let p=try parseS3Page(xmlData:xmlData,prefix:prefix)
        return (p.resources,p.isTruncated,p.nextContinuationToken)
    }
}
