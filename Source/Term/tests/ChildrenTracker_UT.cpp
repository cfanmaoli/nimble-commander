// Copyright (C) 2023-2026 Michael Kazakov. Subject to GNU General Public License version 3.

#include "Tests.h"
#include "AtomicHolder.h"
#include "ChildrenTracker.h"
#include <array>
#include <cerrno>
#include <limits>
#include <unistd.h>

#define PREFIX "nc::term::ChildrenTracker "

namespace ChildrenTrackerTest {

using namespace nc;
using namespace nc::term;
using namespace std::chrono_literals;

namespace {

// Synchronises a forked child with the parent without fixed sleeps: the child blocks in Wait()
// until the parent has observed the fork event (proving ChildrenTracker subscribed to the child)
// and calls Release().
class PipeGate
{
public:
    PipeGate() { REQUIRE(::pipe(m_FDs) == 0); }
    ~PipeGate() { CloseAll(); }
    PipeGate(const PipeGate &) = delete;
    PipeGate &operator=(const PipeGate &) = delete;

    void Release()
    {
        if( m_FDs[1] >= 0 ) {
            ::close(m_FDs[1]);
            m_FDs[1] = -1;
        }
    }

    void WaitInChild()
    {
        if( m_FDs[1] >= 0 ) {
            ::close(m_FDs[1]);
            m_FDs[1] = -1;
        }
        char buf = 0;
        while( ::read(m_FDs[0], &buf, 1) < 0 && errno == EINTR ) {
        }
        ::close(m_FDs[0]);
        m_FDs[0] = -1;
    }

    void CloseReadInParent()
    {
        if( m_FDs[0] >= 0 ) {
            ::close(m_FDs[0]);
            m_FDs[0] = -1;
        }
    }

private:
    void CloseAll()
    {
        for( int &fd : m_FDs ) {
            if( fd >= 0 ) {
                ::close(fd);
                fd = -1;
            }
        }
    }

