// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <functional>
#include <vector>
#include <string>
#include <map>
#include <memory>
#include <mutex>
#include <span>

namespace nc::term {

class Task
{
public:
    Task();
    ~Task(); // NO virtual here

    void SetOnChildOutput(std::function<void(const void *_d, size_t _sz)> _callback);

    // Returns false if _feed contains ASCII/C1 control characters (including CR, LF, TAB, NUL, ESC)
    // or Unicode line/paragraph separators that cannot be transported safely through interactive PTY input.
    static bool IsSafeForShellFeed(std::string_view _feed) noexcept;

    static std::string EscapeShellFeed(std::string_view _feed);

    struct WriteQueueResult {
        bool accepted = false;
        size_t written_now = 0;
        bool hard_error = false;
    };

    // Writes _data non-blockingly to _fd when _pending is empty and queues any remainder in _pending, all-or-nothing.
    // If adding _data would exceed _max_pending_bytes, returns accepted=false with 0 bytes written or queued.
    [[nodiscard]] static WriteQueueResult
    WriteOrQueueAll(int _fd, std::string &_pending, std::string_view _data, size_t _max_pending_bytes);

    // TODO: pwd
    // _process_path is a full path to the executable
    // Returns a pid of a new process or -1 and errno indicates an error
    static int RunDetachedProcess(const std::string &_process_path, const std::vector<std::string> &_args);

protected:
    void DoCalloutOnChildOutput(const void *_d, size_t _sz);

    static int SetupTermios(int _fd);

    static int SetTermWindow(int _fd,
                             unsigned short _chars_width,
                             unsigned short _chars_height,
                             unsigned short _pix_width = 0,
                             unsigned short _pix_height = 0);

    static void SetupHandlesAndSID(int _slave_fd);

    static std::span<const std::pair<std::string, std::string>> BuildEnv();
    static std::vector<std::string>
    BuildChildEnvEntries(std::span<const std::pair<std::string, std::string>> _base_env,
                         std::span<const std::pair<std::string, std::string>> _custom_env,
                         bool _add_bash_hist_control);
    static void SetEnv(std::span<const std::pair<std::string, std::string>> _env);

    // assumes that some data is available already (call only after select()'ing)
    // will block for _usec_wait usecs
    // returns amount of bytes read
    // no error return available
    static unsigned ReadInputAsMuchAsAvailable(int _fd, void *_buf, unsigned _buf_sz, int _usec_wait = 1);

private:
    std::shared_ptr<std::function<void(const void *_d, size_t _sz)>> m_OnChildOutput;
    std::mutex m_OnChildOutputLock;
};

} // namespace nc::term
