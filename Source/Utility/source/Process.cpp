// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <Utility/Process.h>
#include <Base/CloseFrom.h>
#include <cstdlib>
#include <cstring>
#include <unistd.h>

namespace nc::utility {

namespace {

const char *GetImgNameFromPath(const char *_path) noexcept
{
    const char *img_name = std::strrchr(_path, '/');
    return img_name != nullptr ? img_name + 1 : _path;
}

} // namespace

int RunDetachedProcess(const std::string &_process_path, const std::vector<std::string> &_args)
{
    if( access(_process_path.c_str(), F_OK | X_OK) < 0 )
        return -1;

    const int rc = fork();
    if( rc == 0 ) {
        char **argvs = static_cast<char **>(std::malloc(sizeof(char *) * (_args.size() + 2)));
        argvs[0] = strdup(GetImgNameFromPath(_process_path.c_str()));
        for( size_t i = 0; i < _args.size(); ++i )
            argvs[i + 1] = strdup(_args[i].c_str());
        argvs[_args.size() + 1] = nullptr;

        nc::base::CloseFrom(3);

        execvp(_process_path.c_str(), argvs);

        _exit(1); // never reached on successful execvp
    }

    return rc;
}

} // namespace nc::utility
