// Copyright (C) 2017-2020 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <atomic>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <Base/spinlock.h>
#include "Statistics.h"
#include "ItemStateReport.h"

namespace nc::ops {

class Job
{
public:
    virtual ~Job();

    void Run();
    void Pause();
    void Resume();
    void Stop();

    bool IsRunning() const noexcept;
    bool IsPaused() const noexcept;
    bool IsStopped() const noexcept;
    bool IsCompleted() const noexcept;

    void SetFinishCallback(std::function<void()> _callback);
    // Invoked at the very end of the job thread, after Execute() has returned. Unlike the finish
    // callback this is not part of the Operation/Job stack frame, so it is safe to release the last
    // external reference from here.
    void SetAfterExecuteCallback(std::function<void()> _callback);
    void SetPauseCallback(std::function<void()> _callback);
    void SetResumeCallback(std::function<void()> _callback);
    void SetItemStateReportCallback(ItemStateReportCallback _callback);

    class Statistics &Statistics();
    const class Statistics &Statistics() const;

protected:
    Job();
    virtual void Perform();
    virtual void OnStopped();

    void SetCompleted();
    std::function<void()> Execute();
    void BlockIfPaused();
    void TellItemReport(ItemStateReport _report);

private:
    std::atomic_bool m_IsRunning;
    std::atomic_bool m_IsPaused;
    std::atomic_bool m_IsCompleted;
    std::atomic_bool m_IsStopped;
    std::mutex m_PauseLock;
    std::condition_variable m_PauseCV;

    std::function<void()> m_OnFinish;
    std::function<void()> m_AfterExecute;
    std::function<void()> m_OnPause;
    std::function<void()> m_OnResume;
    ItemStateReportCallback m_OnItemStateReport;
    spinlock m_CallbackLock;

    class Statistics m_Stats;
};

} // namespace nc::ops
