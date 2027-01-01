// Copyright (C) 2024-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "TextModeWorkingSetHighlighting.h"
#include "Highlighting/Client.h"
#include "Log.h"
#include <Base/dispatch_cpp.h>
#include <Utility/Encodings.h>
#include <cassert>
#include <cstring>
#include <fmt/chrono.h>
#include <stdexcept>

namespace nc::viewer {

namespace {

dispatch_queue_t SharedAsyncQueue() noexcept
{
    static dispatch_queue_t queue = nullptr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      queue =
          dispatch_queue_create("io.github.cfanmaoli.NCFork.TextModeWorkingSetHighlighting", DISPATCH_QUEUE_CONCURRENT);
    });
    return queue;
}

} // namespace

// TODO: cover it with unit tests somehow

TextModeWorkingSetHighlighting::TextModeWorkingSetHighlighting(std::shared_ptr<const TextModeWorkingSet> _working_set,
                                                               std::shared_ptr<const std::string> _highlighting_options)
    : m_WorkingSet(std::move(_working_set)), m_HighlightingOptions(std::move(_highlighting_options))
{
    assert(m_WorkingSet);
    assert(m_HighlightingOptions);
    m_Styles.resize(m_WorkingSet->Length(), hl::Style::Default);
}

TextModeWorkingSetHighlighting::~TextModeWorkingSetHighlighting() = default;

void TextModeWorkingSetHighlighting::Cancel() noexcept
{
    m_Cancelled->store(true, std::memory_order_release);
    std::function<void(std::shared_ptr<const TextModeWorkingSetHighlighting>)> dropped_cb;
    {
        const std::lock_guard lock{m_StatusMut};
        dropped_cb = std::move(m_Callback);
        m_Callback = nullptr;
    }
    m_StatusCV.notify_all();
}

std::span<const hl::Style> TextModeWorkingSetHighlighting::Styles() const noexcept
{
    return m_Styles;
}

enum TextModeWorkingSetHighlighting::Status TextModeWorkingSetHighlighting::Status() const noexcept
{
    return m_Status;
}

void TextModeWorkingSetHighlighting::MapUTF8ToUTF16(const std::span<const hl::Style> _styles_utf8,
                                                    const std::span<const char16_t> _chars_utf16,
                                                    const std::span<hl::Style> _styles_utf16)
{
    assert(_chars_utf16.size() == _styles_utf16.size());

    // Every non-ASCII UTF-16 codepoint expands to strictly more UTF-8 bytes than UTF-16 code units,
    // so equal sizes guarantee a 1:1 pure-ASCII mapping.
    if( _styles_utf8.size() == _chars_utf16.size() ) {
        if( !_styles_utf8.empty() )
            std::memcpy(_styles_utf16.data(), _styles_utf8.data(), _styles_utf8.size() * sizeof(hl::Style));
        return;
    }

    static const uint16_t g_ReplacementCharacter = 0xFFFD; //  � character

    const size_t utf8_length = _styles_utf8.size();
    const size_t utf16_length = _chars_utf16.size();
    size_t i_utf8 = 0;
    size_t i_utf16 = 0;
    while( i_utf16 < utf16_length && i_utf8 < utf8_length ) {
        const char16_t val = _chars_utf16[i_utf16];
        size_t utf16_delta = 1;
        uint32_t codepoint = 0;

        // decode UTF16 aka Unichars
        if( val <= 0xD7FF || (val >= 0xE000 && val <= 0xFFFF) ) {
            // BMP - just use it
            codepoint = val;
        }
        else {
            // process surrogates
            if( val >= 0xD800 && val <= 0xDBFF ) {
                // leading surrogate
                if( i_utf16 + 1 < utf16_length ) {
                    const char16_t next = _chars_utf16[i_utf16 + 1];
                    if( next >= 0xDC00 && next <= 0xDFFF ) { // ok, normal surrogates
                        codepoint = (((val - 0xD800) << 10) + (next - 0xDC00) + 0x0010000);
                        utf16_delta = 2;
                    }
                    else {
                        codepoint = g_ReplacementCharacter; // corrupted surrogate - without trailing
                    }
                }
                else {
                    codepoint = g_ReplacementCharacter; // torn surrogate pair
                }
            }
            else {
                codepoint = g_ReplacementCharacter; // trailing surrogate found - invalid situation
            }
        }

        // Deduce a length of utf8 chars this codepoint was mapped into
        size_t utf8_delta = 1;
        if( codepoint < 0x0080 ) {
            utf8_delta = 1;
        }
        else if( codepoint <= 0x7FF ) {
            utf8_delta = 2;
        }
        else if( codepoint <= 0xFFFF ) {
            utf8_delta = 3;
        }
        else if( codepoint <= 0x10FFFF ) {
            utf8_delta = 4;
        }

        for( size_t i = i_utf16; i < i_utf16 + utf16_delta; ++i ) {
            _styles_utf16[i] = _styles_utf8[i_utf8];
        }

        i_utf8 += utf8_delta;
        i_utf16 += utf16_delta;
    }
}

