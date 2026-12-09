// DOOM (2016) settings for the game-agnostic runtime (see game.h).
#include "game.h"
#include <stdlib.h>

#ifdef DOOM_EDITION_GOG
// The GOG release (built with EDITION=gog): its steam_api64.dll is GOG's adapter to Galaxy, and the player
// may not own DOOM on Steam, so the Steam layer always runs offline (the player is "Player", saves stay
// local, no Steam Cloud sync), whether or not the Steam client is running.
__attribute__((constructor)) static void gog_steam_offline(void) { setenv("DOOM_STEAM_OFFLINE", "1", 0); }
#endif

static const char *const doom_args[] = {
    // Always Vulkan: the OpenGL renderer is the game's other executable (DOOMx64.exe), which is not part of
    // this port. A saved r_renderAPI "0" (from picking OpenGL in the Video menu) would otherwise make every
    // launch fail; command-line cvars are applied after the config file, so this wins.
    "+r_renderAPI", "1", NULL,
};

const RtGame rt_game = {
    .name = "DOOM",
    .exe = "DOOMx64vk.exe",
    .win_dir = "C:\\DOOM",
    .data_name = "doom-recomp",
    .log_name = "DOOM-recomp",
    .env_prefix = "DOOM",
    .steam_folder = "DOOM",
    .steam_app_id = 379720,
    .relaunch_prefix = "DOOMx64",
    .extra_args = doom_args,
    // Mac-only Steam Cloud sync of the save folder; with NSR, src/cloud_doom.c turns it off and saves go to the
    // folder Steam syncs with Windows instead
    .cloud_save_dir = "c/users/Player/Saved Games/id Software/DOOM/base/savegame.user/%llu",
    .cloud_prefix = "doomrecomp/",
    .computer_name = "DOOM-MAC",
    .pick_folder_msg = "Choose your DOOM (2016) game folder: the one that contains DOOMx64vk.exe.",
    // Offline (GOG, or no Steam client): no "Loading title storage" wait while the game retries its online
    // sign-in, which can't succeed without Steam, and no telemetry or other web requests.
    .steam_offline_logged_off = 1,
    .offline_no_http = 1,
};

// DOOM_DEV_COMMANDS=1: the engine's developer commands (map, devmap, nextmap, god, noclip, ...) for testing, as
// in Dev Mode, which a production build otherwise enters only by loading a save made in it. Read by two
// instruction patches (tools/patches_gog.txt): the command system then looks a command up among all of them,
// not only the production ones, and lets a developer command run. Off, the game is unchanged.
// The engine marks every save made in Dev Mode as "cheat" for good, so the switch works only with a save folder
// of its own (DOOM_DATA_DIR): the player's own saves are never touched.
int doom_dev_commands(void) {
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("DOOM_DEV_COMMANDS"), *d = getenv("DOOM_DATA_DIR");
        on = e && *e && *e != '0' && d && *d;
    }
    return on;
}
