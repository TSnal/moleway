import Foundation
import Darwin

/// 只有 flock 冲突才代表已有实例。目录、文件和权限错误需单独报告。
public final class SingleInstanceLock {
    public enum Failure: Error, Equatable {
        case inUse(pid: Int32?)
        case unavailable(String)
    }

    public let path: String
    private var fd: Int32

    public convenience init?(path: String) {
        try? self.init(acquiring: path)
    }

    public init(acquiring path: String) throws {
        self.path = path
        let directory = (path as NSString).deletingLastPathComponent
        if !directory.isEmpty {
            do {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            } catch {
                throw Failure.unavailable(error.localizedDescription)
            }
        }
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw Failure.unavailable(String(cString: strerror(errno)))
        }
        do {
            if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                guard code == EWOULDBLOCK else {
                    throw Failure.unavailable(String(cString: strerror(code)))
                }
                let owner = try? String(contentsOfFile: path, encoding: .utf8)
                throw Failure.inUse(pid: owner.flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
            }
            let pidText = "\(getpid())\n"
            let count = pidText.utf8.count
            guard ftruncate(descriptor, 0) == 0,
                  pidText.withCString({ write(descriptor, $0, count) }) == count else {
                throw Failure.unavailable(String(cString: strerror(errno)))
            }
            self.fd = descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    /// 显式释放锁（幂等）。
    public func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit {
        release()
    }
}
