// Copyright (C) 2017-2023 Michael Kazakov. Subject to GNU General Public License version 3.
#include "../include/Operations/Job.h"
#include <Base/IdleSleepPreventer.h>
#include <cxxabi.h>
#include <cstdlib>
#include <string>
#include <thread>
#include <utility>
#include <cassert>
#include <iostream>

namespace nc::ops {

Job::Job() : m_IsRunning{false}, m_IsPaused{false}, m_IsCompleted{false}, m_IsStopped{false}
{
}

Job::~Job() = default;

void Job::Perform()
{
}

void Job::Run()
{
    if( m_IsRunning || m_IsStopped )
        return;

    m_IsRunning = true;
    try {
        std::thread{[this] {
            auto after_execute = Execute();
            if( after_execute )
                after_execute();
        }}.detach();
    } catch( ... ) {
        m_IsRunning = false;
        throw;
    }
}

namespace {
// Small stand-in for boost::core::demangle - the whole reason that library was pulled in.
std::string Demangle(const char *_name)
{
    int status = 0;
    char *const demangled = abi::__cxa_demangle(_name, nullptr, nullptr, &status);
    std::string result = status == 0 && demangled != nullptr ? demangled : _name;
    std::free(demangled);
    return result;
}
} // namespace

std::function<void()> Job::Execute()
{
    const auto thread_title = "com.magnumbytes.nimblecommander." + Demangle(typeid(*this).name());
    pthread_setname_np(thread_title.c_str());

    const auto sleep_preventer = base::IdleSleepPreventer::GetPromise();
    m_Stats.StartTiming();

    try {
        Perform();
    } catch( const std::exception &e ) {
        std::cerr << "Error: operation " << typeid(*this).name() << " has thrown an exeption: " << e.what() << "."
                  << '\n';
        Stop();
    } catch( ... ) {
        std::cerr << "Error: operation " << typeid(*this).name() << " has thrown an unknown exeption." << '\n';
        Stop();
    }

    if( !IsStopped() )
        SetCompleted();

    m_Stats.StopTiming();

    // Extract both callbacks before marking the job not-running and firing m_OnFinish: once
    // m_OnFinish notifies waiters, the owner may destroy this Job immediately, so Execute()
    // must not touch any member of 'this' afterwards.
    std::function<void()> callback;
    std::function<void()> after_execute;
    {
        const auto guard = std::lock_guard{m_CallbackLock};
        callback = m_OnFinish;
        after_execute = std::exchange(m_AfterExecute, {});
    }

    m_IsRunning = false;

    if( callback )
        callback();

    return after_execute;
}

bool Job::IsRunning() const noexcept
{
    return m_IsRunning;
}

void Job::SetFinishCallback(std::function<void()> _callback)
{
    const auto guard = std::lock_guard{m_CallbackLock};
    m_OnFinish = std::move(_callback);
}

void Job::SetAfterExecuteCallback(std::function<void()> _callback)
{
    const auto guard = std::lock_guard{m_CallbackLock};
    m_AfterExecute = std::move(_callback);
}

bool Job::IsCompleted() const noexcept
{
    return m_IsCompleted;
}

bool Job::IsStopped() const noexcept
{
    return m_IsStopped;
}

void Job::Stop()
{
    bool was_paused = false;
    {
        const auto lock = std::lock_guard{m_PauseLock};
        if( m_IsStopped )
            return;
        m_IsStopped = true;
        if( m_IsPaused ) {
            m_IsPaused = false;
            was_paused = true;
        }
    }
    m_PauseCV.notify_all();
    if( was_paused ) {
        m_CallbackLock.lock();
        const auto callback = m_OnResume;
        m_CallbackLock.unlock();
        if( callback )
            callback();
    }
    OnStopped();
}

void Job::OnStopped()
{
}

void Job::SetCompleted()
{
    bool was_paused = false;
    {
        const auto lock = std::lock_guard{m_PauseLock};
        if( m_IsCompleted )
            return;
        if( m_IsPaused ) {
            m_IsPaused = false;
            was_paused = true;
        }
        m_IsCompleted = true;
    }
    if( was_paused ) {
        m_PauseCV.notify_all();
        m_CallbackLock.lock();
        const auto callback = m_OnResume;
        m_CallbackLock.unlock();
        if( callback )
            callback();
    }
}

class Statistics &Job::Statistics()
{
    return m_Stats;
}

const class Statistics &Job::Statistics() const
{
    return m_Stats;
}

void Job::Pause()
{
    {
        const auto lock = std::lock_guard{m_PauseLock};
        if( m_IsPaused || m_IsCompleted || m_IsStopped )
            return;
        m_IsPaused = true;
    }

    m_CallbackLock.lock();
    const auto callback = m_OnPause;
    m_CallbackLock.unlock();
    if( callback )
        callback();
}

void Job::Resume()
{
    {
        const auto lock = std::lock_guard{m_PauseLock};
        if( !m_IsPaused )
            return;
        m_IsPaused = false;
    }
    m_PauseCV.notify_all();

    m_CallbackLock.lock();
    const auto callback = m_OnResume;
    m_CallbackLock.unlock();
    if( callback )
        callback();
}

bool Job::IsPaused() const noexcept
{
    return m_IsPaused;
}

void Job::BlockIfPaused()
{
    if( m_IsPaused.load(std::memory_order_acquire) && !m_IsStopped.load(std::memory_order_acquire) ) {
        std::unique_lock<std::mutex> lock{m_PauseLock};
        if( !m_IsPaused || m_IsStopped )
            return;
        const auto predicate = [this] { return !m_IsPaused || m_IsStopped; };

        m_Stats.PauseTiming();
        m_PauseCV.wait(lock, predicate);
        m_Stats.ResumeTiming();
    }
}

void Job::SetPauseCallback(std::function<void()> _callback)
{
    const auto guard = std::lock_guard{m_CallbackLock};
    m_OnPause = std::move(_callback);
}

void Job::SetResumeCallback(std::function<void()> _callback)
{
    m_OnResume = std::move(_callback);
}

void Job::SetItemStateReportCallback(ItemStateReportCallback _callback)
{
    if( m_IsRunning )
        throw std::logic_error("Job::SetResumeCallback should be only called before job start");
    m_OnItemStateReport = std::move(_callback);
}

void Job::TellItemReport(ItemStateReport _report)
{
    if( m_OnItemStateReport ) {
        m_OnItemStateReport(_report);
    }
}

} // namespace nc::ops
