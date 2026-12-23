// Tests for control-file parsing and shared-memory file security (ShmConnection.h).
#include "test_framework.h"
#include "test_support.h"

#include "ShmConnection.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <fstream>
#include <sstream>

using rftest::TempDir;

namespace {

bool WriteFile(const std::string& path, const std::string& content, mode_t mode) {
    unlink(path.c_str());
    const int fd = open(path.c_str(), O_CREAT | O_EXCL | O_WRONLY, mode);
    if (fd < 0) return false;
    const bool ok = write(fd, content.data(), content.size()) == static_cast<ssize_t>(content.size());
    fchmod(fd, mode);
    close(fd);
    return ok;
}

// Creates a valid host-style shared memory file.
bool MakeShm(const std::string& path, mode_t mode, uint32_t capacity_ms = 100) {
    const size_t size = rf_shared_audio_size(rf_frames_for_duration(48000, capacity_ms), 2, 4);
    std::vector<uint8_t> buf(size, 0);
    if (!rf_shared_audio_init(reinterpret_cast<RFSharedAudio*>(buf.data()), 48000, 2, RF_FORMAT_FLOAT32, capacity_ms)) {
        return false;
    }
    return WriteFile(path, std::string(reinterpret_cast<char*>(buf.data()), size), mode);
}

}  // namespace

RF_TEST(control_lines_split_on_last_pipe) {
    std::istringstream in("Speakers|BuiltInSpeakerDevice\r\n"
                          "My | Weird | DAC|USB:1234:5\n"
                          "\n"
                          "no separator\n"
                          "|missing-name\n"
                          "missing-uid|\n");
    const auto entries = rf::ParseControlLines(in);
    RF_CHECK(entries.size() == 2);
    RF_CHECK(entries[0].name == "Speakers" && entries[0].uid == "BuiltInSpeakerDevice");
    RF_CHECK(entries[1].name == "My | Weird | DAC" && entries[1].uid == "USB:1234:5");
}

RF_TEST(control_file_security_checks) {
    TempDir dir;
    RF_CHECK(!dir.path().empty());
    const std::string good = dir.file("devices.txt");
    RF_CHECK(WriteFile(good, "Name|UID\n", 0644));
    auto cf = rf::ReadControlFile(good);
    RF_CHECK(cf.ok && cf.owner == getuid() && cf.devices.at("UID") == "Name");

    const std::string writable = dir.file("writable.txt");
    RF_CHECK(WriteFile(writable, "Name|UID\n", 0666));
    cf = rf::ReadControlFile(writable);
    RF_CHECK(!cf.ok);

    const std::string link = dir.file("link.txt");
    RF_CHECK(symlink(good.c_str(), link.c_str()) == 0);
    cf = rf::ReadControlFile(link);
    RF_CHECK(!cf.ok);  // O_NOFOLLOW

    cf = rf::ReadControlFile(dir.file("missing.txt"));
    RF_CHECK(!cf.ok);
}

RF_TEST(shared_memory_open_enforces_owner_mode_and_validation) {
    TempDir dir;
    const std::string shm = dir.file("radioform-Dev");
    RF_CHECK(MakeShm(shm, 0600));
    rf::SharedMapping m;
    std::string err;
    RF_CHECK_MSG(rf::OpenMapping(shm, getuid(), &m, &err), "%s", err.c_str());
    RF_CHECK(m.valid() && m.ring.capacity == 4800 && m.ring.channels == 2);
    RF_CHECK(!rf::MappingIsStale(shm, m));
    rf::CloseMapping(&m);
    RF_CHECK(!m.valid());

    // Wrong owner (expected uid differs from the file's owner).
    RF_CHECK(!rf::OpenMapping(shm, getuid() + 1, &m, &err));
    RF_CHECK(err == "unexpected owner");

    // World-accessible files are rejected (old 0666 behaviour).
    const std::string open_mode = dir.file("radioform-Open");
    RF_CHECK(MakeShm(open_mode, 0666));
    RF_CHECK(!rf::OpenMapping(open_mode, getuid(), &m, &err));
    RF_CHECK(err == "group/other permissions set");

    // Symlinks are rejected.
    const std::string link = dir.file("radioform-Link");
    RF_CHECK(symlink(shm.c_str(), link.c_str()) == 0);
    RF_CHECK(!rf::OpenMapping(link, getuid(), &m, &err));

    // Truncated payload (header claims more frames than the file holds).
    const std::string trunc = dir.file("radioform-Trunc");
    RF_CHECK(MakeShm(trunc, 0600));
    RF_CHECK(truncate(trunc.c_str(), 512 + 1000) == 0);
    RF_CHECK(!rf::OpenMapping(trunc, getuid(), &m, &err));
    RF_CHECK(err == "invalid ring geometry");

    // Too small to hold a header.
    const std::string tiny = dir.file("radioform-Tiny");
    RF_CHECK(WriteFile(tiny, "x", 0600));
    RF_CHECK(!rf::OpenMapping(tiny, getuid(), &m, &err));
}

RF_TEST(shared_memory_detects_host_restart_by_inode) {
    TempDir dir;
    const std::string shm = dir.file("radioform-Dev");
    RF_CHECK(MakeShm(shm, 0600));
    rf::SharedMapping m;
    std::string err;
    RF_CHECK(rf::OpenMapping(shm, getuid(), &m, &err));
    // Keep another file alive so the inode number is not immediately reused.
    const std::string keep = dir.file("keep");
    RF_CHECK(rename(shm.c_str(), keep.c_str()) == 0);
    RF_CHECK(rf::MappingIsStale(shm, m));  // removed
    RF_CHECK(MakeShm(shm, 0600));
    RF_CHECK(rf::MappingIsStale(shm, m));  // recreated with a new inode
    rf::CloseMapping(&m);
}

RF_TEST(shared_header_probe_reads_heartbeat) {
    TempDir dir;
    const std::string shm = dir.file("radioform-Dev");
    RF_CHECK(MakeShm(shm, 0600));
    rf::SharedMapping m;
    std::string err;
    RF_CHECK(rf::OpenMapping(shm, getuid(), &m, &err));
    rf_update_host_heartbeat(m.ring.mem);
    rf_update_host_heartbeat(m.ring.mem);
    unsigned char header[sizeof(RFSharedAudio)];
    RF_CHECK(rf::ReadSharedHeader(shm, getuid(), header, &err));
    RF_CHECK(rf::HeaderHostHeartbeat(header) == 2);
    RF_CHECK(!rf::ReadSharedHeader(shm, getuid() + 1, header, &err));
    rf::CloseMapping(&m);
}

RF_TEST(sanitize_uid_matches_host) {
    RF_CHECK(rf::SanitizeUID("AppleHDAEngineOutput:1B,0,1,1:0") == "AppleHDAEngineOutput_1B,0,1,1_0");
    RF_CHECK(rf::SanitizeUID("a/b c") == "a_b_c");
    RF_CHECK(rf::SharedMemoryPathForUID("/tmp/radioform-", "X:Y") == "/tmp/radioform-X_Y");
}
