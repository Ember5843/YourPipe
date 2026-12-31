/*
 * MPV player N-API bridge for OHOS.
 *
 * The ArkTS surface derives from the upstream `wang-bin/libmdk-napi`
 * package (historical `mdk` names in old commits); playback is MPV only.
 */
#include <ace/xcomponent/native_interface_xcomponent.h>
#include <filemanagement/file_uri/oh_file_uri.h>
#include <hilog/log.h>
#include <mpv/client.h>
#include <mpv/stream_cb.h>
#include <napi/native_api.h>
#include <native_window/external_window.h>

#include "global_napi.h"
#include "hwdec_probe.h"
#include "media_info_napi.h"
#include "mux_napi.h"
#include "stream/mpv_stream_bridge.h"

// FFmpeg (n8.0) for direct libav* use — e.g. muxing an audio + video file into
// one output. These are C headers, so they need C linkage from C++.
extern "C" {
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
}

#include <algorithm>
#include <cmath>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <iterator>
#include <condition_variable>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <type_traits>
#include <unordered_map>
#include <unordered_set>
#include <vector>

using namespace std;

namespace {

constexpr int32_t kStateStopped = 0;
constexpr int32_t kStatePlaying = 1;
constexpr int32_t kStatePaused = 2;

constexpr int32_t kStatusNoMedia = 0;
constexpr int32_t kStatusUnloaded = 1;
constexpr int32_t kStatusLoading = 1 << 1;
constexpr int32_t kStatusLoaded = 1 << 2;
constexpr int32_t kStatusStalled = 1 << 3;
constexpr int32_t kStatusBuffering = 1 << 4;
constexpr int32_t kStatusBuffered = 1 << 5;
constexpr int32_t kStatusEnd = 1 << 6;
constexpr int32_t kStatusSeeking = 1 << 7;
constexpr int32_t kStatusPrepared = 1 << 8;
constexpr int32_t kStatusInvalid = 1 << 31;

struct MpvApi {
    void* library = nullptr;
    bool attempted = false;
    bool available = false;
    mpv_handle* (*create)() = nullptr;
    int (*set_option_string)(mpv_handle*, const char*, const char*) = nullptr;
    int (*set_option)(mpv_handle*, const char*, mpv_format, void*) = nullptr;
    int (*initialize)(mpv_handle*) = nullptr;
    void (*destroy)(mpv_handle*) = nullptr;
    void (*terminate_destroy)(mpv_handle*) = nullptr;
    int (*command)(mpv_handle*, const char**) = nullptr;
    int (*command_async)(mpv_handle*, uint64_t, const char**) = nullptr;
    const char* (*error_string)(int) = nullptr;
    int (*set_property)(mpv_handle*, const char*, mpv_format, void*) = nullptr;
    char* (*get_property_string)(mpv_handle*, const char*) = nullptr;
    void (*free)(void*) = nullptr;
    int (*set_property_async)(mpv_handle*, uint64_t, const char*, mpv_format, void*) = nullptr;
    int (*set_property_string)(mpv_handle*, const char*, const char*) = nullptr;
    int (*request_log_messages)(mpv_handle*, const char*) = nullptr;
    int (*observe_property)(mpv_handle*, uint64_t, const char*, mpv_format) = nullptr;
    int (*unobserve_property)(mpv_handle*, uint64_t) = nullptr;
    mpv_event* (*wait_event)(mpv_handle*, double) = nullptr;
    void (*wakeup)(mpv_handle*) = nullptr;
    int (*stream_cb_add_ro)(mpv_handle*, const char*, void*, mpv_stream_cb_open_ro_fn) = nullptr;
};

MpvApi& Mpv()
{
    static MpvApi api;
    return api;
}

template<typename T>
bool LoadSymbol(void* library, T& target, const char* name)
{
    target = reinterpret_cast<T>(dlsym(library, name));
    if (!target) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, 0xFF00, "mpv", "dlsym %{public}s failed: %{public}s", name, dlerror());
        return false;
    }
    return true;
}

bool LoadMpv()
{
    auto& api = Mpv();
    if (api.attempted) {
        return api.available;
    }
    api.attempted = true;

    if (!dlopen("libmpv_ohcodec_shim.so", RTLD_NOW | RTLD_GLOBAL)) {
        OH_LOG_Print(LOG_APP, LOG_WARN, 0xFF00, "mpv", "dlopen libmpv_ohcodec_shim.so failed: %{public}s", dlerror());
    }

    api.library = dlopen("libmpv.so.2", RTLD_NOW | RTLD_GLOBAL);
    if (!api.library) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, 0xFF00, "mpv", "dlopen libmpv.so.2 failed: %{public}s", dlerror());
        return false;
    }

    bool ok = true;
    ok = LoadSymbol(api.library, api.create, "mpv_create") && ok;
    ok = LoadSymbol(api.library, api.set_option_string, "mpv_set_option_string") && ok;
    ok = LoadSymbol(api.library, api.set_option, "mpv_set_option") && ok;
    ok = LoadSymbol(api.library, api.initialize, "mpv_initialize") && ok;
    ok = LoadSymbol(api.library, api.destroy, "mpv_destroy") && ok;
    ok = LoadSymbol(api.library, api.terminate_destroy, "mpv_terminate_destroy") && ok;
    ok = LoadSymbol(api.library, api.command, "mpv_command") && ok;
    ok = LoadSymbol(api.library, api.command_async, "mpv_command_async") && ok;
    ok = LoadSymbol(api.library, api.error_string, "mpv_error_string") && ok;
    ok = LoadSymbol(api.library, api.set_property, "mpv_set_property") && ok;
    ok = LoadSymbol(api.library, api.get_property_string, "mpv_get_property_string") && ok;
    ok = LoadSymbol(api.library, api.free, "mpv_free") && ok;
    ok = LoadSymbol(api.library, api.set_property_async, "mpv_set_property_async") && ok;
    ok = LoadSymbol(api.library, api.set_property_string, "mpv_set_property_string") && ok;
    ok = LoadSymbol(api.library, api.request_log_messages, "mpv_request_log_messages") && ok;
    ok = LoadSymbol(api.library, api.observe_property, "mpv_observe_property") && ok;
    api.unobserve_property = reinterpret_cast<int (*)(mpv_handle*, uint64_t)>(
        dlsym(api.library, "mpv_unobserve_property"));
    if (!api.unobserve_property) {
        OH_LOG_Print(LOG_APP, LOG_WARN, 0xFF00, "mpv", "dlsym mpv_unobserve_property unavailable");
    }
    ok = LoadSymbol(api.library, api.wait_event, "mpv_wait_event") && ok;
    ok = LoadSymbol(api.library, api.wakeup, "mpv_wakeup") && ok;
    // Optional stream_cb symbol for ypstream:// custom protocol support.
    api.stream_cb_add_ro = reinterpret_cast<int (*)(mpv_handle*, const char*, void*, mpv_stream_cb_open_ro_fn)>(
        dlsym(api.library, "mpv_stream_cb_add_ro"));
    if (!api.stream_cb_add_ro) {
        OH_LOG_Print(LOG_APP, LOG_WARN, 0xFF00, "mpv", "dlsym mpv_stream_cb_add_ro unavailable");
    }

    api.available = ok;
    if (!ok) {
        dlclose(api.library);
        api.library = nullptr;
    }
    return api.available;
}

struct PlayerContext {
    mpv_handle* mpv = nullptr;
    void* window = nullptr;
    string surfaceId;
    /** Surface ID last pushed to MPV (commandThread-owned once initialized). */
    string appliedSurfaceId;
    string mediaUrl;
    int64_t mediaStartPositionMs = 0;
    bool pendingLoad = false;
    /** Monotonic epoch bumped on Stop / LoadMedia; gates queued worker commands. */
    atomic_uint64_t mediaEpoch {0};
    /** True between LoadMedia(non-empty) and Stop()/LoadMedia("")/DestroyMpv(). */
    atomic_bool hasActiveMedia {false};
    /** Tracks app-requested "vid" property (default "auto") so surface detach can force vid=no without losing audio-only intent. */
    string userVidSetting = "auto";
    /** Last "vid" value applied to MPV on commandThread. */
    string appliedVidSetting = "auto";
    /** True when surface detach forced vid=no on an active media session; restored on next attach/load. */
    bool surfaceDetachedVid = false;
    atomic_int32_t state {kStateStopped};
    atomic_int32_t mediaStatus {kStatusNoMedia};
    atomic_int64_t lastPositionMs {0};
    atomic_int64_t lastDurationMs {0};
    atomic_int64_t lastBufferedMs {0};
    mutex cacheRangesMutex;
    string seekableRangesJson = "[]";
    bool initialized = false;
    atomic_bool eventLoopRunning {false};
    thread eventThread;
    atomic_bool commandLoopRunning {false};
    mutex commandMutex;
    condition_variable commandCv;
    deque<function<void(PlayerContext&)>> commandQueue;
    thread commandThread;
    atomic_int64_t cacheBufferingState {-1};
    atomic_bool idleActive {false};
    atomic_bool pausedForCache {false};
    atomic_bool seeking {false};
    atomic_bool eofReached {false};
    atomic_bool paused {true};
    atomic_int64_t frameDropCount {0};
    atomic_int64_t decoderFrameDropCount {0};
    atomic_int64_t estimatedFrameNumber {0};
    atomic_int64_t lastCacheFwBytes {0};
    atomic_int64_t lastCacheSpeedBps {0};
    atomic<double> lastAvSyncSec {0.0};
    atomic_bool hasAvSync {false};
    atomic<double> lastEstimatedVfFps {0.0};
    int32_t surfaceWidth = 0;
    int32_t surfaceHeight = 0;
    /** Last ohos-surface-size pushed to MPV (commandThread-owned). */
    int32_t appliedSurfaceWidth = 0;
    int32_t appliedSurfaceHeight = 0;
    napi_threadsafe_function tsfn = nullptr;
    atomic_bool released {false};
    /** Native-side throttle for time-pos events (type 1); 0 = push immediately. */
    atomic_int64_t lastTimePosPushMs {0};
    /** Native-side dedup for status events (type 2); -1 = force next push. */
    atomic_int32_t lastPushedStatus {-1};
    atomic_int32_t lastPushedState {-1};
    /** Native-side throttle for seekable-ranges events (type 4); 0 = push immediately. */
    atomic_int64_t lastCacheRangesPushMs {0};
    /** On-demand observation for high-frequency Stats-for-Nerds properties. */
    atomic_bool statsObserveEnabled {false};
    atomic_bool statsObservedInMpv {false};
    /** Throttle for the time-pos stats probe while estimated-frame-number is still 0. */
    atomic_int64_t lastInfoProbeMs {0};
    /** Properties set before mpv_initialize (e.g. while waiting for surface); applied on EnsureMpv(). */
    mutex pendingPropsMutex;
    vector<pair<string, string>> pendingProperties;
    /** Observed string/stats property snapshot updated asynchronously by eventThread. */
    mutex cachedPropsMutex;
    unordered_map<string, string> cachedProps;
};

mutex gMutex;
map<string, unique_ptr<PlayerContext>> gPlayers;
atomic_uint64_t gAsyncReplyId {1};

void LogMpvError(const char* action, int error)
{
    if (error < 0) {
        const char* message = Mpv().error_string ? Mpv().error_string(error) : "unknown mpv error";
        OH_LOG_Print(LOG_APP, LOG_WARN, 0xFF00, "mpv", "%{public}s failed: %{public}s", action, message);
    }
}

void SetMediaStatus(PlayerContext& ctx, int32_t status, const char* reason)
{
    ctx.mediaStatus.store(status);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv-status", "%{public}s status=0x%{public}x", reason, status);
}

void SetTransientBuffering(PlayerContext& ctx, bool seeking, const char* reason)
{
    int32_t status = ctx.mediaStatus.load();
    status |= kStatusBuffering | kStatusStalled;
    if (seeking) {
        status |= kStatusSeeking;
        // A user seek moves off the last frame, so we are no longer at EOF.
        // mpv does not clear eof-reached on a seek-from-end by itself (it only
        // clears on unpause), so clear our cached copy here to avoid the status
        // snapping back to End on the next time-pos update.
        ctx.eofReached.store(false);
    }
    status &= ~(kStatusBuffered | kStatusEnd | kStatusInvalid | kStatusUnloaded);
    ctx.mediaStatus.store(status);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv-status", "%{public}s status=0x%{public}x", reason, status);
}

