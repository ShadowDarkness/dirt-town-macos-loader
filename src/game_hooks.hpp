#pragma once

#include <string_view>

namespace dirt_town::hooks {

struct LoaderApiInfo {
    int api_version = 1;
    std::string_view game_build = "unverified";
};

inline LoaderApiInfo current_api() {
    return LoaderApiInfo{};
}

} // namespace dirt_town::hooks
