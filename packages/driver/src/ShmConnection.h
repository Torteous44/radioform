// File-level plumbing between the Radioform driver and host: control-file
// parsing, shared-memory file security checks and validated mappings.
//
// Security model (the driver runs as _coreaudiod, the host as the user):
//  * The control file must be a regular file (not a symlink) that is not
//    writable by group/other. Its owner is the "host uid".
//  * Each shared-memory file must be a regular file owned by the host uid with
//    no group/other permission bits (the host grants _coreaudiod access with
//    an ACL), so other local users can neither read the audio nor tamper with
//    the ring.
//  * Headers are validated against the real file size and the ring geometry
//    is snapshotted (RFRing), so a corrupt header cannot cause out-of-bounds
//    access inside the driver.
//
// None of this is realtime code; it runs on the driver's monitor thread or in
// StartIO/StopIO.

#pragma once

#include "../include/RFSharedAudio.h"

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstring>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace rf {

inline std::string SanitizeUID(const std::string& uid) {
    std::string safe = uid;
    for (char& c : safe) {
        if (c == ':' || c == '/' || c == ' ') c = '_';
    }
    return safe;
}

inline std::string SharedMemoryPathForUID(const std::string& dir_prefix, const std::string& uid) {
    return dir_prefix + SanitizeUID(uid);
}

// Returns nullptr if the stat result describes an acceptable file, otherwise
// a short reason. `require_private` = no group/other permission bits at all
// (shared memory); otherwise only group/other WRITE is forbidden (control
// file, which may be world-readable).
inline const char* CheckFileSecurity(const struct stat& st, bool check_owner, uid_t expected_uid,
                                     bool require_private) {
    if (S_ISLNK(st.st_mode)) return "is a symlink";
    if (!S_ISREG(st.st_mode)) return "not a regular file";
    if (check_owner && st.st_uid != expected_uid) return "unexpected owner";
    if (require_private) {
        if (st.st_mode & (S_IRWXG | S_IRWXO)) return "group/other permissions set";
    } else {
        if (st.st_mode & (S_IWGRP | S_IWOTH)) return "group/other writable";
    }
    return nullptr;
}

struct ControlEntry {
    std::string name;
    std::string uid;
};

// Parses "name|uid" lines. The UID is everything after the LAST '|' so
// device names containing '|' still work. Empty / malformed lines and CR
// characters are ignored.
inline std::vector<ControlEntry> ParseControlLines(std::istream& in) {
    std::vector<ControlEntry> out;
    std::string line;
    while (std::getline(in, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        const size_t sep = line.rfind('|');
        if (sep == std::string::npos || sep == 0 || sep + 1 >= line.size()) continue;
        out.push_back({line.substr(0, sep), line.substr(sep + 1)});
    }
    return out;
}

struct ControlFile {
    bool ok = false;
    uid_t owner = 0;
    std::string error;
    std::map<std::string, std::string> devices;  // uid -> name
};

inline ControlFile ReadControlFile(const std::string& path) {
    ControlFile result;
    const int fd = open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        result.error = std::string("open: ") + std::strerror(errno);
        return result;
    }
    struct stat st {};
    if (fstat(fd, &st) != 0) {
        result.error = std::string("fstat: ") + std::strerror(errno);
        close(fd);
        return result;
    }
    if (const char* why = CheckFileSecurity(st, false, 0, false)) {
        result.error = why;
        close(fd);
        return result;
    }
    if (st.st_size > 1024 * 1024) {
        result.error = "too large";
        close(fd);
        return result;
    }
    std::string content(static_cast<size_t>(st.st_size), '\0');
    ssize_t total = 0;
    while (total < st.st_size) {
        const ssize_t r = read(fd, &content[static_cast<size_t>(total)], static_cast<size_t>(st.st_size - total));
        if (r <= 0) break;
        total += r;
    }
    close(fd);
    content.resize(static_cast<size_t>(total));
    std::istringstream in(content);
    for (auto& e : ParseControlLines(in)) {
        result.devices[e.uid] = e.name;
    }
    result.owner = st.st_uid;
    result.ok = true;
    return result;
}

// Opens `path` read-only with the security checks and copies + validates the
// header. Used for heartbeat probing without mapping the file.
inline bool ReadSharedHeader(const std::string& path, uid_t expected_uid,
                             unsigned char (&header)[sizeof(RFSharedAudio)], std::string* error) {
    const int fd = open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (error) *error = std::string("open: ") + std::strerror(errno);
        return false;
    }
    struct stat st {};
    bool ok = false;
    if (fstat(fd, &st) != 0) {
        if (error) *error = std::string("fstat: ") + std::strerror(errno);
    } else if (const char* why = CheckFileSecurity(st, true, expected_uid, true)) {
        if (error) *error = why;
    } else if (pread(fd, header, sizeof(RFSharedAudio), 0) != static_cast<ssize_t>(sizeof(RFSharedAudio))) {
        if (error) *error = "short read";
    } else {
        const auto* hdr = reinterpret_cast<const RFSharedAudio*>(header);
        const RFValidateResult r = rf_shared_audio_validate(hdr, static_cast<size_t>(st.st_size));
        if (r != RF_VALIDATE_OK) {
            if (error) *error = rf_validate_result_string(r);
        } else {
            ok = true;
        }
    }
    close(fd);
    return ok;
}