void TextModeWorkingSetHighlighting::Highlight(
    std::chrono::milliseconds _sync_timeout,
    std::function<void(std::shared_ptr<const TextModeWorkingSetHighlighting> me)> _on_highlighted)
{
    dispatch_assert_main_queue();

    if( m_Status != Status::Inactive ) {
        throw std::logic_error("TextModeWorkingSetHighlighting::Highlight can only be called once");
    }

    const std::weak_ptr<TextModeWorkingSetHighlighting> weak_me = weak_from_this();
    if( weak_me.expired() ) {
        throw std::logic_error("TextModeWorkingSetHighlighting must be held in a shared pointer");
    }

    const std::shared_ptr<TextModeWorkingSetHighlighting> me = weak_me.lock();

    m_Status.store(Status::Working, std::memory_order_release);
    m_Callback = std::move(_on_highlighted);

    Log::Trace("TextModeWorkingSetHighlighting: sending async highlighting request");
    const auto timepoint_start = std::chrono::steady_clock::now();

    // Perform UTF-16 -> UTF-8 encoding off the main thread on the shared concurrent queue before sending the XPC
    // request.
    const dispatch_queue_t queue = SharedAsyncQueue();
    dispatch_async(queue, [me, queue] {
        if( me->m_Cancelled->load(std::memory_order_acquire) )
            return;

        const size_t utf16_length = me->m_WorkingSet->Length();
        const char16_t *const utf16_chars = me->m_WorkingSet->Characters();

        size_t exact_utf8_len = 0;
        bool all_ascii = true;
        for( size_t i = 0; i < utf16_length; ++i ) {
            const char16_t c = utf16_chars[i];
            if( c < 0x0080 ) {
                exact_utf8_len += 1;
            }
            else {
                all_ascii = false;
                if( c <= 0x07FF ) {
                    exact_utf8_len += 2;
                }
                else if( c >= 0xD800 && c <= 0xDBFF && (i + 1) < utf16_length && utf16_chars[i + 1] >= 0xDC00 &&
                         utf16_chars[i + 1] <= 0xDFFF ) {
                    exact_utf8_len += 4;
                    ++i;
                }
                else {
                    exact_utf8_len += 3;
                }
            }
        }

        std::string utf8;
        if( all_ascii ) {
            utf8.resize(utf16_length);
            char *const dst = utf8.data();
            for( size_t i = 0; i < utf16_length; ++i )
                dst[i] = static_cast<char>(utf16_chars[i]);
        }
        else {
            // InterpretUnicharsAsUTF8 requires +1 byte for its NUL terminator.
            utf8.resize(exact_utf8_len + 1);
            size_t utf8_len = 0;
            utility::InterpretUnicharsAsUTF8(reinterpret_cast<const uint16_t *>(utf16_chars),
                                             utf16_length,
                                             reinterpret_cast<uint8_t *>(utf8.data()),
                                             utf8.size(),
                                             utf8_len,
                                             nullptr);
            utf8.resize(utf8_len);
        }

        if( me->m_Cancelled->load(std::memory_order_acquire) )
            return;

        nc::viewer::hl::Client::HighlightAsync(
            std::move(utf8),
            std::string{*me->m_HighlightingOptions},
            [me](std::expected<std::vector<hl::Style>, std::string> _result) { me->Commit(std::move(_result)); },
            queue,
            me->m_Cancelled);
    });

    if( _sync_timeout > std::chrono::milliseconds{0} ) {
        Log::Trace("TextModeWorkingSetHighlighting: waiting synchronously for a response");

        std::unique_lock lock{m_StatusMut};
        m_StatusCV.wait_for(
            lock, _sync_timeout, [&] { return m_Completed || m_Cancelled->load(std::memory_order_acquire); });
        const bool completed = m_Completed && !m_Cancelled->load(std::memory_order_acquire);
        lock.unlock();

        const auto timepoint_end = std::chrono::steady_clock::now();
        const auto time_spent = std::chrono::duration_cast<std::chrono::milliseconds>(timepoint_end - timepoint_start);

        if( completed ) {
            ApplyPendingStylesOnMainThread();
            Log::Info(
                "TextModeWorkingSetHighlighting: got asynchronous response in {}, providing highlighting immediately",
                time_spent);
            const std::lock_guard cb_lock{m_StatusMut};
            m_Callback = nullptr;
        }
        else {
            Log::Info(
                "TextModeWorkingSetHighlighting: didn't get an asynchronous response in {}, deferring the highlighting",
                time_spent);
        }
    }
}

