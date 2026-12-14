// lsm-session-bench: runs LSM's window session (the Streamer of `lsm run --independent`) without
// SDL windows against the running macOS runtime, and times what a user feels:
//   keys   a key typed into <bundle>'s window until its changed pixels reach the presenter
//   moves  how many pointer moves the session had to ask LSMCapture about
// Stop `lsm run` first: LSMCapture serves one video connection. LSM_PROTOCOL=1 measures the
// session as LSM before protocol 2 ran it.
//
//   lsm-session-bench com.apple.TextEdit 40
#include "streamer.hpp"
#include "util.hpp"

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <iostream>
#include <map>
#include <mutex>
#include <optional>
#include <sstream>

using namespace lsm::lnx;

namespace {
using Clock = std::chrono::steady_clock;

class Recorder : public Presenter {
public:
    void upsert(const GuestWindow&, double) override {}
    void destroy(uint32_t) override {}
    void guest_clipboard(const std::string&) override {}
    // A whole frame counts only when its pixels differ from the last one: protocol 1 sends
    // frames whether or not anything changed.
    void present(uint32_t wid, int, int, std::vector<uint8_t>&& px) override {
        bool changed;
        size_t bytes = 0;
        {
            std::lock_guard lock(mu_);
            auto& last = frames_[wid];
            changed = last != px;
            last = std::move(px);
            bytes = last.size();
        }
        seen(wid, bytes, true, changed);
    }
    void present_rects(uint32_t wid, int, int, std::vector<PixelRect>&&, std::vector<uint8_t>&& px) override { seen(wid, px.size(), false, true); }

    // Waits for a frame of wid presented after `after`; returns when it came.
    std::optional<Clock::time_point> wait(uint32_t wid, Clock::time_point after, int ms) {
        std::unique_lock lock(mu_);
        cv_.wait_for(lock, std::chrono::milliseconds(ms), [&] { return last_[wid] > after; });
        if (last_[wid] > after) return last_[wid];
        return std::nullopt;
    }
    std::string summary() {
        std::lock_guard lock(mu_);
        char buf[160];
        std::snprintf(buf, sizeof buf, "%zu full frames, %zu region updates, %.2f MiB of pixels handed on", full_, partial_, bytes_ / 1048576.0);
        return buf;
    }

private:
    void seen(uint32_t wid, size_t bytes, bool full, bool changed) {
        {
            std::lock_guard lock(mu_);
            if (changed) last_[wid] = Clock::now();
            (full ? full_ : partial_)++;
            bytes_ += bytes;
        }
        cv_.notify_all();
    }
    std::mutex mu_;
    std::condition_variable cv_;
    std::map<uint32_t, Clock::time_point> last_;
    std::map<uint32_t, std::vector<uint8_t>> frames_;
    size_t full_ = 0, partial_ = 0, bytes_ = 0;
};

uint64_t field(const std::string& json, const std::string& key) {
    auto p = json.find("\"" + key + "\":");
    return p == std::string::npos ? 0 : std::stoull(json.substr(p + key.size() + 3));
}

// The first ordinary window of `bundle` in the session's debug JSON, with its size.
uint32_t window_of(const std::string& json, const std::string& bundle, int& w, int& h) {
    const uint32_t focused = uint32_t(field(json, "focus"));
    uint32_t first = 0;
    int fw = 0, fh = 0;
    for (size_t p = 0; (p = json.find("{\"wid\":", p)) != std::string::npos; ++p) {
        const auto end = json.find('}', p);
        const std::string item = json.substr(p, end - p);
        if (item.find("\"bundle\":\"" + bundle + "\"") == std::string::npos ||
            item.find("\"kind\":\"window\"") == std::string::npos) continue;
        const uint32_t id = uint32_t(field(item, "wid"));
        const int iw = int(field(item, "w")), ih = int(field(item, "h"));
        if (id == focused) { w = iw; h = ih; return id; }
        if (!first) { first = id; fw = iw; fh = ih; }
    }
    w = fw; h = fh;
    return first;
}

void stats(const char* what, std::vector<double> v) {
    if (v.empty()) { std::printf("%s: no samples\n", what); return; }
    std::sort(v.begin(), v.end());
    auto at = [&](double q) { return v[std::min(v.size() - 1, size_t(q * v.size()))]; };
    std::printf("%s: n=%zu p50 %.1f ms, p90 %.1f ms, max %.1f ms\n", what, v.size(), at(0.5), at(0.9), v.back());
}
} // namespace

int main(int argc, char** argv) {
    if (argc != 3) { std::cerr << "usage: lsm-session-bench <bundle id> <keys>\n"; return 2; }
    const std::string bundle = argv[1];
    const int n = std::atoi(argv[2]);
    Recorder out;
    Streamer st(out, default_vm(), 2222, CaptureMode::Independent);
    const auto t0 = Clock::now();
    st.start();
    for (int i = 0; i < 300 && !st.watching(); ++i) sleep_ms(50);
    if (!st.watching()) { std::cerr << "no capture: " << st.capture_error() << "\n"; return 1; }
    std::printf("capture connected after %.0f ms\n", std::chrono::duration<double, std::milli>(Clock::now() - t0).count());
    std::string err;
    if (!st.launch_app(bundle, err)) { std::cerr << "open: " << err << "\n"; return 1; }
    uint32_t wid = 0;
    int w = 0, h = 0;
    for (int i = 0; i < 200 && !wid; ++i) { sleep_ms(50); wid = window_of(st.debug_json(), bundle, w, h); }
    if (!wid) { std::cerr << "no window of " << bundle << "\n"; return 1; }
    // Raise and focus the target window first, then click into its middle so it has keyboard focus.
    st.focus(wid);
    sleep_ms(250);
    st.mouse_button(wid, w / 2.0, h / 2.0, 0, true);
    st.mouse_button(wid, w / 2.0, h / 2.0, 0, false);
    for (int i = 0; i < 40 && uint32_t(field(st.debug_json(), "focus")) != wid; ++i) sleep_ms(50);
    auto json = st.debug_json();
    if (std::getenv("LSM_BENCH_VERBOSE")) std::printf("%s\n", json.c_str());
    std::printf("protocol %llu, focus %llu, window %u (%dx%d)\n", (unsigned long long)field(json, "protocol"),
                (unsigned long long)field(json, "focus"), wid, w, h);

    std::vector<double> typed;
    const char* letters[] = {"a", "s", "d", "f"};
    for (int i = 0; i < n; ++i) {
        const auto start = Clock::now();
        st.key(wid, letters[i % 4], true);
        sleep_ms(20);
        st.key(wid, letters[i % 4], false);
        if (auto when = out.wait(wid, start, 2000)) typed.push_back(std::chrono::duration<double, std::milli>(*when - start).count());
        sleep_ms(250);
    }
    for (int i = 0; i < n; ++i) { st.key(wid, "backspace", true); st.key(wid, "backspace", false); sleep_ms(20); }
    sleep_ms(500);
    stats("key to changed pixels in the presenter", typed);

    json = st.debug_json();
    const auto asked = field(json, "input_asked"), direct = field(json, "input_direct");
    for (int i = 0; i < 200; ++i) { st.mouse_move(wid, w * (0.2 + 0.6 * (i % 50) / 50.0), h * 0.5); sleep_ms(4); }
    sleep_ms(500);
    json = st.debug_json();
    std::printf("200 pointer moves: %llu asked LSMCapture, %llu sent directly\n",
                (unsigned long long)(field(json, "input_asked") - asked), (unsigned long long)(field(json, "input_direct") - direct));
    std::printf("%s\n", out.summary().c_str());
    st.stop();
    return 0;
}