void StartCommandLoop(PlayerContext& ctx)
{
    if (ctx.commandLoopRunning.load()) {
        return;
    }
    if (ctx.commandThread.joinable()) {
        ctx.commandThread.join();
    }

    ctx.commandLoopRunning = true;
    ctx.commandThread = thread([&ctx]() {
        while (ctx.commandLoopRunning.load()) {
            function<void(PlayerContext&)> task;
            {
                unique_lock<mutex> lock(ctx.commandMutex);
                ctx.commandCv.wait(lock, [&ctx]() {
                    return !ctx.commandLoopRunning.load() || !ctx.commandQueue.empty();
                });
                if (!ctx.commandLoopRunning.load() && ctx.commandQueue.empty()) {
                    break;
                }
                task = move(ctx.commandQueue.front());
                ctx.commandQueue.pop_front();
            }
            if (task) {
                task(ctx);
            }
        }
        ctx.commandLoopRunning = false;
    });
}

void StopCommandLoop(PlayerContext& ctx)
{
    ctx.commandLoopRunning = false;
    {
        const scoped_lock lock(ctx.commandMutex);
        ctx.commandQueue.clear();
    }
    ctx.commandCv.notify_all();
    if (ctx.commandThread.joinable()) {
        ctx.commandThread.join();
    }
}

void PostCommand(PlayerContext& ctx, function<void(PlayerContext&)> task)
{
    StartCommandLoop(ctx);
    {
        const scoped_lock lock(ctx.commandMutex);
        ctx.commandQueue.push_back(move(task));
    }
    ctx.commandCv.notify_one();
}

void SetOptionString(mpv_handle* mpv, const char* name, const char* value)
{
    LogMpvError(name, Mpv().set_option_string(mpv, name, value));
}

int64_t SecondsToMilliseconds(double seconds)
{
    if (!isfinite(seconds) || seconds <= 0.0) {
        return 0;
    }
    return static_cast<int64_t>(llround(seconds * 1000.0));
}

void ResetObservedPlaybackState(PlayerContext& ctx)
{
    ctx.lastPositionMs.store(0);
    ctx.lastBufferedMs.store(0);
    ctx.cacheBufferingState.store(-1);
    ctx.idleActive.store(false);
    ctx.pausedForCache.store(false);
    ctx.seeking.store(false);
    ctx.eofReached.store(false);
    ctx.frameDropCount.store(0);
    ctx.decoderFrameDropCount.store(0);
    ctx.estimatedFrameNumber.store(0);
    ctx.lastCacheFwBytes.store(0);
    ctx.lastCacheSpeedBps.store(0);
    ctx.lastAvSyncSec.store(0.0);
    ctx.hasAvSync.store(false);
    ctx.lastEstimatedVfFps.store(0.0);
    ctx.lastInfoProbeMs.store(0);
    ctx.lastTimePosPushMs.store(0);
    ctx.lastPushedStatus.store(-1);
    ctx.lastPushedState.store(-1);
    ctx.lastCacheRangesPushMs.store(0);
    {
        const scoped_lock lock(ctx.cacheRangesMutex);
        ctx.seekableRangesJson = "[]";
    }
    {
        const scoped_lock lock(ctx.cachedPropsMutex);
        static const unordered_set<string> kPersistentProps = {"volume", "speed", "loop-file"};
        for (auto it = ctx.cachedProps.begin(); it != ctx.cachedProps.end();) {
            if (kPersistentProps.find(it->first) == kPersistentProps.end()) {
                it = ctx.cachedProps.erase(it);
            } else {
                ++it;
            }
        }
    }
    // Do not reset ctx.paused here. "pause" is an observed MPV property and
    // START_FILE does not necessarily change it, so MPV may emit no follow-up
    // property event. Retaining the last observed value keeps MPV authoritative.
}

string SerializeSeekableRanges(const mpv_node* node)
{
    if (!node || node->format != MPV_FORMAT_NODE_MAP || !node->u.list) {
        return "[]";
    }
    const mpv_node_list* map = node->u.list;
    const mpv_node* rangesNode = nullptr;
    for (int i = 0; i < map->num; i++) {
        if (map->keys && map->keys[i] && string(map->keys[i]) == "seekable-ranges") {
            rangesNode = &map->values[i];
            break;
        }
    }
    if (!rangesNode || rangesNode->format != MPV_FORMAT_NODE_ARRAY || !rangesNode->u.list) {
        return "[]";
    }

    const mpv_node_list* ranges = rangesNode->u.list;
    string result = "[";
    bool first = true;
    for (int i = 0; i < ranges->num; i++) {
        const mpv_node* range = &ranges->values[i];
        if (range->format != MPV_FORMAT_NODE_MAP || !range->u.list) continue;
        const mpv_node_list* rangeMap = range->u.list;
        double start = -1.0;
        double end = -1.0;
        for (int j = 0; j < rangeMap->num; j++) {
            if (!rangeMap->keys || !rangeMap->keys[j]) continue;
            const mpv_node* value = &rangeMap->values[j];
            const double number = value->format == MPV_FORMAT_DOUBLE ? value->u.double_ : -1.0;
            const string key = rangeMap->keys[j];
            if (key == "start") start = number;
            else if (key == "end") end = number;
        }
        if (!isfinite(start) || !isfinite(end) || start < 0.0 || end <= start) continue;
        char buffer[80];
        snprintf(buffer, sizeof(buffer), first ? "[%.3f,%.3f]" : ",[%.3f,%.3f]", start, end);
        result += buffer;
        first = false;
    }
    result += "]";
    return result;
}

void UpdateStatusFromObservedProperties(PlayerContext& ctx)
{
    if (!ctx.hasActiveMedia.load()) {
        ctx.state.store(kStateStopped);
        ctx.mediaStatus.store(kStatusNoMedia);
        return;
    }

    int32_t status = ctx.mediaStatus.load();
    if (status & kStatusInvalid) {
        return;
    }

    // End must strictly follow the live eof-reached property. The old code also
    // treated the kStatusEnd bit as a trigger, which made End self-sustaining:
    // once set it could never be cleared by observed-property updates, so a
    // seek-back could not recover. Derive End from eof-reached only.
    if (ctx.eofReached.load()) {
        status |= kStatusEnd;
        status &= ~(kStatusLoading | kStatusBuffering | kStatusStalled | kStatusSeeking);
        ctx.state.store(kStateStopped);
        ctx.mediaStatus.store(status);
        return;
    }
    status &= ~kStatusEnd;

    if (ctx.idleActive.load() && !(status & kStatusLoading)) {
        ctx.state.store(kStateStopped);
        ctx.mediaStatus.store(kStatusUnloaded);
        return;
    }

    const int64_t durationMs = ctx.lastDurationMs.load();
    const int64_t positionMs = ctx.lastPositionMs.load();
    const int64_t bufferedMs = ctx.lastBufferedMs.load();
    const int64_t cacheState = ctx.cacheBufferingState.load();
    ctx.state.store(ctx.paused.load() ? kStatePaused : kStatePlaying);

    if (durationMs > 0) {
        status &= ~kStatusLoading;
        status |= kStatusLoaded | kStatusPrepared;
    } else if (!(status & (kStatusLoaded | kStatusPrepared | kStatusEnd))) {
        status |= kStatusLoading;
    }

    if (ctx.seeking.load()) {
        status |= kStatusSeeking | kStatusBuffering | kStatusStalled;
        status &= ~kStatusBuffered;
    } else {
        status &= ~kStatusSeeking;
        if (ctx.pausedForCache.load() || (cacheState >= 0 && cacheState < 100)) {
            status |= kStatusBuffering | kStatusStalled;
            status &= ~kStatusBuffered;
        } else if ((durationMs > 0 || positionMs > 0) && !(status & kStatusLoading)) {
            status |= kStatusBuffered;
            status &= ~(kStatusBuffering | kStatusStalled);
        }
    }

    if (bufferedMs > 500 && !(status & kStatusBuffering)) {
        status |= kStatusBuffered;
    }

    ctx.mediaStatus.store(status);
}

constexpr uint64_t kFrameDropReplyId = 910;
constexpr uint64_t kDecoderFrameDropReplyId = 911;
constexpr uint64_t kEstFrameNumReplyId = 912;
constexpr uint64_t kAvSyncReplyId = 913;
constexpr uint64_t kEstVfFpsReplyId = 914;
constexpr uint64_t kCacheSpeedReplyId = 915;
constexpr uint64_t kInfoPropReplyBase = 1000;

constexpr const char* kInfoStringProps[] = {
    "video-codec", "video-format", "width", "height", "container-fps", "video-bitrate",
    "video-params/pixelformat", "video-params/colormatrix", "video-params/primaries",
    "video-params/gamma", "video-params/rotate", "hwdec-current", "vid",
    "audio-codec-name", "audio-codec", "audio-bitrate", "audio-params/channel-count",
    "audio-params/samplerate", "audio-params/format", "audio-params/hr-channels", "aid",
    "file-format", "media-title", "track-list/count", "file-size",
    "af", "volume"
};

bool IsCachedInfoProp(const string& name)
{
    for (const char* prop : kInfoStringProps) {
        if (name == prop) {
            return true;
        }
    }
    return false;
}

void ApplyStatsObservation(PlayerContext& ctx, bool enable)
{
    if (!ctx.mpv) {
        return;
    }
    const bool currentlyObserved = ctx.statsObservedInMpv.load();
    if (enable == currentlyObserved) {
        return;
    }
    if (enable) {
        if (!Mpv().observe_property) {
            return;
        }
        LogMpvError("estimated-frame-number",
                    Mpv().observe_property(ctx.mpv, kEstFrameNumReplyId, "estimated-frame-number", MPV_FORMAT_INT64));
        LogMpvError("avsync",
                    Mpv().observe_property(ctx.mpv, kAvSyncReplyId, "avsync", MPV_FORMAT_DOUBLE));
        LogMpvError("estimated-vf-fps",
                    Mpv().observe_property(ctx.mpv, kEstVfFpsReplyId, "estimated-vf-fps", MPV_FORMAT_DOUBLE));
        LogMpvError("cache-speed",
                    Mpv().observe_property(ctx.mpv, kCacheSpeedReplyId, "cache-speed", MPV_FORMAT_INT64));
        ctx.statsObservedInMpv.store(true);
    } else {
        if (!Mpv().unobserve_property) {
            return;
        }
        Mpv().unobserve_property(ctx.mpv, kEstFrameNumReplyId);
        Mpv().unobserve_property(ctx.mpv, kAvSyncReplyId);
        Mpv().unobserve_property(ctx.mpv, kEstVfFpsReplyId);
        Mpv().unobserve_property(ctx.mpv, kCacheSpeedReplyId);
        ctx.statsObservedInMpv.store(false);
        ctx.estimatedFrameNumber.store(0);
        ctx.hasAvSync.store(false);
        ctx.lastEstimatedVfFps.store(0.0);
        ctx.lastCacheSpeedBps.store(0);
    }
}

