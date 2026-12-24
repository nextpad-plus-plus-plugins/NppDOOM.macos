// NppDOOM — macOS port of the Windows Notepad++ plugin (GPL-3, DOOM lineage;
// bundled Freedoom assets are free). Plays DOOM in a document tab: every
// frame is rendered as TEXT into a real buffer, with five render modes
// (mono / highlight / true-colour / backdrop / g-buffer) cycled with the
// . and , keys. Switching to another tab pauses it.
//
// Port notes vs. the Windows source (plugin/src/*):
//  * The headless MJDOOM engine (portable chocolate-doom-derived C17) builds
//    as MJDOOM.dylib with three tiny mac shims (malloc-zone heap, mach-clock
//    ticks/usleep, a plain UTF-8 validator) — see engine/mjdoom. It is
//    dlopen'd per session and dlclose'd at stop: Doom keeps its state in
//    globals, and a fresh module per run restores restartability exactly the
//    way the Windows build gets it from reloading MJDOOM.dll.
//  * The WH_KEYBOARD hook becomes a local NSEvent monitor (in-process, no
//    TCC), active only while the canvas tab is frontmost: game keys map by
//    PHYSICAL key code (WASD stays WASD on any layout), letters/digits also
//    carry their character so cheats and savegame names type correctly, and
//    handled events are swallowed. Cmd/Ctrl/Opt chords always pass through.
//  * The Win32 frame timer becomes a 30 ms NSTimer; MJ_Tick itself sleeps
//    until the next game tic like upstream.
//  * render_context is ported with the same five modes, the allocated block
//    indicator (SC_INDICFLAG_VALUEFORE full boxes), SCI_REPLACETARGETMINIMAL
//    diffs, per-mode style tables rebuilt after theme changes, and the
//    editor-decoration save/restore (whitespace, EOL, edge, indent guides,
//    caret-line element). WM_SETREDRAW suppression has no Cocoa equivalent
//    and is omitted — Scintilla coalesces invalidation itself.
//  * The built-in IWAD ships as a plain freedoom1.wad next to the dylib
//    (the Windows build embeds it zipped as a resource; no miniz needed).
//  * Settings: JSON config with the upstream "selected_iwad" key; custom
//    IWADs go into plugins/Config/NppDOOM/iwad/, picked in a small panel.
//  * NPPN_FILEBEFORECLOSE is 1.1.5-only here; NPPN_FILECLOSED (in 1.1.4)
//    stops the session when the canvas closes, as the analysis planned.
#import <Cocoa/Cocoa.h>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"
#include "mjdoom/mjdoom.h"
#include "rasterizer.hh"
#include <dlfcn.h>
#include <optional>
#include <string>
#include <sys/stat.h>
#include <vector>

namespace {

using nppdoom::rasterizer::cell_info;
using nppdoom::rasterizer::cell_look;
namespace raster = nppdoom::rasterizer;

NppData g_npp;
FuncItem g_funcs[5];

intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._nppHandle, msg, w, l);
}
NppHandle curSci() {
    int which = 0;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return which == 1 ? g_npp._scintillaSecondHandle : g_npp._scintillaMainHandle;
}

// Runs of equal values (ported from utils.hh for_each_run).
template <typename Span, typename Fn>
void for_each_run(const Span &values, Fn &&fn) {
    const size_t n = values.size();
    for (size_t begin = 0; begin < n;) {
        size_t end = begin + 1;
        while (end < n && values[end] == values[begin]) ++end;
        fn(begin, end);
        begin = end;
    }
}

void alertError(const std::string &text) {
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleCritical;
    a.messageText = @"NppDOOM";
    a.informativeText = [NSString stringWithUTF8String:text.c_str()] ?: @"Error";
    [a runModal];
}

