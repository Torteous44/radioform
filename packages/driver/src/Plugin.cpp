// Radioform HAL driver implementation.
//
// Threads:
//  * HAL IO thread: OnWriteMixedOutput(). Realtime: never blocks (try_lock
//    only), never allocates, never logs. See DriverWritePath.h.
//  * HAL control threads: OnStartIO()/OnStopIO(). Never sleep; a missing host
//    is handled by the monitor thread retrying in the background.
//  * Monitor thread (one per driver): syncs proxy devices with the host's
//    control file (1 Hz), maintains shared-memory connections (10 Hz; detects
//    a restarted host by inode change and reconnects), logs statistics.

#include <aspl/Driver.hpp>
#include <CoreAudio/AudioServerPlugIn.h>

#include "../include/RFSharedAudio.h"
#include "DriverWritePath.h"
#include "ShmConnection.h"

#include <mach/mach_time.h>
#include <os/log.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// Logging (unified logging only; no files).
static os_log_t rf_log = os_log_create("com.radioform.driver", "default");

#define RF_LOG_ERROR(fmt, ...) os_log_error(rf_log, "[Radioform ERROR] " fmt, ##__VA_ARGS__)
#define RF_LOG_INFO(fmt, ...) os_log_info(rf_log, "[Radioform INFO] " fmt, ##__VA_ARGS__)

namespace {

// Configuration
constexpr UInt32 DEFAULT_SAMPLE_RATE = 48000;
constexpr UInt32 DEFAULT_CHANNELS = 2;
// CoreAudio AudioServerPlugIn.h documents a minimum allowed zero timestamp period
// of 10923 frames. Use a conservative ring-sized period common to virtual drivers.
constexpr UInt32 HAL_ZERO_TIMESTAMP_PERIOD_FRAMES = 16384;
constexpr UInt32 HAL_SAFETY_OFFSET_FRAMES = 128;
constexpr UInt32 HAL_PRESENTATION_LATENCY_FRAMES = 512;
static_assert(HAL_ZERO_TIMESTAMP_PERIOD_FRAMES >= 10923,
    "ZeroTimeStampPeriod must satisfy CoreAudio minimum (10923 frames)");

constexpr const char* kControlFilePath = "/tmp/radioform-devices.txt";
constexpr const char* kSharedMemoryPrefix = "/tmp/radioform-";

constexpr int kMonitorTickMs = 100;
constexpr int kSyncEveryTicks = 10;           // control file sync at 1 Hz
constexpr int kStatsLogIntervalSec = 30;
constexpr int kHeartbeatTimeoutSec = 5;
constexpr int kDeviceCooldownSec = 5;         // min time between remove and re-add
constexpr int kReconnectLogIntervalSec = 10;

// Custom Device subclass with correct GetZeroTimeStamp implementation.
// libASPL's default GetZeroTimeStampImpl only increments periodCounter_ by 1 per
// call. If the HAL calls GetZeroTimeStamp late, the counter can fall behind and
// never catch up, causing monotonic clock drift that Safari's Web Audio
// drift-compensation interprets as stutter.
// This override computes elapsed periods via integer division from an anchor time.
class RadioformDevice : public aspl::Device {
public:
    RadioformDevice(std::shared_ptr<aspl::Context> context,
                    const aspl::DeviceParameters& params)
        : aspl::Device(context, params)
        , anchorTime_(0)
        , periodCounter_(0)
        , hostTicksPerFrame_(0)
        , lastSampleRate_(0)
        , hostClockFreq_(0)
        , clockSeed_(1)
    {
        // Cache mach timebase at construction (non-RT-safe syscall).
        // The ratio is a hardware constant and does not change at runtime.
        struct mach_timebase_info tb = {};
        mach_timebase_info(&tb);
        // Guard against failure (numer==0). Fallback 1e9 = 1ns/tick, correct for Apple Silicon.
        hostClockFreq_ = (tb.numer > 0)
            ? Float64(tb.denom) / Float64(tb.numer) * 1.0e9
            : 1.0e9;
    }

protected:
    // StartIOImpl intentionally not overridden. The anchor is set once lazily in
    // GetZeroTimeStampImpl and never reset, keeping the clock timeline continuous
    // across IO start/stop cycles and preventing the cold-start underrun that
    // triggers Safari's Web Audio stutter.