void HandleObservedProperty(PlayerContext& ctx, mpv_event_property* property, uint64_t replyId,
                            bool* outShouldPushCacheRanges = nullptr)
{
    if (!property || !property->name) {
        return;
    }

    const string name = property->name;
    if (replyId >= kInfoPropReplyBase) {
        const scoped_lock lock(ctx.cachedPropsMutex);
        if (property->format == MPV_FORMAT_STRING && property->data) {
            const char* raw = *static_cast<char**>(property->data);
            ctx.cachedProps[name] = raw ? string(raw) : "";
        } else if (property->format == MPV_FORMAT_NONE) {
            ctx.cachedProps.erase(name);
        }
        return;
    }

    if (!property->data) {
        return;
    }
    if (property->format == MPV_FORMAT_DOUBLE) {
        const double value = *static_cast<double*>(property->data);
        if (!isfinite(value)) {
            return;
        }
        if (name == "duration") {
            const int64_t durationMs = SecondsToMilliseconds(value);
            if (durationMs > 0) {
                ctx.lastDurationMs.store(durationMs);
            }
        } else if (name == "time-pos") {
            ctx.lastPositionMs.store(SecondsToMilliseconds(value));
        } else if (name == "demuxer-cache-duration") {
            ctx.lastBufferedMs.store(SecondsToMilliseconds(value));
        }
    } else if (property->format == MPV_FORMAT_INT64) {
        const int64_t value = *static_cast<int64_t*>(property->data);
        if (name == "cache-buffering-state") {
            ctx.cacheBufferingState.store(value);
        }
    } else if (property->format == MPV_FORMAT_FLAG) {
        const bool value = *static_cast<int*>(property->data) != 0;
        if (name == "idle-active") {
            ctx.idleActive.store(value);
        } else if (name == "paused-for-cache") {
            ctx.pausedForCache.store(value);
        } else if (name == "seeking") {
            ctx.seeking.store(value);
        } else if (name == "eof-reached") {
            ctx.eofReached.store(value);
        } else if (name == "pause") {
            ctx.paused.store(value);
        }
    } else if (property->format == MPV_FORMAT_NODE && name == "demuxer-cache-state") {
        const auto* cacheNode = static_cast<const mpv_node*>(property->data);
        bool cacheIdle = false;
        if (cacheNode && cacheNode->format == MPV_FORMAT_NODE_MAP && cacheNode->u.list) {
            const mpv_node_list* map = cacheNode->u.list;
            for (int i = 0; i < map->num; ++i) {
                if (!map->keys || !map->keys[i]) {
                    continue;
                }
                if (std::strcmp(map->keys[i], "fw-bytes") == 0) {
                    const mpv_node& val = map->values[i];
                    if (val.format == MPV_FORMAT_INT64) {
                        ctx.lastCacheFwBytes.store(val.u.int64 > 0 ? val.u.int64 : 0);
                    }
                } else if (std::strcmp(map->keys[i], "cache-idle") == 0) {
                    const mpv_node& val = map->values[i];
                    if (val.format == MPV_FORMAT_FLAG) {
                        cacheIdle = val.u.flag != 0;
                    }
                }
            }
        }
        const string rangesJson = SerializeSeekableRanges(cacheNode);
        bool rangesChanged = false;
        {
            const scoped_lock lock(ctx.cacheRangesMutex);
            if (rangesJson != ctx.seekableRangesJson) {
                ctx.seekableRangesJson = rangesJson;
                rangesChanged = true;
            }
        }
        if (rangesChanged && outShouldPushCacheRanges) {
            const int64_t now = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now().time_since_epoch()).count();
            const int64_t last = ctx.lastCacheRangesPushMs.load();
            if (cacheIdle || last == 0 || now - last >= 300) {
                ctx.lastCacheRangesPushMs.store(now);
                *outShouldPushCacheRanges = true;
            }
        }
    }

    UpdateStatusFromObservedProperties(ctx);
}

/**
 * Command-thread-only active re-read of the observed info properties.
 *
 * mpv only emits PROPERTY_CHANGE on value edges. After a quality switch the
 * audio track often stays identical, so audio-params/* never re-emits even
 * though ResetObservedPlaybackState cleared the cache at START_FILE. Re-read
 * the values once the new file is loaded/restarted (never on the UI thread).
 */
void RefreshObservedInfoProps(PlayerContext& ctx, uint64_t epoch)
{
    if (ctx.released.load() || ctx.mediaEpoch.load() != epoch || !ctx.mpv || !ctx.initialized) {
        return;
    }
    auto& mpvApi = Mpv();
    if (!mpvApi.get_property_string) {
        return;
    }
    for (const char* prop : kInfoStringProps) {
        char* raw = mpvApi.get_property_string(ctx.mpv, prop);
        if (!raw) {
            continue;
        }
        {
            const scoped_lock lock(ctx.cachedPropsMutex);
            ctx.cachedProps[prop] = raw;
        }
        mpvApi.free(raw);
    }
    if (!ctx.statsObserveEnabled.load()) {
        return;
    }
    const auto readInt = [&](const char* prop, atomic_int64_t& target) {
        char* raw = mpvApi.get_property_string(ctx.mpv, prop);
        if (!raw) {
            return;
        }
        char* end = nullptr;
        const long long value = strtoll(raw, &end, 10);
        if (end != raw) {
            target.store(value);
        }
        mpvApi.free(raw);
    };
    readInt("estimated-frame-number", ctx.estimatedFrameNumber);
    readInt("frame-drop-count", ctx.frameDropCount);
    readInt("decoder-frame-drop-count", ctx.decoderFrameDropCount);
    char* vfRaw = mpvApi.get_property_string(ctx.mpv, "estimated-vf-fps");
    if (vfRaw) {
        const double val = strtod(vfRaw, nullptr);
        ctx.lastEstimatedVfFps.store(std::isfinite(val) && val > 0.0 ? val : 0.0);
        mpvApi.free(vfRaw);
    }
    string containerFps;
    {
        const scoped_lock lock(ctx.cachedPropsMutex);
        auto it = ctx.cachedProps.find("container-fps");
        if (it != ctx.cachedProps.end()) {
            containerFps = it->second;
        }
    }
    OH_LOG_Print(LOG_APP, LOG_DEBUG, 0xFF00, "mpv-stats",
                 "refresh epoch=%{public}llu estFrame=%{public}lld container-fps=%{public}s vf-fps=%{public}.3f",
                 static_cast<unsigned long long>(epoch),
                 static_cast<long long>(ctx.estimatedFrameNumber.load()),
                 containerFps.c_str(), ctx.lastEstimatedVfFps.load());
}

void ObservePlaybackProperties(PlayerContext& ctx)
{
    if (!ctx.mpv || !Mpv().observe_property) {
        return;
    }

    struct ObservedProperty {
        const char* name;
        mpv_format format;
    };
    constexpr ObservedProperty properties[] = {
        {"duration", MPV_FORMAT_DOUBLE},
        {"time-pos", MPV_FORMAT_DOUBLE},
        {"demuxer-cache-duration", MPV_FORMAT_DOUBLE},
        {"cache-buffering-state", MPV_FORMAT_INT64},
        {"idle-active", MPV_FORMAT_FLAG},
        {"paused-for-cache", MPV_FORMAT_FLAG},
        {"seeking", MPV_FORMAT_FLAG},
        {"eof-reached", MPV_FORMAT_FLAG},
        {"pause", MPV_FORMAT_FLAG},
        {"demuxer-cache-state", MPV_FORMAT_NODE},
    };

    uint64_t replyId = 1;
    for (const auto& property : properties) {
        LogMpvError(property.name, Mpv().observe_property(ctx.mpv, replyId++, property.name, property.format));
    }

    // Frame drop counters only fire when drops actually occur (0 overhead during smooth playback)
    // and are needed by diagnostic snapshots even when the Stats overlay is closed.
    LogMpvError("frame-drop-count",
                Mpv().observe_property(ctx.mpv, kFrameDropReplyId, "frame-drop-count", MPV_FORMAT_INT64));
    LogMpvError("decoder-frame-drop-count",
                Mpv().observe_property(ctx.mpv, kDecoderFrameDropReplyId, "decoder-frame-drop-count", MPV_FORMAT_INT64));

    // High-frequency stats properties (estimated-frame-number, avsync, estimated-vf-fps,
    // cache-speed) are observed on demand only while a Stats UI is visible.
    if (ctx.statsObserveEnabled.load()) {
        ApplyStatsObservation(ctx, true);
    }

    // Observe media info & live stats asynchronously so GetMediaInfo()/GetProperty()
    // read from cachedProps without blocking the UI thread on mpv_get_property_string.
    uint64_t infoReplyId = kInfoPropReplyBase;
    for (const char* propName : kInfoStringProps) {
        LogMpvError(propName, Mpv().observe_property(ctx.mpv, infoReplyId++, propName, MPV_FORMAT_STRING));
    }
}

struct TsfnEvent { int type; int64_t value; };

void PushEvent(PlayerContext& ctx, int type, int64_t value)
{
    if (ctx.released.load() || !ctx.tsfn) return;
    // time-pos fires per mpv property update (far above UI needs); throttle to
    // 100ms on the native side so a busy JS thread cannot grow the TSFN queue.
    if (type == 1) {
        const int64_t now = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
        const int64_t last = ctx.lastTimePosPushMs.load();
        if (now - last < 100) {
            return;
        }
        ctx.lastTimePosPushMs.store(now);
    }
    auto* evt = new TsfnEvent{type, value};
    if (napi_call_threadsafe_function(ctx.tsfn, evt, napi_tsfn_nonblocking) != napi_ok) {
        // Queue full / tsfn released: drop the event, never leak the allocation.
        delete evt;
    }
}

void PushStatusEvent(PlayerContext& ctx, bool force)
{
    const int32_t status = ctx.mediaStatus.load();
    const int32_t state = ctx.state.load();
    if (!force && status == ctx.lastPushedStatus.load() && state == ctx.lastPushedState.load()) {
        return;
    }
    ctx.lastPushedStatus.store(status);
    ctx.lastPushedState.store(state);
    PushEvent(ctx, 2, status);
}