std::string plugin_dir() {
    Dl_info info;
    if (dladdr((const void *)&plugin_dir, &info) && info.dli_fname) {
        std::string p(info.dli_fname);
        size_t s = p.find_last_of('/');
        if (s != std::string::npos) return p.substr(0, s);
    }
    return ".";
}
bool file_exists(const std::string &p) {
    struct stat st;
    return !p.empty() && stat(p.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

std::string config_folder() {
    char dir[2048] = {};
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(dir), (intptr_t)dir);
    std::string p = std::string(dir) + "/NppDOOM";
    [[NSFileManager defaultManager] createDirectoryAtPath:@(p.c_str())
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return p;
}
std::string iwad_folder() {
    std::string p = config_folder() + "/iwad";
    [[NSFileManager defaultManager] createDirectoryAtPath:@(p.c_str())
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return p;
}

// config: {"selected_iwad": "name.wad"} — same key as Windows; "" = built-in
std::string load_selected_iwad() {
    NSData *d = [NSData dataWithContentsOfFile:
        [NSString stringWithFormat:@"%s/NppDOOM.json", config_folder().c_str()]];
    if (!d) return "";
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    NSString *name = [json isKindOfClass:[NSDictionary class]] ? json[@"selected_iwad"] : nil;
    if (![name isKindOfClass:[NSString class]] || !name.length) return "";
    if ([name containsString:@"/"]) return "";
    return name.UTF8String ?: "";
}
void save_selected_iwad(const std::string &name) {
    NSDictionary *json = @{@"selected_iwad": @(name.c_str())};
    NSData *d = [NSJSONSerialization dataWithJSONObject:json options:NSJSONWritingPrettyPrinted error:nil];
    [d writeToFile:[NSString stringWithFormat:@"%s/NppDOOM.json", config_folder().c_str()]
        atomically:YES];
}

bool is_iwad_file(const std::string &file) {
    // The engine takes a file as a WAD only when its name ends in `wad`.
    NSString *ext = [@(file.c_str()) pathExtension].lowercaseString;
    if (![ext isEqualToString:@"wad"]) return false;
    FILE *f = fopen(file.c_str(), "rb");
    if (!f) return false;
    char magic[4] = {};
    bool ok = fread(magic, 1, 4, f) == 4 && memcmp(magic, "IWAD", 4) == 0;
    fclose(f);
    return ok;
}

// ─── render modes (ported from render_context.cc) ────────────────────────────

enum class render_mode { mono, highlight, true_color, backdrop, gbuffer };
constexpr render_mode kDefaultRenderMode = render_mode::backdrop;
constexpr bool is_styled_mode(render_mode m) {
    return m == render_mode::highlight || m == render_mode::true_color || m == render_mode::backdrop;
}
constexpr bool is_true_color_mode(render_mode m) {
    return m == render_mode::true_color || m == render_mode::backdrop;
}
const char *render_mode_name(render_mode m) {
    switch (m) {
        case render_mode::highlight: return "highlight";
        case render_mode::true_color: return "true color";
        case render_mode::backdrop: return "backdrop";
        case render_mode::gbuffer: return "g-buffer";
        default: return "mono";
    }
}

constexpr int kLookStyleBase = 1;
constexpr int kTrueStyleBase = STYLE_LASTPREDEFINED + 1;
constexpr double kTargetAspect = 4.0 / 3.0;
constexpr int kMinGridCols = 16, kMinGridRows = 8;
constexpr int kMaxGridCols = MJ_FRAME_WIDTH, kMaxGridRows = MJ_FRAME_HEIGHT;
constexpr double kGamma = 0.6;
constexpr float kTextureMix = 0.3f;
constexpr int kColorLevels = 6;

uint32_t getR(uint32_t rgb) { return rgb & 0xFF; }          // Scintilla colours are BGR
uint32_t getG(uint32_t rgb) { return (rgb >> 8) & 0xFF; }
uint32_t getB(uint32_t rgb) { return (rgb >> 16) & 0xFF; }
uint32_t makeBGR(uint32_t r, uint32_t g, uint32_t b) { return r | (g << 8) | (b << 16); }

uint32_t adapt_to_background(uint32_t bgr, bool dark_background) {
    if (dark_background) return bgr;
    return makeBGR(getR(bgr) * 55 / 100, getG(bgr) * 55 / 100, getB(bgr) * 55 / 100);
}

uint32_t quantize_to_indicator_value(uint32_t bgra) {
    auto q = [](uint32_t c) -> uint32_t {
        const uint32_t level = (c * (kColorLevels - 1) + 127) / 255;
        return level * 255 / (kColorLevels - 1);
    };
    const uint32_t b = bgra & 0xFF, g = (bgra >> 8) & 0xFF, r = (bgra >> 16) & 0xFF;
    return SC_INDICVALUEBIT | q(r) | (q(g) << 8) | (q(b) << 16);
}

// ─── the session ──────────────────────────────────────────────────────────────

struct DoomSession;
DoomSession *g_session = nullptr;   // one DOOM at a time

struct DoomSession {
    // engine module
    void *module = nullptr;
    mj_create_fn create_fn = nullptr;
    mj_tick_fn tick_fn = nullptr;
    mj_post_key_fn post_key_fn = nullptr;

    // canvas
    NppHandle view = 0;
    intptr_t canvas_buffer = 0;
    intptr_t canvas_document = 0;
    NSView *canvas_view = nil;          // for client-size measurement (weak-ish)

    // iwad bytes (must outlive every MJ_Tick)
    std::vector<uint8_t> iwad_data;
    std::string iwad_path;

    // state
    bool paused = true;
    bool in_tick = false;
    bool stopped = false;
    bool stop_requested = false;
    std::string stop_error;

    // render state
    int indicator = -1;
    render_mode applied_mode = render_mode::mono;
    render_mode chosen_mode = kDefaultRenderMode;
    bool dark_background = false;
    bool highlight_styles_dark = false;

    // grid
    struct GridKey {
        int zoom = 0, text_w = 0, text_h = 0, padding = 0;
        long client_w = -1, client_h = -1;
        bool operator==(const GridKey &) const = default;
    } grid_key;
    int cols = 0, rows = 0, stride = 0;
    std::vector<char> text_frame;
    std::vector<uint32_t> prev_cell_values;

    // conversion buffers
    raster::tone_lut gamma_lut = raster::make_gamma_lut(kGamma);
    raster::gray_image gray_frame, cell_brightness;
    raster::area_resizer resizer;
    std::vector<cell_info> cells;
    std::vector<uint32_t> cell_pixels, cell_values;
    std::vector<char> style_bytes;
    std::vector<uint8_t> cube_bytes;

    // saved decorations
    int saved_ws = 0, saved_edge = 0, saved_guides = 0;
    bool saved_eol = false, caret_line_was_set = false, decorations_hidden = false;
    int saved_caret_line_colour = 0;
    int saved_layout_cache = -1;
    int saved_mod_mask_valid = false;

    // stats (fps only — the detailed timing split stays in the Windows build)
    int frames = 0;
    double stats_started = 0;
    std::string stats_text;

    intptr_t sci(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) const {
        return g_npp._sendMessage(view, msg, w, l);
    }

    // ── lifetime ──
    bool start(std::string *error);
    void stop();
    void tick();
    void pause_session();
    void resume_session();
    bool is_canvas_visible() const {
        return sci(SCI_GETDOCPOINTER) == canvas_document;
    }
    bool is_focused() const {
        if (paused || stopped) return false;
        if (![NSApp isActive]) return false;
        NSWindow *key = [NSApp keyWindow];
        if (!key || key != [NSApp mainWindow]) return false;
        intptr_t current = npp(NPPM_GETCURRENTBUFFERID);
        return current == canvas_buffer;
    }

    // ── engine callbacks ──
    static void on_present(void *user, const mj_frame_t *frame) {
        static_cast<DoomSession *>(user)->present(*frame);
    }
    static void on_exit_cb(void *user, int code, const mj_u8char_t *message) {
        auto *s = static_cast<DoomSession *>(user);
        if (code != 0 && s->stop_error.empty())
            s->stop_error = message ? (const char *)message : "engine error";
        s->stop_requested = true;
    }
    static void on_log(void *, int level, const mj_u8char_t *line) {
        NSLog(@"[NppDOOM/%s] %s", level == MJ_LOG_ERROR ? "err" : "info", (const char *)line);
    }

    // ── rendering (render_context port) ──
    void update_dark_background() {
        const uint32_t back = (uint32_t)sci(SCI_STYLEGETBACK, STYLE_DEFAULT);
        dark_background = (getR(back) * 299 + getG(back) * 587 + getB(back) * 114) < 128 * 1000;
    }

    std::string style_font() const {
        char font[256] = {};
        sci(SCI_STYLEGETFONT, STYLE_DEFAULT, (intptr_t)font);
        return font;
    }

    void apply_highlight_styles() {
        const std::string font = style_font();
        const intptr_t size = sci(SCI_STYLEGETSIZEFRACTIONAL, STYLE_DEFAULT);
        const uint32_t back = (uint32_t)sci(SCI_STYLEGETBACK, STYLE_DEFAULT);
        const uint32_t plain = (uint32_t)sci(SCI_STYLEGETFORE, STYLE_DEFAULT);
        auto blend = [&](uint32_t to, float tone) {
            auto mix = [tone](uint32_t from, uint32_t t) {
                return (uint32_t)((float)from + ((float)t - (float)from) * tone + 0.5f);
            };
            return makeBGR(mix(getR(back), getR(to)), mix(getG(back), getG(to)), mix(getB(back), getB(to)));
        };
        for (size_t i = 0; i < raster::kLookColors.size(); ++i) {
            const uint32_t rgb = raster::kLookColors[i];   // 0xRRGGBB
            const uint32_t base = rgb
                ? adapt_to_background(makeBGR((rgb >> 16) & 0xFF, (rgb >> 8) & 0xFF, rgb & 0xFF), dark_background)
                : plain;
            const int style = kLookStyleBase + (int)i;
            sci(SCI_STYLESETFONT, (uintptr_t)style, (intptr_t)font.c_str());
            sci(SCI_STYLESETSIZEFRACTIONAL, (uintptr_t)style, size);
            sci(SCI_STYLESETBACK, (uintptr_t)style, (intptr_t)back);
            sci(SCI_STYLESETFORE, (uintptr_t)style, (intptr_t)blend(base, raster::kLookTones[i]));
        }
        highlight_styles_dark = dark_background;
    }

    void apply_true_color_styles() {
        const std::string font = style_font();
        const intptr_t size = sci(SCI_STYLEGETSIZEFRACTIONAL, STYLE_DEFAULT);
        constexpr int levels = raster::kCubeLevels;
        for (int r = 0; r < levels; ++r)
            for (int g = 0; g < levels; ++g)
                for (int b = 0; b < levels; ++b) {
                    const int style = kTrueStyleBase + raster::cube_color{r, g, b}.get_index();
                    auto channel = [](int level) { return (uint32_t)(level * 255 / (levels - 1)); };
                    sci(SCI_STYLESETFONT, (uintptr_t)style, (intptr_t)font.c_str());
                    sci(SCI_STYLESETSIZEFRACTIONAL, (uintptr_t)style, size);
                    sci(SCI_STYLESETBACK, (uintptr_t)style, 0);   // black
                    sci(SCI_STYLESETFORE, (uintptr_t)style,
                        (intptr_t)makeBGR(channel(r), channel(g), channel(b)));
                    sci(SCI_STYLESETEOLFILLED, (uintptr_t)style, 1);
                }
    }

    void apply_block_indicator_style() {
        const bool under_text = applied_mode == render_mode::backdrop;
        sci(SCI_INDICSETSTYLE, (uintptr_t)indicator, INDIC_FULLBOX);
        sci(SCI_INDICSETFLAGS, (uintptr_t)indicator, SC_INDICFLAG_VALUEFORE);
        sci(SCI_INDICSETALPHA, (uintptr_t)indicator, 255);
        sci(SCI_INDICSETOUTLINEALPHA, (uintptr_t)indicator, 255);
        sci(SCI_INDICSETUNDER, (uintptr_t)indicator, under_text);
    }

    void apply_render_mode_styles() {
        update_dark_background();
        if (applied_mode == render_mode::highlight) apply_highlight_styles();
        else if (is_true_color_mode(applied_mode)) apply_true_color_styles();
        if (applied_mode == render_mode::backdrop || applied_mode == render_mode::gbuffer)
            apply_block_indicator_style();
    }

    void clear_styling() {
        style_bytes.assign((size_t)sci(SCI_GETLENGTH), 0);
        sci(SCI_STARTSTYLING, 0);
        if (!style_bytes.empty())
            sci(SCI_SETSTYLINGEX, style_bytes.size(), (intptr_t)style_bytes.data());
    }

    raster::text_grid grid_over(std::vector<char> &bytes) {
        return {cols, rows, stride, std::span<char>(bytes)};
    }

    std::string_view frame_text() const {
        if (text_frame.empty()) return {};
        return {text_frame.data(), text_frame.size() - 1};   // without the final '\n'
    }

    void replace_whole_document() {
        sci(SCI_SETTARGETRANGE, 0, sci(SCI_GETLENGTH));
        const auto text = frame_text();
        sci(SCI_REPLACETARGET, text.size(), (intptr_t)text.data());
        sci(SCI_SETINDICATORCURRENT, (uintptr_t)indicator);
        sci(SCI_INDICATORCLEARRANGE, 0, sci(SCI_GETLENGTH));
        std::fill(prev_cell_values.begin(), prev_cell_values.end(), 0);
        sci(SCI_SETFIRSTVISIBLELINE, 0);
        sci(SCI_SETXOFFSET, 0);
    }

    void fill_text_cells(char ch) {
        auto grid = grid_over(text_frame);
        for (int y = 0; y < rows; ++y) {
            auto row = grid.get_row_cells(y);
            std::fill(row.begin(), row.end(), ch);
        }
    }

    void ensure_grid() {
        GridKey key;
        key.zoom = (int)sci(SCI_GETZOOM);
        key.text_w = (int)sci(SCI_TEXTWIDTH, STYLE_DEFAULT, (intptr_t)"0000000000");
        key.text_h = (int)sci(SCI_TEXTHEIGHT, 0);
        key.padding = (int)(sci(SCI_GETMARGINLEFT) + sci(SCI_GETMARGINRIGHT));
        NSRect bounds = canvas_view ? canvas_view.bounds : NSZeroRect;
        key.client_w = (long)bounds.size.width;
        key.client_h = (long)bounds.size.height;
        if (key == grid_key && !text_frame.empty()) return;
        grid_key = key;

        const double cell_w = key.text_w / 10.0;
        const double cell_h = key.text_h;
        if (cell_w <= 0 || cell_h <= 0) return;

        int margins_w = key.padding;
        for (int i = 0, n = (int)sci(SCI_GETMARGINS); i < n; ++i)
            margins_w += (int)sci(SCI_GETMARGINWIDTHN, (uintptr_t)i);
        const int avail_rows = (int)sci(SCI_LINESONSCREEN);
        int avail_cols;
        if (key.client_w > 0) {
            avail_cols = (int)((key.client_w - margins_w) / cell_w) - 1;
        } else {
            // no view handle: width-unbounded, let the height drive the grid
            avail_cols = kMaxGridCols;
        }

        int new_cols = avail_cols, new_rows = avail_rows;
        if (avail_cols * cell_w > avail_rows * cell_h * kTargetAspect)
            new_cols = (int)(avail_rows * cell_h * kTargetAspect / cell_w);
        else
            new_rows = (int)(avail_cols * cell_w / kTargetAspect / cell_h);
        if (new_cols > kMaxGridCols) {
            new_cols = kMaxGridCols;
            new_rows = (int)(new_cols * cell_w / kTargetAspect / cell_h);
        }
        if (new_rows > kMaxGridRows) {
            new_rows = kMaxGridRows;
            new_cols = (int)(new_rows * cell_h * kTargetAspect / cell_w);
        }
        new_cols = std::max(new_cols, kMinGridCols);
        new_rows = std::max(new_rows, kMinGridRows);
        if (new_cols == cols && new_rows == rows && !text_frame.empty()) return;

        cols = new_cols;
        rows = new_rows;
        stride = cols + 1;
        text_frame.assign((size_t)rows * stride, ' ');
        for (int y = 0; y < rows; ++y)
            text_frame[(size_t)y * stride + cols] = '\n';
        prev_cell_values.assign((size_t)rows * cols, 0);
        replace_whole_document();
    }

    void hide_decorations() {
        if (decorations_hidden) return;
        decorations_hidden = true;
        saved_ws = (int)sci(SCI_GETVIEWWS);
        if (saved_ws != SCWS_INVISIBLE) sci(SCI_SETVIEWWS, SCWS_INVISIBLE);
        saved_eol = sci(SCI_GETVIEWEOL) != 0;
        if (saved_eol) sci(SCI_SETVIEWEOL, 0);
        saved_edge = (int)sci(SCI_GETEDGEMODE);
        if (saved_edge != EDGE_NONE) sci(SCI_SETEDGEMODE, EDGE_NONE);
        saved_guides = (int)sci(SCI_GETINDENTATIONGUIDES);
        if (saved_guides != SC_IV_NONE) sci(SCI_SETINDENTATIONGUIDES, SC_IV_NONE);
        caret_line_was_set = sci(SCI_GETELEMENTISSET, SC_ELEMENT_CARET_LINE_BACK) != 0;
        if (caret_line_was_set) {
            saved_caret_line_colour = (int)sci(SCI_GETELEMENTCOLOUR, SC_ELEMENT_CARET_LINE_BACK);
            sci(SCI_RESETELEMENTCOLOUR, SC_ELEMENT_CARET_LINE_BACK);
        }
    }
    void restore_decorations() {
        if (!decorations_hidden) return;
        decorations_hidden = false;
        if (sci(SCI_GETVIEWWS) == SCWS_INVISIBLE) sci(SCI_SETVIEWWS, (uintptr_t)saved_ws);
        if (!sci(SCI_GETVIEWEOL)) sci(SCI_SETVIEWEOL, saved_eol);
        if (sci(SCI_GETEDGEMODE) == EDGE_NONE) sci(SCI_SETEDGEMODE, (uintptr_t)saved_edge);
        if (sci(SCI_GETINDENTATIONGUIDES) == SC_IV_NONE)
            sci(SCI_SETINDENTATIONGUIDES, (uintptr_t)saved_guides);
        if (caret_line_was_set && !sci(SCI_GETELEMENTISSET, SC_ELEMENT_CARET_LINE_BACK))
            sci(SCI_SETELEMENTCOLOUR, SC_ELEMENT_CARET_LINE_BACK, saved_caret_line_colour);
        caret_line_was_set = false;
    }
    void enable_layout_cache() {
        if (saved_layout_cache >= 0) return;
        saved_layout_cache = (int)sci(SCI_GETLAYOUTCACHE);
        if (saved_layout_cache < SC_CACHE_PAGE) sci(SCI_SETLAYOUTCACHE, SC_CACHE_PAGE);
    }
    void disable_layout_cache() {
        if (saved_layout_cache < 0) return;
        sci(SCI_SETLAYOUTCACHE, (uintptr_t)saved_layout_cache);
        saved_layout_cache = -1;
    }

    void switch_render_mode(render_mode mode) {
        if (mode == applied_mode) return;
        const render_mode old_mode = applied_mode;
        applied_mode = mode;
        if (is_styled_mode(old_mode)) clear_styling();
        if (old_mode == render_mode::backdrop || old_mode == render_mode::gbuffer) {
            sci(SCI_SETINDICATORCURRENT, (uintptr_t)indicator);
            sci(SCI_INDICATORCLEARRANGE, 0, sci(SCI_GETLENGTH));
        }
        if (mode == render_mode::gbuffer) {
            fill_text_cells(' ');
            replace_whole_document();
            enable_layout_cache();
        } else if (old_mode == render_mode::gbuffer) {
            disable_layout_cache();
        }
        apply_render_mode_styles();
        update_status_bar(render_mode_name(mode));
    }

    void update_status_bar(const char *extra = nullptr) {
        char text[160];
        if (extra)
            snprintf(text, sizeof(text), "NppDOOM — %s", extra);
        else if (!stats_text.empty())
            snprintf(text, sizeof(text), "NppDOOM: %s", stats_text.c_str());
        else
            snprintf(text, sizeof(text), "NppDOOM");
        npp(NPPM_SETSTATUSBAR, STATUSBAR_DOC_TYPE, (intptr_t)text);
    }

    void fill_block_indicator_range(size_t begin, size_t end, uint32_t value, uint32_t &current) {
        if (value != current) {
            sci(SCI_SETINDICATORVALUE, (uintptr_t)value);
            current = value;
        }
        sci(SCI_INDICATORFILLRANGE, (uintptr_t)begin, (intptr_t)(end - begin));
    }

    void draw_frame_text(const mj_frame_t &frame) {
        const render_mode mode = applied_mode;
        raster::to_gray(raster::frame_rgb_pixels(frame), frame.width, frame.height, gray_frame);
        resizer.resize(gray_frame, cols, rows, cell_brightness);
        raster::glyph_options opt;
        opt.dark_background = dark_background || is_true_color_mode(mode);
        opt.texture_detail = mode == render_mode::true_color;
        opt.tone = &gamma_lut;
        opt.texture_mix = kTextureMix;
        const raster::gbuffer_view gb = raster::frame_gbuffer(frame);
        const raster::text_grid grid = grid_over(text_frame);
        raster::read_cells(gb, grid, cells);
        raster::write_glyphs(cell_brightness, gb, grid, cells, opt);

        if (mode == render_mode::highlight) {
            style_bytes.assign(text_frame.size(), 0);
            raster::text_grid styles = grid_over(style_bytes);
            for (int y = 0; y < rows; ++y) {
                auto row = styles.get_row_cells(y);
                auto src = raster::slice_row(cells, cols, y);
                for (int x = 0; x < cols; ++x)
                    row[(size_t)x] = (char)(kLookStyleBase + (int)src[(size_t)x].look);
            }
        } else if (is_true_color_mode(mode)) {
            cell_pixels.resize((size_t)cols * rows);
            resizer.resize(raster::frame_rgb_pixels(frame), frame.width, frame.height,
                           cols, rows, cell_pixels);
            raster::write_cube_bytes(grid_over(text_frame), cell_pixels, cube_bytes);
            style_bytes.resize(cube_bytes.size());
            for (size_t i = 0; i < cube_bytes.size(); ++i)
                style_bytes[i] = (char)(kTrueStyleBase + cube_bytes[i]);
        }
        if (mode == render_mode::backdrop) {
            cell_values.resize(cells.size());
            for (size_t i = 0; i < cell_values.size(); ++i) {
                const auto bgr = raster::backdrop_color(cells[i].look, cell_pixels[i]);
                cell_values[i] = bgr ? (SC_INDICVALUEBIT | *bgr) : 0;
            }
        }

        // Replace the whole document with the minimal diff.
        sci(SCI_SETTARGETRANGE, 0, sci(SCI_GETLENGTH));
        const auto text = frame_text();
        sci(SCI_REPLACETARGETMINIMAL, text.size(), (intptr_t)text.data());

        if (is_styled_mode(mode)) {
            if (mode == render_mode::highlight && highlight_styles_dark != dark_background)
                apply_highlight_styles();
            sci(SCI_STARTSTYLING, 0);
            sci(SCI_SETSTYLINGEX, text.size(), (intptr_t)style_bytes.data());
        }

        if (mode == render_mode::backdrop) {
            sci(SCI_SETINDICATORCURRENT, (uintptr_t)indicator);
            sci(SCI_INDICATORCLEARRANGE, 0, sci(SCI_GETLENGTH));
            uint32_t current = 0;
            for (int y = 0; y < rows; ++y) {
                auto values = raster::slice_row(cell_values, cols, y);
                const size_t row_pos = (size_t)y * stride;
                for_each_run(values, [&](size_t begin, size_t end) {
                    if (values[begin] == 0) return;
                    fill_block_indicator_range(row_pos + begin, row_pos + end, values[begin], current);
                });
            }
        }
    }

    void draw_color_cells(const mj_frame_t &frame) {
        const size_t cell_count = (size_t)cols * rows;
        cell_pixels.resize(cell_count);
        resizer.resize(raster::frame_rgb_pixels(frame), frame.width, frame.height,
                       cols, rows, cell_pixels);
        cell_values.resize(cell_count);
        const raster::gbuffer_view gb = raster::frame_gbuffer(frame);
        const raster::text_grid grid = grid_over(text_frame);
        for (int y = 0; y < rows; ++y) {
            auto values = raster::slice_row(cell_values, cols, y);
            auto pixels = raster::slice_row(cell_pixels, cols, y);
            for (int x = 0; x < cols; ++x) {
                const auto color = raster::gbuffer_color(gb, grid, x, y);
                values[(size_t)x] = color ? (SC_INDICVALUEBIT | *color)
                                          : quantize_to_indicator_value(pixels[(size_t)x]);
            }
        }
        sci(SCI_SETINDICATORCURRENT, (uintptr_t)indicator);
        uint32_t current = 0;
        for (int y = 0; y < rows; ++y) {
            auto values = raster::slice_row(cell_values, cols, y);
            auto prev = raster::slice_row(prev_cell_values, cols, y);
            const size_t row_pos = (size_t)y * stride;
            for_each_run(values, [&](size_t begin, size_t end) {
                const uint32_t value = values[begin];
                bool same = true;
                for (size_t i = begin; i < end; ++i)
                    if (prev[i] != value) { same = false; break; }
                if (same) return;
                for (size_t i = begin; i < end; ++i) prev[i] = value;
                fill_block_indicator_range(row_pos + begin, row_pos + end, value, current);
            });
        }
    }

    void present(const mj_frame_t &frame) {
        if (stopped || !is_canvas_visible()) return;
        // Mask change notifications during the write (every plugin sees them).
        const intptr_t org_mask = sci(SCI_GETMODEVENTMASK);
        sci(SCI_SETMODEVENTMASK, 0);
        sci(SCI_SETREADONLY, 0);
        update_dark_background();
        ensure_grid();
        switch_render_mode(chosen_mode);
        if (applied_mode == render_mode::gbuffer) draw_color_cells(frame);
        else draw_frame_text(frame);
        if (sci(SCI_GETFIRSTVISIBLELINE) != 0) sci(SCI_SETFIRSTVISIBLELINE, 0);
        sci(SCI_SETREADONLY, 1);
        sci(SCI_SETMODEVENTMASK, (uintptr_t)org_mask);

        // fps once a second
        frames++;
        const double now = [NSDate timeIntervalSinceReferenceDate];
        if (stats_started == 0) stats_started = now;
        if (now - stats_started >= 1.0) {
            char buf[80];
            snprintf(buf, sizeof(buf), "%dx%d %.0f fps (%s)", cols, rows,
                     frames / (now - stats_started), render_mode_name(applied_mode));
            stats_text = buf;
            frames = 0;
            stats_started = now;
            update_status_bar();
        }
    }

    void cycle_render_mode(int step) {
        constexpr render_mode kCycle[] = {render_mode::mono, render_mode::highlight,
                                          render_mode::true_color, render_mode::backdrop,
                                          render_mode::gbuffer};
        constexpr int count = 5;
        int at = 0;
        for (int i = 0; i < count; ++i)
            if (kCycle[i] == chosen_mode) { at = i; break; }
        chosen_mode = kCycle[((at + step) % count + count) % count];
    }

    void reapply_view_settings() {
        if (paused || stopped) return;
        hide_decorations();
        apply_render_mode_styles();
        update_status_bar();
    }
};

// ── session lifetime ──────────────────────────────────────────────────────────

bool DoomSession::start(std::string *error) {
    // engine module (fresh per session)
    const std::string module_path = plugin_dir() + "/MJDOOM.dylib";
    module = dlopen(module_path.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (!module) {
        *error = std::string("could not load MJDOOM.dylib: ") + (dlerror() ?: "?");
        return false;
    }
    auto get_api_version = (mj_get_api_version_fn)dlsym(module, "MJ_GetApiVersion");
    if (!get_api_version || get_api_version() != MJ_API_VERSION) {
        *error = "MJDOOM.dylib has the wrong engine API version.";
        return false;
    }
    create_fn = (mj_create_fn)dlsym(module, "MJ_Create");
    tick_fn = (mj_tick_fn)dlsym(module, "MJ_Tick");
    post_key_fn = (mj_post_key_fn)dlsym(module, "MJ_PostKey");
    if (!create_fn || !tick_fn || !post_key_fn) {
        *error = "MJDOOM.dylib is missing its API.";
        return false;
    }

    // IWAD: custom file from the config, else the bundled Freedoom
    const std::string selected = load_selected_iwad();
    if (!selected.empty()) {
        std::string file = iwad_folder() + "/" + selected;
        if (is_iwad_file(file)) iwad_path = file;
    }
    if (iwad_path.empty()) {
        const std::string builtin = plugin_dir() + "/freedoom/freedoom1.wad";
        if (!file_exists(builtin)) {
            *error = "the bundled freedoom1.wad is missing from the plugin folder.";
            return false;
        }
        iwad_path = builtin;
    }

    // view state
    canvas_document = sci(SCI_GETDOCPOINTER);
    sci(SCI_SETUNDOCOLLECTION, 0);
    sci(SCI_EMPTYUNDOBUFFER);

    // probe REPLACETARGETMINIMAL with one space
    sci(SCI_SETTARGETRANGE, 0, sci(SCI_GETLENGTH));
    if (sci(SCI_REPLACETARGETMINIMAL, 1, (intptr_t)" ") != 1) {
        *error = "this host's Scintilla lacks SCI_REPLACETARGETMINIMAL.";
        return false;
    }

    // the focused view is the canvas tab's editor (Run DOOM just created it)
    id responder = [[NSApp keyWindow] firstResponder];
    canvas_view = [responder isKindOfClass:[NSView class]] ? (NSView *)responder : nil;

    // indicator (allocate once per process)
    static int allocated = [] {
        int id_ = -1;
        npp(NPPM_ALLOCATEINDICATOR, 1, (intptr_t)&id_);
        return id_;
    }();
    indicator = allocated >= 0 ? allocated : 9;

    update_dark_background();
    ensure_grid();
    hide_decorations();
    update_status_bar();

    // engine start
    mj_host_t host = {};
    host.user = this;
    host.present = &on_present;
    host.on_exit = &on_exit_cb;
    host.log = &on_log;
    const std::string engine_cfg = config_folder() + "/mjdoom";
    mj_options_t opts = {};
    opts.iwad_path = (const mj_u8char_t *)iwad_path.c_str();
    opts.config_dir = (const mj_u8char_t *)engine_cfg.c_str();
    opts.enable_gbuffer = 1;
    if (!create_fn(&host, &opts)) {
        *error = stop_error.empty() ? "the engine could not start." : stop_error;
        return false;
    }
    paused = false;
    return true;
}

void DoomSession::stop() {
    if (stopped) return;
    stopped = true;
    paused = true;
    // restore the view when the canvas is still in it
    if (view && is_canvas_visible()) {
        disable_layout_cache();
        restore_decorations();
        sci(SCI_SETREADONLY, 0);
        sci(SCI_SETUNDOCOLLECTION, 1);
        sci(SCI_EMPTYUNDOBUFFER);
        clear_styling();
        if (indicator >= 0) {
            sci(SCI_SETINDICATORCURRENT, (uintptr_t)indicator);
            sci(SCI_INDICATORCLEARRANGE, 0, sci(SCI_GETLENGTH));
        }
    }
    if (module) {
        dlclose(module);   // atexit in the dylib destroys the engine's malloc zone
        module = nullptr;
    }
}

void DoomSession::tick() {
    if (paused || in_tick || stopped) return;
    in_tick = true;
    const bool running = tick_fn() != 0;
    in_tick = false;
    if (!running) stop_requested = true;
}

void DoomSession::pause_session() {
    if (paused) return;
    paused = true;
    disable_layout_cache();
    restore_decorations();
}

void DoomSession::resume_session() {
    if (!paused || stopped) return;
    if (!is_canvas_visible()) return;
    paused = false;
    if (applied_mode == render_mode::gbuffer) enable_layout_cache();
    apply_render_mode_styles();
    hide_decorations();
    stats_text.clear();
    frames = 0;
    stats_started = 0;
    update_status_bar();
}

// ── key routing (NSEvent monitor; upstream key_router semantics) ──────────────

id g_key_monitor = nil;
int g_held_keys[128] = {};   // physical keyCode → MJ key currently held (0 = none)

std::optional<int> map_doom_key(unsigned short keyCode, NSString *chars) {
    switch (keyCode) {
        case 3: return MJ_KEY_RCTRL;        // F = fire
        case 14: return ' ';                // E = use
        case 13: return MJ_KEY_UPARROW;     // W
        case 0: return ',';                 // A = strafe left
        case 1: return MJ_KEY_DOWNARROW;    // S
        case 2: return '.';                 // D = strafe right
        case 126: return MJ_KEY_UPARROW;
        case 123: return MJ_KEY_LEFTARROW;
        case 125: return MJ_KEY_DOWNARROW;
        case 124: return MJ_KEY_RIGHTARROW;
        case 36: return MJ_KEY_ENTER;
        case 53: return MJ_KEY_ESCAPE;
        case 122: return MJ_KEY_F1;
        case 49: return ' ';
        case 48: return MJ_KEY_TAB;
        case 51: return MJ_KEY_BACKSPACE;
        case 27: return '-';
        case 24: return '=';
        default: break;
    }
    if (chars.length == 1) {
        unichar c = [chars characterAtIndex:0];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))
            return tolower((int)c);
    }
    return std::nullopt;
}

bool doom_holds(int key) {
    for (int held : g_held_keys)
        if (held == key) return true;
    return false;
}

void drop_doom_strokes() {
    if (!g_session || !g_session->post_key_fn) return;
    for (int i = 0; i < 128; ++i) {
        if (!g_held_keys[i]) continue;
        const int key = g_held_keys[i];
        g_held_keys[i] = 0;
        if (!doom_holds(key)) g_session->post_key_fn(0, key, 0);
    }
}

// returns true when the event was consumed by DOOM
bool handle_key_event(NSEvent *ev) {
    DoomSession *s = g_session;
    if (!s || !s->post_key_fn) return false;
    const unsigned short code = ev.keyCode & 0x7F;

    if (ev.type == NSEventTypeFlagsChanged) {
        // Shift = run. Track press/release from the flag.
        if (code == 56 || code == 60) {
            const bool pressed = (ev.modifierFlags & NSEventModifierFlagShift) != 0;
            if (pressed && s->is_focused()) {
                g_held_keys[code] = MJ_KEY_RSHIFT;
                s->post_key_fn(1, MJ_KEY_RSHIFT, 0);
            } else if (!pressed && g_held_keys[code]) {
                g_held_keys[code] = 0;
                if (!doom_holds(MJ_KEY_RSHIFT)) s->post_key_fn(0, MJ_KEY_RSHIFT, 0);
            }
        }
        return false;   // never swallow modifier transitions
    }

    const bool released = ev.type == NSEventTypeKeyUp;
    if (released) {
        if (!g_held_keys[code]) return false;
        const int key = g_held_keys[code];
        g_held_keys[code] = 0;
        if (!doom_holds(key)) s->post_key_fn(0, key, 0);
        return s->is_focused();
    }

    // Cmd / Ctrl / Opt chords go to the app.
    if (ev.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl |
                            NSEventModifierFlagOption))
        return false;
    if (!s->is_focused()) return false;

    NSString *chars = ev.charactersIgnoringModifiers ?: @"";
    if (const auto key = map_doom_key(code, chars)) {
        g_held_keys[code] = *key;
        int ch = 0;
        if (chars.length == 1) {
            unichar c = [chars characterAtIndex:0];
            if (c >= ' ' && c < 0x7F) ch = (int)c;
        }
        s->post_key_fn(1, *key, ch);
        return true;
    }
    // physical , . cycle the render modes (A/D send the strafe keys)
    if (code == 43) { if (!ev.isARepeat) s->cycle_render_mode(-1); return true; }
    if (code == 47) { if (!ev.isARepeat) s->cycle_render_mode(1); return true; }
    // block everything else (it would edit the canvas or move its caret)
    return true;
}

void install_key_monitor() {
    if (g_key_monitor) return;
    g_key_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:
                         (NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged)
                                                          handler:^NSEvent *(NSEvent *ev) {
        return handle_key_event(ev) ? nil : ev;
    }];
}
void remove_key_monitor() {
    if (g_key_monitor) {
        [NSEvent removeMonitor:g_key_monitor];
        g_key_monitor = nil;
    }
}

