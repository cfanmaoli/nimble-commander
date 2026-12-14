// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Viewer/Highlighting/LexerSettings.h> // NOLINT
#include <Viewer/Highlighting/Highlighter.h>   // NOLINT

#include <cstdio>
#include <fmt/format.h>
#include <list>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <xpc/xpc.h>

namespace {

struct CachedSettingsEntry {
    std::string raw_settings;
    std::shared_ptr<const nc::viewer::hl::LexerSettings> settings;
};

constexpr size_t kMaxCachedSettings = 16;
[[clang::no_destroy]] std::mutex g_CacheMutex;
[[clang::no_destroy]] std::list<CachedSettingsEntry> g_SettingsCache;

// Encode style byte stream as RLE: repeated [uint8_t style, ULEB128 count].
std::vector<uint8_t> EncodeStylesRLE(std::span<const nc::viewer::hl::Style> _styles)
{
    std::vector<uint8_t> out;
    if( _styles.empty() )
        return out;
    out.reserve(std::min<size_t>(_styles.size(), 4096));
    size_t i = 0;
    while( i < _styles.size() ) {
        const auto st = static_cast<uint8_t>(_styles[i]);
        size_t run = 1;
        while( i + run < _styles.size() && static_cast<uint8_t>(_styles[i + run]) == st )
            ++run;
        out.push_back(st);
        size_t v = run;
        while( v >= 0x80 ) {
            out.push_back(static_cast<uint8_t>((v & 0x7Fu) | 0x80u));
            v >>= 7;
        }
        out.push_back(static_cast<uint8_t>(v));
        i += run;
    }
    return out;
}

} // namespace

static void send_reply_error(xpc_connection_t _peer, xpc_object_t _from_event, const std::string &_error_msg) noexcept
{
    xpc_object_t reply = xpc_dictionary_create_reply(_from_event);
    if( reply == nullptr ) {
        return;
    }
    xpc_dictionary_set_string(reply, "error", _error_msg.c_str());
    xpc_connection_send_message(_peer, reply);
    xpc_release(reply);
}

static void send_reply_styles(xpc_connection_t _peer,
                              xpc_object_t _from_event,
                              std::span<const nc::viewer::hl::Style> _styles) noexcept
{
    xpc_object_t reply = xpc_dictionary_create_reply(_from_event);
    if( reply == nullptr ) {
        return;
    }
    const std::vector<uint8_t> rle = EncodeStylesRLE(_styles);
    if( rle.size() < _styles.size() ) {
        xpc_dictionary_set_uint64(reply, "response_len", static_cast<uint64_t>(_styles.size()));
        xpc_dictionary_set_data(reply, "response_rle", rle.data(), rle.size());
    }
    else {
        xpc_dictionary_set_data(reply, "response", _styles.data(), _styles.size() * sizeof(nc::viewer::hl::Style));
    }
    xpc_connection_send_message(_peer, reply);
    xpc_release(reply);
}

static void peer_event_handler(xpc_connection_t _peer, xpc_object_t _event) noexcept
{
    const xpc_type_t type = xpc_get_type(_event);
    if( type == XPC_TYPE_ERROR ) {
        if( _event == XPC_ERROR_TERMINATION_IMMINENT ) {
            exit(0);
        }
        return;
    }

    if( type != XPC_TYPE_DICTIONARY ) {
        send_reply_error(_peer, _event, "The request type must be dictionary.");
        return;
    }

    size_t text_size = 0;
    const void *text = xpc_dictionary_get_data(_event, "text", &text_size);
    if( text == nullptr && text_size != 0 ) {
        send_reply_error(_peer, _event, "Unable to find the 'text' field in the request.");
        return;
    }
    if( text == nullptr && xpc_dictionary_get_value(_event, "text") == nullptr ) {
        send_reply_error(_peer, _event, "Unable to find the 'text' field in the request.");
        return;
    }

    size_t settings_size = 0;
    const void *settings = xpc_dictionary_get_data(_event, "settings", &settings_size);
    if( settings == nullptr && settings_size != 0 ) {
        send_reply_error(_peer, _event, "Unable to find the 'settings' field in the request.");
        return;
    }
    if( settings == nullptr && xpc_dictionary_get_value(_event, "settings") == nullptr ) {
        send_reply_error(_peer, _event, "Unable to find the 'settings' field in the request.");
        return;
    }

    const std::string_view raw_settings{settings != nullptr ? static_cast<const char *>(settings) : "", settings_size};
    const std::string_view document{text != nullptr ? static_cast<const char *>(text) : "", text_size};

    try {
        std::shared_ptr<const nc::viewer::hl::LexerSettings> parsed;
        {
            const std::lock_guard lock{g_CacheMutex};
            for( auto it = g_SettingsCache.begin(); it != g_SettingsCache.end(); ++it ) {
                if( it->raw_settings == raw_settings ) {
                    g_SettingsCache.splice(g_SettingsCache.begin(), g_SettingsCache, it);
                    parsed = g_SettingsCache.front().settings;
                    break;
                }
            }
        }

        if( !parsed ) {
            auto parsed_res = nc::viewer::hl::ParseLexerSettings(raw_settings);
            if( !parsed_res ) {
                send_reply_error(
                    _peer, _event, fmt::format("Unable to parse the lexing settings: '{}'", parsed_res.error()));
                return;
            }
            parsed = std::make_shared<const nc::viewer::hl::LexerSettings>(std::move(*parsed_res));
            const std::lock_guard lock{g_CacheMutex};
            bool already_cached = false;
            for( auto it = g_SettingsCache.begin(); it != g_SettingsCache.end(); ++it ) {
                if( it->raw_settings == raw_settings ) {
                    g_SettingsCache.splice(g_SettingsCache.begin(), g_SettingsCache, it);
                    parsed = g_SettingsCache.front().settings;
                    already_cached = true;
                    break;
                }
            }
            if( !already_cached ) {
                g_SettingsCache.push_front(CachedSettingsEntry{
                    .raw_settings = std::string{raw_settings},
                    .settings = parsed,
                });
                while( g_SettingsCache.size() > kMaxCachedSettings )
                    g_SettingsCache.pop_back();
            }
        }

        // Construct a fresh Highlighter per request outside the cache lock so stateful Lexilla
        // ILexer5 instances never bleed state across documents or serialize concurrent requests.
        const nc::viewer::hl::Highlighter highlighter(*parsed);
        const std::vector<nc::viewer::hl::Style> styles = highlighter.Highlight(document);
        send_reply_styles(_peer, _event, styles);
    } catch( std::exception &ex ) {
        send_reply_error(_peer, _event, fmt::format("Unable to highlight the document: '{}'", ex.what()));
    }
}

static void event_handler(xpc_connection_t _connection)
{
    xpc_connection_set_event_handler(_connection, ^(xpc_object_t _event) {
      peer_event_handler(_connection, _event);
    });
    xpc_connection_resume(_connection);
}

int main([[maybe_unused]] int _argc, [[maybe_unused]] const char *_argv[])
{
    xpc_main(event_handler);
}