void StartEventLoop(PlayerContext& ctx)
{
    if (!ctx.mpv || ctx.eventLoopRunning.load()) {
        return;
    }

    ctx.eventLoopRunning = true;
    mpv_handle* handle = ctx.mpv;
    ctx.eventThread = thread([handle, &ctx]() {
        while (ctx.eventLoopRunning.load()) {
            mpv_event* event = Mpv().wait_event(handle, -1);
            if (!event || event->event_id == MPV_EVENT_NONE) {
                continue;
            }
            if (event->event_id == MPV_EVENT_SHUTDOWN) {
                break;
            }
            if (event->event_id == MPV_EVENT_START_FILE) {
                ResetObservedPlaybackState(ctx);
                SetMediaStatus(ctx, kStatusLoading, "start-file");
                PushStatusEvent(ctx, true);
            } else if (event->event_id == MPV_EVENT_FILE_LOADED) {
                SetMediaStatus(ctx, kStatusLoaded | kStatusPrepared, "file-loaded");
                PushStatusEvent(ctx, true);
                const uint64_t epoch = ctx.mediaEpoch.load();
                PostCommand(ctx, [epoch](PlayerContext& workerCtx) {
                    RefreshObservedInfoProps(workerCtx, epoch);
                });
            } else if (event->event_id == MPV_EVENT_SEEK) {
                int32_t status = ctx.mediaStatus.load();
                status |= kStatusSeeking | kStatusBuffering | kStatusStalled;
                status &= ~kStatusBuffered;
                ctx.mediaStatus.store(status);
                ctx.lastCacheRangesPushMs.store(0);
                OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv-status", "seek status=0x%{public}x",
                             ctx.mediaStatus.load());
                PushStatusEvent(ctx, true);
            } else if (event->event_id == MPV_EVENT_PLAYBACK_RESTART) {
                SetMediaStatus(ctx, kStatusLoaded | kStatusPrepared | kStatusBuffered, "playback-restart");
                PushStatusEvent(ctx, true);
                const uint64_t epoch = ctx.mediaEpoch.load();
                PostCommand(ctx, [epoch](PlayerContext& workerCtx) {
                    RefreshObservedInfoProps(workerCtx, epoch);
                });
            } else if (event->event_id == MPV_EVENT_PROPERTY_CHANGE && event->data) {
                auto* prop = static_cast<mpv_event_property*>(event->data);
                if (event->reply_userdata == kFrameDropReplyId) {
                    if (prop->format == MPV_FORMAT_INT64 && prop->data) {
                        ctx.frameDropCount.store(*static_cast<int64_t*>(prop->data));
                    } else if (prop->format == MPV_FORMAT_NONE) {
                        ctx.frameDropCount.store(0);
                    }
                    continue;
                }
                if (event->reply_userdata == kDecoderFrameDropReplyId) {
                    if (prop->format == MPV_FORMAT_INT64 && prop->data) {
                        ctx.decoderFrameDropCount.store(*static_cast<int64_t*>(prop->data));
                    } else if (prop->format == MPV_FORMAT_NONE) {
                        ctx.decoderFrameDropCount.store(0);
                    }
                    continue;
                }
                if (event->reply_userdata == kEstFrameNumReplyId) {
                    if (prop->format == MPV_FORMAT_INT64 && prop->data) {
                        ctx.estimatedFrameNumber.store(*static_cast<int64_t*>(prop->data));
                    } else if (prop->format == MPV_FORMAT_NONE) {
                        ctx.estimatedFrameNumber.store(0);
                    }
                    continue;
                }
                if (event->reply_userdata == kAvSyncReplyId) {
                    if (prop->format == MPV_FORMAT_DOUBLE && prop->data) {
                        const double val = *static_cast<double*>(prop->data);
                        if (std::isfinite(val)) {
                            ctx.lastAvSyncSec.store(val);
                            ctx.hasAvSync.store(true);
                        } else {
                            ctx.hasAvSync.store(false);
                        }
                    } else if (prop->format == MPV_FORMAT_NONE) {
                        ctx.hasAvSync.store(false);
                    }
                    continue;
                }
                if (event->reply_userdata == kEstVfFpsReplyId) {
                    if (prop->format == MPV_FORMAT_DOUBLE && prop->data) {
                        const double val = *static_cast<double*>(prop->data);
                        ctx.lastEstimatedVfFps.store(std::isfinite(val) && val > 0.0 ? val : 0.0);
                    } else if (prop->format == MPV_FORMAT_NONE) {
                        ctx.lastEstimatedVfFps.store(0.0);
                    }
                    continue;
                }
                if (event->reply_userdata == kCacheSpeedReplyId) {
                    if (prop->format == MPV_FORMAT_INT64 && prop->data) {
                        const int64_t val = *static_cast<int64_t*>(prop->data);
                        ctx.lastCacheSpeedBps.store(val > 0 ? val : 0);
                    } else if (prop->format == MPV_FORMAT_NONE) {
                        ctx.lastCacheSpeedBps.store(0);
                    }
                    continue;
                }
                if (event->reply_userdata >= kInfoPropReplyBase) {
                    HandleObservedProperty(ctx, prop, event->reply_userdata);
                    continue;
                }
                if (prop->format == MPV_FORMAT_NONE) { continue; }
                bool shouldPushCacheRanges = false;
                HandleObservedProperty(ctx, prop, event->reply_userdata, &shouldPushCacheRanges);
                if (prop->name && std::strcmp(prop->name, "time-pos") == 0) {
                    PushEvent(ctx, 1, ctx.lastPositionMs.load());
                    // PLAYBACK_RESTART can precede the first decoded frame, so the
                    // initial estimated-frame-number read is sometimes unavailable.
                    // Retry (throttled) while the stats UI still has no total.
                    if (ctx.statsObserveEnabled.load() && ctx.estimatedFrameNumber.load() == 0) {
                        const int64_t now = std::chrono::duration_cast<std::chrono::milliseconds>(
                            std::chrono::steady_clock::now().time_since_epoch()).count();
                        const int64_t last = ctx.lastInfoProbeMs.load();
                        if (now - last >= 1000) {
                            ctx.lastInfoProbeMs.store(now);
                            const uint64_t epoch = ctx.mediaEpoch.load();
                            PostCommand(ctx, [epoch](PlayerContext& workerCtx) {
                                RefreshObservedInfoProps(workerCtx, epoch);
                            });
                        }
                    }
                } else if (prop->name && std::strcmp(prop->name, "duration") == 0) {
                    PushEvent(ctx, 3, ctx.lastDurationMs.load());
                } else if (prop->name && std::strcmp(prop->name, "demuxer-cache-state") == 0) {
                    if (shouldPushCacheRanges) {
                        PushEvent(ctx, 4, 0);
                    }
                } else {
                    PushStatusEvent(ctx, false);
                }
            } else if (event->event_id == MPV_EVENT_END_FILE && event->data) {
                auto* end = static_cast<mpv_event_end_file*>(event->data);
                if (end->reason == MPV_END_FILE_REASON_EOF) {
                    // keep-open=yes / keep-open-pause=yes: at EOF the file stays loaded,
                    // paused on the last frame and fully seekable, so Prepared must stay
                    // set — exactly like the observed-property path (which derives End from
                    // eof-reached and keeps Loaded|Prepared). Dropping Prepared here made
                    // the ArkTS engine report isReady=false, so the loop-one replay's
                    // seek(0)+play() were deferred forever and the player froze at the end.
                    SetMediaStatus(ctx, kStatusLoaded | kStatusPrepared | kStatusBuffered | kStatusEnd,
                                   "end-file-eof");
                    ctx.state.store(kStateStopped);
                } else if (end->reason == MPV_END_FILE_REASON_ERROR) {
                    SetMediaStatus(ctx, kStatusInvalid, "end-file-error");
                    ctx.state.store(kStateStopped);
                } else if (end->reason == MPV_END_FILE_REASON_STOP || end->reason == MPV_END_FILE_REASON_QUIT) {
                    SetMediaStatus(ctx, !ctx.hasActiveMedia.load() ? kStatusNoMedia : kStatusUnloaded, "end-file-stop");
                    ctx.state.store(kStateStopped);
                }
                PushStatusEvent(ctx, true);
            }
            if (event->event_id == MPV_EVENT_LOG_MESSAGE && event->data) {
                auto* message = static_cast<mpv_event_log_message*>(event->data);
                LogLevel level = LOG_INFO;
                if (message->log_level <= MPV_LOG_LEVEL_ERROR) {
                    level = LOG_ERROR;
                } else if (message->log_level <= MPV_LOG_LEVEL_WARN) {
                    level = LOG_WARN;
                }
                OH_LOG_Print(LOG_APP, level, 0xFF00, "mpv-core", "[%{public}s] %{public}s",
                             message->prefix ? message->prefix : "mpv",
                             message->text ? message->text : "");
            }
        }
        ctx.eventLoopRunning = false;
    });
}

void StopEventLoop(PlayerContext& ctx)
{
    ctx.eventLoopRunning = false;
    if (ctx.mpv && Mpv().wakeup) {
        Mpv().wakeup(ctx.mpv);
    }
    if (ctx.eventThread.joinable()) {
        ctx.eventThread.join();
    }
}

uint64_t NextAsyncReplyId()
{
    return gAsyncReplyId.fetch_add(1);
}

void RunMpvCommand(PlayerContext& ctx, const vector<string>& args, const char* action)
{
    if (!ctx.mpv) {
        return;
    }

    vector<const char*> rawArgs;
    rawArgs.reserve(args.size() + 1);
    for (const auto& arg : args) {
        rawArgs.push_back(arg.c_str());
    }
    rawArgs.push_back(nullptr);

    if (ctx.initialized && Mpv().command_async) {
        LogMpvError(action, Mpv().command_async(ctx.mpv, NextAsyncReplyId(), rawArgs.data()));
        return;
    }
    LogMpvError(action, Mpv().command(ctx.mpv, rawArgs.data()));
}

void RunMpvCommandSync(PlayerContext& ctx, const vector<string>& args, const char* action)
{
    if (!ctx.mpv) {
        return;
    }

    vector<const char*> rawArgs;
    rawArgs.reserve(args.size() + 1);
    for (const auto& arg : args) {
        rawArgs.push_back(arg.c_str());
    }
    rawArgs.push_back(nullptr);

    LogMpvError(action, Mpv().command(ctx.mpv, rawArgs.data()));
}

}  // namespace
namespace {

void SetMpvFlagProperty(PlayerContext& ctx, const char* property, int value, const char* action)
{
    if (!ctx.mpv) {
        return;
    }
    if (ctx.initialized && Mpv().set_property_async) {
        LogMpvError(action, Mpv().set_property_async(ctx.mpv, NextAsyncReplyId(), property, MPV_FORMAT_FLAG, &value));
        return;
    }
    LogMpvError(action, Mpv().set_property(ctx.mpv, property, MPV_FORMAT_FLAG, &value));
}

void SetMpvDoubleProperty(PlayerContext& ctx, const char* property, double value, const char* action)
{
    if (!ctx.mpv) {
        return;
    }
    if (ctx.initialized && Mpv().set_property_async) {
        LogMpvError(action, Mpv().set_property_async(ctx.mpv, NextAsyncReplyId(), property, MPV_FORMAT_DOUBLE, &value));
        return;
    }
    LogMpvError(action, Mpv().set_property(ctx.mpv, property, MPV_FORMAT_DOUBLE, &value));
}

void SetMpvStringProperty(PlayerContext& ctx, const char* property, const string& value, const char* action)
{
    if (!ctx.mpv) {
        return;
    }
    if (ctx.initialized && Mpv().set_property_async) {
        char* rawValue = const_cast<char*>(value.c_str());
        LogMpvError(action, Mpv().set_property_async(ctx.mpv, NextAsyncReplyId(), property, MPV_FORMAT_STRING, &rawValue));
        return;
    }
    LogMpvError(action, Mpv().set_property_string(ctx.mpv, property, value.c_str()));
}

void SetMpvStringPropertySync(PlayerContext& ctx, const char* property, const string& value, const char* action)
{
    if (!ctx.mpv) {
        return;
    }
    if (ctx.initialized) {
        LogMpvError(action, Mpv().set_property_string(ctx.mpv, property, value.c_str()));
    } else {
        LogMpvError(action, Mpv().set_option_string(ctx.mpv, property, value.c_str()));
    }
}

void ApplySurfaceSizeWithDims(PlayerContext& ctx, int32_t width, int32_t height, bool sync)
{
    if (!ctx.mpv || width <= 0 || height <= 0) {
        return;
    }
    if (ctx.appliedSurfaceWidth == width && ctx.appliedSurfaceHeight == height) {
        return;
    }
    char buf[32];
    snprintf(buf, sizeof(buf), "%dx%d", width, height);
    if (ctx.initialized) {
        if (sync) {
            SetMpvStringPropertySync(ctx, "ohos-surface-size", buf, "ApplySurfaceSizeSync set ohos-surface-size");
        } else {
            SetMpvStringProperty(ctx, "ohos-surface-size", buf, "ApplySurfaceSize set ohos-surface-size");
        }
    } else {
        LogMpvError("ApplySurfaceSize set ohos-surface-size option",
                    Mpv().set_option_string(ctx.mpv, "ohos-surface-size", buf));
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv",
                 "ApplySurfaceSize: %{public}dx%{public}d -> %{public}s (sync=%{public}d)",
                 width, height, buf, sync ? 1 : 0);
    ctx.appliedSurfaceWidth = width;
    ctx.appliedSurfaceHeight = height;
}

void ApplySurfaceSize(PlayerContext& ctx)
{
    ApplySurfaceSizeWithDims(ctx, ctx.surfaceWidth, ctx.surfaceHeight, false);
}

void ApplyWindowOptionWithSurface(PlayerContext& ctx, const string& surfaceId, bool sync)
{
    if (!ctx.mpv) {
        return;
    }
    string wid;
    const char* widSource = "surfaceId";
    if (ctx.window != nullptr && !surfaceId.empty() && surfaceId != "0"
        && (uintptr_t)ctx.window < (1ULL << 40)) {
        uint64_t windowSurfaceId = 0;
        if (OH_NativeWindow_GetSurfaceId((OHNativeWindow*)ctx.window, &windowSurfaceId) == 0
            && std::to_string(windowSurfaceId) == surfaceId) {
            wid = std::to_string((uint64_t)(uintptr_t)ctx.window);
            widSource = "native-window-ptr";
        }
    }
    if (wid.empty()) {
        if (surfaceId.empty() || surfaceId == "0") {
            return;
        }
        wid = surfaceId;
    }
    if (ctx.initialized) {
        if (sync) {
            SetMpvStringPropertySync(ctx, "wid", wid, "set surface id wid property sync");
        } else {
            SetMpvStringProperty(ctx, "wid", wid, "set surface id wid property");
        }
    } else {
        LogMpvError("set surface id wid option", Mpv().set_option_string(ctx.mpv, "wid", wid.c_str()));
    }
    ctx.appliedSurfaceId = surfaceId;
    OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv", "wid=%{public}s source=%{public}s sync=%{public}d",
                 wid.c_str(), widSource, sync ? 1 : 0);
}

void ApplyWindowOption(PlayerContext& ctx)
{
    ApplyWindowOptionWithSurface(ctx, ctx.surfaceId, false);
}

