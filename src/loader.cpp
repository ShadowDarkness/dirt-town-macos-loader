#include "game_hooks.hpp"
#include <filesystem>
#include <fstream>
#include <mach-o/dyld.h>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace {

fs::path get_executable_dir() {
    uint32_t size = 0;
    _NSGetExecutablePath(nullptr, &size);
    std::string buf(size, '\0');
    if (_NSGetExecutablePath(buf.data(), &size) != 0) {
        return fs::current_path();
    }
    return fs::weakly_canonical(fs::path(buf.c_str())).parent_path();
}

void log_line(const fs::path& log_path, const std::string& msg) {
    std::ofstream out(log_path, std::ios::app);
    if (out) {
        out << msg << "\n";
    }
}

} // namespace

__attribute__((constructor))
static void dirt_town_loader_init() {
    const fs::path game_dir = get_executable_dir();
    const fs::path mods_dir = game_dir / "mods";
    const fs::path log_path = mods_dir / "modloader.log";

    std::error_code ec;
    fs::create_directories(mods_dir, ec);
    const auto api = dirt_town::hooks::current_api();
    log_line(log_path, "[init] Dirt Town macOS loader starting (api=" + std::to_string(api.api_version) + ")");

    std::vector<std::string> enabled;
    std::vector<std::string> disabled;

    for (const auto& entry : fs::directory_iterator(mods_dir, ec)) {
        const std::string name = entry.path().filename().string();
        if (name == "modloader.log" || name.starts_with(".")) {
            continue;
        }
        if (name.starts_with("_")) {
            disabled.push_back(name);
        } else {
            enabled.push_back(name);
        }
    }

    log_line(log_path, "[mods] enabled=" + std::to_string(enabled.size()) +
                       " disabled=" + std::to_string(disabled.size()));
    for (const auto& m : enabled) {
        log_line(log_path, "  + " + m);
    }
}
