// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <atomic>
#include <thread>
#include "../include/Operations/Operation.h"
#include "../include/Operations/Job.h"

namespace BasicOperationsSemanticsTests {

using namespace std;
using namespace nc::ops;

namespace {

struct MyJob : public Job {
    void Perform() override
    {
        std::this_thread::sleep_for(std::chrono::milliseconds{500});
        SetCompleted();
    }
};

struct MyOperation : public Operation {
    ~MyOperation() override { Wait(); }
    Job *GetJob() noexcept override { return &job; }
    MyJob job;
};

} // namespace

#define PREFIX "Basic Operations Semantics: "

TEST_CASE(PREFIX "External wait")
{
    MyOperation myop;

    std::mutex cv_lock;
    std::condition_variable cv;

    myop.ObserveUnticketed(Operation::NotifyAboutFinish, [&] { cv.notify_all(); });

    myop.Start();
    REQUIRE(myop.State() == OperationState::Running);

    std::unique_lock<std::mutex> lock{cv_lock};
    cv.wait(lock, [&] { return myop.State() >= OperationState::Stopped; });

    REQUIRE(myop.State() == OperationState::Completed);
}

TEST_CASE(PREFIX "builtin wait")
{
    MyOperation myop;
    myop.Start();
    myop.Wait();
    REQUIRE(myop.State() == OperationState::Completed);
}

TEST_CASE(PREFIX "builtin partial wait")
{
    MyOperation myop;
    myop.Start();
    REQUIRE(myop.Wait(std::chrono::milliseconds{200}) == false);
    REQUIRE(myop.State() == OperationState::Running);
}

TEST_CASE(PREFIX "accidental operation wait")
{
    MyOperation myop;
    myop.Start();
    REQUIRE(myop.State() == OperationState::Running);
}

TEST_CASE(PREFIX "non-started operation behaviour")
{
    const MyOperation myop;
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

    std::atomic<int> after_calls{0};
    constexpr int kIterations = 200;
    for( int i = 0; i < kIterations; ++i ) {
        FastOperation op;
        op.SetAfterJobFinishedCallback([&after_calls] { after_calls.fetch_add(1, std::memory_order_relaxed); });
        op.Start();
        op.Wait();
        REQUIRE(op.State() == OperationState::Completed);
    }
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{5};
    while( after_calls.load(std::memory_order_relaxed) < kIterations && std::chrono::steady_clock::now() < deadline )
        std::this_thread::sleep_for(std::chrono::milliseconds{1});
    CHECK(after_calls.load(std::memory_order_relaxed) == kIterations);
}

#undef PREFIX

} // namespace BasicOperationsSemanticsTests
