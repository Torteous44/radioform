#pragma once

#include "RFSharedAudio.h"

#include <sys/stat.h>
#include <unistd.h>

#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace rftest {

// Heap-backed shared-audio region (64-byte aligned) for in-process tests.
class OwnedRing {
public:
    OwnedRing(uint32_t rate, uint32_t channels, RFAudioFormat format, uint32_t duration_ms) {
        size_ = rf_shared_audio_size(rf_frames_for_duration(rate, duration_ms), channels, rf_bytes_per_sample(format));
        buf_ = static_cast<uint8_t*>(std::aligned_alloc(128, (size_ + 127) / 128 * 128));
        std::memset(buf_, 0, size_);
        ok_ = rf_shared_audio_init(mem(), rate, channels, format, duration_ms);
    }
    ~OwnedRing() { std::free(buf_); }
    OwnedRing(const OwnedRing&) = delete;
    OwnedRing& operator=(const OwnedRing&) = delete;

    RFSharedAudio* mem() { return reinterpret_cast<RFSharedAudio*>(buf_); }
    size_t size() const { return size_; }
    bool ok() const { return ok_; }

private:
    uint8_t* buf_ = nullptr;
    size_t size_ = 0;
    bool ok_ = false;
};

// Temporary directory removed on destruction.
class TempDir {
public:
    TempDir() {
        const char* base = std::getenv("TMPDIR");
        std::string tmpl = std::string(base ? base : "/tmp/") + "/rf-driver-test-XXXXXX";
        std::vector<char> buf(tmpl.begin(), tmpl.end());
        buf.push_back('\0');
        if (mkdtemp(buf.data())) path_ = buf.data();
    }
    ~TempDir() {
        if (!path_.empty()) {
            std::string cmd = "/bin/rm -rf '" + path_ + "'";
            (void)std::system(cmd.c_str());
        }
    }
    const std::string& path() const { return path_; }
    std::string file(const std::string& name) const { return path_ + "/" + name; }

private:
    std::string path_;
};

}  // namespace rftest