bool EnsureMpv(PlayerContext& ctx)
{
    if (ctx.surfaceId.empty() || ctx.surfaceId == "0") {
        SetMediaStatus(ctx, ctx.mediaUrl.empty() ? kStatusNoMedia : kStatusLoading, "waiting-surface");
        return false;
    }

    if (!LoadMpv()) {
        SetMediaStatus(ctx, kStatusInvalid, "load-mpv-failed");
        return false;
    }

    if (!ctx.mpv) {
        ctx.mpv = Mpv().create();
        if (!ctx.mpv) {
            SetMediaStatus(ctx, kStatusInvalid, "mpv-create-failed");
            OH_LOG_Print(LOG_APP, LOG_ERROR, 0xFF00, "mpv", "mpv_create failed");
            return false;
        }

        SetOptionString(ctx.mpv, "terminal", "no");
        SetOptionString(ctx.mpv, "config", "no");
        SetOptionString(ctx.mpv, "idle", "yes");
        SetOptionString(ctx.mpv, "vo", "gpu-next");
        SetOptionString(ctx.mpv, "gpu-api", "vulkan");
        SetOptionString(ctx.mpv, "gpu-context", "ohosvk");
        SetOptionString(ctx.mpv, "ao", "ohaudio");
        SetOptionString(ctx.mpv, "audio-buffer", "0.4");
        SetOptionString(ctx.mpv, "hwdec", "ohcodec-copy");
        // Prefer OHCodec; lavc falls back to software when HW is missing.
        SetOptionString(ctx.mpv, "vd-lavc-software-fallback", "yes");
        // Whitelist only codecs with a real hardware decoder on this device (probe
        // failure keeps the legacy full list inside HwDecCodecsWhitelist()).
        SetOptionString(ctx.mpv, "hwdec-codecs", HwDecCodecsWhitelist());
        OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv", "hwdec-codecs=%{public}s",
                     HwDecCodecsWhitelist());
        // Cheap libplacebo path: rotate/fullscreen reconfig stays light.
        // video-sync=audio avoids display-resample GPU work; framedrop=vo
        // drops late frames under brief spikes instead of backlog stutter.
        SetOptionString(ctx.mpv, "scale", "bilinear");
        SetOptionString(ctx.mpv, "cscale", "bilinear");
        SetOptionString(ctx.mpv, "dscale", "bilinear");
        SetOptionString(ctx.mpv, "dither", "no");
        SetOptionString(ctx.mpv, "deband", "no");
        SetOptionString(ctx.mpv, "correct-downscaling", "no");
        SetOptionString(ctx.mpv, "linear-downscaling", "no");
        SetOptionString(ctx.mpv, "sigmoid-upscaling", "no");
        SetOptionString(ctx.mpv, "hdr-compute-peak", "no");
        SetOptionString(ctx.mpv, "video-sync", "audio");
        SetOptionString(ctx.mpv, "framedrop", "vo");
        // Soft VP9/AV1: skip loopfilter on non-keyframes (no quality hit on HW).
        SetOptionString(ctx.mpv, "vd-lavc-skiploopfilter", "nonkey");
        // Product path: vo=gpu-next + hwdec=ohcodec-copy.
        // Background audio-only uses vid=no at app layer, not a VO switch.
        SetOptionString(ctx.mpv, "keep-open", "yes");
        SetOptionString(ctx.mpv, "keep-open-pause", "yes");
        SetOptionString(ctx.mpv, "ytdl", "no");
        SetOptionString(ctx.mpv, "load-scripts", "no");
        SetOptionString(ctx.mpv, "sub-auto", "no");
        SetOptionString(ctx.mpv, "audio-display", "no");
        SetOptionString(ctx.mpv, "gpu-shader-cache", "yes");
        SetOptionString(ctx.mpv, "msg-level", "all=warn");
        SetOptionString(ctx.mpv, "osc", "no");
        SetOptionString(ctx.mpv, "input-default-bindings", "no");
        SetOptionString(ctx.mpv, "input-vo-keyboard", "no");
        SetOptionString(ctx.mpv, "demuxer-max-back-bytes", "8388608");
        SetOptionString(ctx.mpv, "network-timeout", "15");
        // Allow our controlled internal edl:// + ypstream:// custom protocol playback.
        SetOptionString(ctx.mpv, "load-unsafe-playlists", "yes");
        // target-colorspace-hint=yes drives the native-window HDR path.
        //
        // The OHOS Vulkan WSI (Maleoon 920C) only offers SDR swapchain
        // colorspaces, but the swapchain image is still 10-bit
        // (A2B10G10R10) AND is backed by the same OHNativeWindow we tag for
        // HDR. The trick: vo_ohos_set_color() returns true for PQ/HLG sources,
        // which makes vo_gpu-next treat the hint as "external params" and set
        // the render target straight to PQ — bypassing the swapchain's SDR
        // colorspace and NOT tone-mapping (see set_colorspace_hint /
        // external_params in vo_gpu_next.c). libplacebo then writes true PQ into
        // the 10-bit buffer, while vo_ohos_set_color tags that native window
        // BT2020_PQ + HDR10 metadata + SOURCE_TYPE=VIDEO, so the compositor
        // displays it as real HDR.
        //
        // (The earlier "very dark" result came from the hint being on but the
        // surface NOT being routed to the HDR pipeline — the missing piece was
        // SET_SOURCE_TYPE=VIDEO, now set in vo_ohos_init.)
        SetOptionString(ctx.mpv, "target-colorspace-hint", "yes");
        // target-colorspace-hint-mode=source: tag the surface after the
        // *content's* colorspace, NOT the display capability.
        //
        // The default mode ("target") sets the render-target hint to the
        // display's preferred csp (vo_ohos_preferred_csp), which on an
        // HDR-capable panel is ALWAYS PQ/HDR10 regardless of what is playing.
        // That makes vo_ohos_set_color() tag SDR clips as BT2020_PQ too, so
        // libplacebo renders bt.709 content into a PQ target and the compositor
        // shows it inverse-tone-mapped — too bright, and visibly ramping as the
        // HDR peak-detect adapts ("dark -> bright on re-entry").
        //
        // "source" makes the hint follow the decoded frame:
        //  - SDR (bt.709/bt.1886) source -> hint is SDR -> set_color sees a
        //    non-HDR transfer, returns false -> normal SDR brightness.
        //  - HDR (PQ/HLG) source -> hint is PQ/HLG -> set_color tags the native
        //    window HDR and returns true -> real HDR output (unchanged).
        SetOptionString(ctx.mpv, "target-colorspace-hint-mode", "source");
        // IMPORTANT: do NOT set target-trc / target-prim here.
        //
        // vo_gpu-next applies opts->target_trc as a hard override of the
        // colorspace hint (vo_gpu_next.c: "if (opts->target_trc)
        // hint.transfer = opts->target_trc"). If we pinned target-trc=gamma2.2
        // at init, it would rewrite the PQ/HLG hint back to SDR gamma22, so
        // vo_ohos_set_color() would see a non-HDR transfer, return false, and
        // the true-HDR native-window path would never engage.
        //
        // Leaving them unset (UNKNOWN) lets the hint flow through as-is:
        //  - HDR source: hint = preferred_csp() = PQ/HLG -> set_color tags the
        //    native window HDR and returns true -> real HDR output.
        //  - SDR source / SDR display: libplacebo presents SDR normally.
        // (The former setColorSpace() runtime override — pinning target-trc /
        // target-prim to force SDR on HDR-broken hardware — was removed as
        // dead code; re-add it there if that escape hatch is ever needed.)
    }

    if (!ctx.initialized) {
        vector<pair<string, string>> preInitProps;
        {
            const scoped_lock lock(ctx.pendingPropsMutex);
            preInitProps.swap(ctx.pendingProperties);
        }
        vector<pair<string, string>> postInitProps;
        for (const auto& kv : preInitProps) {
            const int optRet = Mpv().set_option_string(ctx.mpv, kv.first.c_str(), kv.second.c_str());
            if (optRet < 0) {
                postInitProps.push_back(kv);
            }
        }

        ApplyWindowOption(ctx);
        ApplySurfaceSize(ctx);
        const int error = Mpv().initialize(ctx.mpv);
        if (error < 0) {
            LogMpvError("mpv_initialize", error);
            Mpv().destroy(ctx.mpv);
            ctx.mpv = nullptr;
            SetMediaStatus(ctx, kStatusInvalid, "mpv-initialize-failed");
            return false;
        }
        ctx.initialized = true;
        if (Mpv().stream_cb_add_ro) {
            LogMpvError("mpv_stream_cb_add_ro(ypstream)",
                        Mpv().stream_cb_add_ro(ctx.mpv, "ypstream", nullptr,
                                               &yp_stream::MpvStreamBridge::OpenRoCallback));
        }
        for (const auto& kv : postInitProps) {
            SetMpvStringProperty(ctx, kv.first.c_str(), kv.second, kv.first.c_str());
        }
        // Keep client log delivery at warn (matching msg-level=all=warn) so
        // verbose core logs don't continuously wake eventThread and flood hilog.
        LogMpvError("request log messages", Mpv().request_log_messages(ctx.mpv, "warn"));
        ObservePlaybackProperties(ctx);
        StartEventLoop(ctx);
        SetMediaStatus(ctx, ctx.mediaUrl.empty() ? kStatusNoMedia : kStatusLoading, "mpv-initialized");
    }

    return true;
}

void DestroyMpv(PlayerContext& ctx)
{
    ctx.mediaEpoch.fetch_add(1);
    ctx.hasActiveMedia.store(false);
    ctx.pendingLoad = false;
    ctx.mediaUrl.clear();
    ctx.appliedSurfaceId.clear();
    ctx.appliedSurfaceWidth = 0;
    ctx.appliedSurfaceHeight = 0;
    ctx.appliedVidSetting = "auto";
    ctx.surfaceDetachedVid = false;
    ctx.commandLoopRunning = false;
    {
        const scoped_lock lock(ctx.commandMutex);
        ctx.commandQueue.clear();
    }
    ctx.commandCv.notify_all();
    StopCommandLoop(ctx);
    StopEventLoop(ctx);
    if (ctx.mpv) {
        Mpv().terminate_destroy(ctx.mpv);
    }

    ctx.mpv = nullptr;
    ctx.initialized = false;
    ctx.statsObservedInMpv.store(false);
    ctx.window = nullptr;
    ctx.state.store(kStateStopped);
    SetMediaStatus(ctx, kStatusNoMedia, "destroy");
}

void SetPause(PlayerContext& ctx, bool pause)
{
    // MPV is the single source of truth. Do not publish the requested state here:
    // the command is asynchronous and may not have taken effect yet. The observed
    // "pause" property updates ctx.paused/ctx.state and emits the callback only
    // after MPV confirms the actual value.
    const uint64_t epoch = ctx.mediaEpoch.load();
    PostCommand(ctx, [pause, epoch](PlayerContext& workerCtx) {
        if (workerCtx.released.load() || workerCtx.mediaEpoch.load() != epoch) {
            return;
        }
        if (!workerCtx.hasActiveMedia.load() && !workerCtx.initialized) {
            return;
        }
        if (!EnsureMpv(workerCtx)) {
            return;
        }
        SetMpvFlagProperty(workerCtx, "pause", pause ? 1 : 0, "set pause");
    });
}

int32_t BuildMediaStatus(PlayerContext& ctx)
{
    return !ctx.hasActiveMedia.load() ? kStatusNoMedia : ctx.mediaStatus.load();
}

// OHOS DocumentPicker / "open from other apps" hand back a "file://docs/..."
// URI, not a real filesystem path. mpv's loadfile can't open that authority,
// so resolve it to a real path first (the upstream libmdk bridge did the same
// before the mpv migration). Non file:// inputs (http/https/fd/...)
// pass through unchanged so mpv's own protocol handlers still apply.
string ResolveMediaUri(const string& url)
{
    if (url.rfind("file://", 0) != 0) {
        return url;
    }
    char* realPath = nullptr;
    FileManagement_ErrCode err =
        OH_FileUri_GetPathFromUri(url.c_str(), static_cast<unsigned int>(url.size()), &realPath);
    if (err == ERR_OK && realPath != nullptr) {
        string resolved(realPath);
        free(realPath);
        OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv", "file uri %{public}s => %{public}s",
                     url.c_str(), resolved.c_str());
        return resolved;
    }
    OH_LOG_Print(LOG_APP, LOG_WARN, 0xFF00, "mpv", "OH_FileUri_GetPathFromUri failed for %{public}s", url.c_str());
    return url;
}

vector<string> BuildLoadFileCommand(const string& url, int64_t startPositionMs)
{
    vector<string> command {"loadfile", url, "replace"};
    if (startPositionMs > 0) {
        const string seconds = to_string(static_cast<double>(startPositionMs) / 1000.0);
        // mpv >= 0.38 reserves the third loadfile argument for a playlist index. The fourth
        // argument is a per-file option list. A leading '+' makes start relative to media start.
        command.push_back("-1");
        command.push_back("start=+" + seconds);
    }
    return command;
}

