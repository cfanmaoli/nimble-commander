// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include <string>
#include <string_view>
#include <vector>
#include <variant>
#include <memory>

struct nc_rg_regex;

namespace nc::utility {

class FileMask
{
public:
    enum class Type : uint8_t {
        Mask, // old-style classic mask, supporting wildcards ('*') and placeholders ('?').
              // Can contain multiple such masks separated by commas (',').
        RegEx // a regular expression string
    };

    // Creates an empty file mask that matches nothing
    FileMask() noexcept;

    // Creates a file mask initialized with a the provided string
    // Any invalid input is discarded silenty.
    FileMask(std::string_view _mask, Type _type = Type::Mask);

    // Checks the correctness of the mask.
    // Only RegEx masks can be invalid.
    static bool Validate(std::string_view _mask, Type _type);

    // Matches the provided filename against the filemask.
    // Returns true if the name maches the mask.
    // Will return false on empty names regardless of current file mask.
    // Any input will be normalized into FormC Lowercase format to perform matching.
    [[nodiscard]] bool MatchName(std::string_view _name) const noexcept;

    /**
     * Return true if there's no valid mask to match for.
     */
    [[nodiscard]] bool IsEmpty() const noexcept;

    /**
     * Return true if this mask is a wildcard match-all pattern (e.g. "*"),
     * matching any non-empty filename without '\n'.
     */
    [[nodiscard]] bool IsMatchAll() const noexcept;

    /**
     * Get current file mask.
     */
    [[nodiscard]] const std::string &Mask() const noexcept;

    /**
     * Return true if _mask is a wildcard(s).
     * If it's a set of fixed names or a single word - return false.
     */
    static bool IsWildCard(const std::string &_mask);

    /**
     * Will try to convert _mask into a wildcard, by preffixing it's parts with "*." or with "*".
     * Return "" on errors.
     */
    static std::string ToExtensionWildCard(const std::string &_mask);

    /**
     * Will try to convert _mask into a wildcard, by preffixing it's parts with "*" and suffixing with "*".
     * Return "" on errors.
     */
    static std::string ToFilenameWildCard(const std::string &_mask);

    bool operator==(const FileMask &_rhs) const noexcept;
    bool operator!=(const FileMask &_rhs) const noexcept;

private:
    struct MatchAll {};
    struct SuffixMask {
        std::string literal;
    };
    struct PrefixMask {
        std::string literal;
    };
    struct SubstringMask {
        std::string literal;
    };
    struct ExactMask {
        std::string literal;
    };
    using ExtFilter =
        std::variant<std::shared_ptr<const nc_rg_regex>, MatchAll, SuffixMask, PrefixMask, SubstringMask, ExactMask>;

    static std::string ProduceFormCLowercase(std::string_view _string);

    // A disjunction (OR) of filters, each can be either a regexp or a fast-path matcher
    std::vector<ExtFilter> m_Masks;

    // The original string this mask was constructed with
    std::string m_Mask;
};

} // namespace nc::utility
