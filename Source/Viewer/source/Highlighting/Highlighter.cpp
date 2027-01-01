// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Viewer/Highlighting/Highlighter.h>

#include <Base/algo.h>
#include <algorithm>
#include <chrono>
#include <cstring>
#include <fmt/format.h>
#include <memory>
#include <mutex>
#include <nc_ripgrep.h>
#include <pthread.h>
#include <stdexcept>
#include <tree_sitter/nc_ts_pack.h>

namespace nc::viewer::hl {

namespace {

constexpr size_t kMaxParseBytes = 2ULL * 1024 * 1024;
constexpr size_t kMaxSingleLineBytes = 16ULL * 1024;
constexpr auto kHighlightTimeout = std::chrono::milliseconds{250};
constexpr uint32_t kQueryMatchLimit = 256;

enum class PredicateKind : uint8_t {
    Eq,
    NotEq,
    AnyOf,
    Match,
    NotMatch,
};

struct RegexDeleter {
    void operator()(nc_rg_regex_t *_re) const noexcept { nc_rg_regex_free(_re); }
};

struct CompiledPredicate {
    PredicateKind kind = PredicateKind::Eq;
    uint32_t capture_id = 0;
    std::vector<std::string> literals;
    std::unique_ptr<nc_rg_regex_t, RegexDeleter> regex;
};

std::string TranslateLuaPatternToRegex(std::string_view _lua)
{
    std::string out;
    out.reserve(_lua.size() + 16);
    for( size_t i = 0; i < _lua.size(); ++i ) {
        const char ch = _lua[i];
        if( ch == '%' && (i + 1) < _lua.size() ) {
            const char next = _lua[++i];
            switch( next ) {
                case 'u':
                    out += "[A-Z]";
                    break;
                case 'l':
                    out += "[a-z]";
                    break;
                case 'a':
                    out += "[A-Za-z]";
                    break;
                case 'd':
                    out += "[0-9]";
                    break;
                case 'w':
                    out += "[A-Za-z0-9]";
                    break;
                case 's':
                    out += "[ \\t\\r\\n]";
                    break;
                case 'x':
                    out += "[0-9A-Fa-f]";
                    break;
                case 'p':
                    out += "[!\"#$%&'()*+,\\-./:;<=>?@\\[\\\\\\]^_`{|}~]";
                    break;
                case '%':
                    out += '%';
                    break;
                default:
                    out += '\\';
                    out += next;
                    break;
            }
        }
        else {
            out += ch;
        }
    }
    return out;
}

struct ReadContext {
    const char *data = nullptr;
    size_t len = 0;
};

const char *ReadInputChunk(void *_payload, uint32_t _byte_offset, TSPoint /*_pos*/, uint32_t *_bytes_read)
{
    const auto *const ctx = static_cast<const ReadContext *>(_payload);
    if( _byte_offset >= ctx->len ) {
        *_bytes_read = 0;
        return nullptr;
    }
    *_bytes_read = static_cast<uint32_t>(ctx->len - _byte_offset);
    return ctx->data + _byte_offset;
}

struct DeadlineState {
    std::chrono::steady_clock::time_point deadline;
    uint32_t ticks = 0;
    bool timed_out = false;
};

bool CheckDeadline(DeadlineState *_dl) noexcept
{
    // Poll steady_clock every 64 callbacks to keep overhead negligible.
    if( (++_dl->ticks & 63u) != 0 )
        return false;
    if( std::chrono::steady_clock::now() >= _dl->deadline ) {
        _dl->timed_out = true;
        return true;
    }
    return false;
}

thread_local DeadlineState *g_ActiveDeadline = nullptr;

bool ActiveParseProgress(TSParseState * /*_state*/)
{
    return g_ActiveDeadline != nullptr && CheckDeadline(g_ActiveDeadline);
}

bool ActiveQueryProgress(TSQueryCursorState * /*_state*/)
{
    return g_ActiveDeadline != nullptr && CheckDeadline(g_ActiveDeadline);
}

// Masks lines longer than kMaxSingleLineBytes with spaces (preserving byte length and '\n')
// so minified bundles never stall Tree-sitter while normal lines remain highlighted accurately.
bool MaskOverlongLines(std::string_view _src, std::string &_out)
{
    bool any_overlong = false;
    size_t line_start = 0;
    while( line_start < _src.size() ) {
        const size_t nl = _src.find('\n', line_start);
        const size_t line_end = (nl == std::string_view::npos) ? _src.size() : nl;
        if( line_end - line_start > kMaxSingleLineBytes ) {
            any_overlong = true;
            break;
        }
        line_start = (nl == std::string_view::npos) ? _src.size() : (nl + 1);
    }
    if( !any_overlong )
        return false;

    _out.assign(_src.data(), _src.size());
    line_start = 0;
    while( line_start < _out.size() ) {
        const size_t nl = _out.find('\n', line_start);
        const size_t line_end = (nl == std::string::npos) ? _out.size() : nl;
        if( line_end - line_start > kMaxSingleLineBytes ) {
            std::fill(_out.begin() + static_cast<std::ptrdiff_t>(line_start),
                      _out.begin() + static_cast<std::ptrdiff_t>(line_end),
                      ' ');
        }
        line_start = (nl == std::string::npos) ? _out.size() : (nl + 1);
    }
    return true;
}

bool MatchSatisfiesPredicates(const TSQueryMatch &_match,
                              const std::vector<CompiledPredicate> &_preds,
                              std::string_view _text)
{
    for( const auto &pred : _preds ) {
        std::string_view captured;
        bool found_capture = false;
        for( uint16_t i = 0; i < _match.capture_count; ++i ) {
            if( _match.captures[i].index == pred.capture_id ) {
                const TSNode node = _match.captures[i].node;
                const uint32_t s = ts_node_start_byte(node);
                const uint32_t e = ts_node_end_byte(node);
                if( s <= e && e <= _text.size() ) {
                    captured = _text.substr(s, e - s);
                    found_capture = true;
                }
                break;
            }
        }
        if( !found_capture )
            return false;

        switch( pred.kind ) {
            case PredicateKind::Eq:
                if( pred.literals.empty() || captured != pred.literals[0] )
                    return false;
                break;
            case PredicateKind::NotEq:
                if( !pred.literals.empty() && captured == pred.literals[0] )
                    return false;
                break;
            case PredicateKind::AnyOf: {
                const bool any =
                    std::ranges::any_of(pred.literals, [&](const std::string &_lit) { return captured == _lit; });
                if( !any )
                    return false;
                break;
            }
            case PredicateKind::Match:
                if( !pred.regex || !nc_rg_regex_is_match(pred.regex.get(), captured.data(), captured.size()) )
                    return false;
                break;
            case PredicateKind::NotMatch:
                if( pred.regex && nc_rg_regex_is_match(pred.regex.get(), captured.data(), captured.size()) )
                    return false;
                break;
        }
    }
    return true;
}

struct HighlightSpan {
    uint32_t start = 0;
    uint32_t end = 0;
    uint32_t pattern_index = 0;
    Style style = Style::Default;
};

struct ThreadLocalTSState {
    TSParser *parser = nullptr;
    TSQueryCursor *cursor = nullptr;
    const TSLanguage *language = nullptr;

