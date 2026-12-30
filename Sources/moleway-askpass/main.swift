import Foundation
import Darwin

/// askpass 与本地服务端之间的 JSON 请求/响应协议。
struct AskpassRequest: Codable {
    let token: String
    let prompt: String
}

struct AskpassResponse: Codable {
    let approved: Bool
    let response: String
}

/// 只输出通用错误，绝不把 prompt/凭据内容写入日志。
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func writeAll(fd: Int32, data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return true }
        var offset = 0
        while offset < raw.count {
            let n = write(fd, base + offset, raw.count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}

let environment = ProcessInfo.processInfo.environment
guard let socketPath = environment["MOLEWAY_ASKPASS_SOCKET"],
      !socketPath.isEmpty,
      let token = environment["MOLEWAY_ASKPASS_TOKEN"],
      !token.isEmpty else {
    fail("moleway-askpass: missing socket environment")
}

let prompt = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""

let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else {
    fail("moleway-askpass: unable to create socket")
}
defer { close(fd) }

var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(socketPath.utf8CString)
let maxPathLength = MemoryLayout.size(ofValue: address.sun_path)
guard pathBytes.count <= maxPathLength else {
    fail("moleway-askpass: socket path too long")
}
withUnsafeMutablePointer(to: &address.sun_path) { pointer in
    pointer.withMemoryRebound(to: CChar.self, capacity: maxPathLength) { destination in
        for (index, byte) in pathBytes.enumerated() {
            destination[index] = byte
        }
    }
}
address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

let connectResult = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddress in
        connect(fd, sockAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connectResult == 0 else {
    fail("moleway-askpass: unable to connect")
}

let request = AskpassRequest(token: token, prompt: prompt)
guard var payload = try? JSONEncoder().encode(request) else {
    fail("moleway-askpass: unable to encode request")
}
payload.append(0x0A)
guard writeAll(fd: fd, data: payload) else {
    fail("moleway-askpass: unable to send request")
}
_ = shutdown(fd, SHUT_WR)

var responseData = Data()
var buffer = [UInt8](repeating: 0, count: 4096)
while true {
    let n = buffer.withUnsafeMutableBytes { raw -> Int in
        read(fd, raw.baseAddress, raw.count)
    }
    if n > 0 {
        responseData.append(buffer, count: n)
        if buffer[0..<n].contains(0x0A) { break }
    } else if n < 0 && errno == EINTR {
        continue
    } else {
        break
    }
}

guard let response = try? JSONDecoder().decode(AskpassResponse.self, from: responseData) else {
    fail("moleway-askpass: invalid response")
}
if response.approved {
    FileHandle.standardOutput.write(Data((response.response + "\n").utf8))
    exit(0)
} else {
    exit(1)
}
