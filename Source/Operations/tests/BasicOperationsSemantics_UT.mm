// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <atomic>
#include <condition_variable>
#include <mutex>
#include "../include/Operations/Operation.h"
#include "../include/Operations/Job.h"

namespace BasicOperationsSemanticsTests {

using namespace std;
using namespace nc::ops;

namespace {

struct GatedJob : public Job {
    void Perform() override
    {
        std::unique_lock lock{m_Lock};
        m_CV.wait(lock, [this] { return m_Release; });
        SetCompleted();
    }

    void Release()
    {
        {
            const std::lock_guard lock{m_Lock};
            m_Release = true;
        }
        m_CV.notify_all();
    }

private:
    std::mutex m_Lock;
    std::condition_variable m_CV;
    bool m_Release = false;
};

struct GatedOperation : public Operation {
    ~GatedOperation() override
    {
        job.Release();
        Wait();
    }
    Job *GetJob() noexcept override { return &job; }
    GatedJob job;
};

} // namespace

#define PREFIX "Basic Operations Semantics: "

TEST_CASE(PREFIX "External wait")
{
    GatedOperation myop;

    std::mutex cv_lock;
    std::condition_variable cv;

    myop.ObserveUnticketed(Operation::NotifyAboutFinish, [&] { cv.notify_all(); });

    myop.Start();
    REQUIRE(myop.State() == OperationState::Running);
    myop.job.Release();

    std::unique_lock<std::mutex> lock{cv_lock};
    cv.wait(lock, [&] { return myop.State() >= OperationState::Stopped; });

    REQUIRE(myop.State() == OperationState::Completed);
}

TEST_CASE(PREFIX "builtin wait")
{
    GatedOperation myop;
    myop.Start();
    myop.job.Release();
    myop.Wait();
    REQUIRE(myop.State() == OperationState::Completed);
}

TEST_CASE(PREFIX "builtin partial wait")
{
    GatedOperation myop;
    myop.Start();
    REQUIRE(myop.Wait(std::chrono::milliseconds{50}) == false);
    REQUIRE(myop.State() == OperationState::Running);
    myop.job.Release();
    REQUIRE(myop.Wait(std::chrono::seconds{5}) == true);
    REQUIRE(myop.State() == OperationState::Completed);
}

TEST_CASE(PREFIX "accidental operation wait")
{
    GatedOperation myop;
    myop.Start();
    REQUIRE(myop.State() == OperationState::Running);
}

TEST_CASE(PREFIX "non-started operation behaviour")
{
    const GatedOperation myop;
    REQUIRE(myop.State() == OperationState::Cold);
}

TEST_CASE(PREFIX "rapid stack destruction after Wait does not race Job teardown")
{
    struct FastJob : public Job {
        void Perform() override { SetCompleted(); }
    };
    struct FastOperation : public Operation {
        ~FastOperation() override { Wait(); }
        Job *GetJob() noexcept override { return &job; }
        FastJob job;
    };

    std::mutex lock;
    std::condition_variable cv;
    int after_calls = 0;
    constexpr int kIterations = 200;
    for( int i = 0; i < kIterations; ++i ) {
        FastOperation op;
        op.SetAfterJobFinishedCallback([&] {
            {
                const std::lock_guard guard{lock};
                ++after_calls;
            }
            cv.notify_one();
        });
        op.Start();
        op.Wait();
        REQUIRE(op.State() == OperationState::Completed);
    }
    std::unique_lock guard{lock};
    CHECK(cv.wait_for(guard, std::chrono::seconds{5}, [&] { return after_calls == kIterations; }));
}

#undef PREFIX

} // namespace BasicOperationsSemanticsTests
