#!/bin/bash
# shellcheck shell=bash
# cpf commit and PR rules: the single implementation used by the git
# commit-msg hook, the Claude Code PR hook, and the CI commit-standards
# jobs.
#
#   commit-check.sh --message-file <file>   one commit message (commit-msg)
#   commit-check.sh --range <base>..<head>  every commit (CI)
#   commit-check.sh --title <title> [--pr <n>] [--title-length warn]
#                   [--gitlab-draft]
#                                           PR title, which becomes the
#                                           squash-merge subject.
#                                           --title-length warn reports an
#                                           over-long title as a warning
#                                           (for bot PRs whose titles the
#                                           project cannot template).
#                                           --gitlab-draft strips GitLab
#                                           draft prefixes (Draft:, [Draft],
#                                           (Draft), WIP:, [WIP]) first, all
#                                           of them (Draft: [Draft] ...).
#                                           GitLab only: a draft MR cannot
#                                           be merged, so the prefix never
#                                           reaches a commit. On GitHub a
#                                           draft is a flag, and a Draft:
#                                           title would become the squash
#                                           subject, so it is checked as is.
#   commit-check.sh --text-file <file>      PR description (prose rules)
#
# Rules:
#   subject    conventional format (feat|fix|docs|style|refactor|perf|test|
#              build|ci|chore|revert), with an optional ! for a breaking
#              change; commit subject over 72 chars warns; PR title must
#              leave room for GitHub's " (#N)" suffix.
#              Git's own Revert "..." and Reapply "..." subjects pass; what
#              they quote is not judged, and as a title they only warn on
#              length. fixup!, squash! and amend! commits pass in
#              --message-file and fail elsewhere: they must not land.
#   prose      no emoji; no self-references, filler, marketing adjectives,
#              or AI branding; "Claude" only as "Claude Code"; no
#              "Generated with <AI tool>" line; no Co-Authored-By trailer.
#              Identifiers, paths, URLs (CLAUDE_PROJECT_DIR,
#              @anthropic-ai/sdk, enhanced-resolve) and code spans are not
#              words, and neither is the package name in a dependency bump
#              ("bump polished from 4.1 to 4.2", "bump gpt-tokenizer from
#              2.1 to 2.2"). A hyphenated adjective
#              ("robust-looking") passes for that reason. GPT next to
#              partition, MBR, UEFI, GUID or timer is no brand. "Do I
#              have" is a question, "refined types" a term.
#              Co-Authored-By counts at the start of a line, or anywhere
#              with an address; in a code span it is text.
#   emoji      what Unicode draws as a picture (Emoji_Presentation), flags,
#              keycaps, anything followed by U+FE0F, and the text-style
#              emoji of the Miscellaneous Symbols and Dingbats blocks
#              (U+26A0, U+2764, U+2714). Plain symbols such as U+2713,
#              U+2717, U+2605, U+2122, arrows and card suits pass.
#   merges     a merge commit whose subject starts with "Merge " is not
#              judged: git or the forge wrote it. That is a commit with two
#              parents in --range, and a merge in progress (MERGE_HEAD) in
#              --message-file, or the merge commit at HEAD with the same
#              subject (git commit --amend). The words alone exempt nothing: an ordinary
#              commit, or a PR title, "Merge branch ..." fails everywhere.
#              (One right after a merge that repeats its subject passes the
#              hook, which cannot tell it from --amend; --range rejects it.)
#   message    draft markers (WIP, TODO, ...) and body lines over 100
#              chars warn
#
# --message-file reads the message as git will store it: see
# _committed_message. Lengths count characters in every locale.
#
# Texts are read as bytes (LC_ALL=C): the macOS tr, sed and grep stop at a
# byte that is not valid UTF-8, and bash 3.2 takes minutes for a pattern
# substitution on a long UTF-8 text. So no ${text//...} on a whole message.
#
# Needs bash, git and POSIX tools only; no python3.
#
# Exit 0 when there are no errors (warnings allowed), 1 otherwise.