    OSStatus GetZeroTimeStampImpl(UInt32 clientID,
        Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) override
    {
        const UInt64 now = mach_absolute_time();

        // Ensure a deterministic anchor even if StartIOImpl has not run yet.
        if (anchorTime_ == 0) {
            anchorTime_ = now;
            periodCounter_ = 0;
        }

        // Recompute host ticks per frame on sample rate change
        Float64 sampleRate = GetNominalSampleRate();
        if (sampleRate <= 0) {
            sampleRate = (lastSampleRate_ > 0) ? lastSampleRate_ : 48000.0;
        }
        if (hostTicksPerFrame_ <= 0) {
            // First initialization — set rate, no anchor reset needed.
            hostTicksPerFrame_ = hostClockFreq_ / sampleRate;
            lastSampleRate_ = sampleRate;
        } else if (sampleRate != lastSampleRate_) {
            // Genuine sample-rate change: re-anchor to now so outSampleTime stays
            // monotonic, and bump seed so the HAL knows to re-sync its IO timeline.
            anchorTime_ = now;
            periodCounter_ = 0;
            hostTicksPerFrame_ = hostClockFreq_ / sampleRate;
            lastSampleRate_ = sampleRate;
            ++clockSeed_;
        }

        const Float64 period = GetZeroTimeStampPeriod();
        if (period <= 0 || hostTicksPerFrame_ <= 0) {
            *outSampleTime = 0;
            *outHostTime = anchorTime_;
            *outSeed = clockSeed_;
            return kAudioHardwareNoError;
        }
        const Float64 ticksPerPeriod = hostTicksPerFrame_ * period;

        // Compute elapsed periods from anchor using division (not single increment)
        if (ticksPerPeriod > 0 && now >= anchorTime_) {
            UInt64 elapsed = now - anchorTime_;
            UInt64 periods = (UInt64)(Float64(elapsed) / ticksPerPeriod);
            periodCounter_ = periods;
        }

        *outSampleTime = periodCounter_ * period;
        *outHostTime = anchorTime_ + UInt64(Float64(periodCounter_) * ticksPerPeriod);
        *outSeed = clockSeed_;
        return kAudioHardwareNoError;
    }

private:
    // Thread-safety: libASPL's top-level StartIO()/GetZeroTimeStamp() take
    // Device::ioMutex_ before invoking these Impl overrides, so these fields are
    // serialized by the base class and do not need extra atomics here.
    UInt64 anchorTime_;
    UInt64 periodCounter_;
    Float64 hostTicksPerFrame_;
    Float64 lastSampleRate_;
    Float64 hostClockFreq_;  // (tb.denom/tb.numer)*1e9, cached at construction
    UInt64 clockSeed_;       // increments on sample-rate change to signal HAL re-sync
};

// IO/control handler for one proxy device.
class UniversalAudioHandler : public aspl::ControlRequestHandler, public aspl::IORequestHandler
{
public:
    explicit UniversalAudioHandler(const std::string& deviceUID)
        : device_uid_(deviceUID)
        , shm_path_(rf::SharedMemoryPathForUID(kSharedMemoryPrefix, deviceUID))
    {
        RF_LOG_INFO("UniversalAudioHandler created: %{public}s", device_uid_.c_str());
    }

    ~UniversalAudioHandler() override {
        std::lock_guard<std::mutex> lock(conn_mutex_);
        DisconnectLocked();
    }

    void SetExpectedOwner(uid_t uid) { expected_owner_.store(uid, std::memory_order_relaxed); }

