// Game-folder setup and menu tracking for noita-ios.
//
// fit_screen: Noita's window/render size comes from config.xml (window_w/h, backbuffer_width/height,
// internal_size_w/h; 1280x720 by default), and the game draws exactly that, so a 16:9 window on a ~1.42 Duo panel
// or a ~2.17 iPhone is letterboxed. Before the game starts, set all six to the screen's shape, keeping at least
// 1280x720 (the size Noita's UI is laid out for: one side stays at its default, the other grows). Applies to the
// game folder's config.xml (the defaults) and, if the game has written one, save_shared/config.xml. The original
// is kept once as config.xml.noita-ios-orig. NOITA_FIT_SCREEN=0 skips it.
//
// noita_ios mod: Noita calls a mod's OnWorldPostUpdate every world frame and OnPausedChanged on pause/inventory.
// The mod hands "noita-ios f=<frame> p=<0 running|1 paused|2 inventory>" to mina4mac_telemetry (mina4mac's Lua
// bridge, read back with lua_telemetry). menu_watch turns that into "in a menu" (main menu, pause menu, any time
// world frames stop) vs "in the world" (frames advancing, or the inventory, which is played with the pad) for the
// on-screen pad. The mod is installed into <game>/mods/noita_ios and enabled in save00/mod_config.xml at every
// launch. It only reads game state. NOITA_IOS_MOD=0 skips it (the pad then stays visible).
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

extern double ios_screen_aspect(void);
extern void ios_controls_set_menu(int in_menu);
extern void lua_telemetry(char *out, size_t n);  // mina4mac runtime/lua51.c

static char *read_file(const char *path, long *len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    rewind(f);
    char *b = malloc(n + 1);
    if (b && fread(b, 1, n, f) != (size_t)n) { free(b); b = NULL; }
    fclose(f);
    if (b) b[n] = 0, *len = n;
    return b;
}

static int write_file(const char *path, const char *data, size_t n) {
    char tmp[4096];
    snprintf(tmp, sizeof tmp, "%s.tmp", path);
    FILE *f = fopen(tmp, "wb");
    if (!f) return -1;
    int ok = fwrite(data, 1, n, f) == n;
    ok &= fclose(f) == 0;
    return ok ? rename(tmp, path) : (remove(tmp), -1);
}

// Sets attribute `name` of the <Config ...> element to `val`, adding it after "<Config" if absent.
// Matches only "name=" preceded by whitespace and outside the leading comment. Returns a new buffer.
static char *set_attr(char *buf, const char *name, const char *val) {
    char *start = strstr(buf, "<Config");
    if (!start) return buf;
    size_t nl = strlen(name);
    char *p = start, *hit = NULL;
    while ((p = strstr(p, name))) {
        if ((p[-1] == ' ' || p[-1] == '\t' || p[-1] == '\n' || p[-1] == '\r') && !strncmp(p + nl, "=\"", 2)) {
            hit = p;
            break;
        }
        p += nl;
    }
    char *out;
    if (hit) {
        char *v = hit + nl + 2, *e = strchr(v, '"');
        if (!e) return buf;
        if ((size_t)(e - v) == strlen(val) && !strncmp(v, val, e - v)) return buf;
        size_t pre = v - buf;
        out = malloc(strlen(buf) + strlen(val) + 1);
        memcpy(out, buf, pre);
        strcpy(out + pre, val);
        strcat(out, e);
    } else {
        size_t pre = start + 7 - buf;  // after "<Config"
        out = malloc(strlen(buf) + nl + strlen(val) + 8);
        memcpy(out, buf, pre);
        sprintf(out + pre, "\r\n\t%s=\"%s\"", name, val);
        strcat(out, start + 7);
    }
    free(buf);
    return out;
}

static void fit_config(const char *path, int w, int h) {
    long n;
    char *b = read_file(path, &n);
    if (!b) return;
    char orig[4096];
    struct stat st;
    snprintf(orig, sizeof orig, "%s.noita-ios-orig", path);
    if (stat(orig, &st)) write_file(orig, b, n);
    char sw[16], sh[16];
    snprintf(sw, sizeof sw, "%d", w), snprintf(sh, sizeof sh, "%d", h);
    const char *ws[] = {"window_w", "backbuffer_width", "internal_size_w"};
    const char *hs[] = {"window_h", "backbuffer_height", "internal_size_h"};
    char *before = strdup(b);
    for (int i = 0; i < 3; i++) b = set_attr(b, ws[i], sw), b = set_attr(b, hs[i], sh);
    if (strcmp(before, b)) {
        int r = write_file(path, b, strlen(b));
        fprintf(stderr, "[ios] %s: %dx%d%s\n", path, w, h, r ? " (write failed)" : "");
    }
    free(before);
    free(b);
}

static int fit_w = 1280, fit_h = 720;  // the window size fit_screen chose (the noita_ios mod's magic numbers)