void LoadMedia(PlayerContext& ctx, const string& rawUrl, int64_t startPositionMs = 0)
{
    const string url = ResolveMediaUri(rawUrl);
    const uint64_t epoch = ctx.mediaEpoch.fetch_add(1) + 1;
    ctx.mediaUrl = url;
    ctx.mediaStartPositionMs = max<int64_t>(0, startPositionMs);
    ctx.pendingLoad = false;
    ctx.lastPositionMs.store(0);
    ctx.lastDurationMs.store(0);
    ctx.lastBufferedMs.store(0);
    if (url.empty()) {
        ctx.hasActiveMedia.store(false);
        ctx.state.store(kStateStopped);
        SetMediaStatus(ctx, kStatusNoMedia, "load-empty");
        PostCommand(ctx, [](PlayerContext& workerCtx) {
            if (workerCtx.released.load() || !workerCtx.mpv || !workerCtx.initialized) {
                return;
            }
            RunMpvCommandSync(workerCtx, {"stop"}, "stop");
            workerCtx.appliedSurfaceId.clear();
            workerCtx.appliedSurfaceWidth = 0;
            workerCtx.appliedSurfaceHeight = 0;
        });
        return;
    }

    ctx.hasActiveMedia.store(true);
    if (ctx.surfaceId.empty() || ctx.surfaceId == "0") {
        ctx.pendingLoad = true;
        SetMediaStatus(ctx, kStatusLoading | kStatusBuffering | kStatusStalled, "load-pending-surface");
        return;
    }

    SetMediaStatus(ctx, kStatusLoading | kStatusBuffering | kStatusStalled, "loadfile-start");
    const int64_t requestedStartMs = ctx.mediaStartPositionMs;
    const string targetSurfaceId = ctx.surfaceId;
    const int32_t targetW = ctx.surfaceWidth;
    const int32_t targetH = ctx.surfaceHeight;
    const string desiredVid = ctx.userVidSetting;
    PostCommand(ctx, [url, requestedStartMs, epoch, targetSurfaceId, targetW, targetH, desiredVid](PlayerContext& workerCtx) {
        if (workerCtx.released.load() || workerCtx.mediaEpoch.load() != epoch) {
            return;
        }
        if (!EnsureMpv(workerCtx)) {
            return;
        }
        if (workerCtx.mediaEpoch.load() != epoch) {
            return;
        }
        // Apply current wid & surface geometry synchronously BEFORE loadfile opens the VO.
        // After a Stop() or surface change while idle, appliedSurfaceId was cleared so this
        // guarantees loadfile binds directly to the live surface without any async wid race.
        if (workerCtx.appliedSurfaceId != targetSurfaceId) {
            ApplyWindowOptionWithSurface(workerCtx, targetSurfaceId, true);
        }
        if (targetW > 0 && targetH > 0
            && (workerCtx.appliedSurfaceWidth != targetW || workerCtx.appliedSurfaceHeight != targetH)) {
            ApplySurfaceSizeWithDims(workerCtx, targetW, targetH, true);
        }
        if (workerCtx.surfaceDetachedVid || workerCtx.appliedVidSetting != desiredVid) {
            SetMpvStringPropertySync(workerCtx, "vid", desiredVid, "sync vid on load");
            workerCtx.appliedVidSetting = desiredVid;
            workerCtx.surfaceDetachedVid = false;
        }
        RunMpvCommand(workerCtx, BuildLoadFileCommand(url, requestedStartMs), "loadfile");
    });
}

void SetStringProperty(PlayerContext& ctx, const char* key, const string& value)
{
    const string property = key ? key : "";
    if (property.empty()) {
        return;
    }
    if (property == "vid") {
        ctx.userVidSetting = value;
    }
    if (!ctx.initialized) {
        const scoped_lock lock(ctx.pendingPropsMutex);
        for (auto& kv : ctx.pendingProperties) {
            if (kv.first == property) {
                kv.second = value;
                return;
            }
        }
        ctx.pendingProperties.emplace_back(property, value);
        return;
    }
    PostCommand(ctx, [property, value](PlayerContext& workerCtx) {
        if (workerCtx.released.load()) {
            return;
        }
        if (!EnsureMpv(workerCtx)) {
            const scoped_lock lock(workerCtx.pendingPropsMutex);
            for (auto& kv : workerCtx.pendingProperties) {
                if (kv.first == property) {
                    kv.second = value;
                    return;
                }
            }
            workerCtx.pendingProperties.emplace_back(property, value);
            return;
        }
        if (property == "vid" && !workerCtx.hasActiveMedia.load()) {
            // Do not wake/re-arm VO while idle or tearing down; LoadMedia applies userVidSetting synchronously before loadfile.
            return;
        }
        SetMpvStringProperty(workerCtx, property.c_str(), value, property.c_str());
        if (property == "vid") {
            workerCtx.appliedVidSetting = value;
            workerCtx.surfaceDetachedVid = false;
        }
    });
}

// Lock gMutex, ensure player context exists, then call f(ctx).
auto lockFor(const string& id, auto&& f)
{
    const scoped_lock lock(gMutex);
    auto& player = gPlayers[id];
    if (!player) {
        player = make_unique<PlayerContext>();
    }
    auto& ctx = *player;
    if constexpr (is_invocable_v<decltype(f), PlayerContext&>) {
        return f(ctx);
    }
}

// Lock gMutex and call f(ctx) only if the context already exists.
void lockFind(const string& id, auto&& f)
{
    const scoped_lock lock(gMutex);
    if (auto it = gPlayers.find(id); it != gPlayers.end() && it->second) {
        f(*it->second);
    }
}

string IdOf(OH_NativeXComponent* component)
{
    char id[OH_XCOMPONENT_ID_LEN_MAX + 1] = {};
    uint64_t idLength = OH_XCOMPONENT_ID_LEN_MAX + 1;
    OH_NativeXComponent_GetXComponentId(component, id, &idLength);
    return id;
}

// DORMANT: 产品渲染走 entry 内联 XComponent + surfaceId；启用条件：entry 切换到 MpvPlayerView/libraryname 路径
// These three native surface callbacks only fire when an XComponent is
// created with libraryname='mpv_napi' (i.e. via MpvPlayerView). The product
// path (entry AVPlayer inline XComponent, no libraryname) never registers
// them, so ctx.window stays nullptr and sizes arrive via SetVideoSurfaceSize.
void OnSurfaceCreated(OH_NativeXComponent* component, void* window)
{
    uint64_t width = 0;
    uint64_t height = 0;
    OH_NativeXComponent_GetXComponentSize(component, window, &width, &height);
    const auto id = IdOf(component);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv", "surface created id=%{public}s window=%{public}p size=%{public}llu x %{public}llu",
                 id.c_str(), window, static_cast<unsigned long long>(width), static_cast<unsigned long long>(height));
    lockFor(id, [=](PlayerContext& ctx) {
        ctx.window = window;
        ctx.surfaceWidth = static_cast<int32_t>(width);
        ctx.surfaceHeight = static_cast<int32_t>(height);
    });
}

void OnSurfaceChanged(OH_NativeXComponent* component, void* window)
{
    uint64_t width = 0;
    uint64_t height = 0;
    OH_NativeXComponent_GetXComponentSize(component, window, &width, &height);
    const auto id = IdOf(component);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv", "surface changed id=%{public}s window=%{public}p size=%{public}llu x %{public}llu",
                 id.c_str(), window, static_cast<unsigned long long>(width), static_cast<unsigned long long>(height));
    lockFind(id, [=](PlayerContext& ctx) {
        ctx.window = window;
        ctx.surfaceWidth = static_cast<int32_t>(width);
        ctx.surfaceHeight = static_cast<int32_t>(height);
        // Propagate the new size to mpv so the VO reconfigures (and re-tags HDR)
        // instead of leaving the video at its old geometry.
        ApplySurfaceSize(ctx);
    });
}

void OnSurfaceDestroyed(OH_NativeXComponent* component, void* /*window*/)
{
    lockFind(IdOf(component), [](PlayerContext& ctx) {
        ctx.window = nullptr;
    });
}

napi_value SetVideoSurfaceSize(napi_env env, napi_callback_info info)
{
    size_t argc = 3; napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t width = 0;
    int32_t height = 0;
    napi_get_value_int32(env, args[1], &width);
    napi_get_value_int32(env, args[2], &height);
    const auto id = ToString(env, args[0]);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv", "surface size id=%{public}s size=%{public}d x %{public}d",
                 id.c_str(), width, height);
    lockFor(id, [=](PlayerContext& ctx) {
        if (width > 0 && height > 0) {
            ctx.surfaceWidth = width;
            ctx.surfaceHeight = height;
            // Only push surface size to MPV while an active media session is bound to a live surface.
            // When idle/stopped, the cached dimensions will be applied synchronously by LoadMedia.
            if (ctx.initialized && ctx.mpv && ctx.hasActiveMedia.load() && !ctx.surfaceId.empty()) {
                const uint64_t epoch = ctx.mediaEpoch.load();
                PostCommand(ctx, [width, height, epoch](PlayerContext& workerCtx) {
                    if (workerCtx.released.load() || workerCtx.mediaEpoch.load() != epoch
                        || !workerCtx.hasActiveMedia.load()) {
                        return;
                    }
                    if (workerCtx.appliedSurfaceWidth != width || workerCtx.appliedSurfaceHeight != height) {
                        ApplySurfaceSizeWithDims(workerCtx, width, height, false);
                    }
                });
            }
        }
    });
    return Undefined(env);
}

napi_value SetVideoSurfaceId(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const string surfaceId = argc > 1 ? ToString(env, args[1]) : "";
    const auto id = ToString(env, args[0]);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv", "surface id id=%{public}s surface=%{public}s",
                 id.c_str(), surfaceId.c_str());

    struct DetachFence {
        mutex m;
        condition_variable cv;
        bool done = false;
    };
    shared_ptr<DetachFence> detachFence;

    lockFor(id, [&](PlayerContext& ctx) {
        if (surfaceId.empty() || surfaceId == "0") {
            ctx.surfaceId.clear();
            ctx.window = nullptr;
            ctx.pendingLoad = false;
            if (ctx.initialized && ctx.mpv) {
                const bool detachActiveVo = ctx.hasActiveMedia.load();
                detachFence = make_shared<DetachFence>();
                PostCommand(ctx, [detachActiveVo, detachFence](PlayerContext& workerCtx) {
                    if (!workerCtx.released.load() && workerCtx.mpv && workerCtx.initialized) {
                        if (detachActiveVo && workerCtx.hasActiveMedia.load()) {
                            // Surface is being destroyed while media is still active:
                            // synchronously turn off video output so MPV destroys its VO
                            // and releases the OHNativeWindow before WMS tears it down.
                            SetMpvStringPropertySync(workerCtx, "vid", "no", "detach surface vid=no");
                            workerCtx.appliedVidSetting = "no";
                            workerCtx.surfaceDetachedVid = true;
                        }
                        workerCtx.appliedSurfaceId.clear();
                        workerCtx.appliedSurfaceWidth = 0;
                        workerCtx.appliedSurfaceHeight = 0;
                    }
                    {
                        const scoped_lock lock(detachFence->m);
                        detachFence->done = true;
                    }
                    detachFence->cv.notify_all();
                });
            }
            return;
        }
        const string previousSurfaceId = ctx.surfaceId;
        const bool surfaceChanged = surfaceId != previousSurfaceId;
        ctx.surfaceId = surfaceId;
        if (!ctx.pendingLoad || ctx.mediaUrl.empty()) {
            // Runtime surface redirect (e.g. PiP restore: a brand-new XComponent
            // hands us a fresh surfaceId while mpv is already initialized and
            // actively playing). NEVER trigger a lightweight wid hot-swap while
            // mpv is idle or stopping — pushing wid concurrently with stop/VO
            // teardown races with OHNativeWindow destruction and causes UAF.
            if (surfaceChanged && ctx.initialized && ctx.mpv
                && ctx.hasActiveMedia.load() && !ctx.mediaUrl.empty()) {
                OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv",
                             "surface redirect old=%{public}s new=%{public}s (lightweight swap)",
                             previousSurfaceId.c_str(), surfaceId.c_str());
                const uint64_t epoch = ctx.mediaEpoch.load();
                const string targetSurfaceId = surfaceId;
                const int32_t targetW = ctx.surfaceWidth;
                const int32_t targetH = ctx.surfaceHeight;
                const string desiredVid = ctx.userVidSetting;
                PostCommand(ctx, [epoch, targetSurfaceId, targetW, targetH, desiredVid](PlayerContext& workerCtx) {
                    if (workerCtx.released.load() || workerCtx.mediaEpoch.load() != epoch
                        || !workerCtx.hasActiveMedia.load()) {
                        return;
                    }
                    ApplyWindowOptionWithSurface(workerCtx, targetSurfaceId, true);
                    if (targetW > 0 && targetH > 0
                        && (workerCtx.appliedSurfaceWidth != targetW || workerCtx.appliedSurfaceHeight != targetH)) {
                        ApplySurfaceSizeWithDims(workerCtx, targetW, targetH, true);
                    }
                    if (workerCtx.surfaceDetachedVid || workerCtx.appliedVidSetting != desiredVid) {
                        SetMpvStringPropertySync(workerCtx, "vid", desiredVid, "restore vid on surface redirect");
                        workerCtx.appliedVidSetting = desiredVid;
                        workerCtx.surfaceDetachedVid = false;
                    }
                });
            }
            return;
        }
        const string url = ctx.mediaUrl;
        const int64_t requestedStartMs = ctx.mediaStartPositionMs;
        const uint64_t epoch = ctx.mediaEpoch.load();
        const string targetSurfaceId = surfaceId;
        const int32_t targetW = ctx.surfaceWidth;
        const int32_t targetH = ctx.surfaceHeight;
        const string desiredVid = ctx.userVidSetting;
        SetMediaStatus(ctx, kStatusLoading | kStatusBuffering | kStatusStalled, "load-pending-start");
        ctx.pendingLoad = false;
        PostCommand(ctx, [url, requestedStartMs, epoch, targetSurfaceId, targetW, targetH, desiredVid](PlayerContext& workerCtx) {
            if (workerCtx.released.load() || workerCtx.mediaEpoch.load() != epoch) {
                return;
            }
            if (!EnsureMpv(workerCtx)) {
                return;
            }
            if (workerCtx.mediaEpoch.load() != epoch) {
                return;
            }
            if (workerCtx.appliedSurfaceId != targetSurfaceId) {
                ApplyWindowOptionWithSurface(workerCtx, targetSurfaceId, true);
            }
            if (targetW > 0 && targetH > 0
                && (workerCtx.appliedSurfaceWidth != targetW || workerCtx.appliedSurfaceHeight != targetH)) {
                ApplySurfaceSizeWithDims(workerCtx, targetW, targetH, true);
            }
            if (workerCtx.surfaceDetachedVid || workerCtx.appliedVidSetting != desiredVid) {
                SetMpvStringPropertySync(workerCtx, "vid", desiredVid, "restore vid on pending load");
                workerCtx.appliedVidSetting = desiredVid;
                workerCtx.surfaceDetachedVid = false;
            }
            RunMpvCommand(workerCtx, BuildLoadFileCommand(url, requestedStartMs), "loadfile");
        });
    });

    // Wait outside gMutex for any preceding synchronous Stop() or vid=no on commandThread
    // to finish tearing down the old VO before ArkUI destroys the OHNativeWindow.
    // Bounded to 150ms so a stalled stream can never trigger AppFreeze.
    if (detachFence) {
        unique_lock<mutex> lock(detachFence->m);
        if (!detachFence->cv.wait_for(lock, chrono::milliseconds(150),
                                      [&detachFence]() { return detachFence->done; })) {
            OH_LOG_Print(LOG_APP, LOG_WARN, 0xFF00, "mpv",
                         "surface detach fence timed out after 150ms id=%{public}s", id.c_str());
        }
    }
    return Undefined(env);
}