    OSStatus OnStartIO() override {
        std::lock_guard<std::mutex> lock(conn_mutex_);
        const int32_t count = ++io_client_count_;
        RF_LOG_INFO("OnStartIO() client #%d (%{public}s)", count, device_uid_.c_str());
        if (count == 1) {
            io_active_.store(true, std::memory_order_release);
            if (!mapping_.valid()) {
                TryConnectLocked("StartIO");
            }
        }
        // Never block or fail StartIO: if the host isn't reachable yet the
        // monitor thread keeps retrying in the background and we output
        // silence meanwhile (the previous 15-attempt sleep loop could stall the
        // HAL for ~17 s while holding the device IO mutex).
        return kAudioHardwareNoError;
    }

    void OnStopIO() override {
        std::lock_guard<std::mutex> lock(conn_mutex_);
        if (io_client_count_ == 0) {
            RF_LOG_ERROR("OnStopIO() called but count already 0");
            return;
        }
        const int32_t count = --io_client_count_;
        RF_LOG_INFO("OnStopIO() remaining: %d", count);
        if (count == 0) {
            io_active_.store(false, std::memory_order_release);
            DisconnectLocked();
        }
    }

    void OnWriteMixedOutput(
        const std::shared_ptr<aspl::Stream>& stream,
        Float64 zeroTimestamp,
        Float64 timestamp,
        const void* bytes,
        UInt32 bytesCount) override
    {
        (void)zeroTimestamp;
        // Realtime: never block. The lock is only contended while the monitor
        // thread swaps in a new mapping; dropping one buffer then is fine.
        std::unique_lock<std::mutex> lock(conn_mutex_, std::try_to_lock);
        if (!lock.owns_lock()) {
            lock_skips_.fetch_add(1, std::memory_order_relaxed);
            return;
        }
        if (!mapping_.valid()) {
            unconnected_writes_.fetch_add(1, std::memory_order_relaxed);
            return;
        }
        rf_update_driver_heartbeat(mapping_.ring.mem);
        const AudioStreamBasicDescription fmt = stream->GetPhysicalFormat();
        write_path_.Write(&mapping_.ring, fmt, bytes, bytesCount, timestamp);
    }

    // Proxy volume is forwarded to the physical device by the host; never
    // apply gain in the driver.
    void OnProcessMixedOutput(
        const std::shared_ptr<aspl::Stream>&, Float64, Float64, Float32*, UInt32, UInt32) override {}

    // Monitor thread (~10 Hz): (re)connect while IO is active.
    void Maintain() {
        if (!io_active_.load(std::memory_order_acquire)) return;

        const bool connected = connected_.load(std::memory_order_acquire);
        bool stale = false;
        if (connected) {
            struct stat st {};
            stale = lstat(shm_path_.c_str(), &st) != 0 ||
                    st.st_ino != mapped_ino_.load(std::memory_order_relaxed) ||
                    st.st_dev != mapped_dev_.load(std::memory_order_relaxed);
            if (!stale) return;
        }

        // Open/validate/map without holding the lock (syscalls).
        rf::SharedMapping fresh;
        std::string error;
        const bool ok = rf::OpenMapping(shm_path_, expected_owner_.load(std::memory_order_relaxed), &fresh, &error);
        if (!ok && !stale) {
            LogReconnectFailure(error);
            return;
        }

        rf::SharedMapping old;
        {
            std::lock_guard<std::mutex> lock(conn_mutex_);
            if (!io_active_.load(std::memory_order_acquire)) {
                old = fresh;  // IO stopped meanwhile
            } else {
                if (mapping_.valid()) rf_set_driver_connected(mapping_.ring.mem, 0);
                old = mapping_;
                mapping_ = ok ? fresh : rf::SharedMapping{};
                PublishIdentityLocked();
                if (ok) {
                    PrimeLocked();
                    reconnections_.fetch_add(1, std::memory_order_relaxed);
                }
            }
        }
        rf::CloseMapping(&old);  // nothing references it any more

        if (ok) {
            RF_LOG_INFO("Connected to host shared memory (%{public}s)%{public}s",
                device_uid_.c_str(), stale ? " after host restart" : "");
        } else {
            LogReconnectFailure(error);
        }
    }