set -euo pipefail
export LC_ALL=C

ERRORS=0
WARNINGS=0

err() {
    echo "ERROR: $*" >&2
    ERRORS=$((ERRORS + 1))
}

warn() {
    echo "WARN: $*" >&2
    WARNINGS=$((WARNINGS + 1))
}

CONVENTIONAL_RE='^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\(.+\))?!?: .+'
# git revert, git revert of a revert, and the same with GitHub's suffix.
REVERT_RE='^(Revert|Reapply) ".+"( \(#[0-9]+\))?$'
AUTOSQUASH_RE='^(fixup|squash|amend)! '

# Characters in $1: UTF-8 bytes without the continuation bytes. ${#x}
# counts bytes in the C locale, which CI and git hooks often run in.
_char_count() {
    printf '%s' "$1" | tr -d '\200-\277' | wc -c | tr -d ' '
}

# Matched on the UTF-8 bytes in hex, so that no locale, grep or python3
# decides the result: one line for each different character. The three-byte
# ranges come from Unicode's emoji-data.txt (18.0): see "emoji" in the rules
# above.
_has_emoji() {
    local hex
    hex="$(printf '%s' "$1" | tr -d '\000-\177' | od -An -v -tx1 | tr ' ' '\n' \
        | awk '/^[c-f]/ { printf "\n" } NF { printf "%s ", $0 } END { printf "\n" }' | sort -u)"
    local re='ef b8 8f|e2 83 a3'
    re="$re|e2 8c 9[ab]|e2 8f (a[9a-f]|b[0-389a])|e2 97 b[de]"
    re="$re|e2 98 (8[0-4e]|9[1458d]|a[0236aef]|b[89a])"
    re="$re|e2 99 (8[89a-f]|9[0-3]|a8|b[bef])"
    re="$re|e2 9a (9[2-79bc]|a[017ab]|b[01de])"
    re="$re|e2 9b (8[458ef]|9[134]|a[9a]|b[0-5789ad])"
    re="$re|e2 9c (8[2589a-df]|9[246d]|a[18]|b[34])"
    re="$re|e2 9d (8[47ce]|9[3-57]|a[34])|e2 9e (9[5-7]|b[0f])"
    re="$re|e2 ac 9[bc]|e2 ad 9[05]"
    re="$re|f0 9f (80 84|83 8f|85 (b[01ef])|86 (8e|9[1-9a])|87 (a[6-9a-f]|b.)|88 ..|89 9[01])"
    re="$re|f0 9f (8[c-f]|9[0-8ab]) ..|f0 9f 99 8.|f0 9f 9f [ab].|f0 9f a[4-7] ..|f0 9f a9 b.|f0 9f a[ab] .."
    grep -qE "^($re)" <<<"$hex"
}

