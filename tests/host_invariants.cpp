// Unit tests for Linux host Streamer & SdlPresenter invariants (no VM or display required).
#include "qmp.hpp"
#include "sdl_presenter.hpp"
#include "streamer.hpp"

#include <cmath>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <limits>
#include <unistd.h>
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

    // 7. Smooth scroll pixel-delta conversion (scale 36 px/tick, clamp +/-1200, non-zero rounding).
    check(scroll_delta_px(0.0) == 0, "scroll_delta_px(0) == 0");
    check(scroll_delta_px(std::numeric_limits<double>::quiet_NaN()) == 0, "scroll_delta_px(NaN) == 0");
    check(scroll_delta_px(std::numeric_limits<double>::infinity()) == 0, "scroll_delta_px(Inf) == 0");
    check(scroll_delta_px(1.0) == 36 && scroll_delta_px(-1.0) == -36, "scroll_delta_px(+/-1) == +/-36");
    check(scroll_delta_px(0.25) == 9 && scroll_delta_px(-0.25) == -9, "scroll_delta_px(+/-0.25) == +/-9");
    check(scroll_delta_px(0.005) == 1 && scroll_delta_px(-0.005) == -1,
          "scroll_delta_px rounds tiny non-zero trackpad deltas to +/-1");
    check(scroll_delta_px(100.0) == 1200 && scroll_delta_px(-100.0) == -1200,
          "scroll_delta_px clamps extreme flings to +/-1200");

    // 8. CGEventPost INPUT 1 wire protocol & QMP fallback classification.
    check(format_guest_scroll(67, 120, 340, -18, 36) == "scroll 67 120 340 -18 36",
          "format_guest_scroll wire syntax");
    check(format_guest_button(67, 120, 340, 0, true) == "btn 67 120 340 0 1" &&
          format_guest_button(67, 120, 340, 2, false) == "btn 67 120 340 2 0",
          "format_guest_button wire syntax");
    check(format_guest_move(67, 120, 340) == "move 67 120 340",
          "format_guest_move wire syntax");
    check(format_guest_key(67, "a", true) == "evkey 67 a 1" &&
          format_guest_key(67, "meta_l", false) == "evkey 67 meta_l 0",
          "format_guest_key wire syntax");
    check(should_use_guest_key("a", true, 2), "normal keys use guest CGEventPost on protocol 2");
    check(!should_use_guest_key("caps_lock", true, 2),
          "caps_lock must bypass guest CGEventPost so QMP HID handles 120ms 한/영 toggle");
    check(!should_use_guest_key("a", true, 1) && !should_use_guest_key("a", false, 2),
          "guest CGEventPost disabled on protocol < 2 or when unsupported");
    check(classify_guest_key_reply("OK") == GuestReplyAction::Done &&
          classify_guest_key_reply("SEC") == GuestReplyAction::FallbackQmp &&
          classify_guest_key_reply("") == GuestReplyAction::FallbackQmp &&
          classify_guest_key_reply("NO") == GuestReplyAction::Reject,
          "classify_guest_key_reply routes SEC/empty to QMP and NO to Reject");
    check(classify_guest_pointer_reply("OK") == GuestReplyAction::Done &&
          classify_guest_pointer_reply("SEC") == GuestReplyAction::FallbackQmp &&
          classify_guest_pointer_reply("NO") == GuestReplyAction::FallbackQmp &&
          classify_guest_pointer_reply("") == GuestReplyAction::FallbackQmp,
          "classify_guest_pointer_reply falls back to QMP on SEC/NO/empty");

    // 9. Software 2D renderer auto-selection & SDL3 "software" blend mode verification.
    check(is_software_drm_vendor("0x1af4\n") && is_software_drm_vendor("0x1234") &&
          is_software_drm_vendor("0x1b36") && is_software_drm_vendor("0x15ad") &&
          is_software_drm_vendor(""),
          "VirtIO/QEMU/QXL/VMware/empty DRM vendors classify as software");
    check(!is_software_drm_vendor("0x8086\n") && !is_software_drm_vendor("0x1002\n") &&
          !is_software_drm_vendor("0x10de\n"),
          "Intel/AMD/NVIDIA DRM vendors classify as hardware");
    check(preferred_sdl_renderer("", false) == "software",
          "No HW DRM render node defaults to SDL software renderer");
    check(preferred_sdl_renderer("auto", false) == "software",
          "LSM_RENDERER=auto without HW DRM defaults to software");
    check(preferred_sdl_renderer("", true).empty(),
          "HW DRM render node leaves renderer auto (nullptr)");
    check(preferred_sdl_renderer("", true, true) == "software",
          "LIBGL_ALWAYS_SOFTWARE forces software renderer");
    check(preferred_sdl_renderer("opengl", false) == "opengl" &&
          preferred_sdl_renderer("software", true) == "software",
          "Explicit LSM_RENDERER override always wins");

    // Test has_hardware_drm_render_node() against synthetic sysfs directories.
    {
        namespace fs = std::filesystem;
        const fs::path base = fs::temp_directory_path() / ("lsm-drm-test-" + std::to_string(getpid()));
        std::error_code ec;
        fs::remove_all(base, ec);
        fs::create_directories(base / "renderD128/device");
        std::ofstream(base / "renderD128/device/vendor") << "0x1af4\n";
        check(!has_hardware_drm_render_node(base.string()),
              "VirtIO-only renderD128 reports no hardware DRM render node");
        fs::create_directories(base / "renderD129/device");
        std::ofstream(base / "renderD129/device/vendor") << "0x1002\n";
        check(has_hardware_drm_render_node(base.string()),
              "Adding AMD renderD129 reports hardware DRM render node");
        fs::remove_all(base, ec);
    }

    // Verify SDL3 "software" renderer supports ARGB8888 + BLEND_PREMULTIPLIED cleanly headless.
    {
        SDL_SetHint(SDL_HINT_VIDEO_DRIVER, "dummy");
        check(SDL_Init(SDL_INIT_VIDEO), "SDL_Init(dummy) succeeds for software renderer check");
        SDL_Window* win = SDL_CreateWindow("lsm-sw-test", 32, 32, SDL_WINDOW_HIDDEN);
        check(win != nullptr, "SDL_CreateWindow succeeds");
        std::string chosen;
        SDL_Renderer* ren = create_best_renderer(win, "software", &chosen);
        check(ren != nullptr && chosen == "software",
              "create_best_renderer selects SDL3 software renderer");
        SDL_Texture* tex = SDL_CreateTexture(ren, SDL_PIXELFORMAT_ARGB8888, SDL_TEXTUREACCESS_STREAMING, 32, 32);
        check(tex != nullptr, "SDL3 software renderer creates ARGB8888 streaming texture");
        check(SDL_SetTextureBlendMode(tex, SDL_BLENDMODE_NONE), "software renderer supports BLENDMODE_NONE");
        check(SDL_SetTextureBlendMode(tex, SDL_BLENDMODE_BLEND), "software renderer supports BLENDMODE_BLEND");
        check(SDL_SetTextureBlendMode(tex, SDL_BLENDMODE_BLEND_PREMULTIPLIED),
              "software renderer supports BLENDMODE_BLEND_PREMULTIPLIED");
        SDL_BlendMode bm = SDL_BLENDMODE_NONE;
        check(SDL_GetTextureBlendMode(tex, &bm) && bm == SDL_BLENDMODE_BLEND_PREMULTIPLIED,
              "BLENDMODE_BLEND_PREMULTIPLIED sticks on software texture");
        check(SDL_RenderClear(ren) && SDL_RenderTexture(ren, tex, nullptr, nullptr),
              "software renderer blits premultiplied ARGB8888 texture cleanly");
        SDL_DestroyTexture(tex);
        SDL_DestroyRenderer(ren);
        SDL_DestroyWindow(win);
        SDL_Quit();
    }

    // 10. apply_profile(): QEMU -vnc pruning in Independent mode + llvmpipe env auto-tuning.
    {
        const std::string in_sock = "/run/user/1000/lsm/lsm-default-in.sock";
        const std::string cap_sock = "/run/user/1000/lsm/lsm-default-cap.sock";
        const std::string vsock = "vhost-vsock-pci,guest-cid=5002061";

        const std::string ind_args = build_qemu_extra_args(in_sock, cap_sock, vsock, false, true);
        check(ind_args.find("-vnc") == std::string::npos,
              "Independent mode omits redundant -vnc display");
        check(ind_args.find(cap_sock) != std::string::npos && ind_args.find(vsock) != std::string::npos,
              "Independent mode keeps QMP cap socket and vsock");

        const std::string crop_args = build_qemu_extra_args(in_sock, cap_sock, vsock, true, true);
        check(crop_args.find("-vnc 127.0.0.1:15,display=gfx") != std::string::npos,
              "DesktopCrop/setup keeps -vnc display");

        const std::string old_toml =
            "extra_args = [\n"
            "    \"-vnc\",\n"
            "    \"127.0.0.1:15,display=gfx\",\n"
            "    \"-qmp\",\n"
            "    \"unix:/run/user/1000/lsm/lsm-default-cap.sock,server=on,wait=off\",\n"
            "    \"-device\",\n"
            "    \"vhost-vsock-pci,guest-cid=5002061\",\n"
            "]\n"
            "[extra_env]\n"
            "REIMS_VGPU_WINDOW = \"0\"\n"
            "LP_NUM_THREADS = \"6\"\n";
        check(extra_args_need_update(old_toml, cap_sock, vsock, false, true),
              "Independent mode triggers extra_args update to strip legacy -vnc");
        check(!extra_args_need_update(old_toml, cap_sock, vsock, true, true),
              "DesktopCrop accepts existing -vnc extra_args without churn");

        const std::string ind_toml =
            "extra_args = [\n"
            "    \"-qmp\",\n"
            "    \"unix:/run/user/1000/lsm/lsm-default-cap.sock,server=on,wait=off\",\n"
            "    \"-device\",\n"
            "    \"vhost-vsock-pci,guest-cid=5002061\",\n"
            "]\n"
            "[extra_env]\n"
            "REIMS_VGPU_WINDOW = \"0\"\n"
            "REIMS_VGPU_WINDOW_REFRESH_RATE = \"30\"\n"
            "LP_NUM_THREADS = \"4\"\n";
        check(!extra_args_need_update(ind_toml, cap_sock, vsock, false, true),
              "Independent mode extra_args without -vnc needs no update");
        check(extra_args_need_update(ind_toml, cap_sock, vsock, true, true),
              "Switching back to DesktopCrop re-adds -vnc");

        const std::string lvp_only =
            "By default a VM gets the only GPU.\n"
            " 1. llvmpipe (LLVM 23.1.5, 256 bits)  [10005:0000]  /usr/share/vulkan/icd.d/lvp_icd.json\n";
        const std::string mixed_gpus =
            " 1. AMD Radeon RX 7900  [1002:744c]  /usr/share/vulkan/icd.d/radeon_icd.json\n"
            " 2. llvmpipe (LLVM 23.1.5, 256 bits)  [10005:0000]  /usr/share/vulkan/icd.d/lvp_icd.json\n";
        check(is_software_vulkan_gpu_list(lvp_only), "llvmpipe-only GPU list detected as software Vulkan");
        check(!is_software_vulkan_gpu_list(mixed_gpus), "HW GPU + llvmpipe is not software-only Vulkan");
        check(!is_software_vulkan_gpu_list(""), "empty GPU list is not software Vulkan");

        const auto updates = llvmpipe_env_updates(old_toml, true);
        check(updates.size() == 2 &&
              updates[0] == "REIMS_VGPU_WINDOW_REFRESH_RATE=30" &&
              updates[1] == "LP_NUM_THREADS=4",
              "llvmpipe tuning adds REFRESH_RATE=30 and lowers LP_NUM_THREADS=6 -> 4");
        check(llvmpipe_env_updates(ind_toml, true).empty(),
              "llvmpipe tuning is idempotent once env vars are set");
        check(llvmpipe_env_updates(old_toml, false).empty(),
              "HW Vulkan receives no llvmpipe env throttles");
    }

    // 11. Zero-EGL Wayland wl_shm CPU BGRA blit & Porter-Duff compositing invariants.
    {
        // 1:1 copy fast path
        std::vector<uint8_t> src = {10, 20, 30, 255,  40, 50, 60, 255,
                                    70, 80, 90, 255,  100, 110, 120, 255};
        std::vector<uint8_t> dst(16, 0);
        blit_bgra_copy(dst.data(), 2, 2, SDL_FRect{0, 0, 2, 2}, src.data(), 2, 2);
        check(dst == src, "blit_bgra_copy 1:1 fast path copies exact BGRA pixels");

        // Premultiplied SrcOver: 50% opaque red premul (B=0, G=0, R=128, A=128) over opaque blue (B=200, G=0, R=0, A=255)
        std::vector<uint8_t> base = {200, 0, 0, 255};
        std::vector<uint8_t> over = {0, 0, 128, 128};
        composite_bgra_premul(base.data(), 1, 1, SDL_FRect{0, 0, 1, 1}, over.data(), 1, 1);
        // inv = 127; B = 0 + (200*127 + 127)/255 = 100; R = 128; A = 128 + 127 = 255
        check(base[0] == 100 && base[1] == 0 && base[2] == 128 && base[3] == 255,
              "composite_bgra_premul matches exact Porter-Duff SrcOver");

        // Straight-alpha traffic-light overlay over premultiplied base
        std::vector<uint8_t> base2 = {0, 0, 0, 255};
        // Straight ARGB: A=128, R=255, G=0, B=0 -> premul R ~= 128
        const uint32_t straight_red = (128u << 24) | (255u << 16);
        composite_bgra_straight(base2.data(), 1, 1, 0, 0, &straight_red, 1, 1);
        check(base2[0] == 0 && base2[1] == 0 && base2[2] == 128 && base2[3] == 255,
              "composite_bgra_straight premultiplies straight-alpha ARGB over BGRA");
    }

    // 12. Phase 5: partial wl_shm dirty-rect blit, union, and intersection helpers.
    {
        check(rects_intersect({0, 0, 10, 10}, {9, 9, 5, 5}), "overlapping rects intersect");
        check(!rects_intersect({0, 0, 10, 10}, {10, 0, 5, 5}), "touching edges do not intersect");

        const auto merged = union_dirty_rects({{-5, -5, 20, 20}}, {{2, 2, 5, 5}, {30, 30, 50, 50}}, 40, 40);
        check(merged.size() == 2 &&
              merged[0].x == 0 && merged[0].y == 0 && merged[0].w == 15 && merged[0].h == 15 &&
              merged[1].x == 30 && merged[1].y == 30 && merged[1].w == 10 && merged[1].h == 10,
              "union_dirty_rects clips to bounds and deduplicates contained rects");

        // 4x4 frame: copy only (1,1,2,2) dirty rect, verify outside pixels untouched
        std::vector<uint8_t> src(4 * 4 * 4, 0xAA);
        std::vector<uint8_t> dst(4 * 4 * 4, 0x11);
        blit_bgra_rects(dst.data(), 4, 4, src.data(), 4, 4, {{1, 1, 2, 2}});
        bool ok_partial = true;
        for (int y = 0; y < 4; ++y) {
            for (int x = 0; x < 4; ++x) {
                const bool inside = x >= 1 && x < 3 && y >= 1 && y < 3;
                const uint8_t want = inside ? 0xAA : 0x11;
                if (dst[(size_t(y) * 4 + x) * 4] != want) ok_partial = false;
            }
        }
        check(ok_partial, "blit_bgra_rects copies strictly the dirty rects without touching outside pixels");
    }

    // 13. Phase 5: CGEventPost key-repeat wire format.
    check(format_guest_key(67, "backspace", true, true) == "evkey 67 backspace 1 1",
          "key-repeat appends 4th token 1 on down+repeat");
    check(format_guest_key(67, "backspace", true, false) == "evkey 67 backspace 1",
          "non-repeat down omits 4th token");
    check(format_guest_key(67, "backspace", false, true) == "evkey 67 backspace 0",
          "key-up never appends repeat token");

    // 14. Phase 5: idle auto-pause predicate invariants.
    check(!should_idle_pause(0, false, true, false, 0, 500000, 0), "idle_pause_secs=0 disables auto-pause");
    check(!should_idle_pause(60, true, true, false, 0, 500000, 0), "already paused does not re-trigger");
    check(!should_idle_pause(60, false, false, false, 0, 500000, 0), "not watching does not pause");
    check(!should_idle_pause(60, false, true, true, 0, 500000, 0), "opening apps suppresses auto-pause");
    check(!should_idle_pause(60, false, true, false, 1, 500000, 0), "visible windows suppress auto-pause");
    check(!should_idle_pause(60, false, true, false, 0, 69999, 10000), "does not pause before timeout");
    check(should_idle_pause(60, false, true, false, 0, 70000, 10000), "pauses once idle >= N seconds with 0 windows");

    // 15. Phase 5: cursor shape mapping & clipboard PNG header parsing.
    check(cursor_shape_to_sdl("arrow") == SDL_SYSTEM_CURSOR_DEFAULT &&
          cursor_shape_to_sdl("ibeam") == SDL_SYSTEM_CURSOR_TEXT &&
          cursor_shape_to_sdl("pointer") == SDL_SYSTEM_CURSOR_POINTER &&
          cursor_shape_to_sdl("ew") == SDL_SYSTEM_CURSOR_EW_RESIZE &&
          cursor_shape_to_sdl("ns") == SDL_SYSTEM_CURSOR_NS_RESIZE &&
          cursor_shape_to_sdl("nwse") == SDL_SYSTEM_CURSOR_NWSE_RESIZE &&
          cursor_shape_to_sdl("nesw") == SDL_SYSTEM_CURSOR_NESW_RESIZE &&
          cursor_shape_to_sdl("crosshair") == SDL_SYSTEM_CURSOR_CROSSHAIR &&
          cursor_shape_to_sdl("not-allowed") == SDL_SYSTEM_CURSOR_NOT_ALLOWED &&
          cursor_shape_to_sdl("grab") == SDL_SYSTEM_CURSOR_MOVE &&
          cursor_shape_to_sdl("unknown") == SDL_SYSTEM_CURSOR_DEFAULT,
          "cursor_shape_to_sdl maps all 10 macOS cursor shapes cleanly");

    {
        size_t sz = 0;
        check(parse_clipboard_image_header("CI 4096", sz) && sz == 4096,
              "parse_clipboard_image_header parses valid CI header");
        check(!parse_clipboard_image_header("CI 0", sz) &&
              !parse_clipboard_image_header("CI 20000000", sz) &&
              !parse_clipboard_image_header("CI 100 extra", sz) &&
              !parse_clipboard_image_header("C 100", sz),
              "parse_clipboard_image_header rejects zero, >16MiB, or malformed headers");
    }

    // 16. Wayland wl_shm opaque-region computation: shrinks on pillarbox and clears when transparent.
    {
        // Full 1:1 opaque 945x1034 window -> (18, 18, 909, 998)
        std::vector<uint8_t> full_buf(size_t(945) * 1034 * 4, 255);
        const PixelRect r1 = compute_opaque_rect(true, 945, 1034, 945, 1034, SDL_FRect{0, 0, 945, 1034}, full_buf.data());
        check(r1.x == 18 && r1.y == 18 && r1.w == 909 && r1.h == 998,
              "1:1 opaque normal window sets 18px-inset opaque rect");

        // Pillarbox: 885x1034 guest centered inside 946x1034 surface (x=30..915 opaque, margins alpha=0)
        std::vector<uint8_t> pbox(size_t(946) * 1034 * 4, 0);
        for (int y = 0; y < 1034; ++y)
            for (int x = 30; x < 915; ++x)
                pbox[(size_t(y) * 946 + size_t(x)) * 4 + 3] = 255;
        const PixelRect r2 = compute_opaque_rect(true, 946, 1034, 946, 1034, SDL_FRect{30, 0, 885, 1034}, pbox.data());
        check(r2.x == 48 && r2.y == 18 && r2.w == 849 && r2.h == 998,
              "pillarboxed window shrinks opaque rect strictly inside dst so sidebars stay transparent");

        // Transparent frame clears opaque rect to empty (triggers wl_surface_set_opaque_region(surf, nullptr))
        std::vector<uint8_t> empty_buf(size_t(200) * 200 * 4, 0);
        const PixelRect r3 = compute_opaque_rect(true, 200, 200, 200, 200, SDL_FRect{0, 0, 200, 200}, empty_buf.data());
        check(r3.w == 0 && r3.h == 0, "transparent buffer returns empty opaque rect");

        // Non-normal popup window never sets opaque region
        const PixelRect r4 = compute_opaque_rect(false, 945, 1034, 945, 1034, SDL_FRect{0, 0, 945, 1034}, full_buf.data());
        check(r4.w == 0 && r4.h == 0, "popup/menu windows return empty opaque rect");
    }

    // 17. Fullscreen & async resize race invariants (#85).
    check(!resize_rejected_by_app(1920, 1080, 1920, 1053, 1920, 1084),
          "fullscreen height clamped by macOS menu bar (1053 vs 1080) must NOT float window");
    check(resize_rejected_by_app(945, 1034, 240, 360, 1920, 1084),
          "fixed-size app (Calculator 240x360 in 945x1034 tile) still registers as rejected");
    check(!guest_size_diverged(1920, 1080, 1920, 1053, true),
          "fullscreen 1920x1053 inside 1920x1080 is converged (menu bar clamped)");
    check(guest_size_diverged(945, 1034, 1920, 1053, false),
          "stale 1920x1053 guest inside 945x1034 restored tile triggers corrective resize");
    check(guest_size_diverged(945, 1034, 1900, 1034, false),
          "stale 1900x1034 guest inside 945x1034 tile triggers corrective resize");

    // 18. Frame HiDPI density inference (#90): half-screen 945x1034 -> fullscreen 1900x1034 must NOT flip to 2x!
    check(infer_frame_density(1900, 1034, 945, 1034, 1.0) == 1.0,
          "1900x1034 frame against stale 945x1034 guest must keep density 1.0 (not 2.0)");
    check(infer_frame_density(1920, 1053, 945, 1034, 1.0) == 1.0,
          "1920x1053 fullscreen frame against stale 945x1034 guest must keep density 1.0");
    check(infer_frame_density(1890, 2068, 945, 1034, 1.0) == 2.0,
          "true 2x Retina frame (1890x2068 for 945x1034) infers density 2.0");
    check(infer_frame_density(945, 1034, 945, 1034, 2.0) == 1.0,
          "true 1x frame (945x1034 for 945x1034) infers density 1.0");

    std::cout << "host_invariants: all checks passed\n";
    return 0;
}