    int m_FDs[2] = {-1, -1};
};

} // namespace

static int reap(const int pid)
{
    pid_t r = 0;
    do {
        r = waitpid(pid, nullptr, 0);
    } while( r == -1 && errno == EINTR );
    return r;
}

TEST_CASE(PREFIX "Generic cases")
{
    const int p1 = getpid();
    QueuedAtomicHolder<ChildrenTracker::Event> ncalled;
    ncalled.strict(false);

    const auto cb = [&ncalled, current = ChildrenTracker::Event{}](ChildrenTracker::Event _event) mutable {
        current.forks += _event.forks;
        current.execs += _event.execs;
        current.exits += _event.exits;
        ncalled.store(current);
    };

    const ChildrenTracker tracker{p1, cb};
    CHECK(tracker.KnownProcesses() == 1); // expect only this single process and no children at the beginning

    SECTION("Nothing")
    {
    }
    SECTION("Single fork")
    {
        PipeGate gate;
        const int p2 = fork();
        if( p2 == 0 ) {
            gate.WaitInChild();
            _exit(0);
        }
        CHECK(p2 > 0);
        gate.CloseReadInParent();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 1, .execs = 0, .exits = 0}, true));
        gate.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 1, .execs = 0, .exits = 1}, true));
        CHECK(reap(p2) == p2);
    }
    SECTION("Two sequent forks")
    {
        PipeGate gate1;
        const int p2 = fork();
        if( p2 == 0 ) {
            gate1.WaitInChild();
            _exit(0);
        }
        CHECK(p2 > 0);
        gate1.CloseReadInParent();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 1, .execs = 0, .exits = 0}, true));
        gate1.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 1, .execs = 0, .exits = 1}, true));

        PipeGate gate2;
        const int p3 = fork();
        if( p3 == 0 ) {
            gate2.WaitInChild();
            _exit(0);
        }
        CHECK(p3 > 0);
        gate2.CloseReadInParent();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 2, .execs = 0, .exits = 1}, true));
        gate2.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 2, .execs = 0, .exits = 2}, true));
        CHECK(reap(p2) == p2);
        CHECK(reap(p3) == p3);
    }
    SECTION("Two recursive forks")
    {
        PipeGate gate1;
        PipeGate gate2;
        const int p2 = fork();
        if( p2 == 0 ) {
            gate2.Release(); // only the top parent holds gate2's write end
            gate1.WaitInChild();
            if( const int p3 = fork(); p3 == 0 ) {
                gate2.WaitInChild();
                _exit(0);
            }
            else {
                gate2.CloseReadInParent();
                reap(p3);
            }
            _exit(0);
        }
        CHECK(p2 > 0);
        gate1.CloseReadInParent();
        gate2.CloseReadInParent();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 1, .execs = 0, .exits = 0}, true));
        gate1.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 2, .execs = 0, .exits = 0}, true));
        gate2.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 2, .execs = 0, .exits = 2}, true));
        CHECK(reap(p2) == p2);
    }
    SECTION("Three recursive forks")
    {
        PipeGate gate1;
        PipeGate gate2;
        PipeGate gate3;
        const int p2 = fork();
        if( p2 == 0 ) {
            gate2.Release();
            gate3.Release();
            gate1.WaitInChild();
            if( const int p3 = fork(); p3 == 0 ) {
                gate2.WaitInChild();
                if( const int p4 = fork(); p4 == 0 ) {
                    gate3.WaitInChild();
                    _exit(0);
                }
                else {
                    gate3.CloseReadInParent();
                    reap(p4);
                }
                _exit(0);
            }
            else {
                gate2.CloseReadInParent();
                gate3.CloseReadInParent();
                reap(p3);
            }
            _exit(0);
        }
        CHECK(p2 > 0);
        gate1.CloseReadInParent();
        gate2.CloseReadInParent();
        gate3.CloseReadInParent();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 1, .execs = 0, .exits = 0}, true));
        gate1.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 2, .execs = 0, .exits = 0}, true));
        gate2.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 3, .execs = 0, .exits = 0}, true));
        gate3.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 3, .execs = 0, .exits = 3}, true));
        CHECK(reap(p2) == p2);
    }
    SECTION("2 x two recursive forks")
    {
        PipeGate level1;
        PipeGate level2;
        const int p2 = fork();
        if( p2 == 0 ) {
            level2.Release();
            level1.WaitInChild();
            if( const int p3 = fork(); p3 == 0 ) {
                level2.WaitInChild();
                _exit(0);
            }
            else {
                level2.CloseReadInParent();
                reap(p3);
            }
            _exit(0);
        }
        const int p4 = fork();
        if( p4 == 0 ) {
            level2.Release();
            level1.WaitInChild();
            if( const int p5 = fork(); p5 == 0 ) {
                level2.WaitInChild();
                _exit(0);
            }
            else {
                level2.CloseReadInParent();
                reap(p5);
            }
            _exit(0);
        }
        CHECK(p2 > 0);
        CHECK(p4 > 0);
        level1.CloseReadInParent();
        level2.CloseReadInParent();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 2, .execs = 0, .exits = 0}, true));
        level1.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 4, .execs = 0, .exits = 0}, true));
        level2.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 4, .execs = 0, .exits = 4}, true));
        CHECK(reap(p2) == p2);
        CHECK(reap(p4) == p4);
    }
    SECTION("Rapid consecutive sibling forks")
    {
        // Regression test: back-to-back forks from the same parent can allow the first Drain() to
        // discover multiple children while a subsequent NOTE_FORK arrives in the next Drain() with
        // no newly discovered PIDs. ChildrenTracker must not synthesize a phantom fork+exit pair.
        PipeGate gate;
        std::array<int, 4> pids{};
        for( int &pid : pids ) {
            pid = fork();
            if( pid == 0 ) {
                gate.WaitInChild();
                _exit(0);
            }
            REQUIRE(pid > 0);
        }
        gate.CloseReadInParent();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 4, .execs = 0, .exits = 0}, true));
        gate.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 4, .execs = 0, .exits = 4}, true));
        for( const int pid : pids ) {
            CHECK(reap(pid) == pid);
        }
    }
    SECTION("Fork and exec")
    {
        PipeGate gate;
        const int p2 = fork();
        if( p2 == 0 ) {
            gate.WaitInChild();
            close(1);
            execl("/usr/bin/uptime", "uptime", nullptr);
            _exit(127);
        }
        CHECK(p2 > 0);
        gate.CloseReadInParent();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 1, .execs = 0, .exits = 0}, true));
        gate.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 1, .execs = 1, .exits = 1}, true));
        CHECK(reap(p2) == p2);
    }

    SECTION("Two recursive forks and exec")
    {
        PipeGate gate1;
        PipeGate gate2;
        const int p2 = fork();
        if( p2 == 0 ) {
            gate2.Release();
            gate1.WaitInChild();
            if( const int p3 = fork(); p3 == 0 ) {
                gate2.WaitInChild();
                close(1);
                execl("/usr/bin/uptime", "uptime", nullptr);
                _exit(127);
            }
            else {
                gate2.CloseReadInParent();
                reap(p3);
            }
            _exit(0);
        }
        CHECK(p2 > 0);
        gate1.CloseReadInParent();
        gate2.CloseReadInParent();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 1, .execs = 0, .exits = 0}, true));
        gate1.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 2, .execs = 0, .exits = 0}, true));
        gate2.Release();
        CHECK(ncalled.wait_to_become_with_runloop(5s, 1ms, {.forks = 2, .execs = 1, .exits = 2}, true));
        CHECK(reap(p2) == p2);
    }
}

TEST_CASE(PREFIX "Invalid input")
{
    const ChildrenTracker tracker{std::numeric_limits<int>::max(), [](ChildrenTracker::Event) { FAIL(); }};
    if( const int p = fork(); p == 0 ) {
        _exit(0);
    }
    else {
        CHECK(reap(p) == p);
    }
}

} // namespace ChildrenTrackerTest

#undef PREFIX