# The text as the prose rules read it: one line per paragraph, list item
# or heading, so that a phrase wrapped over a line break is still one
# phrase; typographic apostrophes as plain ones.
_prose_lines() {
    printf '%s\n' "$1" | tr -d '\r' | sed $'s/\xe2\x80\x99/\'/g' | awk '
        {
            line = $0
            sub(/^[ \t]*(>[ \t]*)*/, "", line)
            if (line == "") { if (open) printf "\n"; open = 0; next }
            if (open && (line ~ /^([-*+]|[0-9]+[.)])[ \t]/ || line ~ /^([#|]|```|---)/)) {
                printf "\n"; open = 0
            }
            printf "%s%s", (open ? " " : ""), line
            open = 1
        }
        END { if (open) printf "\n" }'
}

# Prints the findings that depend on where a word stands in <prose lines>, one word each: "claude"
# (the word outside "Claude Code"), "brand" (another vendor or product),
# "generated" (an attribution line), "marketing" (an adjective).
_word_findings() {
    awk '
        function trim(w) {
            gsub(/^[^A-Za-z0-9@]+|[^A-Za-z0-9]+$/, "", w)
            return w
        }
        # Is the word at [s, s + n) of <line> part of an identifier, path,
        # domain, option or assignment?
        function is_name(line, s, n, word, lower,    before, before2, after, after2) {
            before = s > 1 ? substr(line, s - 1, 1) : " "
            before2 = s > 2 ? substr(line, s - 2, 1) : " "
            after = substr(line, s + n, 1)
            after2 = substr(line, s + n + 1, 1)
            if (after == "") after = " "
            if (after2 == "") after2 = " "
            if (before ~ /[A-Za-z0-9]/ || after ~ /[A-Za-z0-9]/) return 1
            # _Claude_ is emphasis, claude_x and x_claude are not.
            if (before == "_" && before2 ~ /[A-Za-z0-9_]/) return 1
            if (after == "_" && after2 ~ /[A-Za-z0-9_]/) return 1
            if (before ~ /[.\/@\\$%~#]/) return 1
            if (before ~ /[=:]/ && before2 ~ /[A-Za-z0-9_]/) return 1
            if (after ~ /[\/\\@=(]/) return 1
            if (after ~ /[.:]/ && after2 ~ /[A-Za-z0-9\/]/) return 1
            if (before == "-" && (before2 ~ /[A-Za-z0-9]/ || lower)) return 1
            if (after == "-" && after2 ~ /[A-Za-z0-9]/ && (lower || after2 ~ /[0-9]/)) return 1
            if (lower && (before == "`" || after == "`" || before == "*" || after == "*")) return 1
            return 0
        }
        function find_claude(line,    low, off, p, s, word) {
            gsub(/`[^`]*`/, "`x`", line)
            line = drop_packages(line, 1)
            low = tolower(line)
            off = 0
            while ((p = index(substr(low, off + 1), "claude")) > 0) {
                s = off + p
                word = substr(line, s, 6)
                off = s + 5
                if (substr(line, s, 11) == "Claude Code" && substr(line, s + 11, 1) !~ /[A-Za-z0-9_]/) continue
                if (is_name(line, s, 6, word, word == "claude")) continue
                return 1
            }
            return 0
        }
        # Drop the package names of a dependency bump: "bump a from 1 to 2",
        # "bump a and b", "update dependency a to v2", "update a requirement
        # from ~=1 to ~=2".
        # strict: "bump robust handling" is no package, "bump robust" is.
        # GPT and Claude are also models with versions: "update GPT to 4.1"
        # and "bump gpt-4 to gpt-4.1" are no packages. With "from 1.0 to 1.1",
        # or in lower case and not the name of a model, they are.
        function drop_packages(line, strict,    n, w, i, j, k, first, last, versioned, from, dep, bump, name, low, out) {
            if (tolower(line) !~ /(bump|update|upgrade|downgrade|pin)s? /) return line
            n = split(line, w, " ")
            for (i = 1; i < n; i++) {
                if (tolower(w[i]) !~ /^(bump|update|upgrade|downgrade|pin)s?$/) continue
                bump = tolower(w[i]) ~ /^bump/
                j = i + 1
                dep = 0
                while (j < n && tolower(w[j]) ~ /^(the|dependency|dependencies|package|packages|module|npm|pip)$/) {
                    if (tolower(w[j]) != "the") dep = 1
                    j++
                }
                first = j
                while (j < n && (w[j] ~ /,$/ || tolower(w[j + 1]) == "and")) {
                    j += (tolower(w[j + 1]) == "and") ? 2 : 1
                }
                last = j > n ? n : j
                k = last + 1
                versioned = 0
                while (k <= n && tolower(w[k]) ~ /^(requirement|digest|action|orb|image|tag|docker|group|monorepo)$/) {
                    if (tolower(w[k]) == "requirement") versioned = 1
                    k++
                }
                from = versioned || (k < n && tolower(w[k]) == "from" && w[k + 1] ~ /[0-9]/)
                versioned = from || (k < n && tolower(w[k]) == "to" && w[k + 1] ~ /[0-9]/)
                if (strict) bump = bump && (k > n || tolower(w[k]) ~ /^(in|for|\(#.*)$/)
                for (j = first; j <= last; j++) {
                    name = trim(w[j])
                    low = tolower(name)
                    if (low ~ /^((chat)?gpt|claude)/ && !from \
                        && (name != low || (!dep && low ~ /^gpt(-?[0-9][0-9.]*[a-z]*(-(mini|nano|turbo|pro|preview))*)?$/))) continue
                    if (versioned || ((dep || bump) && name == tolower(name))) w[j] = "x"
                }
            }
            out = w[1]
            for (i = 2; i <= n; i++) out = out " " w[i]
            return out
        }
        function find_brand(line,    rest, out, low, names, count, i, off, p, s, len, word, lower) {
            low = tolower(line)
            if (low !~ /openai|anthropic|gpt|copilot/) return 0
            # A link whose text is a package name, link targets, URLs, and
            # code spans that hold an identifier.
            gsub(/\[`?[a-z@][^] A-Z]*`?\]\([^)]*\)/, "x", line)
            gsub(/\]\([^)]*\)/, "]", line)
            gsub(/[a-z]+:\/\/[^ ]+/, "x", line)
            gsub(/`[^`A-Z]*`/, "x", line)
            gsub(/`[^`]*[_().:\/=][^`]*`/, "x", line)
            gsub(/dependency-name: *[^ ]+/, "x", line)
            line = drop_packages(line, 0)
            low = tolower(line)
            if (low ~ /partition|(^|[^a-z])(mbr|guid|uefi|gdisk|sgdisk|parted|timers?)([^a-z]|$)/) {
                rest = low; out = ""
                while (match(rest, /(^|[^a-z0-9_])gpt([^a-z0-9_]|$)/)) {
                    p = RSTART + index(substr(rest, RSTART), "gpt") - 1
                    out = out substr(line, 1, p - 1) "   "
                    rest = substr(rest, p + 3); line = substr(line, p + 3)
                }
                line = out line
                low = tolower(line)
            }
            count = split("openai anthropic chatgpt gpt copilot", names, " ")
            for (i = 1; i <= count; i++) {
                len = length(names[i])
                off = 0
                while ((p = index(substr(low, off + 1), names[i])) > 0) {
                    s = off + p
                    word = substr(line, s, len)
                    lower = (word == names[i])
                    off = s + len - 1
                    # A model name (GPT-4, gpt-4.1) is branding.
                    if (names[i] ~ /gpt$/ && substr(line, s + len, 1) == "-" \
                        && (s == 1 || substr(line, s - 1, 1) !~ /[A-Za-z0-9_\/.-]/)) return 1
                    if (is_name(line, s, len, word, lower)) continue
                    # "the openai 1.2.3 bump": a package with its version.
                    if (lower && names[i] !~ /gpt$/ && substr(line, s + len, 8) ~ /^ v?[0-9]+[.][0-9]/) continue
                    return 1
                }
            }
            return 0
        }
        # Is the adjective at [s, s + n) of <low> part of a package name,
        # path, identifier, option or assignment?
        function joined(low, s, n,    before, before2, after, after2) {
            before = s > 1 ? substr(low, s - 1, 1) : " "
            before2 = s > 2 ? substr(low, s - 2, 1) : " "
            after = substr(low, s + n, 1); after2 = substr(low, s + n + 1, 1)
            if (before ~ /[a-z0-9\/.@$~#=-]/ || after ~ /[a-z0-9\/@=]/) return 1
            # _robust_ is emphasis.
            if (before == "_" && before2 ~ /[a-z0-9_]/) return 1
            if (after ~ /[_.-]/ && after2 ~ /[a-z0-9_]/) return 1
            # "polished 4.1.0"
            return substr(low, s + n, 8) ~ /^ v?[0-9]+[.][0-9]/
        }
        # [polished](https://github.com/styled-components/polished) is a
        # package; of any other link the text counts.
        function drop_links(line,    out, link, text, i) {
            while (match(line, /\[[^]]*\]\([^)]*\)/)) {
                link = substr(line, RSTART, RLENGTH)
                i = index(link, "](")
                text = substr(link, 2, i - 2)
                if (index(tolower(substr(link, i)), "/" tolower(text)) && text !~ / /) text = "x"
                out = out substr(line, 1, RSTART - 1) text
                line = substr(line, RSTART + RLENGTH)
            }
            return out line
        }
        function find_marketing(line,    low, names, count, i, off, p, s, len) {
            gsub(/`[^`]*`/, "x", line)
            line = drop_links(line)
            gsub(/[a-z]+:\/\/[^ ]+/, "x", line)
            gsub(/dependency-name: *[^ ]+/, "x", line)
            line = drop_packages(line, 1)
            low = tolower(line)
            gsub(/refined types?/, "x", low)
            count = split("seamless|robust|powerful|elegant|streamlined|polished|enhanced|refined|beautified|improved efficiency", names, "|")
            for (i = 1; i <= count; i++) {
                len = length(names[i])
                off = 0
                while ((p = index(substr(low, off + 1), names[i])) > 0) {
                    s = off + p
                    if (!joined(low, s, len)) return 1
                    off = s + len - 1
                }
            }
            return 0
        }
        # The loops above copy the rest of the line for each name in it: a
        # long line is judged in pieces, cut after a word, not in a code span.
        function pieces(line,    n, w, i, s, ticks) {
            n = split(line, w, "[ ]")
            for (i = 1; i <= n; i++) {
                s = s (i > 1 ? " " : "") w[i]
                if (index(w[i], "`")) ticks += gsub(/`/, "`", w[i])
                if ((length(s) > 8000 && w[i] !~ /[Cc]laude$/) || (length(s) > 4000 && ticks % 2 == 0 && w[i] ~ /[.,;!?]$/)) {
                    judge(s); s = ""; ticks = 0
                }
            }
            judge(s)
        }
        BEGIN { adjective = "seamless|robust|powerful|elegant|streamlined|polished|enhanced|refined|beautified|improved efficiency" }
        length($0) > 6000 { pieces($0); next }
        { judge($0) }
        function judge(line,    rest, out, s, low) {
            if (tolower(line) ~ adjective && find_marketing(line)) print "marketing"
            # "Claude/Copilot" are two words, not a path.
            rest = line; out = ""
            while (match(rest, /(^|[ (])[A-Z][A-Za-z]*\/[A-Z][A-Za-z]*([ ,.;:)\/]|$)/)) {
                s = RSTART + index(substr(rest, RSTART), "/") - 1
                out = out substr(rest, 1, s - 1)
                rest = " " substr(rest, s + 1)
            }
            line = out rest
            low = tolower(line)
            if (low ~ /claude/ && find_claude(line)) print "claude"
            if (find_brand(line)) print "brand"
            if (low ~ /^[^a-z]*(co-?)?(generated|written|created|authored|made|built|produced|powered|assisted) ((entirely|automatically) )?(with|by|using|via) (the )?[^a-z]*((claude|codex|chatgpt|copilot|github copilot|openai|anthropic|gemini)([^a-z]|$)|(an? )?ai([^a-z\/_.-]|-[^f]|[.]([^a-z]|$)|$))/) print "generated"
        }' <<<"$1"
}

# _says <extended regex> <prose lines>
_says() {
    grep -qiE "\\b($1)\\b" <<<"$2"
}

check_prose() {
    local text="$1" label="$2" lines names
    if _has_emoji "$text"; then
        err "Emoji in $label."
    fi
    lines="$(_prose_lines "$text")"
    # "Do I have to upgrade?" is a question.
    # shellcheck disable=SC2001  # ${lines//...} is slow in bash 3.2
    if _says "I've|I updated|I fixed|I added|I removed|I refactored|my changes" "$lines" \
        || _says "I have" "$(sed 's/\([Dd][Oo]\) I have/\1 we have/g' <<<"$lines")"; then
        err "Self-referential language in $label."
    fi
    if _says "Certainly|I'd be happy to|As an AI|Happy to help" "$lines"; then
        err "AI filler language in $label."
    fi
    names="$(_word_findings "$lines")"
    if [[ "$names" == *marketing* ]]; then
        err "Marketing adjective in $label."
    fi
    if [[ "$names" == *brand* ]]; then
        err "AI branding in $label."
    fi
    if [[ "$names" == *claude* ]]; then
        err "Standalone 'Claude' in $label (use 'Claude Code' if needed)."
    fi
    if [[ "$names" == *generated* ]]; then
        err "AI attribution line (\"Generated with ...\") in $label."
    fi
    # shellcheck disable=SC2001,SC2016  # as above; Markdown code spans
    if grep -qiE '^[[:space:]>*-]*Co-Authored-By:|Co-Authored-By:.*<[^ >]*@' <<<"$(sed 's/`[^`]*`/x/g' <<<"$text")"; then
        err "Co-Authored-By trailer in $label."
    fi
}

check_subject() {
    local subject="$1" label="$2"
    [[ "$subject" =~ $REVERT_RE ]] && return 0
    if [[ "$subject" =~ $AUTOSQUASH_RE ]]; then
        [[ "$MODE" == --message-file ]] && return 0
        err "$label is a ${BASH_REMATCH[1]}! commit; squash it first (git rebase -i --autosquash)."
        return 0
    fi
    if ! grep -qE "$CONVENTIONAL_RE" <<<"$subject"; then
        err "$label does not match conventional commit format: type(scope)?: description"
    fi
}

# The part of a subject the prose rules apply to. A Revert or autosquash
# subject quotes a commit that already exists.
_own_subject() {
    if [[ "$1" =~ $REVERT_RE || "$1" =~ $AUTOSQUASH_RE ]]; then
        return 0
    fi
    printf '%s\n' "$1"
}

# _committed_message <file>: the message as git will store it. A commit-msg
# hook gets the file before git's cleanup, which depends on:
# - whether an editor was used: git sets GIT_EDITOR=: for the hook when
#   not (commit -m, -F, --no-edit). "#" lines are then part of the message,
#   and CI would judge them; after an editor they are dropped;
# - commit.cleanup and core.commentChar / core.commentString;
# - commit -v: the diff below the scissors line is dropped.
# A --cleanup option on the command line is not visible to a hook.
_committed_message() {
    local file="$1" editor=1 comment mode
    comment="$(git config --get-regexp '^core\.comment(char|string)$' 2>/dev/null | tail -n 1 || true)"
    comment="${comment#* }"
    if [[ "$comment" == auto ]]; then
        # Git picked a character that starts no line of the message; its
        # own comment block is at the end of the file.
        comment="$(awk 'NF { c = substr($0, 1, 1) } END { print c }' "$file")"
        [[ "$comment" == ['#;@!$%^&|:'] ]] || comment="#"
    fi
    comment="${comment:-#}"
    if [[ "${GIT_EDITOR:-}" == ":" ]] \
        && ! grep -qF -- "$comment Please enter the commit message" "$file"; then
        editor=0
    fi
    mode="$(git config --get commit.cleanup 2>/dev/null || true)"
    case "$mode" in
        verbatim | whitespace | strip) ;;
        scissors) mode="whitespace" ;;
        *) if [[ "$editor" -eq 1 ]]; then mode="strip"; else mode="whitespace"; fi ;;
    esac
    CPF_COMMENT="$comment" awk -v editor="$editor" -v mode="$mode" '
        BEGIN {
            comment = ENVIRON["CPF_COMMENT"]
            cut = comment " ------------------------ >8 ------------------------"
        }
        editor && $0 == cut { exit }
        mode == "strip" && index($0, comment) == 1 { next }
        { print }' "$file"
}

check_message() {
    local msg="$1" label="${2:-commit message}"
    if [[ "$msg" != *[![:space:]]* ]]; then
        err "Empty $label."
        return 0
    fi
    # Git drops leading blank lines.
    msg="$(awk 'NF { seen = 1 } seen' <<<"$msg")"
    local subject length
    subject="$(head -n 1 <<<"$msg")"
    check_subject "$subject" "Subject of $label"
    length="$(_char_count "$subject")"
    if [[ "$length" -gt 72 ]]; then
        warn "Subject of $label exceeds 72 characters ($length)."
    fi
    check_prose "$(_own_subject "$subject")"$'\n'"$(tail -n +2 <<<"$msg")" "$label"
    if grep -qE '\b(WIP|FIXME|TODO|XXX|DO NOT MERGE)\b' <<<"$msg"; then
        warn "Draft marker in $label."
    fi
    local long
    long="$(tail -n +3 <<<"$msg" | tr -d '\200-\277' | awk 'length > 100 { n++ } END { print n + 0 }')"
    if [[ "$long" -gt 0 ]]; then
        warn "$long body line(s) of $label exceed 100 characters."
    fi
}

MODE=""
ARG=""
PR_NUMBER=""
TITLE_LENGTH="error"
GITLAB_DRAFT=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --message-file | --range | --title | --text-file)
            if [[ $# -lt 2 ]]; then
                echo "commit-check.sh: $1 needs a value" >&2
                exit 2
            fi
            MODE="$1"
            ARG="${2:-}"
            shift 2
            ;;
        --pr)
            PR_NUMBER="${2:-}"
            shift 2
            ;;
        --gitlab-draft)
            GITLAB_DRAFT=1
            shift
            ;;
        --title-length)
            TITLE_LENGTH="${2:-}"
            [[ "$TITLE_LENGTH" == error || "$TITLE_LENGTH" == warn ]] || {
                echo "commit-check.sh: --title-length must be error or warn" >&2
                exit 2
            }
            shift 2
            ;;
        *)
            echo "commit-check.sh: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

