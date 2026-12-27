#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-trigger.sh -- may a git or session hook sync the toolchain on its own?
# An install runs code of the checkout, and the checkout may be a branch that
# nobody has reviewed. So this decides from git's own records whether the
# commits are ours, and only then runs anything of the checkout.
#
# Never sourced from a checkout: install-hooks.sh copies this file to
# <shared git dir>/cpf-trigger.sh for the git hooks (post-checkout,
# post-merge, post-rewrite); the session hook has the plugin's copy.
#
# Until the decision there is only bash, git and the system's find, awk and
# grep, on a fixed PATH: no jq, no mise or asdf shim, nothing of the user's
# PATH. git runs no hook, fsmonitor or filter, and fetches nothing.
#
# HEAD is trusted when each commit of
#   git rev-list HEAD --not <default branch> <commits synced before>
# was made in this repository (at most 200 commits).
#
# Default branch: what the symbolic ref origin/HEAD names (of the only remote,
# when none is called origin). Not the local branch of that name: anything
# can have been merged there. Without origin/HEAD there is none. (A pushed
# branch named HEAD can create a plain origin/HEAD; and where file names
# ignore case, one named Main writes over main: _cpf_tr_ref_ok.)
#
# Synced before: <shared git dir>/cpf-toolchain-synced, one commit per line:
# the HEAD of every `pins.sh ensure` somebody ran, and those this file found
# trusted: of every automatic sync, and after a rebase or fast-forward, whose
# proof goes away with the worktree or branch it was made in.
#
# A checkout inside another one (.claude/worktrees/<name>): uv, yarn, pnpm and
# others also read configuration from the directories above. So the outer
# HEAD must be trusted too, and those files there must not be changed. Not
# seen: files that the outer .gitignore hides.
#
# Made here: the reflogs in the shared git dir say so (HEAD of every
# checkout, and the local branches). Pushing changes neither reflogs nor
# local refs; what a push can choose is a commit's subject, which stands only
# after the first ": " of an entry. The part before it is git's:
#   commit, commit (initial), commit (merge), commit (cherry-pick), revert,
#   cherry-pick (not "cherry-pick: fast-forward"), "merge|pull ...: Merge
#   made by ..."       made here. A merge does not vouch for its parents:
#                      they are in the list themselves
#   commit (amend)     holds the content of the commit it replaces: made
#                      here when that one was
#   everything made between "rebase|pull (start)" and "(finish)", a plain
#                      "commit:" after a conflict included: copies of the
#                      commits of the branch before the rebase, so made here
#                      when all of those were
#   checkout, reset, clone, fetch, fast-forward, branch, am, ...
#                      say nothing about who made the commit
# No reflog (switched off, expired, reftable), a missing object or an error:
# not trusted.
#
# A new worktree has no uncommitted changes. In another checkout they can
# come from anywhere (`git checkout <branch> -- .`, a patch being reviewed):
# with any, nothing runs by itself. Untracked files count, whatever their name:
# besides its configuration files, an install runs a setup.py or a binding.gyp
# that just lies there, and the project's build and toolchain.sync_command can
# read anything.
#
# Not trusted: one line with the reason and the command, and only when the
# pins differ from what was last synced here.

# --- the trusted runtime ----------------------------------------------------

# "<git hash-object> <path>" per file under .cpf/runtime/, sorted by path:
# what install-hooks.sh records in <shared git dir>/cpf-runtime-trusted, with
# "@<path>" for a project below the top of the repository.
cpf_runtime_record() { # <project root>
    local root="$1" f h i=0 out="" hashes files=()
    [[ -d "$root/.cpf/runtime" ]] || return 1
    while IFS= read -r f; do
        [[ -n "$f" ]] && files+=("$f")
    done < <(cd "$root" && find -H .cpf/runtime -type f 2>/dev/null | LC_ALL=C sort)
    [[ "${#files[@]}" -gt 0 ]] || return 1
    hashes="$(cd "$root" && git hash-object --no-filters -- "${files[@]}" 2>/dev/null)" || return 1
    while IFS= read -r h; do
        [[ -n "$h" ]] || continue
        out+="$h ${files[$i]}"$'\n'
        i=$((i + 1))
    done <<<"$hashes"
    printf '%s' "$out"
}