    ~ThreadLocalTSState()
    {
        if( cursor != nullptr )
            ts_query_cursor_delete(cursor);
        if( parser != nullptr )
            ts_parser_delete(parser);
    }

    TSParser *AcquireParser(const TSLanguage *_lang) noexcept
    {
        if( parser == nullptr ) {
            parser = ts_parser_new();
            if( parser == nullptr )
                return nullptr;
        }
        if( language != _lang ) {
            if( !ts_parser_set_language(parser, _lang) ) {
                language = nullptr;
                return nullptr;
            }
            language = _lang;
        }
        else {
            ts_parser_reset(parser);
        }
        return parser;
    }

    TSQueryCursor *AcquireCursor() noexcept
    {
        if( cursor == nullptr )
            cursor = ts_query_cursor_new();
        return cursor;
    }
};

void DestroyThreadLocalTSState(void *_ptr) noexcept
{
    delete static_cast<ThreadLocalTSState *>(_ptr);
}

ThreadLocalTSState *GetThreadLocalTSState() noexcept
{
    static std::once_flag init_flag;
    static pthread_key_t key{};
    static bool key_ready = false;
    std::call_once(init_flag, [] { key_ready = (pthread_key_create(&key, &DestroyThreadLocalTSState) == 0); });
    if( !key_ready )
        return nullptr;
    auto *state = static_cast<ThreadLocalTSState *>(pthread_getspecific(key));
    if( state == nullptr ) {
        state = new(std::nothrow) ThreadLocalTSState();
        if( state == nullptr )
            return nullptr;
        if( pthread_setspecific(key, state) != 0 ) {
            delete state;
            return nullptr;
        }
    }
    return state;
}

} // namespace

struct Highlighter::Impl {
    const TSLanguage *language = nullptr;
    TSQuery *query = nullptr;
    std::vector<std::optional<Style>> capture_styles;
    std::vector<std::vector<CompiledPredicate>> pattern_predicates;