napi_value ReleasePlayer(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const auto id = ToString(env, args[0]);
    unique_ptr<PlayerContext> player;
    {
        const scoped_lock lock(gMutex);
        auto it = gPlayers.find(id);
        if (it != gPlayers.end()) {
            player = move(it->second);
            gPlayers.erase(it);
        }
    }
    if (player) {
        player->released.store(true);
        // Destroy asynchronously off the UI thread so terminate_destroy + thread joins
        // can never stall ArkUI frame rendering.
        std::thread([p = move(player)]() mutable {
            DestroyMpv(*p);
            if (p->tsfn) {
                napi_release_threadsafe_function(p->tsfn, napi_tsfn_release);
                p->tsfn = nullptr;
            }
        }).detach();
    }
    return Undefined(env);
}

napi_value SetMedia(napi_env env, napi_callback_info info)
{
    size_t argc = 3; napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const string url = ToString(env, args[1]);
    int64_t startPositionMs = 0;
    if (argc > 2) {
        napi_get_value_int64(env, args[2], &startPositionMs);
    }
    lockFor(ToString(env, args[0]), [&](PlayerContext& ctx) {
        LoadMedia(ctx, url, startPositionMs);
    });
    return Undefined(env);
}

napi_value Play(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    lockFor(ToString(env, args[0]), [](PlayerContext& ctx) { SetPause(ctx, false); });
    return Undefined(env);
}

napi_value Pause(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    lockFor(ToString(env, args[0]), [](PlayerContext& ctx) { SetPause(ctx, true); });
    return Undefined(env);
}

napi_value Stop(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    lockFor(ToString(env, args[0]), [](PlayerContext& ctx) {
        ctx.mediaEpoch.fetch_add(1);
        ctx.hasActiveMedia.store(false);
        ctx.mediaUrl.clear();
        ctx.pendingLoad = false;
        ctx.mediaStartPositionMs = 0;
        ctx.state.store(kStateStopped);
        SetMediaStatus(ctx, kStatusNoMedia, "stop");
        if (!ctx.mpv || !ctx.initialized) {
            return;
        }
        PostCommand(ctx, [](PlayerContext& workerCtx) {
            if (workerCtx.released.load() || !workerCtx.mpv || !workerCtx.initialized) {
                return;
            }
            // Synchronous stop on commandThread guarantees MPV tears down its VO
            // and releases the previous OHNativeWindow before any subsequent
            // surface detach fence returns or LoadMedia binds a new surface.
            RunMpvCommandSync(workerCtx, {"stop"}, "stop");
            workerCtx.appliedSurfaceId.clear();
            workerCtx.appliedSurfaceWidth = 0;
            workerCtx.appliedSurfaceHeight = 0;
        });
    });
    return Undefined(env);
}

napi_value Prepare(napi_env env, napi_callback_info info)
{
    size_t argc = 2; napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t startPosition = 0;
    if (argc > 1) {
        napi_get_value_int64(env, args[1], &startPosition);
    }
    lockFor(ToString(env, args[0]), [=](PlayerContext& ctx) {
        if (startPosition > 0) {
            const uint64_t epoch = ctx.mediaEpoch.load();
            const string seconds = to_string(static_cast<double>(startPosition) / 1000.0);
            SetTransientBuffering(ctx, true, "prepare-seek-start");
            PostCommand(ctx, [seconds, epoch](PlayerContext& workerCtx) {
                if (workerCtx.released.load() || workerCtx.mediaEpoch.load() != epoch
                    || !workerCtx.hasActiveMedia.load()) {
                    return;
                }
                if (!EnsureMpv(workerCtx)) {
                    return;
                }
                RunMpvCommand(workerCtx, {"seek", seconds, "absolute+exact"}, "seek");
            });
        }
        ctx.mediaStatus.fetch_or(kStatusPrepared);
    });
    return Undefined(env);
}

napi_value SeekWithFlags(napi_env env, napi_callback_info info)
{
    size_t argc = 3; napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t ms = 0;
    napi_get_value_int64(env, args[1], &ms);
    bool keyframe = false;
    if (argc > 2) {
        napi_valuetype t = napi_undefined;
        if (napi_typeof(env, args[2], &t) == napi_ok && t == napi_boolean) {
            napi_get_value_bool(env, args[2], &keyframe);
        }
    }
    const string seekMode = keyframe ? "absolute+keyframes" : "absolute+exact";
    lockFor(ToString(env, args[0]), [=](PlayerContext& ctx) {
        if (!ctx.hasActiveMedia.load()) {
            return;
        }
        const uint64_t epoch = ctx.mediaEpoch.load();
        const string seconds = to_string(static_cast<double>(ms) / 1000.0);
        SetTransientBuffering(ctx, true, "seek-flags-command-start");
        PostCommand(ctx, [seconds, seekMode, epoch](PlayerContext& workerCtx) {
            if (workerCtx.released.load() || workerCtx.mediaEpoch.load() != epoch
                || !workerCtx.hasActiveMedia.load()) {
                return;
            }
            if (!EnsureMpv(workerCtx)) {
                return;
            }
            RunMpvCommand(workerCtx, {"seek", seconds, seekMode}, "seek");
        });
    });
    return Undefined(env);
}

napi_value SetPlaybackRate(napi_env env, napi_callback_info info)
{
    size_t argc = 2; napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    double rate = 1.0;
    napi_get_value_double(env, args[1], &rate);
    if (!std::isfinite(rate) || rate <= 0.0) {
        return Undefined(env);
    }
    lockFor(ToString(env, args[0]), [=](PlayerContext& ctx) {
        PostCommand(ctx, [rate](PlayerContext& workerCtx) {
            if (!EnsureMpv(workerCtx)) {
                return;
            }
            SetMpvDoubleProperty(workerCtx, "speed", rate, "set speed");
        });
    });
    return Undefined(env);
}

napi_value SetVolume(napi_env env, napi_callback_info info)
{
    size_t argc = 2; napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    double volume = 1.0;
    napi_get_value_double(env, args[1], &volume);
    lockFor(ToString(env, args[0]), [=](PlayerContext& ctx) {
        double mpvVolume = volume <= 1.0 ? volume * 100.0 : volume;
        PostCommand(ctx, [mpvVolume](PlayerContext& workerCtx) {
            if (!EnsureMpv(workerCtx)) {
                return;
            }
            SetMpvDoubleProperty(workerCtx, "volume", mpvVolume, "set volume");
        });
    });
    return Undefined(env);
}

napi_value SetProperty(napi_env env, napi_callback_info info)
{
    size_t argc = 3; napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const auto key = ToString(env, args[1]);
    const auto value = ToString(env, args[2]);
    lockFor(ToString(env, args[0]), [&](PlayerContext& ctx) { SetStringProperty(ctx, key.c_str(), value); });
    return Undefined(env);
}

napi_value GetProperty(napi_env env, napi_callback_info info)
{
    size_t argc = 2; napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const auto key = ToString(env, args[1]);
    const auto value = lockFor(ToString(env, args[0]), [&](PlayerContext& ctx) -> string {
        if (key.empty()) {
            return {};
        }
        if (key == "frame-drop-count" || key == "dropped-frame-count") {
            return std::to_string(ctx.frameDropCount.load());
        }
        if (key == "decoder-frame-drop-count" || key == "decoder-dropped-frame-count") {
            return std::to_string(ctx.decoderFrameDropCount.load());
        }
        if (key == "estimated-frame-number") {
            return std::to_string(ctx.estimatedFrameNumber.load());
        }
        if (key == "demuxer-cache-fw-bytes") {
            return std::to_string(ctx.lastCacheFwBytes.load());
        }
        if (key == "demuxer-cache-duration") {
            const int64_t bufferedMs = ctx.lastBufferedMs.load();
            char buf[32];
            snprintf(buf, sizeof(buf), "%.3f", static_cast<double>(bufferedMs) / 1000.0);
            return buf;
        }
        if (key == "cache-speed") {
            return std::to_string(ctx.lastCacheSpeedBps.load());
        }
        if (key == "avsync") {
            if (!ctx.hasAvSync.load()) {
                return {};
            }
            char buf[32];
            snprintf(buf, sizeof(buf), "%.6f", ctx.lastAvSyncSec.load());
            return buf;
        }
        if (key == "estimated-vf-fps") {
            char buf[32];
            snprintf(buf, sizeof(buf), "%.3f", ctx.lastEstimatedVfFps.load());
            return buf;
        }
        if (IsCachedInfoProp(key)) {
            const scoped_lock lock(ctx.cachedPropsMutex);
            auto it = ctx.cachedProps.find(key);
            return (it != ctx.cachedProps.end()) ? it->second : string{};
        }
        mpv_handle* handle = ctx.mpv;
        if (!handle || !Mpv().get_property_string) {
            return {};
        }
        char* val = Mpv().get_property_string(handle, key.c_str());
        if (!val) {
            return {};
        }
        string out(val);
        Mpv().free(val);
        return out;
    });
    napi_value result = nullptr;
    napi_create_string_utf8(env, value.c_str(), value.size(), &result);
    return result;
}

napi_value MpvCommand(napi_env env, napi_callback_info info)
{
    size_t argc = 2; napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    uint32_t cmdArgc = 0;
    napi_get_array_length(env, args[1], &cmdArgc);
    vector<string> cmdArgs;
    cmdArgs.reserve(cmdArgc);
    for (uint32_t i = 0; i < cmdArgc; ++i) {
        napi_value element = nullptr;
        napi_get_element(env, args[1], i, &element);
        cmdArgs.push_back(ToString(env, element));
    }
    lockFor(ToString(env, args[0]), [cmdArgs = move(cmdArgs)](PlayerContext& ctx) {
        PostCommand(ctx, [cmdArgs](PlayerContext& workerCtx) {
            if (!EnsureMpv(workerCtx)) return;
            RunMpvCommand(workerCtx, cmdArgs, cmdArgs.empty() ? "command" : cmdArgs[0].c_str());
        });
    });
    return Undefined(env);
}