case "$MODE" in
    --message-file)
        msg="$(_committed_message "$ARG")"
        # A merge in progress with git's own message ("Merge branch ...",
        # from git merge or git pull), or git commit --amend on a merge: a
        # hook is not told, but HEAD is the merge then. See "merges" in the
        # rules.
        if [[ "$msg" == "Merge "* ]]; then
            if [[ -f "$(git rev-parse --git-path MERGE_HEAD 2>/dev/null || true)" ]]; then
                exit 0
            fi
            if git rev-parse -q --verify 'HEAD^2' >/dev/null 2>&1 \
                && head_msg="$(git log --format='%B' -n 1 HEAD)" \
                && [[ "${msg%%$'\n'*}" == "${head_msg%%$'\n'*}" ]]; then
                exit 0
            fi
        fi
        check_message "$msg"
        ;;
    --range)
        # git reads a missing side as HEAD; in CI it is an unset variable.
        case "$ARG" in
            -* | ..* | *..) range_ok=0 ;;
            *..*) range_ok=1 ;;
            *) range_ok=0 ;;
        esac
        if [[ "$range_ok" -eq 0 ]]; then
            echo "commit-check.sh: --range needs <base>..<head>, got '$ARG'" >&2
            exit 2
        fi
        # List the commits first: read from a process substitution, a range
        # git cannot resolve looks like an empty one and passes.
        if ! shas="$(git rev-list --parents "$ARG" --)"; then
            echo "commit-check.sh: --range $ARG: git cannot list the commits (see above); is the target branch fetched?" >&2
            exit 1
        fi
        # In a shallow clone the list ends at the clone's edge without an
        # error, and the commits beyond it would go unchecked.
        merges="$(awk 'NF > 2 { print $1 }' <<<"$shas")"
        shas="$(awk '{ print $1 }' <<<"$shas")"
        shallow="$(git rev-parse --git-path shallow)"
        if [[ -n "$shas" && -s "$shallow" ]] && grep -qxFf "$shallow" <<<"$shas"; then
            echo "commit-check.sh: --range $ARG: the shallow clone ends inside the range; fetch the full history (git fetch --unshallow, or depth 0 in CI)" >&2
            exit 1
        fi
        while IFS= read -r sha; do
            [[ -z "$sha" ]] && continue
            msg="$(git log --format='%B' -n 1 "$sha")"
            # The subject only: a body line starting with "Merge " must
            # not switch the rules off.
            if [[ "$msg" == "Merge "* && $'\n'"$merges"$'\n' == *$'\n'"$sha"$'\n'* ]]; then
                continue
            fi
            check_message "$msg" "commit ${sha:0:7}"
        done <<<"$shas"
        ;;
    --title)
        # With --gitlab-draft: a GitLab draft MR title starts with Draft:,
        # [Draft], or (Draft) (WIP: and [WIP] in older GitLab), in any
        # case. GitLab drops the prefix when the MR is marked ready, so the
        # rules apply to the rest. Tools add a prefix to a title that has
        # one ("Draft: Draft: feat: x"): GitLab drops them all, or (14.x) one,
        # and the merge request stays a draft. Either way none is merged.
        draft_re='^[[:space:]]*(([Dd][Rr][Aa][Ff][Tt]|[Ww][Ii][Pp]):|\[([Dd][Rr][Aa][Ff][Tt]|[Ww][Ii][Pp])\]|\([Dd][Rr][Aa][Ff][Tt]\))[[:space:]]*'
        while [[ "$GITLAB_DRAFT" -eq 1 && "$ARG" =~ $draft_re ]]; do
            ARG="${ARG:${#BASH_REMATCH[0]}}"
        done
        what="PR title"
        [[ "$GITLAB_DRAFT" -eq 0 ]] || what="Merge request title"
        check_subject "$ARG" "$what"
        max=72
        if [[ -n "$PR_NUMBER" ]]; then
            suffix=" (#${PR_NUMBER})"
            max=$((72 - ${#suffix}))
        fi
        length="$(_char_count "$ARG")"
        if [[ "$length" -gt "$max" ]]; then
            msg="$what is $length chars; max $max so the squash subject stays within 72."
            # GitHub and git write Revert titles around the original one.
            if [[ "$TITLE_LENGTH" == warn || "$ARG" =~ $REVERT_RE ]]; then
                warn "$msg"
            else
                err "$msg"
            fi
        fi
        check_prose "$(_own_subject "$ARG")" "$what"
        ;;
    --text-file)
        # Read first: a failing cat inside the argument would be ignored.
        if ! text="$(cat -- "$ARG")"; then
            echo "commit-check.sh: --text-file: cannot read '$ARG'" >&2
            exit 1
        fi
        check_prose "$text" "PR description"
        ;;
    *)
        echo "Usage: commit-check.sh --message-file F | --range A..B | --title T [--pr N] [--title-length warn] [--gitlab-draft] | --text-file F" >&2
        exit 2
        ;;
esac

if [[ "$ERRORS" -gt 0 ]]; then
    echo "Commit standards: $ERRORS error(s), $WARNINGS warning(s)." >&2
    exit 1
fi
if [[ "$WARNINGS" -gt 0 ]]; then
    echo "Commit standards: passed with $WARNINGS warning(s)." >&2
fi
exit 0