void TextModeWorkingSetHighlighting::Commit(std::expected<std::vector<hl::Style>, std::string> _result)
{
    dispatch_assert_background_queue();
    if( m_Cancelled->load(std::memory_order_acquire) ) {
        m_StatusCV.notify_all();
        return;
    }

    std::vector<hl::Style> computed_styles;
    if( _result ) {
        const std::vector<hl::Style> &styles_utf8 = _result.value();
        const size_t utf16_length = m_WorkingSet->Length();
        const char16_t *const utf16_chars = m_WorkingSet->Characters();
        computed_styles.assign(utf16_length, hl::Style::Default);
        MapUTF8ToUTF16(styles_utf8, {utf16_chars, utf16_length}, computed_styles);
    }

    if( m_Cancelled->load(std::memory_order_acquire) ) {
        m_StatusCV.notify_all();
        return;
    }

    {
        const std::lock_guard lock{m_StatusMut};
        m_PendingStyles = std::move(computed_styles);
        m_Completed = true;
    }
    m_StatusCV.notify_one();

    dispatch_to_main_queue([me = shared_from_this()] { me->Notify(); });
}

void TextModeWorkingSetHighlighting::ApplyPendingStylesOnMainThread() noexcept
{
    dispatch_assert_main_queue();
    if( m_Cancelled->load(std::memory_order_acquire) )
        return;
    std::vector<hl::Style> ready;
    {
        const std::lock_guard lock{m_StatusMut};
        if( !m_Completed )
            return;
        ready = std::move(m_PendingStyles);
    }
    if( !ready.empty() )
        m_Styles = std::move(ready);
    m_Status.store(Status::Done, std::memory_order_release);
}

void TextModeWorkingSetHighlighting::Notify()
{
    dispatch_assert_main_queue();
    if( m_Cancelled->load(std::memory_order_acquire) )
        return;
    ApplyPendingStylesOnMainThread();
    std::function<void(std::shared_ptr<const TextModeWorkingSetHighlighting>)> cb;
    {
        const std::lock_guard lock{m_StatusMut};
        cb = std::move(m_Callback);
        m_Callback = nullptr;
    }
    if( cb )
        cb(shared_from_this());
}

std::shared_ptr<const TextModeWorkingSet> TextModeWorkingSetHighlighting::WorkingSet() const noexcept
{
    return m_WorkingSet;
}

} // namespace nc::viewer
