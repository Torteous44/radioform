import Foundation
import Darwin

/// Driver control file writer.
///
/// Lines are `name|uid` (the driver splits on the LAST `|`). Names are
/// stripped of `\n`/`\r` and any `|` is replaced to keep the line structure
/// unambiguous. The file is written atomically: a unique temp file in the
/// same directory is created with O_CREAT|O_EXCL|O_NOFOLLOW at mode 0644,
/// fully written, then renamed over the destination.
enum ControlFile {
    static func sanitizeName(_ name: String) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(name.unicodeScalars.count)
        for scalar in name.unicodeScalars {
            switch scalar {
            case "\n", "\r":
                continue
            case "|":
                result.append("_")
            default:
                result.append(scalar)
            }
        }
        return String(result)
    }

    static func sanitizeUID(_ uid: String) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(uid.unicodeScalars.count)
        for scalar in uid.unicodeScalars {
            switch scalar {
            case "\n", "\r":
                continue
            case "|":
                result.append("_")
            default:
                result.append(scalar)
            }
        }
        return String(result)
    }

    static func content(for devices: [PhysicalDevice]) -> String {
        return devices.map { device in
            "\(sanitizeName(device.name))|\(sanitizeUID(device.uid))"
        }.joined(separator: "\n")
    }

    @discardableResult
    static func writeAtomic(path: String, content: String) -> Bool {
        let data = Data(content.utf8)
        let pid = getpid()

        for _ in 0..<10 {
            let nonce = UInt32.random(in: 0...UInt32.max)
            let tempPath = "\(path).tmp.\(pid).\(nonce)"

            let fd = tempPath.withCString { cPath in
                open(cPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
            }
            if fd < 0 {
                if errno == EEXIST { continue }
                print("[ControlFile] ERROR: open(\(tempPath)) failed: \(String(cString: strerror(errno)))")
                return false
            }

            var ok = true
            if fchmod(fd, 0o644) != 0 {
                ok = false
            }

            if ok {
                let written = data.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return true }
                    var offset = 0
                    let total = raw.count
                    while offset < total {
                        let n = write(fd, base.advanced(by: offset), total - offset)
                        if n < 0 {
                            if errno == EINTR { continue }
                            return false
                        }
                        offset += n
                    }
                    return true
                }
                if !written { ok = false }
            }

            if close(fd) != 0 { ok = false }

            if !ok {
                let message = String(cString: strerror(errno))
                tempPath.withCString { unlink($0) }
                print("[ControlFile] ERROR: failed writing \(tempPath): \(message)")
                return false
            }

            let renamed = tempPath.withCString { src in
                path.withCString { dst in
                    rename(src, dst)
                }
            }
            if renamed == 0 {
                return true
            }

            let message = String(cString: strerror(errno))
            tempPath.withCString { unlink($0) }
            print("[ControlFile] ERROR: rename to \(path) failed: \(message)")
            return false
        }

        print("[ControlFile] ERROR: could not create temp file for \(path)")
        return false
    }
}
