import Foundation
import CloudDriveContracts
import CloudDriveSupport
import Network

extension LocalWebDAVServer {
    private var maxHeader: Int { 64 * 1024 }
    private var maxBody: Int { 64 * 1024 * 1024 } // test-only bridge, bounded in memory
    func handleConnection(_ connection: NWConnection) {
        connection.start(queue: serverQueue)
        readRequest(connection: connection, accumulated: Data())
    }
    private func invalid(_ c:NWConnection, status:String="400 Bad Request") {
        sendResponse(connection:c,status:status,headers:["Content-Length":"0"],body:nil)
    }
    func readRequest(connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength:1,maximumLength:65536) { [weak self] content, _, complete, error in
            guard let self else { connection.cancel();return }
            var data=accumulated; if let content { data.append(content) }
            guard error == nil else { connection.cancel();return }
            if let end=data.range(of:Data("\r\n\r\n".utf8)) {
                guard end.lowerBound <= maxHeader, let header=String(data:data[..<end.lowerBound],encoding:.utf8),
                      let headers=parseHeaders(header), headers["transfer-encoding"] == nil else { invalid(connection);return }
                let length: Int
                if let value=headers["content-length"] {
                    guard let parsed=Int(value),parsed>=0 else { invalid(connection);return };length=parsed
                } else { length=0 }
                guard length <= maxBody else { invalid(connection,status:"413 Payload Too Large");return }
                let body=Data(data[end.upperBound...])
                guard body.count <= length else { invalid(connection);return }
                if body.count == length { processRequest(headerStr:header,headers:headers,body:body,connection:connection);return }
                if complete { invalid(connection);return }
                readRemainingBody(connection:connection,headerStr:header,body:body,targetLength:length)
            } else {
                guard data.count<=maxHeader, !complete else { invalid(connection);return }
                readRequest(connection:connection,accumulated:data)
            }
        }
    }
    func readRemainingBody(connection: NWConnection, headerStr: String, body: Data, targetLength: Int) {
        connection.receive(minimumIncompleteLength:1,maximumLength:65536) { [weak self] content,_,complete,error in
            guard let self else { connection.cancel();return }
            guard error == nil else { connection.cancel();return }
            var updated=body;if let content {updated.append(content)}
            guard updated.count<=targetLength else {invalid(connection);return}
            if updated.count==targetLength {
                guard let headers=parseHeaders(headerStr) else {invalid(connection);return}
                processRequest(headerStr:headerStr,headers:headers,body:updated,connection:connection)
            } else if complete {invalid(connection)}
            else {readRemainingBody(connection:connection,headerStr:headerStr,body:updated,targetLength:targetLength)}
        }
    }
    func parseHeaders(_ text:String)->[String:String]? {
        var headers=[String:String]()
        for line in text.components(separatedBy:"\r\n").dropFirst() {
            let parts=line.split(separator:":",maxSplits:1,omittingEmptySubsequences:false).map{$0.trimmingCharacters(in:.whitespaces)}
            guard parts.count==2,!parts[0].isEmpty else{return nil}
            let key=parts[0].lowercased()
            guard headers[key]==nil else{return nil}
            headers[key]=parts[1]
        }
        return headers
    }
}