_cpf_tr_runtime_ok() { # <project root> <record file>
    local record now
    [[ -f "$2" ]] || return 1
    record="$(<"$2")"
    now="$(cpf_runtime_record "$1")" || return 1
    [[ -n "$record" && "$record" == "$now" ]]
}

# --- the environment of the decision ----------------------------------------

_CPF_TR_PATH=""
_CPF_TR_GIT=""
# Fix PATH and git for this shell. The git: the one that runs the hook, else
# the user's first one in a directory of the system or a package manager.
cpf_trigger_env() {
    local d IFS=:
    _CPF_TR_PATH="$PATH"
    if [[ "${GIT_EXEC_PATH:-}" == /* && -x "$GIT_EXEC_PATH/git" ]]; then
        _CPF_TR_GIT="$GIT_EXEC_PATH/git"
    else
        for d in $PATH /usr/bin; do
            case "$d" in
                /usr/bin | /bin | /usr/local/bin | /opt/homebrew/bin | /opt/local/bin \
                    | /home/linuxbrew/.linuxbrew/bin | /run/current-system/sw/bin) ;;
                *) continue ;;
            esac
            [[ -x "$d/git" ]] && _CPF_TR_GIT="$d/git" && break
        done
    fi
    PATH=/usr/bin:/bin:/usr/sbin:/sbin
    [[ -n "$_CPF_TR_GIT" ]] || return 1
    # shellcheck disable=SC2317,SC2329  # called by everything below
    git() {
        GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 \
            "$_CPF_TR_GIT" -c core.fsmonitor= -c core.hooksPath=/dev/null -c core.quotePath=false \
            -c protocol.allow=never -c safe.bareRepository=explicit "$@"
    }
}

# The checkout of <dir>: CPF_TR_TOP, CPF_TR_GIT_DIR (its own), CPF_TR_COMMON
# (shared), CPF_TR_HEAD. Makes its top the working directory.
cpf_trigger_checkout() { # <dir>
    local v out
    out="$(git -C "$1" rev-parse --path-format=absolute --show-toplevel --git-dir --git-common-dir 2>/dev/null)" || return 1
    { IFS= read -r CPF_TR_TOP; IFS= read -r CPF_TR_GIT_DIR; IFS= read -r CPF_TR_COMMON; } <<<"$out"
    # git sets GIT_DIR and others, possibly relative, for its hooks.
    for v in $(git rev-parse --local-env-vars 2>/dev/null); do unset "$v"; done
    cd "$CPF_TR_TOP" 2>/dev/null || return 1
    CPF_TR_HEAD="$(git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null)" || return 1
    [[ -n "$CPF_TR_COMMON" && -n "$CPF_TR_HEAD" ]]
}

# --- is HEAD trusted? -------------------------------------------------------

# Is <ref>, the default branch of <remote>, there and really that branch? A
# push cannot choose it, but a fetch can write another branch into it:
# - a branch named HEAD (or head) through the symbolic ref <remote>/HEAD, whose
#   reflog then has an entry of a fetch;
# - where file names ignore case, a branch "Main" into the file of "main".
#   Either its name shows that, or both names are known, or the reflog has an
#   entry that creates the ref a second time ("storing head"; for a branch it
#   knows, a fetch says "fast-forward" or "forced-update").
_cpf_tr_ref_ok() { # <ref> <remote>
    local logs="$CPF_TR_COMMON/logs" names
    git show-ref --verify -q "$1" 2>/dev/null || return 1
    ! grep -qiE ': (storing head|fast-forward|forced-update)$' "$logs/refs/remotes/$2/HEAD" 2>/dev/null || return 1
    [[ "$CPF_TR_COMMON/HEAD" -ef "$CPF_TR_COMMON/head" ]] || return 0
    names="$(git for-each-ref --format='%(refname)' "refs/remotes/$2" 2>/dev/null)" || return 1
    [[ "$(grep -cixF -- "$1" <<<"$names")" -eq 1 ]] || return 1
    if [[ -e "$CPF_TR_COMMON/$1" ]]; then
        grep -qxF -- "$CPF_TR_COMMON/$1" <<<"$(find "$CPF_TR_COMMON/refs" -type f 2>/dev/null)" || return 1
        [[ -f "$logs/$1" ]] || return 1
    fi
    # As it came with the clone.
    [[ -f "$logs/$1" ]] || return 0
    awk '(NR > 1 && /^0+ /) || (!/^0+ / && /: storing head$/) { bad = 1 } END { exit bad }' "$logs/$1"
}

# What the reflogs prove, one line each:
#   made <commit>            made <commit> <time> (when the commit has it)
#   amend <commit> <replaced commit>
#   copy <commit> <tip the rebase ended with>
#   from <that tip> <tip before the rebase> <reflog file>
_cpf_tr_proofs() {
    find "$CPF_TR_COMMON/logs/HEAD" "$CPF_TR_COMMON/logs/refs/heads" "$CPF_TR_COMMON"/worktrees/*/logs/HEAD \
        -type f -exec awk '
        # What commit entries prove is held back until it is clear that they
        # were not made in a rebase whose start has expired.
        function flush() { printf "%s", held; held = "" }
        FNR == 1 { flush(); rebasing = 0; n = 0; gap = 0; last = "" }
        {
            tab = index($0, "\t")
            if (!tab) next
            msg = substr($0, tab + 1)
            nf = split(substr($0, 1, tab - 1), f, " ")
            old = f[1]; new = f[2]; time = f[nf - 1]
            # Entries are missing here: what follows may belong to such a rebase.
            if (last != "" && old != last) { gap = 1; rebasing = 0 }
            last = new
            colon = index(msg, ": ")
            if (!colon) next
            act = substr(msg, 1, colon - 1); rest = substr(msg, colon + 2)
            step = ""
            if (act ~ /^(rebase|pull)( .*)? \([a-z]+\)$/) { step = act; sub(/^.*\(/, "", step); sub(/\)$/, "", step) }
        }
        act == "checkout" || step == "start" { gap = 0; flush() }
        # A step of a rebase without its start: the commits before it, too.
        step != "" && step != "start" && !rebasing \
            && !(step == "finish" && rest ~ /^refs\/heads\/[^ ]+ onto [0-9a-f]+$/) { held = "" }
        gap && step == "" { next }
        step == "start" { rebasing = 1; n = 0; next }
        step == "abort" { rebasing = 0; next }
        step == "finish" {
            if (rest ~ /^refs\/heads\/[^ ]+ onto [0-9a-f]+$/) {
                sub(/^.* /, "", rest)
                if (rest != new) print "from", new, old, FILENAME
            } else if (rebasing) {
                for (i = 1; i <= n; i++) print "copy", copy[i], new
                rebasing = 0
            }
            next
        }
        # Not in a rebase step ("pull --rebase (pick): <subject>"): there the
        # rest is the subject of a commit.
        step == "" && !rebasing && act ~ /^(merge|pull)( |$)/ && rest ~ /^Merge made by / { print "made", new; next }
        rebasing {
            if (step ~ /^(pick|reword|edit|squash|fixup|continue|merge)$/ || act ~ /^commit( \([a-z-]+\))?$/ \
                || (act ~ /^(cherry-pick|revert)$/ && rest != "fast-forward")) copy[++n] = new
            next
        }
        act == "commit (amend)" { held = held "amend " new " " old "\n"; next }
        act ~ /^commit( \((initial|merge|cherry-pick)\))?$/ { held = held "made " new "\n"; next }
        act ~ /^(cherry-pick|revert)$/ && rest != "fast-forward" { print "made", new, time }
        END { flush() }' {} + 2>/dev/null
}

# Return 0 when CPF_TR_HEAD is trusted, else 1 with CPF_TR_WHY.
cpf_trigger_trusted() {
    local def remote=origin c list proofs graph have tips more hint="" n base=()
    CPF_TR_WHY=""
    if [[ -z "$(git config remote.origin.url 2>/dev/null)" ]]; then
        remote="$(git remote 2>/dev/null)" || remote=""
        [[ "$remote" != *$'\n'* ]] || remote=""
    fi
    if [[ -n "$remote" ]]; then
        def="$(git symbolic-ref -q "refs/remotes/$remote/HEAD" 2>/dev/null)" || def=""
        if [[ "$def" != "refs/remotes/$remote/"?* ]]; then
            hint=" (the default branch is not known here: git remote set-head $remote --auto)"
        elif _cpf_tr_ref_ok "$def" "$remote"; then
            base+=("^$def")
        else
            hint=" (${def#refs/remotes/} cannot be relied on: it is missing, or a fetch wrote another branch into it)"
        fi
    fi
    if [[ -f "$CPF_TR_COMMON/cpf-toolchain-synced" ]]; then
        while IFS= read -r c; do
            [[ "$c" =~ ^[0-9a-f]{40,64}$ ]] && base+=("^$c")
        done < <(tail -n 200 "$CPF_TR_COMMON/cpf-toolchain-synced")
    fi
    CPF_TR_WHY="git cannot list its commits"
    list="$(git rev-list --ignore-missing --max-count=201 "$CPF_TR_HEAD" ${base[@]+"${base[@]}"} 2>/dev/null)" || return 1
    [[ -n "$list" ]] || return 0
    n="$(grep -c . <<<"$list")"
    if [[ "$n" -gt 200 ]]; then
        CPF_TR_WHY="more than 200 commits are not on the default branch$hint"
        return 1
    fi
    proofs="$(_cpf_tr_proofs)"
    # git does not know the parents of a commit at the edge of a shallow
    # clone, so nothing can be said about what it stands on.
    [[ ! -f "$CPF_TR_COMMON/shallow" ]] || proofs="$(awk 'NR == FNR { edge[$1] = 1; next }
        !($2 in edge)' "$CPF_TR_COMMON/shallow" - <<<"$proofs")"
    # The commits that were amended or rebased are not in the list: add their
    # history until nothing is missing.
    tips="$CPF_TR_HEAD"
    for _ in 1 2 3 4 5 6 7 8; do
        # shellcheck disable=SC2086  # a list of commits
        graph="$(git rev-list --ignore-missing --max-count=5000 --topo-order --timestamp --parents \
            $tips ${base[@]+"${base[@]}"} 2>/dev/null)" || return 1
        [[ "$(grep -c . <<<"$graph")" -lt 5000 ]] || return 1
        have="$(git cat-file --batch-check='%(objecttype) %(objectname)' <<<"$tips" 2>/dev/null)" || return 1
        more="$({ printf '%s\n' "$proofs" "=" "$have" "=" "$graph" "=" "$list"; } | awk -v head="$CPF_TR_HEAD" '
            # A commit that exists and is not in the graph is on the default
            # branch or was synced before.
            function good(c) { return (c in at) ? ok[c] && clean[c] : (c in have) }
            $0 == "=" { part++; next }
            part == 0 && $1 == "made" { made[$2] = 1; time[$2] = $3 }
            part == 0 && $1 == "amend" { was[$2] = $3 }
            part == 0 && $1 == "copy" { copy[$2] = $3 }
            part == 0 && $1 == "from" {
                file = $0; sub(/^[^ ]+ [^ ]+ [^ ]+ /, "", file)
                nfrom++; fnew[nfrom] = $2; fold[nfrom] = $3; ffile[nfrom] = file
            }
            part == 1 && $1 == "commit" { have[$2] = 1 }
            part == 2 && NF > 1 { g[++ng] = $2; at[$2] = $1; line[$2] = $0 }
            part == 3 && NF { l[++nl] = $1 }
            END {
                # A fast-forward has the time its author chose.
                for (i = 1; i <= ng; i++) {
                    c = g[i]; d = at[c] - time[c]
                    if ((c in made) && (time[c] == "" || (d <= 5 && d >= -5))) ok[c] = 1
                }
                do {
                    changed = 0
                    for (i = ng; i > 0; i--) {
                        c = g[i]
                        before = ok[c]
                        if (!ok[c] && (c in was)) { o = was[c]; ok[c] = (o in at) ? ok[o] : (o in have) }
                        if (!ok[c] && (c in copy)) {
                            some = 0; all = 1
                            for (j = 1; j <= nfrom; j++) if (fnew[j] == copy[c]) { some = 1; if (!good(fold[j])) all = 0 }
                            ok[c] = some && all
                        }
                        if (ok[c] && !before) changed = 1
                        if (!ok[c] || clean[c]) continue
                        all = 1; np = split(line[c], p, " ")
                        # A parent outside the graph is on the excluded side.
                        for (j = 3; j <= np; j++) if ((p[j] in at) && !(ok[p[j]] && clean[p[j]])) all = 0
                        if (all) { clean[c] = 1; changed = 1 }
                    }
                } while (changed)
                if (good(head)) { print "trusted"; exit }
                for (i = 1; i <= ng; i++) {
                    c = g[i]
                    if (ok[c]) continue
                    for (o = c; (o in was) && !(was[o] in need); o = was[o]) need[was[o]] = 1
                    if (c in copy) for (j = 1; j <= nfrom; j++) if (fnew[j] == copy[c])
                        # All rebases of that branch at once.
                        for (k = 1; k <= nfrom; k++) if (ffile[k] == ffile[j]) need[fold[k]] = 1
                }
                for (c in need) if (!(c in have) && !(c in at)) print "need", c
                n = 0
                for (i = 1; i <= nl; i++) if (!ok[l[i]]) { if (!n) first = l[i]; n++ }
                print "why", substr(first, 1, 10), n - 1
            }')" || return 1
        [[ "$more" != trusted ]] || return 0
        c="$(awk '$1 == "need" { print $2 }' <<<"$more")"
        # What was asked for before and is still missing is gone.
        n="$tips"
        tips="$(printf '%s\n' "$tips" "$c" | awk 'NF && !seen[$0]++')"
        [[ "$tips" != "$n" ]] || break
    done
    n="${more##* }"
    c="${more% *}"
    CPF_TR_WHY="commit ${c##* }$([[ "$n" -lt 1 ]] || echo " (and $n more)") was not made in this repository, or its reflog is gone$hint"
    return 1
}

# Keep the proof that <commit> is trusted.
_cpf_tr_keep() { # <commit>
    local file="$CPF_TR_COMMON/cpf-toolchain-synced"
    grep -qxF -- "$1" "$file" 2>/dev/null || printf '%s\n' "$1" >>"$file" 2>/dev/null || true
}

# What package managers read from the directories above a project. In
# package.json and pyproject.toml only a workspace matters, or a tool version:
# adding a dependency there must not stop the worktrees below.
_CPF_TR_OUTER_FILES=(.npmrc pnpm-workspace.yaml package.yaml package.json5 '.pnpmfile.*' '.yarnrc*' bunfig.toml uv.toml .python-version .python-versions
    .venv '.venv/**' '.yarn/**' .corepack.env 'mise*.toml' '.mise*.toml' .tool-versions .gitignore)
_cpf_tr_outer_changed() { # <top> <directory below it, with a / at the end>...
    local top="$1" dir f out specs=()
    shift
    for dir in "$@"; do
        for f in "${_CPF_TR_OUTER_FILES[@]}"; do specs+=(":(top,glob,icase)$dir$f"); done
    done
    out="$(git -C "$top" status --porcelain --untracked-files=all --ignore-submodules=all -- "${specs[@]}" 2>/dev/null)" || return 0
    [[ -z "$out" ]] || return 0
    for dir in "$@"; do
        for f in package.json pyproject.toml; do
            out="$(git -C "$top" status --porcelain --untracked-files=all -- ":(top,glob,icase)$dir$f" 2>/dev/null)" || return 0
            [[ -n "$out" && -e "$top/$dir$f" ]] || continue
            [[ -f "$top/$dir$f" && ! -L "$top/$dir$f" ]] || return 0
            # A backslash can spell any of the names; in the C locale, for
            # grep skips a line that is not valid text.
            ! LC_ALL=C grep -qiE 'workspaces|packageManager|devEngines|"pnpm"|(^|[^a-z0-9_-])uv([^a-z0-9_-]|$)|[\\]' "$top/$dir$f" || return 0
        done
    done
    return 1
}

# Return 0 when no other checkout is around this one, or each is trusted, else
# 1 with CPF_TR_WHY. Every directory up to / is looked at: where git finds no
# checkout (inside a .git, or in a directory a branch made look like a bare
# repository), the next one up decides.
_cpf_tr_outer_ok() {
    local dir="$CPF_TR_TOP" top why head="$CPF_TR_HEAD" common="$CPF_TR_COMMON" between=() d rel
    while dir="${dir%/*}" && [[ -n "$dir" ]]; do
        between+=("$dir")
        top="$(git -C "$dir" rev-parse --path-format=absolute --show-toplevel 2>/dev/null)" || top=""
        [[ -n "$top" ]] || continue
        # All directories from there to here, also those git refused.
        while [[ "$dir" != "$top" && "$dir" == "$top"/* ]]; do
            dir="${dir%/*}"
            between+=("$dir")
        done
        rel=()
        for d in "${between[@]}"; do
            d="${d#"$top"}"
            d="${d#/}"
            rel+=("${d:+$d/}")
        done
        between=()
        why="$(
            cpf_trigger_checkout "$top" || { echo "git cannot read it"; exit 0; }
            # The same commit of the same repository has been decided.
            if [[ "$CPF_TR_HEAD" != "$head" || ! "$CPF_TR_COMMON" -ef "$common" ]]; then
                cpf_trigger_trusted || { echo "$CPF_TR_WHY"; exit 0; }
            fi
            ! _cpf_tr_outer_changed "$top" "${rel[@]}" \
                || echo "it has uncommitted changes to files that package managers read"
        )"
        if [[ -n "$why" ]]; then
            CPF_TR_WHY="the checkout around this one ($top) is not trusted: $why"
            return 1
        fi
    done
    return 0
}

# The decision, for every caller: may this checkout sync by itself?
cpf_trigger_decide() {
    cpf_trigger_trusted && _cpf_tr_outer_ok
}

# Does this checkout hold changes that no commit has? Sets CPF_TR_WHY, which
# names the first file when they are only untracked ones. An error counts. The
# clean filters of the git config do not run: a file they changed counts too.
_cpf_tr_dirty() {
    local name out off=()
    CPF_TR_WHY="this checkout has uncommitted changes"
    while IFS= read -r name; do
        name="${name%.*}"
        [[ -n "$name" && "$name" != *=* ]] || continue
        off+=(-c "$name.clean=" -c "$name.process=" -c "$name.required=false")
    done < <(git config --name-only --get-regexp '^filter\..*\.(clean|process)$' 2>/dev/null)
    out="$(git ${off[@]+"${off[@]}"} status --porcelain --untracked-files=normal \
        --ignore-submodules=dirty 2>/dev/null)" || return 0
    [[ -n "$out" ]] || return 1
    # git lists the untracked ones last, and quotes odd names.
    [[ "$out" != "?? "* ]] || CPF_TR_WHY+=": the untracked ${out:3}"
    [[ "$CPF_TR_WHY" != *$'\n'* ]] || CPF_TR_WHY="${CPF_TR_WHY%%$'\n'*} and $(($(grep -c . <<<"$out") - 1)) more"
}

# --- is there anything to say? ----------------------------------------------

# Files that make a sync step, in any directory, and those that only change
# what it installs. As git pathspecs: a file too many costs a look.
_CPF_TR_STEP_FILES=(package-lock.json npm-shrinkwrap.json pnpm-lock.yaml yarn.lock bun.lock bun.lockb uv.lock
    'mise*.toml' '.mise*.toml' 'mise/**' '.mise/**')
_CPF_TR_PIN_FILES=("${_CPF_TR_STEP_FILES[@]}" package.json .npmrc pnpm-workspace.yaml .pnpmfile.cjs .yarnrc .yarnrc.yml
    bunfig.toml pyproject.toml uv.toml .python-version .python-versions mise.lock .miserc.toml .tool-versions
    .cpf/shellcheck-checksums .cpf/policy.json go.sum Cargo.lock)

# Did a pin file change between two commits? An error counts as a change.
_cpf_tr_pins_changed() { # <commit> <commit>
    local out
    out="$(git diff-tree -r --name-only "$1" "$2" -- "${_CPF_TR_PIN_FILES[@]/#/:(glob)**/}" 2>/dev/null)" || return 0
    [[ -n "$out" ]]
}

# Are the pin files of <project> those of its last sync, or has it none? Read
# by git alone: the blob ids of the files against the ones in the stamp, and
# the names that came since the commit of the stamp.
_cpf_tr_current() { # <project root> <suffix of its files in the git dir>
    local stamp="$CPF_TR_GIT_DIR/cpf-toolchain$2.stamp" re='^ *"[a-z]+\|src:(.*)=([0-9a-f]{40,64})",?$' line out commit=""
    local names=$'\n' files=() hashes=""
    if [[ ! -f "$stamp" ]]; then
        out="$(git -C "$1" ls-files -- "${_CPF_TR_STEP_FILES[@]/#/:(glob)**/}" 2>/dev/null)" || return 1
        [[ -z "$out" ]] || return 1
        ! git -C "$1" grep -q '"sync_command"' -- .cpf/policy.json 2>/dev/null
        return
    fi
    while IFS= read -r line; do
        if [[ "$line" =~ $re ]]; then
            [[ -f "$1/${BASH_REMATCH[1]}" ]] || return 1
            files+=("${BASH_REMATCH[1]}")
            names+="${BASH_REMATCH[1]}"$'\n'
            hashes+="${BASH_REMATCH[2]}"$'\n'
        elif [[ "$line" =~ \"commit\":\ \"([0-9a-f]{40,64})\" ]]; then
            commit="${BASH_REMATCH[1]}"
        fi
    done <"$stamp"
    if [[ "${#files[@]}" -gt 0 ]]; then
        out="$(cd "$1" && git hash-object --no-filters -- "${files[@]}" 2>/dev/null)" || return 1
        [[ "$out"$'\n' == "$hashes" ]] || return 1
    fi
    [[ -n "$commit" ]] || return 1
    out="$(git -C "$1" diff-tree -r --relative --no-renames --diff-filter=A --name-only "$commit" "$CPF_TR_HEAD" \
        -- "${_CPF_TR_STEP_FILES[@]/#/:(glob)**/}" 2>/dev/null)" || return 1
    while IFS= read -r line; do
        [[ -z "$line" || "$names" == *$'\n'"$line"$'\n'* ]] || return 1
    done <<<"$out"
}

# --- the triggers -----------------------------------------------------------

# A rebase or bisect step is no place to sync (bisect runs post-checkout at
# every step).
_cpf_tr_busy() {
    [[ -d "$CPF_TR_GIT_DIR/rebase-merge" || -d "$CPF_TR_GIT_DIR/rebase-apply" \
        || -f "$CPF_TR_GIT_DIR/BISECT_LOG" || "${GIT_REFLOG_ACTION:-}" == *rebase* ]]
}

# Sync the project, or say why not. CPF_TR_FROM: where the user's shell is.
#   new, session   a sync when the toolchain is stale
#   switch         a report; a sync with toolchain.sync_on_switch
# <record>: its trusted-runtime record; empty when <runtime> is the plugin's.
CPF_TR_TRUSTED=""
cpf_trigger_project() { # <new|switch|session> <project root> <record> <suffix> <runtime>
    local kind="$1" root="$2" cmd
    [[ -f "$5/pins.sh" && -f "$5/lib/cpf-toolchain.sh" ]] || return 0
    if [[ -z "$CPF_TR_TRUSTED" ]]; then
        CPF_TR_TRUSTED=yes
        cpf_trigger_decide || CPF_TR_TRUSTED=no
    fi
    if [[ "$CPF_TR_TRUSTED" == yes ]]; then
        if [[ -n "$3" ]] && ! _cpf_tr_runtime_ok "$root" "$3"; then
            echo "cpf: $([[ -z "$4" ]] || echo "${root#"$CPF_TR_TOP"/}: ").cpf/runtime differs from the trusted copy; toolchain check skipped. Run: bash .cpf/runtime/pins.sh status (to trust this runtime: bash .cpf/scripts/install-hooks.sh)"
            return 0
        elif [[ "$kind" == new ]] || ! _cpf_tr_dirty; then
            (
                unset -f git
                export PATH="$_CPF_TR_PATH" CLAUDE_PROJECT_DIR="$root" CPF_TC_HEAD="$CPF_TR_HEAD" CPF_TC_FROM="${CPF_TR_FROM:-/}"
                cd "$root" && exec bash "$5/pins.sh" trigger "$kind" </dev/null
            ) || true
            return 0
        fi
    fi
    ! _cpf_tr_current "$root" "$4" || return 0
    cmd="bash .cpf/runtime/pins.sh ensure"
    [[ -f "$root/.cpf/runtime/pins.sh" ]] || cmd="bash $(printf '%q' "$5/pins.sh") ensure"
    [[ "${CPF_TR_FROM:-/}" -ef "$root" ]] || cmd="(cd $(printf '%q' "$root") && $cmd)"
    echo "cpf: toolchain not synced automatically: $CPF_TR_WHY; review it, then run: $cmd"
}

# The git hooks. Serves the projects that install-hooks.sh recorded in this
# repository, or the one named (run from a hook manager).
cpf_trigger_git_hook() { # <hook file> <event> <the arguments of the hook>
    local hook="$1" event="$2" kind=switch only="*" record sub from="${GIT_PREFIX:-}"
    shift 2
    case "$event" in
        post-checkout) [[ "${3:-}" == 1 ]] || return 0 ;;
        # A squash merge commits nothing.
        post-merge) [[ "${1:-}" != 1 ]] || return 0 ;;
        post-rewrite) [[ "${1:-}" == rebase ]] || return 0 ;;
    esac
    cpf_trigger_checkout . || return 0
    # A rebase, a fast-forward: see "Synced before".
    [[ "$event" == post-checkout ]] || ! cpf_trigger_trusted || _cpf_tr_keep "$CPF_TR_HEAD"
    # After a rebase its state files may still exist.
    [[ "$event" != post-rewrite ]] && _cpf_tr_busy && return 0
    if [[ "$event" == post-checkout && "${1:-}" =~ ^0+$ ]]; then
        kind=new
        CPF_TR_FROM=/
    else
        CPF_TR_FROM="$CPF_TR_TOP/$from"
        if [[ "$event" == post-checkout ]]; then
            _cpf_tr_pins_changed "$1" "$2" || return 0
        elif git rev-parse -q --verify ORIG_HEAD >/dev/null 2>&1; then
            _cpf_tr_pins_changed ORIG_HEAD HEAD || return 0
        fi
    fi
    case "$hook" in
        .cpf/scripts/hooks/*) only="" ;;
        */.cpf/scripts/hooks/*)
            only="$(cd -P "${hook%/.cpf/scripts/hooks/*}" 2>/dev/null && pwd -P)" || only=""
            only="${only#"$(cd -P "$CPF_TR_TOP" && pwd -P)"}"
            only="${only#/}"
            ;;
    esac
    for record in "$CPF_TR_COMMON/cpf-runtime-trusted" "$CPF_TR_COMMON"/cpf-runtime-trusted@*; do
        sub=""
        if [[ "${record##*/}" == cpf-runtime-trusted@* ]]; then
            [[ -f "$record" ]] || continue
            sub="${record##*/cpf-runtime-trusted@}"
            sub="${sub//%2F//}"
            sub="${sub//%25/%}"
        fi
        [[ "$only" == "*" || "$only" == "$sub" ]] || continue
        cpf_trigger_project "$kind" "$CPF_TR_TOP${sub:+/$sub}" "$record" "${record##*/cpf-runtime-trusted}" \
            "$CPF_TR_TOP${sub:+/$sub}/.cpf/runtime"
    done
    return 0
}