    ~Impl()
    {
        if( query != nullptr )
            ts_query_delete(query);
    }
};

Highlighter::Highlighter(LexerSettings _settings) : m_Impl(std::make_unique<Impl>())
{
    m_Impl->language = nc_ts_language(_settings.name.c_str());
    if( m_Impl->language == nullptr ) {
        throw std::invalid_argument(fmt::format("Unable to find Tree-sitter grammar named '{}'.", _settings.name));
    }

    std::string_view query_view;
    if( _settings.query.has_value() ) {
        query_view = *_settings.query;
    }
    else if( const char *const builtin = nc_ts_highlights_query(_settings.name.c_str()) ) {
        query_view = std::string_view{builtin};
    }

    if( query_view.empty() )
        return;

    uint32_t err_offset = 0;
    TSQueryError err_type = TSQueryErrorNone;
    m_Impl->query = ts_query_new(
        m_Impl->language, query_view.data(), static_cast<uint32_t>(query_view.size()), &err_offset, &err_type);
    if( m_Impl->query == nullptr ) {
        throw std::invalid_argument(fmt::format("Failed to compile Tree-sitter query for '{}': error {} at offset {}.",
                                                _settings.name,
                                                static_cast<int>(err_type),
                                                err_offset));
    }

    const uint32_t capture_count = ts_query_capture_count(m_Impl->query);
    m_Impl->capture_styles.resize(capture_count);
    for( uint32_t i = 0; i < capture_count; ++i ) {
        uint32_t name_len = 0;
        const char *const cname = ts_query_capture_name_for_id(m_Impl->query, i, &name_len);
        const std::string_view sv{cname, name_len};
        if( const auto ov = _settings.capture_overrides.find(std::string{sv});
            ov != _settings.capture_overrides.end() ) {
            m_Impl->capture_styles[i] = ov->second;
        }
        else {
            m_Impl->capture_styles[i] = MapCaptureName(sv);
        }
    }

    const uint32_t pattern_count = ts_query_pattern_count(m_Impl->query);
    m_Impl->pattern_predicates.resize(pattern_count);
    for( uint32_t p = 0; p < pattern_count; ++p ) {
        uint32_t step_count = 0;
        const TSQueryPredicateStep *const steps = ts_query_predicates_for_pattern(m_Impl->query, p, &step_count);
        uint32_t idx = 0;
        while( idx < step_count ) {
            uint32_t end_idx = idx;
            while( end_idx < step_count && steps[end_idx].type != TSQueryPredicateStepTypeDone )
                ++end_idx;

            if( end_idx > idx + 2 && steps[idx].type == TSQueryPredicateStepTypeString &&
                steps[idx + 1].type == TSQueryPredicateStepTypeCapture ) {
                uint32_t op_len = 0;
                const char *const op_ptr = ts_query_string_value_for_id(m_Impl->query, steps[idx].value_id, &op_len);
                const std::string_view op{op_ptr, op_len};

                CompiledPredicate pred;
                pred.capture_id = steps[idx + 1].value_id;
                bool keep = false;
                if( op == "eq?" || op == "not-eq?" || op == "any-of?" ) {
                    if( op == "eq?" )
                        pred.kind = PredicateKind::Eq;
                    else if( op == "not-eq?" )
                        pred.kind = PredicateKind::NotEq;
                    else
                        pred.kind = PredicateKind::AnyOf;
                    for( uint32_t k = idx + 2; k < end_idx; ++k ) {
                        if( steps[k].type == TSQueryPredicateStepTypeString ) {
                            uint32_t vlen = 0;
                            const char *const vptr =
                                ts_query_string_value_for_id(m_Impl->query, steps[k].value_id, &vlen);
                            pred.literals.emplace_back(vptr, vlen);
                        }
                    }
                    keep = !pred.literals.empty();
                }
                else if( (op == "match?" || op == "not-match?" || op == "lua-match?") &&
                         steps[idx + 2].type == TSQueryPredicateStepTypeString ) {
                    pred.kind = (op == "not-match?") ? PredicateKind::NotMatch : PredicateKind::Match;
                    uint32_t plen = 0;
                    const char *const pptr =
                        ts_query_string_value_for_id(m_Impl->query, steps[idx + 2].value_id, &plen);
                    std::string pat{pptr, plen};
                    if( op == "lua-match?" )
                        pat = TranslateLuaPatternToRegex(pat);
                    pred.regex.reset(nc_rg_regex_compile(pat.data(), pat.size(), true));
                    keep = (pred.regex != nullptr);
                }
                if( keep )
                    m_Impl->pattern_predicates[p].push_back(std::move(pred));
            }
            idx = end_idx + 1;
        }
    }
}

Highlighter::~Highlighter() = default;

std::vector<Style> Highlighter::Highlight(std::string_view _text) const
{
    std::vector<Style> styles(_text.size(), Style::Default);
    if( _text.empty() || m_Impl->language == nullptr || m_Impl->query == nullptr )
        return styles;

    const size_t parse_len = std::min(_text.size(), kMaxParseBytes);
    const std::string_view parse_slice = _text.substr(0, parse_len);

    std::string masked_buf;
    const std::string_view effective_text =
        MaskOverlongLines(parse_slice, masked_buf) ? std::string_view{masked_buf} : parse_slice;

    ThreadLocalTSState *const tl_ts = GetThreadLocalTSState();
    if( tl_ts == nullptr )
        return styles;
    TSParser *const parser = tl_ts->AcquireParser(m_Impl->language);
    if( parser == nullptr )
        return styles;

    DeadlineState dl{.deadline = std::chrono::steady_clock::now() + kHighlightTimeout};
    g_ActiveDeadline = &dl;
    const auto clear_deadline = at_scope_end([&] { g_ActiveDeadline = nullptr; });

    ReadContext read_ctx{.data = effective_text.data(), .len = effective_text.size()};
    const TSInput input{
        .payload = &read_ctx,
        .read = &ReadInputChunk,
        .encoding = TSInputEncodingUTF8,
        .decode = nullptr,
    };
    const TSParseOptions parse_opts{
        .payload = &dl,
        .progress_callback = &ActiveParseProgress,
    };

    TSTree *const tree = ts_parser_parse_with_options(parser, nullptr, input, parse_opts);
    ts_parser_reset(parser);
    if( tree == nullptr )
        return styles;
    const auto delete_tree = at_scope_end([tree] { ts_tree_delete(tree); });

    TSQueryCursor *const cursor = tl_ts->AcquireCursor();
    if( cursor == nullptr )
        return styles;

    ts_query_cursor_set_match_limit(cursor, kQueryMatchLimit);
    const TSQueryCursorOptions cursor_opts{
        .payload = &dl,
        .progress_callback = &ActiveQueryProgress,
    };
    ts_query_cursor_exec_with_options(cursor, m_Impl->query, ts_tree_root_node(tree), &cursor_opts);

    std::vector<HighlightSpan> spans;
    spans.reserve(std::min<size_t>(effective_text.size() / 4, 65536));

    TSQueryMatch match{};
    while( ts_query_cursor_next_match(cursor, &match) ) {
        if( match.pattern_index < m_Impl->pattern_predicates.size() &&
            !m_Impl->pattern_predicates[match.pattern_index].empty() ) {
            if( !MatchSatisfiesPredicates(match, m_Impl->pattern_predicates[match.pattern_index], effective_text) )
                continue;
        }

        for( uint16_t i = 0; i < match.capture_count; ++i ) {
            const uint32_t cid = match.captures[i].index;
            if( cid >= m_Impl->capture_styles.size() || !m_Impl->capture_styles[cid].has_value() )
                continue;
            const TSNode node = match.captures[i].node;
            const uint32_t start = ts_node_start_byte(node);
            const uint32_t end = ts_node_end_byte(node);
            if( start < end && end <= effective_text.size() ) {
                spans.push_back(HighlightSpan{
                    .start = start,
                    .end = end,
                    .pattern_index = match.pattern_index,
                    .style = *m_Impl->capture_styles[cid],
                });
            }
        }
    }

    // Paint broader parent spans first, then narrower child spans; for identical spans, later patterns win.
    std::ranges::sort(spans, [](const HighlightSpan &_a, const HighlightSpan &_b) {
        if( _a.start != _b.start )
            return _a.start < _b.start;
        const uint32_t len_a = _a.end - _a.start;
        const uint32_t len_b = _b.end - _b.start;
        if( len_a != len_b )
            return len_a > len_b;
        return _a.pattern_index < _b.pattern_index;
    });

    for( const auto &sp : spans ) {
        std::fill(styles.begin() + sp.start, styles.begin() + sp.end, sp.style);
    }

    return styles;
}

} // namespace nc::viewer::hl