    // Monitor thread: periodic statistics (cheap atomic loads only).
    void LogStats() {
        if (!io_active_.load(std::memory_order_acquire)) return;
        const auto& s = write_path_.stats();
        RF_LOG_INFO("Stats %{public}s: callbacks=%llu in=%llu out=%llu dropped=%llu gaps=%llu overlaps=%llu "
                    "failed=%llu lockSkips=%llu unconnected=%llu reconnects=%llu drift=%.1fppm fmt=%uHz/%uch",
            device_uid_.c_str(),
            (unsigned long long)s.callbacks.load(), (unsigned long long)s.frames_in.load(),
            (unsigned long long)s.frames_out.load(), (unsigned long long)s.frames_dropped.load(),
            (unsigned long long)s.gap_frames.load(), (unsigned long long)s.overlap_frames.load(),
            (unsigned long long)s.failed.load(), (unsigned long long)lock_skips_.load(),
            (unsigned long long)unconnected_writes_.load(), (unsigned long long)reconnections_.load(),
            s.drift_ppm_x1000.load() / 1000.0, s.last_sample_rate.load(), s.last_channels.load());
    }

private:
    // Requires conn_mutex_.
    void TryConnectLocked(const char* context) {
        rf::SharedMapping fresh;
        std::string error;
        if (rf::OpenMapping(shm_path_, expected_owner_.load(std::memory_order_relaxed), &fresh, &error)) {
            mapping_ = fresh;
            PublishIdentityLocked();
            PrimeLocked();
            RF_LOG_INFO("%{public}s: connected (%{public}s, %uHz %uch, %u frames)", context,
                device_uid_.c_str(), mapping_.ring.sample_rate, mapping_.ring.channels, mapping_.ring.capacity);
        } else {
            RF_LOG_ERROR("%{public}s: cannot connect to %{public}s: %{public}s (will retry)", context,
                shm_path_.c_str(), error.c_str());
        }
    }

    // Requires conn_mutex_. Resets the write path and prebuffers silence up
    // to the drift controller's target so the host never starts empty.
    void PrimeLocked() {
        rf_set_driver_connected(mapping_.ring.mem, 1);
        write_path_.Reset(mapping_.ring);
        const uint32_t target = static_cast<uint32_t>(
            mapping_.ring.capacity * write_path_.drift().target_fraction);
        const uint32_t used = rf_ring_used(&mapping_.ring);
        if (target > used) {
            rf_ring_write_silence(&mapping_.ring, target - used);
        }
    }

    // Requires conn_mutex_.
    void PublishIdentityLocked() {
        mapped_dev_.store(mapping_.dev, std::memory_order_relaxed);
        mapped_ino_.store(mapping_.ino, std::memory_order_relaxed);
        connected_.store(mapping_.valid(), std::memory_order_release);
    }

    // Requires conn_mutex_.
    void DisconnectLocked() {
        if (mapping_.valid()) {
            RF_LOG_INFO("Disconnecting: %{public}s", device_uid_.c_str());
            rf_set_driver_connected(mapping_.ring.mem, 0);
        }
        rf::CloseMapping(&mapping_);  // uses the real mapped size
        PublishIdentityLocked();
    }

    void LogReconnectFailure(const std::string& error) {
        const auto now = std::chrono::steady_clock::now();
        if (now - last_reconnect_log_ >= std::chrono::seconds(kReconnectLogIntervalSec)) {
            last_reconnect_log_ = now;
            RF_LOG_ERROR("Waiting for host shared memory %{public}s: %{public}s",
                shm_path_.c_str(), error.c_str());
        }
    }

    const std::string device_uid_;
    const std::string shm_path_;