// ── frame timer ───────────────────────────────────────────────────────────────

NSTimer *g_frame_timer = nil;

void command_stop_doom();

void frame_tick() {
    DoomSession *s = g_session;
    if (!s) return;
    if (s->stop_requested) { command_stop_doom(); return; }
    if (!s->is_focused()) drop_doom_strokes();
    s->tick();
    if (s->stop_requested) command_stop_doom();
}

void start_frame_timer() {
    if (g_frame_timer) return;
    g_frame_timer = [NSTimer timerWithTimeInterval:0.030 repeats:YES block:^(NSTimer *t) {
        frame_tick();
    }];
    [[NSRunLoop currentRunLoop] addTimer:g_frame_timer forMode:NSRunLoopCommonModes];
}
void stop_frame_timer() {
    [g_frame_timer invalidate];
    g_frame_timer = nil;
}

// ── commands ──────────────────────────────────────────────────────────────────

void command_run_doom_phase2(DoomSession *s, intptr_t prevBuf, int attempt) {
    intptr_t now = npp(NPPM_GETCURRENTBUFFERID);
    if (now == prevBuf || now == 0) {
        if (attempt >= 20) {
            delete s;
            g_session = nullptr;
            alertError("Could not create the DOOM tab.");
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            command_run_doom_phase2(s, prevBuf, attempt + 1);
        });
        return;
    }
    s->canvas_buffer = now;
    s->view = curSci();
    npp(NPPM_SETUNTITLEDNAME, (uintptr_t)now, (intptr_t)"NppDOOM");   // 1.1.5; harmless no-op before

    std::string error;
    if (!s->start(&error)) {
        s->stop();
        delete s;
        g_session = nullptr;
        alertError("NppDOOM couldn't start.\n\n" + error);
        return;
    }
    install_key_monitor();
    start_frame_timer();
}