static void fit_screen(const char *game, const char *save) {
    const char *env = getenv("NOITA_FIT_SCREEN");
    if (env && *env == '0') return;
    double a = ios_screen_aspect();
    if (a < 1.2 || a > 3) return;  // nonsense: leave the config alone
    int w = 1280, h = 720;
    if (a >= 1280.0 / 720) w = ((int)(720 * a + 0.5)) & ~1;
    else h = ((int)(1280 / a + 0.5)) & ~1;
    char p[4096];
    snprintf(p, sizeof p, "%s/config.xml", game);
    fit_w = w, fit_h = h;
    fit_config(p, w, h);
    snprintf(p, sizeof p, "%s/save_shared/config.xml", save);
    fit_config(p, w, h);
}

static const char MOD_XML[] =
    "<Mod\n"
    "\tname=\"noita_ios\"\n"
    "\tdescription=\"noita-ios: tells the iOS app whether you are in the world or a menu, to show or hide the "
    "on-screen controller (installed by the app; reads game state only)\"\n"
    ">\n"
    "</Mod>\n";
static const char MOD_LUA[] =
    "-- noita-ios (installed by the iOS app): reports world frames and pause state to the app through\n"
    "-- mina4mac_telemetry, so it can hide the on-screen controller in menus. Reads game state only.\n"
    "if ModDoesFileExist and ModDoesFileExist(\"mods/noita_ios/magic.xml\") then\n"
    "\tModMagicNumbersFileAdd(\"mods/noita_ios/magic.xml\")\n"
    "end\n"
    "local paused = 0\n"
    "local function inventory_open()\n"
    "\tlocal player = EntityGetWithTag(\"player_unit\")[1]\n"
    "\tif not player then return false end\n"
    "\tlocal gui = EntityGetFirstComponentIncludingDisabled(player, \"InventoryGuiComponent\")\n"
    "\treturn gui ~= nil and ComponentGetValue2(gui, \"mActive\") == true\n"
    "end\n"
    "-- SEEK fire mode: nearest enemy on screen with no terrain between it and the player (RaytraceSurfaces).\n"
    "local function target()\n"
    "\tlocal player = EntityGetWithTag(\"player_unit\")[1]\n"
    "\tif not player then return 0, 0, 0 end\n"
    "\tlocal px, py = EntityGetTransform(player)\n"
    "\tpy = py - 5\n"
    "\tlocal cx, cy, cw, ch = GameGetCameraBounds()\n"
    "\tlocal bd, bx, by = nil, 0, 0\n"
    "\tfor _, e in ipairs(EntityGetInRadiusWithTag(px, py, 400, \"enemy\") or {}) do\n"
    "\t\tlocal ex, ey = EntityGetTransform(e)\n"
    "\t\tey = ey - 4\n"
    "\t\tif ex >= cx and ex <= cx + cw and ey >= cy and ey <= cy + ch and GameGetGameEffectCount(e, \"CHARM\") == 0 then\n"
    "\t\t\tlocal d = (ex - px) ^ 2 + (ey - py) ^ 2\n"
    "\t\t\tif (not bd or d < bd) and not RaytraceSurfaces(px, py, ex, ey) then bd, bx, by = d, ex - px, ey - py end\n"
    "\t\tend\n"
    "\tend\n"
    "\tif bd then return 1, bx, by end\n"
    "\treturn 0, 0, 0\n"
    "end\n"
    "local function report()\n"
    "\tif mina4mac_telemetry then\n"
    "\t\tlocal p = paused\n"
    "\t\tif p == 0 and inventory_open() then p = 2 end\n"
    "\t\tlocal t, tx, ty = 0, 0, 0\n"
    "\t\tif p == 0 then t, tx, ty = target() end\n"
    "\t\tmina4mac_telemetry(string.format(\"noita-ios f=%d p=%d t=%d x=%d y=%d\", GameGetFrameNum(), p, t,\n"
    "\t\t\tmath.floor(tx), math.floor(ty)))\n"
    "\tend\n"
    "end\n"
    "function OnWorldPostUpdate() report() end\n"
    "function OnPausedChanged(is_paused, is_inventory_pause)\n"
    "\tpaused = (not is_paused and 0) or (is_inventory_pause and 2) or 1\n"
    "\treport()\n"
    "end\n";

static void mkdirs(const char *path) {  // mkdir -p
    char p[4096];
    snprintf(p, sizeof p, "%s", path);
    for (char *c = p + 1; *c; c++)
        if (*c == '/') *c = 0, mkdir(p, 0755), *c = '/';
    mkdir(p, 0755);
}

static void put_file(const char *path, const char *data) {
    long n;
    char *old = read_file(path, &n);
    int same = old && (size_t)n == strlen(data) && !memcmp(old, data, n);
    free(old);
    if (!same) write_file(path, data, strlen(data));
}