    std::mutex conn_mutex_;            // guards mapping_ and write_path_
    rf::SharedMapping mapping_;
    rf::WritePath write_path_;
    int32_t io_client_count_ = 0;      // guarded by conn_mutex_ (and libASPL's IO mutex)

    std::atomic<bool> io_active_{false};
    std::atomic<bool> connected_{false};
    std::atomic<dev_t> mapped_dev_{0};
    std::atomic<ino_t> mapped_ino_{0};
    std::atomic<uid_t> expected_owner_{0};

    std::atomic<uint64_t> lock_skips_{0};
    std::atomic<uint64_t> unconnected_writes_{0};
    std::atomic<uint64_t> reconnections_{0};
    std::chrono::steady_clock::time_point last_reconnect_log_{};
};

struct ProxyEntry {
    std::shared_ptr<aspl::Device> device;
    std::shared_ptr<UniversalAudioHandler> handler;
};

// Global state. Only the monitor thread (and the factory, before the monitor
// thread starts) touches the maps.
struct RadioformGlobalState {
    std::shared_ptr<aspl::Context> context;
    std::shared_ptr<aspl::Plugin> plugin;
    std::shared_ptr<aspl::Driver> driver;
    std::map<std::string, ProxyEntry> devices;
    std::thread monitor_thread;
    std::atomic<bool> should_stop{false};

    struct HostHeartbeatState {
        uint64_t last_value{0};
        std::chrono::steady_clock::time_point last_change{std::chrono::steady_clock::now()};
    };
    std::map<std::string, HostHeartbeatState> host_hb_cache;

