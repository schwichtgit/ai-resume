#!/bin/bash
# shellcheck shell=bash
# Secret rules: the single implementation used by the git pre-commit hook
# and the Claude Code protect-files hook. Sourced; bash 3.2, POSIX tools.
#
#   cpf_secret_forbidden_name <path>
#       A file that is a secret by its name or directory. Exit 0 and the
#       kind on stdout when forbidden, 1 when not.
#   cpf_secret_scan < <content>
#       Secret material in the content on stdin. Exit 0 and the kind on
#       stdout when found (never the secret), 1 when none, 2 when the scan
#       itself failed: callers must treat 2 as an error, not as "none".
#
# Two kinds of rules. A token format of a vendor is found wherever it is.
# A credential assignment (password = "...") is judged by its value, since
# ordinary code assigns words, labels, message keys, paths and URLs to such
# names. Found: values with a digit or a symbol, and a single lower-case
# word of 12 or more letters. Not found, by design: weaker passwords that
# read like words ("required", "correct-horse"), a value that repeats the
# name among words and numbers ("api-token-v2", "test-token-12345", but not
# "token-9f8d7f6g5h4j3k2l"), values without quotes, and names that are not
# in the list below. A name that goes on after the word (tokenizer,
# secretName, tokenAddress) is not in it.
#
# Rules are about content, not about classes of files: a template, a test
# or a document is scanned like any other file. Tests build fake secrets
# from concatenated parts.
#
# Token formats (checked 2026-12):
#   AWS        AKIA, ASIA + 16: "Understanding unique ID prefixes",
#              docs.aws.amazon.com/IAM/latest/UserGuide/reference_identifiers.html
#   GitHub     ghp_, gho_, ghu_, ghs_, ghr_, github_pat_, and the 2026
#              ghs_<app id>_<JWT>: "About authentication to GitHub",
#              docs.github.com
#   GitLab     "Token prefixes", docs.gitlab.com/security/tokens/
#   Slack      xoxb-, xoxp-, xapp-, xwfp- and the rotated xoxe- forms:
#              docs.slack.dev/authentication/tokens and
#              .../using-token-rotation
#   Anthropic  sk-ant-admin01-, sk-ant-api01-: "Admin API keys and tokens",
#              platform.claude.com/docs/en/manage-claude/admin-api-keys;
#              sk-ant-api03- as in the gitleaks rules
#   OpenAI     no published format; prefixes as in the gitleaks rules and
#              OpenAI's developer forum
# Where a vendor publishes no length, the length is a lower bound.