// Returns 1 if the mod was already enabled in the save before this launch (the game kept it: it will report).
static int install_mod(const char *game, const char *save) {
    const char *env = getenv("NOITA_IOS_MOD");
    if (env && *env == '0') return 0;
    char p[4096];
    snprintf(p, sizeof p, "%s/mods", game);
    mkdir(p, 0755);
    snprintf(p, sizeof p, "%s/mods/noita_ios", game);
    mkdir(p, 0755);
    snprintf(p, sizeof p, "%s/mods/noita_ios/mod.xml", game);
    put_file(p, MOD_XML);
    snprintf(p, sizeof p, "%s/mods/noita_ios/init.lua", game);
    put_file(p, MOD_LUA);
    // The world is drawn over VIRTUAL_RESOLUTION_X x _Y world pixels (427x242 for the default 1280x720 window).
    // A taller/wider window keeps that world area and leaves the extra strip without terrain (the missing
    // floor), so scale the virtual resolution with the window: same world pixels per screen pixel.
    snprintf(p, sizeof p, "%s/mods/noita_ios/magic.xml", game);
    char magic[256];
    snprintf(magic, sizeof magic, "<MagicNumbers\n  VIRTUAL_RESOLUTION_X=\"%d\"\n  VIRTUAL_RESOLUTION_Y=\"%d\"\n>\n</MagicNumbers>\n",
             (fit_w * 427 + 640) / 1280, (fit_h * 242 + 360) / 720);
    put_file(p, magic);
    fprintf(stderr, "[ios] noita_ios magic numbers: virtual resolution %dx%d\n", (fit_w * 427 + 640) / 1280,
            (fit_h * 242 + 360) / 720);

    snprintf(p, sizeof p, "%s/save00/mod_config.xml", save);
    long n;
    char *cfg = read_file(p, &n);
    static const char ENABLED[] = "<Mod enabled=\"1\" name=\"noita_ios\"";
    static const char ENTRY[] =
        "  <Mod enabled=\"1\" name=\"noita_ios\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n";
    int was = cfg && strstr(cfg, ENABLED);
    if (!was) {
        char *out;
        char *dis = cfg ? strstr(cfg, "<Mod enabled=\"0\" name=\"noita_ios\"") : NULL;
        char *end = cfg ? strstr(cfg, "</Mods>") : NULL;
        if (dis) {
            dis[14] = '1';  // enabled="0" -> "1"
            out = strdup(cfg);
        } else if (end) {
            size_t pre = end - cfg;
            out = malloc(n + sizeof ENTRY);
            memcpy(out, cfg, pre);
            strcpy(out + pre, ENTRY);
            strcat(out, end);
        } else {  // no save yet: the game fills in the other mods it finds
            char d[4096];
            snprintf(d, sizeof d, "%s/save00", save);
            mkdirs(d);
            out = malloc(sizeof ENTRY + 32);
            sprintf(out, "<Mods>\n%s</Mods>\n", ENTRY);
        }
        int r = out ? write_file(p, out, strlen(out)) : -1;
        free(out);
        if (r) {
            free(cfg);
            fprintf(stderr, "[ios] noita_ios mod: could not write %s\n", p);
            return 0;
        }
    }
    free(cfg);
    fprintf(stderr, "[ios] noita_ios mod installed, %s\n", was ? "enabled" : "enabled now");
    return 1;  // enabled for this launch either way (the game reads mod_config.xml at start)
}

void ios_game_setup(const char *game) {
    char save[4096];
    snprintf(save, sizeof save, "%s/Library/Application Support/mina4mac/AppData/LocalLow/Nolla_Games_Noita",
             getenv("HOME"));
    fit_screen(game, save);
    if (install_mod(game, save)) ios_controls_set_menu(1);  // starts in the main menu
}

// Every frame (render thread): the mod's latest report -> menu / world for the on-screen pad.
void ios_menu_watch(void) {
    static int last_frame = -1, state = -1;
    static double changed;
    char t[256];
    int f, p;
    lua_telemetry(t, sizeof t);
    int tseen = 0, tx = 0, ty = 0;
    // The Steam button (glue/steam_ui.m) belongs to the main menu: no run has reported yet (the title screen, about
    // 5 s after the first frame so it skips the logos), or the world has stopped without the pause screen being open
    // (back at the title screen; also briefly while a new run loads).
    extern void ios_steam_set_main_menu(int on);
    static int frames;
    frames++;
    if (sscanf(t, "noita-ios f=%d p=%d t=%d x=%d y=%d", &f, &p, &tseen, &tx, &ty) < 2) {  // no reports yet
        if (frames > 300) ios_steam_set_main_menu(1);
        return;
    }
    extern void ios_controls_set_target(int seen, int dx, int dy);
    ios_controls_set_target(tseen, tx, ty);
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    double now = ts.tv_sec + ts.tv_nsec / 1e9;
    if (f != last_frame) last_frame = f, changed = now;
    static int last_p = -1;
    if (p != last_p) {
        fprintf(stderr, "[ios] game state p=%d (0 running, 1 paused, 2 inventory) at frame %d\n", p, f);
        last_p = p;
    }
    int in_menu = !(p == 2 || (p == 0 && now - changed < 0.75));
    ios_steam_set_main_menu(p == 0 && now - changed > 2.0);
    if (in_menu != state) {
        state = in_menu;
        ios_controls_set_menu(in_menu);
    }
    static int inv = -1;
    if ((p == 2) != inv) {
        inv = p == 2;
        extern void ios_controls_set_inventory(int open);
        ios_controls_set_inventory(inv);
    }
}
