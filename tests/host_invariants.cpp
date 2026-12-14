// Unit tests for Linux host Streamer & SdlPresenter invariants (no VM or display required).
#include "qmp.hpp"
#include "sdl_presenter.hpp"
#include "streamer.hpp"

#include <cstdlib>
#include <iostream>
#include <set>
#include <string>
#include <vector>

namespace lsm::lnx {

struct StreamerTestPeer {
    static void set_screen(Streamer& s, int w, int h) {
        std::lock_guard lock(s.mu_);
        s.screen_w_ = w;
        s.screen_h_ = h;
    }
    static void set_protocol_focus(Streamer& s, int proto, uint32_t focus) {
        s.protocol_.store(proto);
        s.focus_.store(focus);
    }
    static void put_win(Streamer& s, const GuestWindow& g) {
        std::lock_guard lock(s.mu_);
        Streamer::Win w;
        static_cast<GuestWindow&>(w) = g;
        s.wins_[g.wid] = std::move(w);
    }
    static bool direct_point(const Streamer& s, uint32_t wid, int x, int y, int& gx, int& gy) {
        return s.direct_point(wid, x, y, gx, gy);
    }
    static bool keyboard_target(const Streamer& s, uint32_t wid) {
        return s.keyboard_target(wid);
    }
};

} // namespace lsm::lnx

namespace {

using namespace lsm::lnx;

class NullPresenter : public Presenter {
public:
    void upsert(const GuestWindow&, double) override {}
    void destroy(uint32_t) override {}
    void present(uint32_t, int, int, std::vector<uint8_t>&&) override {}
    void guest_clipboard(const std::string&) override {}
};

void check(bool passed, const char* message) {
    if (!passed) {
        std::cerr << "FAIL: " << message << '\n';
        std::exit(1);
    }
}

} // namespace