inline uint64_t HeaderHostHeartbeat(const unsigned char (&header)[sizeof(RFSharedAudio)]) {
    return rf_load_host_heartbeat(reinterpret_cast<const RFSharedAudio*>(header));
}

// A validated, mapped shared-memory file.
struct SharedMapping {
    void* base = nullptr;
    size_t size = 0;
    dev_t dev = 0;
    ino_t ino = 0;
    RFRing ring{};

    bool valid() const { return base != nullptr && rf_ring_is_attached(&ring); }
};

inline void CloseMapping(SharedMapping* m) {
    if (m && m->base) {
        munmap(m->base, m->size);
    }
    if (m) *m = SharedMapping{};
}

// Opens, checks, maps and attaches. On failure returns false with *error set
// and leaves *out empty.
inline bool OpenMapping(const std::string& path, uid_t expected_uid, SharedMapping* out, std::string* error) {
    *out = SharedMapping{};
    const int fd = open(path.c_str(), O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (error) *error = std::string("open: ") + std::strerror(errno);
        return false;
    }
    struct stat st {};
    if (fstat(fd, &st) != 0) {
        if (error) *error = std::string("fstat: ") + std::strerror(errno);
        close(fd);
        return false;
    }
    if (const char* why = CheckFileSecurity(st, true, expected_uid, true)) {
        if (error) *error = why;
        close(fd);
        return false;
    }
    if (static_cast<size_t>(st.st_size) < sizeof(RFSharedAudio)) {
        if (error) *error = "file too small";
        close(fd);
        return false;
    }
    const size_t size = static_cast<size_t>(st.st_size);
    void* mem = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (mem == MAP_FAILED) {
        if (error) *error = std::string("mmap: ") + std::strerror(errno);
        return false;
    }
    SharedMapping m;
    m.base = mem;
    m.size = size;
    m.dev = st.st_dev;
    m.ino = st.st_ino;
    const RFValidateResult r = rf_ring_attach(&m.ring, static_cast<RFSharedAudio*>(mem), size);
    if (r != RF_VALIDATE_OK) {
        if (error) *error = rf_validate_result_string(r);
        munmap(mem, size);
        return false;
    }
    *out = m;
    return true;
}

// True if the file at `path` is no longer the one that is mapped (removed or
// replaced, e.g. because the host restarted and recreated it).
inline bool MappingIsStale(const std::string& path, const SharedMapping& m) {
    struct stat st {};
    if (lstat(path.c_str(), &st) != 0) return true;
    return st.st_ino != m.ino || st.st_dev != m.dev;
}

}  // namespace rf