void command_run_doom() {
    if (g_session) {
        // Only one DOOM runs at a time (engine globals); point at its tab.
        // (switching to it fires NPPN_BUFFERACTIVATED, which resumes it)
        npp(NPPM_SETSTATUSBAR, STATUSBAR_DOC_TYPE,
            (intptr_t)"NppDOOM is already running — switch to its NppDOOM tab to resume");
        return;
    }
    DoomSession *s = new DoomSession();
    g_session = s;
    intptr_t prevBuf = npp(NPPM_GETCURRENTBUFFERID);
    npp(NPPM_MENUCOMMAND, 0, 41001);   // IDM_FILE_NEW
    command_run_doom_phase2(s, prevBuf, 0);
}

void command_stop_doom() {
    DoomSession *s = g_session;
    if (!s) return;
    if (s->in_tick) { s->stop_requested = true; return; }
    stop_frame_timer();
    remove_key_monitor();
    drop_doom_strokes();
    const std::string error = s->stop_error;
    s->stop();
    delete s;
    g_session = nullptr;
    memset(g_held_keys, 0, sizeof(g_held_keys));
    if (!error.empty())
        alertError("DOOM stopped with an error.\n\n" + error);
}

void command_settings() {
    // IWAD picker: bundled Freedoom or a .wad from plugins/Config/NppDOOM/iwad
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"NppDOOM Settings";
    NSMutableArray<NSString *> *wads = [NSMutableArray array];
    NSArray *files = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:@(iwad_folder().c_str()) error:nil];
    for (NSString *f in [files sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)])
        if ([f.pathExtension.lowercaseString isEqualToString:@"wad"]) [wads addObject:f];
    a.informativeText = [NSString stringWithFormat:
        @"IWAD to play. Drop your own .wad files into\n%s\nand reopen Settings to pick them.",
        iwad_folder().c_str()];
    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 280, 26) pullsDown:NO];
    [popup addItemWithTitle:@"Built-in Freedoom (Phase 1)"];
    for (NSString *w in wads) [popup addItemWithTitle:w];
    const std::string selected = load_selected_iwad();
    if (!selected.empty()) [popup selectItemWithTitle:@(selected.c_str())];
    a.accessoryView = popup;
    [a addButtonWithTitle:@"Save"];
    [a addButtonWithTitle:@"Open IWAD Folder"];
    [a addButtonWithTitle:@"Cancel"];
    NSModalResponse resp = [a runModal];
    if (resp == NSAlertFirstButtonReturn) {
        save_selected_iwad(popup.indexOfSelectedItem == 0
                               ? "" : (popup.selectedItem.title.UTF8String ?: ""));
    } else if (resp == NSAlertSecondButtonReturn) {
        [[NSWorkspace sharedWorkspace] openURL:
            [NSURL fileURLWithPath:@(iwad_folder().c_str())]];
    }
}