int main() {
    NullPresenter out;
    Streamer st(out, "lsm-test", 2222, CaptureMode::Independent);
    StreamerTestPeer::set_screen(st, 1920, 1080);
    StreamerTestPeer::set_protocol_focus(st, 2, 67);

    // 1. Primary Aside window (normal) with traffic lights.
    GuestWindow aside{.wid=67, .pid=1919, .layer=0, .z=0, .x=0, .y=31, .w=945, .h=1034,
                      .owner="Aside", .bundle="at.studio.AsideBrowser", .kind=WindowKind::Window,
                      .independent=true};
    aside.buttons = parse_buttons("9,9,14,16,1/29,9,14,16,1/49,9,14,16,1");
    StreamerTestPeer::put_win(st, aside);

    check(st.hit_test(67, 15, 16) == Streamer::Hit::Close, "Close traffic light hits Hit::Close");
    check(st.hit_test(67, 35, 16) == Streamer::Hit::Minimize, "Minimize traffic light hits Hit::Minimize");
    check(st.hit_test(67, 55, 16) == Streamer::Hit::Zoom, "Zoom traffic light hits Hit::Zoom");
    check(st.hit_test(67, 100, 100) == Streamer::Hit::Content, "Below titlebar hits Hit::Content");

    // 2. Layer-0 inline menu & nested submenu (empty buttons, no frames_ entry): top 52px MUST be Hit::Content.
    GuestWindow menu{.wid=1232, .pid=1919, .layer=0, .z=1, .x=6, .y=557, .w=240, .h=469,
                     .parent=67, .kind=WindowKind::Menu, .independent=true};
    GuestWindow submenu{.wid=1233, .pid=1919, .layer=0, .z=2, .x=248, .y=726, .w=300, .h=72,
                        .parent=1232, .kind=WindowKind::Menu, .independent=true};
    GuestWindow sheet{.wid=1374, .pid=1919, .layer=0, .z=3, .x=100, .y=80, .w=600, .h=400,
                      .parent=67, .kind=WindowKind::Dialog, .independent=true, .modal=true};
    GuestWindow setup{.wid=2000, .pid=200, .layer=0, .z=0, .x=0, .y=31, .w=800, .h=600,
                      .owner="Setup Assistant", .bundle="com.apple.SetupAssistant",
                      .kind=WindowKind::Window, .independent=true};
    StreamerTestPeer::put_win(st, menu);
    StreamerTestPeer::put_win(st, submenu);
    StreamerTestPeer::put_win(st, sheet);
    StreamerTestPeer::put_win(st, setup);

    for (uint32_t wid : {uint32_t(1232), uint32_t(1233), uint32_t(1374), uint32_t(2000)}) {
        check(st.hit_test(wid, 49, 26) == Streamer::Hit::Content,
              "Layer-0 menu/submenu/sheet/SetupAssistant at (49,26) must return Hit::Content (not Minimize)");
        check(st.hit_test(wid, 10, 10) == Streamer::Hit::Content,
              "Layer-0 menu/submenu/sheet/SetupAssistant at (10,10) must return Hit::Content (not Chrome)");
        check(st.hit_test(wid, 150, 20) == Streamer::Hit::Content,
              "Layer-0 menu/submenu/sheet/SetupAssistant at (150,20) must return Hit::Content (not Chrome)");
    }

    // 3. direct_point() ignores overlapping Overlay, Tooltip, and child Suggestion, but respects blocking windows.
    NullPresenter out2;
    Streamer st2(out2, "lsm-test2", 2222, CaptureMode::Independent);
    StreamerTestPeer::set_screen(st2, 1920, 1080);
    StreamerTestPeer::set_protocol_focus(st2, 2, 67);
    StreamerTestPeer::put_win(st2, aside);

    GuestWindow child_sugg{.wid=1279, .pid=1919, .layer=0, .z=5, .x=11, .y=42, .w=66, .h=20,
                           .parent=67, .kind=WindowKind::Suggestion, .independent=true};
    GuestWindow overlay{.wid=1280, .pid=1919, .layer=3, .z=6, .x=100, .y=100, .w=100, .h=100,
                        .parent=67, .kind=WindowKind::Overlay, .independent=true};
    GuestWindow tooltip{.wid=1281, .pid=1919, .layer=3, .z=7, .x=250, .y=100, .w=120, .h=40,
                        .parent=67, .kind=WindowKind::Tooltip, .independent=true};
    GuestWindow blocker{.wid=99, .pid=2000, .layer=0, .z=8, .x=400, .y=200, .w=300, .h=300,
                        .kind=WindowKind::Window, .independent=true};
    StreamerTestPeer::put_win(st2, child_sugg);
    StreamerTestPeer::put_win(st2, overlay);
    StreamerTestPeer::put_win(st2, tooltip);
    StreamerTestPeer::put_win(st2, blocker);

    int gx = 0, gy = 0;
    check(StreamerTestPeer::direct_point(st2, 67, 20, 15, gx, gy) && gx == 20 && gy == 46,
          "direct_point must not be blocked by overlapping child Suggestion (66x20)");
    check(StreamerTestPeer::direct_point(st2, 67, 120, 90, gx, gy) && gx == 120 && gy == 121,
          "direct_point must not be blocked by overlapping Overlay");
    check(StreamerTestPeer::direct_point(st2, 67, 270, 80, gx, gy) && gx == 270 && gy == 111,
          "direct_point must not be blocked by overlapping Tooltip");
    check(!StreamerTestPeer::direct_point(st2, 67, 450, 250, gx, gy),
          "direct_point must return false under an overlapping independent Window");

    // 4. keyboard_target(): parent menu stays hoverable when child submenu has focus; modal blocks parent.
    StreamerTestPeer::put_win(st2, menu);
    StreamerTestPeer::put_win(st2, submenu);
    StreamerTestPeer::set_protocol_focus(st2, 2, 1233);
    check(StreamerTestPeer::keyboard_target(st2, 1232),
          "Parent menu stays a keyboard/hover target while its nested submenu holds focus");
    StreamerTestPeer::set_protocol_focus(st2, 2, 67);
    StreamerTestPeer::put_win(st2, sheet);
    check(!StreamerTestPeer::keyboard_target(st2, 67) && StreamerTestPeer::keyboard_target(st2, 1374),
          "Modal sheet blocks its parent and takes keyboard target");

    // 5. scancode_to_qcode() mappings including Korean LANG1/LANG2 and F13..F24.
    check(std::string(scancode_to_qcode(SDL_SCANCODE_LANG1)) == "caps_lock",
          "LANG1 maps to caps_lock");
    check(std::string(scancode_to_qcode(SDL_SCANCODE_LANG2)) == "lang2",
          "LANG2 maps to lang2");
    check(std::string(scancode_to_qcode(SDL_SCANCODE_LCTRL)) == "meta_l",
          "LCTRL maps to macOS Command (meta_l)");
    check(std::string(scancode_to_qcode(SDL_SCANCODE_LGUI)) == "ctrl",
          "LGUI maps to macOS Control (ctrl)");
    for (int i = 0; i < 12; ++i) {
        const auto sc = static_cast<SDL_Scancode>(SDL_SCANCODE_F13 + i);
        const char* q = scancode_to_qcode(sc);
        const std::string want = "f" + std::to_string(13 + i);
        check(q && want == q, "F13..F24 map to f13..f24");
    }

    // 6. Wheel batching via input_commands() never puts wheel down+up in the same QMP command.
    std::vector<std::string> batch;
    batch.push_back("M{\"type\":\"abs\",\"data\":{\"axis\":\"x\",\"value\":100}},{\"type\":\"abs\",\"data\":{\"axis\":\"y\",\"value\":200}}");
    for (int i = 0; i < 5; ++i) {
        batch.push_back("E{\"type\":\"btn\",\"data\":{\"down\":true,\"button\":\"wheel-down\"}}");
        batch.push_back("E{\"type\":\"btn\",\"data\":{\"down\":false,\"button\":\"wheel-down\"}}");
    }
    const auto cmds = input_commands(batch);
    check(cmds.size() == 10, "5 wheel ticks produce 10 separate QMP input-send-event commands");
    for (const auto& cmd : cmds) {
        const auto first = cmd.find("wheel-down");
        check(first != std::string::npos && cmd.find("wheel-down", first + 1) == std::string::npos,
              "No QMP command may contain two events for the same wheel button");
    }

    std::cout << "host_invariants: all checks passed\n";
    return 0;
}