cpf_secret_forbidden_name() {
    local path="$1" name restore="shopt -s nocasematch" rc=0
    # No process here: pre-commit asks this for every staged file.
    name="${path##*/}"
    case "/$path" in
        */.ssh/* | */.gnupg/* | */.aws/* | */.gcloud/*)
            echo "File in sensitive directory"
            return 0
            ;;
    esac
    shopt -q nocasematch || restore="shopt -u nocasematch"
    shopt -s nocasematch
    _cpf_forbidden_kind "$name" || rc=1
    $restore
    return "$rc"
}
_cpf_forbidden_kind() {
    case "$1" in
        # Committed templates: the name is fine, the content is scanned.
        *.example | *.sample | .env.template | .env.dist | .env.*.template | .env.*.dist)
            return 1
            ;;
        .env | .env.*) echo "Environment file" ;;
        id_rsa* | id_ed25519* | id_ecdsa* | authorized_keys | known_hosts)
            echo "SSH key/config file"
            ;;
        *.pem | *.key | *.crt | *.p12 | *.pfx | *.keystore)
            echo "Certificate/key file"
            ;;
        credentials.json | service-account*.json | aws-credentials | gcloud-*.json)
            echo "Cloud credentials file"
            ;;
        *) return 1 ;;
    esac
    return 0
}

# Prints the kind of the first secret among the matches on stdin, one per
# line: a token format, or an assignment, which starts with the name.
_cpf_secret_kind() {
    LC_ALL=C awk '
        # Is every part of v, split at . _ - | : / , + and spaces, a word
        # (password, Password, PASSWORD, passwordField) or a short number?
        # Bytes above 127 arrive as "?" and count as letters.
        function wordy(v,    n, i, w) {
            sub(/[.:!*]+$/, "", v)
            n = split(v, w, /[._|:\/,+-]+/)
            if (n == 1 && v ~ /^[a-z]+$/ && length(v) >= 12) return 0
            for (i = 1; i <= n; i++) {
                if (w[i] ~ /^[?]*([A-Z?]*|[A-Za-z?]?[a-z?]+([A-Z][a-z?][a-z?]+)*[A-Z]?)$/) continue
                if (n > 1 && w[i] ~ /^[0-9][0-9]?[0-9]?$/) continue
                return 0
            }
            return 1
        }
        function secret(hit,    v, low, name) {
            if (!match(hit, /["\047][^"\047]*["\047]$/)) return 1
            v = substr(hit, RSTART + 1, RLENGTH - 2)
            sub(/\\$/, "", v)
            # References and templates, placeholders, URLs, paths.
            if (v ~ /[$#%]?[{][A-Za-z0-9_.() ]+[}]|[$][({]|<[A-Za-z_ -]+>|%[(sdv]/) return 0
            low = tolower(v)
            if (low ~ /xxxxxxxx|[*][*][*][*]|[.][.][.]|your|example|placeholder|change[_-]?me|dummy|redacted/) return 0
            if (v ~ /^[A-Za-z][A-Za-z0-9+.-]*:\/\// && v !~ /:[^\/@]+@/) return 0
            if (v ~ /^[.~@]*\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.\/-]*$/) return 0
            if (wordy(v)) return 0
            # A line of /etc/passwd without a password hash.
            if (v ~ /^[a-z_][a-z0-9_-]*:[x*!]*:[0-9]+:[0-9]*:/ && v !~ /[$]/) return 0
            # The value repeats the name; "password1!" is still a password.
            name = tolower(substr(hit, 1, RSTART - 1))
            name = name ~ /^passw/ ? "passw" : name ~ /^token/ ? "token" : name ~ /^secret[^_a-z-]/ ? "secret" : "key"
            if (index(low, name) && (v ~ /[._:\/-]/ || v !~ /[0-9!@#$%^&*?]$/)) return !rest_wordy(v, name ~ /^passw/ && low ~ /password/ ? "password" : name)
            return 1
        }
        # Is what is left of v without the name wordy as well? Also
        # AWSSecret, V1Volume, oauth2Access, "v2" and imdsv2session.
        # Except for passwords, one part may be a longer number, a size or
        # a zone: test-token-12345, es256-key-1, eu-west-1a.
        function rest_wordy(v, name,    i, n, w, p, odd) {
            n = split(v, w, /[]._|:\/,+ #(){}[-]+/)
            for (i = 1; i <= n; i++) {
                while ((p = index(tolower(w[i]), name)) > 0)
                    w[i] = substr(w[i], 1, p - 1) substr(w[i], p + length(name))
                if (w[i] ~ /^[a-z]+$/ && length(w[i]) >= 16) return 0
                if (w[i] !~ /^([A-Za-z][0-9])?[a-z?]*[0-9]?([A-Z]*[A-Z][a-z?][a-z?]+)*([A-Z][a-z])?[A-Z?]*$/ \
                    && w[i] !~ /^([A-Za-z]+[0-9][0-9]?|[a-z][a-z][a-z]+[0-9][a-z][a-z][a-z]+)$/ \
                    && !(n > 1 && w[i] ~ /^[0-9][0-9]?[0-9]?$/)) {
                    if (name ~ /^passw/ || n == 1 || length(w[i]) > 10 || odd++) return 0
                    if (w[i] !~ /^([0-9]+|[0-9][0-9]?[0-9]?[0-9]?[a-z]|[a-z][a-z]+[0-9][0-9]?[0-9]?[0-9]?)$/) return 0
                }
            }
            return 1
        }
        function format(s) {
            if (s ~ /A[KS]IA[0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z]/) return "AWS key pattern"
            if (s ~ /sk-ant-[a-z]+[0-9]/) return "Anthropic key pattern"
            if (s ~ /(^|[^A-Za-z0-9])sk-/) return "OpenAI key pattern"
            if (s ~ /gh[pousr]_[A-Za-z0-9]|github_pat_/) return "GitHub token pattern"
            if (s ~ /(^|[^a-z])gl[a-z]+-/) return "GitLab token pattern"
            if (s ~ /xox[a-z][.-]|xapp-|xwfp-/) return "Slack token pattern"
            return s ~ /PRIVATE KEY/ ? "private key" : ""
        }
        # A placeholder in a token format: a run of x or *.
        /xxxxxxxx|XXXXXXXX|[*][*][*][*][*][*][*][*]/ { next }
        tolower($0) ~ /^(passw|token|secret|(api|access|private|encryption|signing)[_-]?key)/ && /["\047]$/ {
            kind = ""
            if (match($0, /["\047][^"\047]*["\047]$/) && RLENGTH > 22) kind = format(substr($0, RSTART + 1))
            if (kind == "" && secret($0)) kind = "Possible credential assignment"
            if (kind == "") next
            print kind; exit
        }
        { kind = format($0); print (kind == "" ? "OpenAI key pattern" : kind); exit }'
}

cpf_secret_scan() {
    local b="[A-Za-z0-9_-]" hits status=0
    # sk- needs a boundary: "disk-<sha256>" is no key. \n, \r and \t are
    # escapes inside a string.
    local start="(^|[^A-Za-z0-9]|\\\\[nrt])"
    local formats="(AKIA|ASIA)[0-9A-Z]{16}"
    formats="$formats|${start}sk-ant-[a-z]+[0-9]+-$b{40}"
    formats="$formats|${start}sk-([A-Za-z0-9]{48}|(proj|svcacct|admin|None)-$b{40})"
    formats="$formats|gh[pousr]_[A-Za-z0-9]{36}|ghs_[0-9]+_eyJ[A-Za-z0-9_-]{10}|github_pat_[A-Za-z0-9_]{36}"
    formats="$formats|gl(pat|oas|dt|rt|rtr|cbt|jsrt|ptt|ft|imt|agent|wt|soat|ffct|hcat)-$b{20}"
    formats="$formats|xoxb-[0-9]{10}|xox[abeoprs]-([0-9]+-)+[A-Za-z0-9]{20}|xapp-[0-9]+-[A-Z0-9]+-[0-9]+-[A-Za-z0-9]{20}|xwfp-[A-Za-z0-9-]{20}"
    formats="$formats|-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY( BLOCK)?-----"
    # A credential assignment: the name (optionally quoted, as in JSON), an
    # optional type (password: string = "..."), = : := or =>, and one quoted
    # word of 8 or more characters. The closing quote is part of the rule:
    # "Password is required" is text for people. A value that starts with $,
    # < or { is a reference or a placeholder.
    local key="[Kk][Ee][Yy]"
    local assign="([Pp][Aa][Ss][Ss][Ww]([Oo][Rr])?[Dd]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]([_-]?([Aa][Cc][Cc][Ee][Ss][Ss][_-]?)?${key})?"
    assign="${assign}|([Aa][Pp][Ii]|[Aa][Cc][Cc][Ee][Ss][Ss]|[Pp][Rr][Ii][Vv][Aa][Tt][Ee]|[Ee][Nn][Cc][Rr][Yy][Pp][Tt][Ii][Oo][Nn]|[Ss][Ii][Gg][Nn][Ii][Nn][Gg])[_-]?${key})"
    # The type needs a colon or a blank before it: in "tokenizer =" the name
    # is another word.
    local type="[A-Za-z][A-Za-z0-9_.]*[?]?[[:space:]]*="
    assign="$assign\\\\?[\"']?([[:space:]]*:[[:space:]]*$type|[[:space:]]+$type|[[:space:]]*(:=|=>|[=:]))"
    assign="${assign}[[:space:]]*\\\\?[\"'][^[:space:]\"'\$<{\\\\][^[:space:]\"']{7,}[\"']"

    # NUL bytes go first, so that UTF-16 text reads as ASCII. Bytes above
    # 127 become "?": BSD and busybox grep stop at an invalid UTF-8 byte
    # and miss what follows it on the line. awk drops the lines without any
    # word the rules start from, and for a name those without a quoted value:
    # 30 times faster than the full expression.
    local words='AKIA|ASIA|sk-|gh[pousr]_|github_pat_|gl[a-z]+-|xox|xapp-|xwfp-|-----BEGIN'
    local names="[Pp][Aa][Ss][Ss][Ww]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|$key"
    hits="$(
        set +e +o pipefail
        trap - ERR
        LC_ALL=C tr -d '\000' | LC_ALL=C tr '\200-\377' '?' \
            | LC_ALL=C awk "/$words/ || (/$names/ && /[=:>][ \\t\\r\\f\\v]*\\\\?[\"']/)" | LC_ALL=C grep -oE -e "$formats|$assign"
        rcs=("${PIPESTATUS[@]}")
        [[ "${rcs[0]}${rcs[1]}${rcs[2]}" == 000 && "${rcs[3]}" -le 1 ]] || exit 2
        exit "${rcs[3]}"
    )" || status=$?
    [[ "$status" -eq 0 ]] || return "$status"
    hits="$(_cpf_secret_kind <<<"$hits")" || return 2
    [[ -n "$hits" ]] || return 1
    printf '%s\n' "$hits"
}