void command_about() {
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"NppDOOM 1.0";
    a.informativeText =
        @"Plays DOOM in a document tab, drawn as text. Start it from "
        @"Plugins ▸ NppDOOM ▸ Run DOOM; switching to another tab pauses it.\n\n"
        @"Keys: WASD / arrows move, F fires, E or Space uses, Shift runs, "
        @"Tab automap, Esc menu. Press . or , to cycle the five render modes "
        @"(mono / highlight / true colour / backdrop / g-buffer).\n\n"
        @"Ships with Freedoom (freedoom.github.io); your own IWADs go in "
        @"Settings. Engine: MJDOOM (chocolate-doom lineage, GPL-2+). "
        @"macOS port of the Windows plugin. Sound is not ported yet.";
    [a runModal];
}

void setCommand(size_t i, const char *name, PFUNCPLUGINCMD f) {
    strncpy(g_funcs[i]._itemName, name, sizeof(g_funcs[i]._itemName) - 1);
    g_funcs[i]._pFunc = f;
    g_funcs[i]._init2Check = false;
    g_funcs[i]._pShKey = nullptr;
}

} // namespace

NPP_EXPORT void setInfo(struct NppData data) {
    g_npp = data;
    setCommand(0, "Run DOOM", command_run_doom);
    setCommand(1, "Stop DOOM", command_stop_doom);
    setCommand(2, "Settings…", command_settings);
    setCommand(3, "---", nullptr);
    setCommand(4, "About…", command_about);
}
NPP_EXPORT const char *getName(void) { return "NppDOOM"; }
NPP_EXPORT struct FuncItem *getFuncsArray(int *count) {
    *count = 5;
    return g_funcs;
}
NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
        case NPPN_BUFFERACTIVATED: {
            if (!g_session) break;
            const intptr_t buffer = (intptr_t)npp(NPPM_GETCURRENTBUFFERID);
            if (buffer == g_session->canvas_buffer) {
                g_session->resume_session();
            } else {
                drop_doom_strokes();
                g_session->pause_session();
            }
            break;
        }
        case NPPN_FILEBEFORECLOSE:   // 1.1.5-only here
        case NPPN_FILECLOSED:        // covers 1.1.4
            if (g_session && (intptr_t)n->nmhdr.idFrom == g_session->canvas_buffer)
                command_stop_doom();
            break;
        case NPPN_LANGCHANGED:
        case NPPN_WORDSTYLESUPDATED:
        case NPPN_DARKMODECHANGED:
            if (g_session) g_session->reapply_view_settings();
            break;
        case NPPN_SHUTDOWN:
            stop_frame_timer();
            remove_key_monitor();
            if (g_session) {
                g_session->view = 0;   // detach: the host is tearing views down
                command_stop_doom();
            }
            break;
    }
}
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