napi_value GetPosition(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const auto pos = lockFor(ToString(env, args[0]), [](PlayerContext& ctx) {
        return ctx.lastPositionMs.load();
    });
    napi_value result = nullptr;
    napi_create_int64(env, pos, &result);
    return result;
}

napi_value GetSeekableRangesJson(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const auto json = lockFor(ToString(env, args[0]), [](PlayerContext& ctx) {
        const scoped_lock lock(ctx.cacheRangesMutex);
        return ctx.seekableRangesJson;
    });
    napi_value result = nullptr;
    napi_create_string_utf8(env, json.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value GetState(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const auto state = lockFor(ToString(env, args[0]), [](PlayerContext& ctx) {
        return ctx.mediaUrl.empty() ? kStateStopped : ctx.state.load();
    });
    napi_value result = nullptr;
    napi_create_int32(env, state, &result);
    return result;
}

napi_value GetMediaStatus(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const auto status = lockFor(ToString(env, args[0]), [](PlayerContext& ctx) {
        return BuildMediaStatus(ctx);
    });
    napi_value result = nullptr;
    napi_create_int32(env, status, &result);
    return result;
}

napi_value GetMediaInfo(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t duration = 0;
    unordered_map<string, string> snapshot;
    lockFor(ToString(env, args[0]), [&](PlayerContext& ctx) {
        duration = ctx.lastDurationMs.load();
        const scoped_lock lock(ctx.cachedPropsMutex);
        snapshot = ctx.cachedProps;
    });
    MpvPropReader reader = [snapshot = move(snapshot)](const char* name) -> std::string {
        if (!name) return {};
        auto it = snapshot.find(name);
        return (it != snapshot.end()) ? it->second : std::string{};
    };
    return MediaInfoToNapi(env, duration, reader);
}

napi_value GetDuration(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const auto dur = lockFor(ToString(env, args[0]), [](PlayerContext& ctx) {
        return ctx.lastDurationMs.load();
    });
    napi_value result = nullptr;
    napi_create_int64(env, dur, &result);
    return result;
}

napi_value SetEventCallback(napi_env env, napi_callback_info info)
{
    size_t argc = 2; napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    napi_value resourceName;
    napi_create_string_utf8(env, "mpvEvent", NAPI_AUTO_LENGTH, &resourceName);
    lockFor(ToString(env, args[0]), [&](PlayerContext& ctx) {
        if (ctx.tsfn) {
            napi_release_threadsafe_function(ctx.tsfn, napi_tsfn_release);
            ctx.tsfn = nullptr;
        }
        // Bounded queue (128): a wedged JS thread must not grow memory without
        // limit; PushEvent drops and frees payloads when the queue is full.
        napi_create_threadsafe_function(env, args[1], nullptr, resourceName, 128, 1,
            nullptr, nullptr, nullptr,
            [](napi_env tEnv, napi_value jsCb, void*, void* data) {
                auto* evt = static_cast<TsfnEvent*>(data);
                napi_value argv[2];
                napi_create_int32(tEnv, evt->type, &argv[0]);
                napi_create_int64(tEnv, evt->value, &argv[1]);
                napi_value global;
                napi_get_global(tEnv, &global);
                napi_call_function(tEnv, global, jsCb, 2, argv, nullptr);
                delete evt;
            }, &ctx.tsfn);
    });
    return Undefined(env);
}

napi_value SetStatsObservationEnabled(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    bool enabled = false;
    if (argc > 1) {
        napi_get_value_bool(env, args[1], &enabled);
    }
    lockFor(ToString(env, args[0]), [enabled](PlayerContext& ctx) {
        ctx.statsObserveEnabled.store(enabled);
        if (ctx.initialized && ctx.mpv) {
            PostCommand(ctx, [enabled](PlayerContext& workerCtx) {
                ApplyStatsObservation(workerCtx, enabled);
            });
        }
    });
    return Undefined(env);
}

napi_value IsPlaying(napi_env env, napi_callback_info info)
{
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const auto playing = lockFor(ToString(env, args[0]), [](PlayerContext& ctx) {
        return !ctx.mediaUrl.empty() && ctx.state.load() == kStatePlaying;
    });
    napi_value result = nullptr;
    napi_get_boolean(env, playing, &result);
    return result;
}

// Process-level proxy env for the vendored FFmpeg: MPV's direct fetches (HLS
// master/segment playlists, sub-add subtitle downloads) bypass libmpv options
// but FFmpeg's http protocol honors http_proxy / no_proxy. A non-empty URL is
// installed as http_proxy (may embed user:pass for an authenticated upstream);
// no_proxy pins the local loopback endpoints (LocalMediaProxy, SOCKS5 bridge)
// so they always stay direct. An empty string clears both. Never log the full
// URL — it may carry credentials; only the host:port tail is logged.
napi_value SetHttpProxyEnv(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1] = { nullptr };
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    std::string url;
    if (argc >= 1 && argv[0] != nullptr) {
        url = ToString(env, argv[0]);
    }
    if (url.empty()) {
        unsetenv("http_proxy");
        unsetenv("no_proxy");
        OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv", "http_proxy env cleared");
    } else {
        setenv("http_proxy", url.c_str(), 1);
        setenv("no_proxy", "127.0.0.1,localhost", 1);
        // Redact userinfo: log only the part after the last '@'.
        const std::string::size_type at = url.rfind('@');
        const std::string safe = (at == std::string::npos) ? url : url.substr(at + 1);
        OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv", "http_proxy env set: %{public}s", safe.c_str());
    }
    return Undefined(env);
}

napi_value RegisterDirectStream(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    std::string specJson = (argc >= 1 && argv[0]) ? ToString(env, argv[0]) : "";
    const std::string streamUrl = yp_stream::MpvStreamBridge::Instance().RegisterDirectStreamJson(specJson);
    napi_value result = nullptr;
    napi_create_string_utf8(env, streamUrl.c_str(), streamUrl.size(), &result);
    return result;
}

napi_value RegisterHlsStream(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    std::string specJson = (argc >= 1 && argv[0]) ? ToString(env, argv[0]) : "";
    const std::string streamUrl = yp_stream::MpvStreamBridge::Instance().RegisterHlsStreamJson(specJson);
    napi_value result = nullptr;
    napi_create_string_utf8(env, streamUrl.c_str(), streamUrl.size(), &result);
    return result;
}

napi_value UnregisterStream(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    if (argc >= 1 && argv[0]) {
        yp_stream::MpvStreamBridge::Instance().UnregisterStream(ToString(env, argv[0]));
    }
    return Undefined(env);
}

napi_value UpdateStreamProxy(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    if (argc >= 1 && argv[0]) {
        yp_stream::MpvStreamBridge::Instance().UpdateProxyJson(ToString(env, argv[0]));
    }
    return Undefined(env);
}

napi_value AbortAllStreams(napi_env env, napi_callback_info /*info*/)
{
    yp_stream::MpvStreamBridge::Instance().AbortAllInFlight();
    return Undefined(env);
}

napi_value ResetStreamErrors(napi_env env, napi_callback_info /*info*/)
{
    yp_stream::MpvStreamBridge::Instance().ResetErrorState();
    return Undefined(env);
}

napi_value GetStreamMetrics(napi_env env, napi_callback_info /*info*/)
{
    const yp_stream::StreamMetrics m = yp_stream::MpvStreamBridge::Instance().SnapshotMetrics();
    napi_value obj = nullptr;
    napi_create_object(env, &obj);
    napi_value vSpeed = nullptr, vBytes = nullptr, vRetry = nullptr, vHttp = nullptr, vErr = nullptr;
    napi_create_int64(env, m.networkSpeedBps, &vSpeed);
    napi_create_int64(env, m.totalBytesRead, &vBytes);
    napi_create_int32(env, m.retryCount, &vRetry);
    napi_create_int32(env, m.lastHttpStatus, &vHttp);
    napi_create_int32(env, m.errorCategory, &vErr);
    napi_set_named_property(env, obj, "networkSpeedBps", vSpeed);
    napi_set_named_property(env, obj, "totalBytesRead", vBytes);
    napi_set_named_property(env, obj, "retryCount", vRetry);
    napi_set_named_property(env, obj, "lastHttpStatus", vHttp);
    napi_set_named_property(env, obj, "errorCategory", vErr);
    return obj;
}

napi_value Init(napi_env env, napi_value exports)
{
    RegisterLogHandlerOnce();
    // Auto-probe on module load: proves the ffmpeg static libs linked and are
    // callable. Look for "ffmpeg probe:" in the log right after app start —
    // no frontend call needed.
    {
        const char* ver = av_version_info();
        unsigned int v = avformat_version();
        OH_LOG_Print(LOG_APP, LOG_INFO, 0xFF00, "mpv",
                     "ffmpeg probe: %{public}s (avformat %u.%u.%u)",
                     ver ? ver : "?", v >> 16, (v >> 8) & 0xff, v & 0xff);
    }
    bool hasXComponent = false;
    if (napi_has_named_property(env, exports, OH_NATIVE_XCOMPONENT_OBJ, &hasXComponent) == napi_ok && hasXComponent) {
        napi_value xcompInstance = nullptr;
        if (napi_get_named_property(env, exports, OH_NATIVE_XCOMPONENT_OBJ, &xcompInstance) == napi_ok) {
            napi_valuetype valueType = napi_undefined;
            napi_typeof(env, xcompInstance, &valueType);
            if (valueType != napi_undefined && valueType != napi_null) {
                OH_NativeXComponent* nativeXComponent = nullptr;
                napi_unwrap(env, xcompInstance, (void**)&nativeXComponent);
                if (nativeXComponent) {
                    lockFor(IdOf(nativeXComponent), nullptr);

                    static OH_NativeXComponent_Callback callbacks {};
                    callbacks.OnSurfaceCreated = OnSurfaceCreated;
                    callbacks.OnSurfaceChanged = OnSurfaceChanged;
                    callbacks.OnSurfaceDestroyed = OnSurfaceDestroyed;
                    callbacks.DispatchTouchEvent = nullptr;
                    OH_NativeXComponent_RegisterCallback(nativeXComponent, &callbacks);
                }
            }
        }
    }

    napi_property_descriptor descriptors[] = {
        {"releasePlayer", nullptr, ReleasePlayer, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setMedia", nullptr, SetMedia, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"play", nullptr, Play, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"pause", nullptr, Pause, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"prepare", nullptr, Prepare, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"seekWithFlags", nullptr, SeekWithFlags, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setPlaybackRate", nullptr, SetPlaybackRate, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setVolume", nullptr, SetVolume, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setProperty", nullptr, SetProperty, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getProperty", nullptr, GetProperty, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getPosition", nullptr, GetPosition, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getSeekableRangesJson", nullptr, GetSeekableRangesJson, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getState", nullptr, GetState, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getMediaStatus", nullptr, GetMediaStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getMediaInfo", nullptr, GetMediaInfo, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"isPlaying", nullptr, IsPlaying, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setVideoSurfaceSize", nullptr, SetVideoSurfaceSize, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setVideoSurfaceId", nullptr, SetVideoSurfaceId, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setHttpProxyEnv", nullptr, SetHttpProxyEnv, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getDuration", nullptr, GetDuration, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setEventCallback", nullptr, SetEventCallback, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setStatsObservationEnabled", nullptr, SetStatsObservationEnabled, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"command", nullptr, MpvCommand, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"registerDirectStream", nullptr, RegisterDirectStream, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"registerHlsStream", nullptr, RegisterHlsStream, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"unregisterStream", nullptr, UnregisterStream, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"updateStreamProxy", nullptr, UpdateStreamProxy, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"abortAllStreams", nullptr, AbortAllStreams, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"resetStreamErrors", nullptr, ResetStreamErrors, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getStreamMetrics", nullptr, GetStreamMetrics, nullptr, nullptr, nullptr, napi_default, nullptr},
    };

    napi_define_properties(env, exports, std::size(descriptors), descriptors);
    RegisterMuxModule(env, exports);
    RegisterHwdecProbeModule(env, exports);
    return exports;
}

NAPI_MODULE(mpv_napi, Init)

} // namespace