    // Track when devices were removed to prevent rapid cycling
    std::map<std::string, std::chrono::steady_clock::time_point> device_removal_times;
};

static RadioformGlobalState* g_state = nullptr;

ProxyEntry CreateProxyDevice(const std::string& name, const std::string& uid, uid_t owner) {
    aspl::DeviceParameters params;
    params.Name = name + " (Radioform)";
    params.DeviceUID = uid + "-radioform";
    params.Manufacturer = "Radioform";
    params.SampleRate = DEFAULT_SAMPLE_RATE;
    params.ChannelCount = DEFAULT_CHANNELS;
    params.EnableMixing = true;
    params.ZeroTimeStampPeriod = HAL_ZERO_TIMESTAMP_PERIOD_FRAMES;
    params.SafetyOffset = HAL_SAFETY_OFFSET_FRAMES;
    params.Latency = HAL_PRESENTATION_LATENCY_FRAMES;

    auto device = std::make_shared<RadioformDevice>(g_state->context, params);
    device->AddStreamWithControlsAsync(aspl::Direction::Output);

    auto handler = std::make_shared<UniversalAudioHandler>(uid);
    handler->SetExpectedOwner(owner);
    device->SetControlHandler(handler);
    device->SetIOHandler(handler);

    RF_LOG_INFO("Device created: %{public}s", params.Name.c_str());
    return {device, handler};
}

void AddDevice(const std::string& name, const std::string& uid, uid_t owner) {
    if (!g_state || g_state->devices.count(uid)) return;
    ProxyEntry entry = CreateProxyDevice(name, uid, owner);
    g_state->plugin->AddDevice(entry.device);
    g_state->devices[uid] = entry;
    if (!g_state->host_hb_cache.count(uid)) {
        g_state->host_hb_cache[uid] = RadioformGlobalState::HostHeartbeatState{};
    }
}

void RemoveDevice(const std::string& uid) {
    auto it = g_state->devices.find(uid);
    if (it == g_state->devices.end()) return;
    g_state->plugin->RemoveDevice(it->second.device);
    g_state->devices.erase(it);
    g_state->device_removal_times[uid] = std::chrono::steady_clock::now();
}

bool IsDeviceInCooldown(const std::string& uid) {
    auto it = g_state->device_removal_times.find(uid);
    if (it == g_state->device_removal_times.end()) return false;
    return std::chrono::steady_clock::now() - it->second < std::chrono::seconds(kDeviceCooldownSec);
}

// Probes the host heartbeat without mapping (pread of a validated header from
// a file owned by the control file's owner).
bool HostHeartbeatFresh(const std::string& uid, uid_t owner) {
    unsigned char header[sizeof(RFSharedAudio)];
    std::string error;
    const std::string path = rf::SharedMemoryPathForUID(kSharedMemoryPrefix, uid);
    if (!rf::ReadSharedHeader(path, owner, header, &error)) {
        RF_LOG_INFO("Skipping uid=%{public}s: %{public}s", uid.c_str(), error.c_str());
        return false;
    }
    const uint64_t hb = rf::HeaderHostHeartbeat(header);
    const auto now = std::chrono::steady_clock::now();
    auto& state = g_state->host_hb_cache[uid];
    if (hb != state.last_value) {
        state.last_value = hb;
        state.last_change = now;
    }
    // Treat a stalled or never-started heartbeat as stale after the timeout.
    return now - state.last_change < std::chrono::seconds(kHeartbeatTimeoutSec);
}

void SyncDevices() {
    if (!g_state) return;

    const rf::ControlFile control = rf::ReadControlFile(kControlFilePath);
    std::map<std::string, std::string> desired;
    if (control.ok) {
        for (const auto& [uid, name] : control.devices) {
            if (HostHeartbeatFresh(uid, control.owner)) desired[uid] = name;
        }
    } else if (!g_state->devices.empty()) {
        RF_LOG_INFO("Control file unavailable (%{public}s); removing proxies", control.error.c_str());
    }

    for (const auto& [uid, name] : desired) {
        auto existing = g_state->devices.find(uid);
        if (existing != g_state->devices.end()) {
            existing->second.handler->SetExpectedOwner(control.owner);
            continue;
        }
        if (IsDeviceInCooldown(uid)) continue;
        AddDevice(name, uid, control.owner);
        g_state->device_removal_times.erase(uid);
    }

    std::vector<std::string> to_remove;
    for (const auto& [uid, entry] : g_state->devices) {
        if (!desired.count(uid)) to_remove.push_back(uid);
    }
    for (const auto& uid : to_remove) {
        RF_LOG_INFO("Removing proxy for uid=%{public}s", uid.c_str());
        RemoveDevice(uid);
    }
}

void MonitorLoop() {
    int tick = 0;
    auto last_stats = std::chrono::steady_clock::now();
    while (!g_state->should_stop.load()) {
        if (tick % kSyncEveryTicks == 0) SyncDevices();
        for (auto& [uid, entry] : g_state->devices) entry.handler->Maintain();

        const auto now = std::chrono::steady_clock::now();
        if (now - last_stats >= std::chrono::seconds(kStatsLogIntervalSec)) {
            last_stats = now;
            for (auto& [uid, entry] : g_state->devices) entry.handler->LogStats();
        }
        tick++;
        std::this_thread::sleep_for(std::chrono::milliseconds(kMonitorTickMs));
    }
}

std::shared_ptr<aspl::Driver> CreateRadioformDriver() {
    g_state = new RadioformGlobalState();
    g_state->context = std::make_shared<aspl::Context>();
    g_state->plugin = std::make_shared<aspl::Plugin>(g_state->context);

    SyncDevices();

    g_state->monitor_thread = std::thread(MonitorLoop);
    g_state->driver = std::make_shared<aspl::Driver>(g_state->context, g_state->plugin);

    RF_LOG_INFO("Driver ready - %zu devices (protocol 0x%x)", g_state->devices.size(), RF_AUDIO_PROTOCOL_VERSION);
    return g_state->driver;
}

} // namespace

extern "C" void* RadioformDriverPluginFactory(CFAllocatorRef allocator, CFUUIDRef typeUUID) {
    (void)allocator;
    if (!CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) return nullptr;
    static std::shared_ptr<aspl::Driver> driver = CreateRadioformDriver();
    return driver->GetReference();
}
