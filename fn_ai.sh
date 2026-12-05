rai() {
    local agent="${CODING_AGENT:-claude}"
    repos && "$agent"
}

# ===========================================================================
# GitHub issue -> Copilot session pipeline
#
#   ghwatch    Checks the repos in ghwatch.json for open issues assigned to
#              you and builds a local branch and queued session for each new
#              one. Runs once, or keeps checking with --watch.
#   ghissue    Builds the session for one issue by hand.
#   ghsession  Creates a local branch off a freshly pulled base (in a new
#              worktree, or in a single checkout with git switch) and adds
#              its Copilot app session to the queue.
#   ghqueue    Goes through the queue like a to-do list: shows each session's
#              details and asks before pushing its branch and opening it.
#   ghtasks    Lists the task cache.
#
# Files in $BASH_FUNCTIONS_DIR, all gitignored:
#   ghwatch.json         repos to watch (start from ghwatch.example.json)
#   ghwatch_cache.json   open issues assigned to you and what was done with each
#   ghsession_queue.txt  sessions waiting for review, one per line
#
# Needs gh (signed in), jq, and repos/worktree from fn_git.sh.
# Full guide: docs/github-issue-pipeline.md
# ===========================================================================

# Usage: urlencode <string>
#   Percent-encodes everything outside the RFC 3986 unreserved set, byte by
#   byte, so multibyte UTF-8 input comes out as e.g. %C3%A9.
urlencode() {
  local LC_ALL=C s=$1 out= c i
  for (( i=0; i<${#s}; i++ )); do
    c=${s:i:1}
    case $c in
      [a-zA-Z0-9._~-]) out+=$c ;;
      *) printf -v c '%%%02X' "'$c"; out+=$c ;;
    esac
  done
  printf '%s' "$out"
}

# jq.exe on Windows ends lines with CRLF, so the CRs are stripped.
_gh_jq() {
    [ -n "$_REPOS_JQ" ] || _REPOS_JQ=$(_repos_jq) || { echo "❌ jq is not available." >&2; return 1; }
    "$_REPOS_JQ" "$@" | tr -d '\r'
    return "${PIPESTATUS[0]}"
}

# Usage: _gh_lock <name> [seconds-to-wait]
#   A mkdir lock in $BASH_FUNCTIONS_DIR. A lock whose owner process has died
#   is taken over, so a killed watcher doesn't block the next one.
_gh_lock() {
    local dir="$BASH_FUNCTIONS_DIR/.$1.lock" wait=${2:-0} pid
    until mkdir "$dir" 2>/dev/null; do
        pid=$(cat "$dir/pid" 2>/dev/null)
        if [[ -n $pid ]] && ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$dir/pid"
            rmdir "$dir" 2>/dev/null
            continue
        fi
        (( wait-- > 0 )) || return 1
        sleep 1
    done
    echo "$BASHPID" > "$dir/pid"
}

_gh_unlock() {
    local dir="$BASH_FUNCTIONS_DIR/.$1.lock"
    rm -f "$dir/pid"
    rmdir "$dir" 2>/dev/null
}

_gh_open() {
    # Links are URL-encoded, so a quote means the queue was edited by hand and
    # would break out of the PowerShell string below.
    [[ $1 == *"'"* ]] && { echo "ghqueue: refusing a link that contains a quote: $1" >&2; return 1; }
    if command -v powershell.exe >/dev/null 2>&1; then
        powershell.exe -NoProfile -Command "Start-Process '$1'"
    elif command -v xdg-open >/dev/null 2>&1; then
        xdg-open "$1"
    elif command -v open >/dev/null 2>&1; then
        open "$1"
    else
        echo "ghqueue: no powershell.exe, xdg-open or open to open links with" >&2
        return 1
    fi
}

# ---------------------------------------------------------------------------
# ghsession
#
# Works with either checkout layout, told apart by what is registered with
# repos (repos.json or worktrees.json):
#   worktree  a folder ending in <project>/<base>, e.g. ~/repos/widget/main.
#             Each new branch gets its own worktree beside it through
#             `worktree add --nested`, e.g. ~/repos/widget/fix/login-crash.
#   single    a folder ending in <project>, e.g. ~/repos/widget. New branches
#             are made in that folder with git switch.
# Folders are matched on whole names at the end of the path. If more than
# one matches, set project to a longer path such as repos/widget.
# ---------------------------------------------------------------------------

# Usage: _ghsession_find <path-ending>
#   Finds the checkout in repos.json or worktrees.json whose path ends in
#   /<path-ending>, ignoring case. Sets _GHS_PATH when exactly one matches.
#   Returns 1 for none, and 2 for several (listed in _GHS_MATCHES).
_ghsession_find() {
    local want="/${1,,}" p
    local -A seen=()
    want=${want//\\//}
    _GHS_PATH="" _GHS_MATCHES=()
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        _repos_key "$p"
        [[ $_KEY == *"$want" && -z ${seen[$_KEY]} ]] || continue
        seen[$_KEY]=1
        _repos_norm "$p"
        [ -d "$_NORM" ] && _GHS_MATCHES+=("$_NORM")
    done < <(_repos_read_json "$BASH_FUNCTIONS_DIR/repos.json"; _repos_read_json "$BASH_FUNCTIONS_DIR/worktrees.json")
    case ${#_GHS_MATCHES[@]} in
        0) return 1 ;;
        1) _GHS_PATH=${_GHS_MATCHES[0]}; return 0 ;;
        *) return 2 ;;
    esac
}

# Usage: ghsession <project> <base-branch> <new-branch> [prompt] [mode]
#   1. finds the checkout (see above) and changes to it; stops if there is
#      none or it has uncommitted changes
#   2. stops if <new-branch> already exists, locally or on origin
#   3. worktree layout: pulls <base-branch>, runs worktree add <new-branch>
#      --nested and changes into the new worktree
#      single layout:   git switch <base-branch>, pull, git switch -c <new-branch>
#   4. adds the session to the queue file; nothing is pushed until it's
#      confirmed in ghqueue
#   mode: interactive (default), plan or autopilot
#   Queue file: $GHSESSION_QUEUE, default $BASH_FUNCTIONS_DIR/ghsession_queue.txt
ghsession() {
    local usage="usage: ghsession <project> <base-branch> <new-branch> [prompt] [mode]"
    [[ $# -ge 3 ]] || { echo "$usage" >&2; return 1; }
    local project=${1%/} base=$2 tip=$3 prompt=${4:-} mode=${5:-interactive}
    local queue=${GHSESSION_QUEUE:-$BASH_FUNCTIONS_DIR/ghsession_queue.txt}
    local url repo link rc layout=""

    case $mode in interactive|plan|autopilot) ;; *) echo "ghsession: mode must be interactive, plan or autopilot" >&2; return 1 ;; esac
    git check-ref-format --branch "$tip" >/dev/null 2>&1 || { echo "ghsession: invalid branch name: $tip" >&2; return 1; }

    # 1. Find the checkout: <project>/<base> means the worktree layout,
    #    otherwise <project> on its own is a single checkout.
    _ghsession_find "$project/$base"; rc=$?
    if [ "$rc" -eq 0 ]; then
        layout=worktree
    elif [ "$rc" -eq 1 ]; then
        _ghsession_find "$project"; rc=$?
        [ "$rc" -eq 0 ] && layout=single
    fi
    if [ -z "$layout" ]; then
        if [ "$rc" -eq 2 ]; then
            echo "ghsession: more than one checkout matches '$project'; set project to a longer path to pick one:" >&2
            printf '  %s\n' "${_GHS_MATCHES[@]}" >&2
        else
            echo "ghsession: no checkout registered with repos ends in '$project/$base' (worktrees) or '$project' (single repo)" >&2
        fi
        return 1
    fi
    echo "📂 Changing directory to: $_GHS_PATH ($layout layout)"
    cd "$_GHS_PATH" || return 1
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "ghsession: $PWD is not a git repo" >&2; return 1; }
    [[ -z $(git status --porcelain) ]] || { echo "ghsession: $PWD has uncommitted changes, commit or stash first" >&2; return 1; }
    if [ "$layout" = worktree ]; then
        [[ $(git branch --show-current 2>/dev/null) == "$base" ]] || { echo "ghsession: $PWD is not on branch '$base'" >&2; return 1; }
    fi

    url=$(git remote get-url origin) || return 1
    repo=$(sed -E 's#/?$##; s#\.git$##; s#.*github\.com[:/]##' <<< "$url")
    [[ $repo =~ ^[^/]+/[^/]+$ ]] || { echo "ghsession: origin is not a GitHub repo: $url" >&2; return 1; }

    # 2. Refuse a branch that already exists here or on origin before touching
    #    anything; worktree add would quietly check it out instead.
    git show-ref --verify --quiet "refs/heads/$tip" && { echo "ghsession: branch '$tip' already exists locally" >&2; return 1; }
    git ls-remote --exit-code --heads origin "refs/heads/$tip" >/dev/null
    case $? in
        0) echo "ghsession: branch '$tip' already exists on origin" >&2; return 1 ;;
        2) ;;
        *) echo "ghsession: could not check origin for branch '$tip'" >&2; return 1 ;;
    esac

    # 3. Update the base and create the new branch from it.
    if [ "$layout" = worktree ]; then
        git pull --ff-only origin "$base" || return 1
        worktree add "$tip" --nested || return 1
        _ghsession_find "$project/$tip" || {
            echo "ghsession: the new worktree isn't in worktrees.json, which worktree add updates with $BASH_FUNCTIONS_DIR/jq" >&2
            return 1
        }
        echo "📂 Changing directory to: $_GHS_PATH"
        cd "$_GHS_PATH" || return 1
    else
        git switch "$base" || return 1
        git pull --ff-only origin "$base" || return 1
        git switch -c "$tip" || return 1
    fi

    # 4. Queue the session for review: the link, the branch's folder (where
    #    ghqueue pushes from) and the base, tab-separated. The lock keeps
    #    ghqueue from rewriting the file while this appends.
    link="ghapp://session/new?repo=$(urlencode "$repo")&branch=$(urlencode "$tip")&mode=$mode"
    [[ -n $prompt ]] && link+="&prompt=$(urlencode "$prompt")"
    _gh_lock ghqueue 10 || { echo "ghsession: queue is locked, link not queued: $link" >&2; return 1; }
    printf '%s\t%s\t%s\n' "$link" "$PWD" "$base" >> "$queue"; rc=$?
    _gh_unlock ghqueue
    [ "$rc" -eq 0 ] || { echo "ghsession: could not write to $queue" >&2; return 1; }
    echo "$link"
    echo "🧾 Queued for review. Run ghqueue next to push $tip and open the session."
}

# ---------------------------------------------------------------------------
# Issues and the task cache
# ---------------------------------------------------------------------------

# Usage: _ghissue_plan <owner/repo> <issue-json> [branch-number]
#   Works out the branch and Copilot prompt for an issue from the GitHub REST
#   issue JSON. Sets _GHI_NUMBER, _GHI_TITLE, _GHI_URL, _GHI_TYPE,
#   _GHI_BRANCH and _GHI_PROMPT. The first matching label picks the type.
#   branch-number false leaves the issue number out of the branch name.
_ghissue_plan() {
    local repo=$1 json=$2 labels body prefix lead slug max=${GHWATCH_BODY_MAX:-1500}
    _GHI_NUMBER=$(_gh_jq -r '.number' <<< "$json") || return 1
    [[ $_GHI_NUMBER =~ ^[0-9]+$ ]] || { echo "ghwatch: unreadable issue in $repo" >&2; return 1; }
    _GHI_TITLE=$(_gh_jq -r '.title' <<< "$json")
    _GHI_URL=$(_gh_jq -r '.html_url // .url' <<< "$json")
    body=$(_gh_jq -r '.body // ""' <<< "$json")
    labels="|$(_gh_jq -r '[.labels[]? | (.name? // .) | ascii_downcase] | join("|")' <<< "$json")|"

    case $labels in
        *"|bug|"*|*"|defect|"*|*"|regression|"*)
            _GHI_TYPE=bug;     prefix=fix;   lead="Fix the bug" ;;
        *"|enhancement|"*|*"|feature|"*|*"|feature request|"*)
            _GHI_TYPE=feature; prefix=feat;  lead="Implement the feature" ;;
        *"|documentation|"*|*"|docs|"*)
            _GHI_TYPE=docs;    prefix=docs;  lead="Make the documentation change" ;;
        *"|chore|"*|*"|refactor|"*|*"|maintenance|"*)
            _GHI_TYPE=chore;   prefix=chore; lead="Complete the task" ;;
        *)
            _GHI_TYPE=task;    prefix=task;  lead="Complete the task" ;;
    esac

    slug=$(printf '%s' "$_GHI_TITLE" | LC_ALL=C tr 'A-Z' 'a-z' | LC_ALL=C sed -E 's/[^a-z0-9]+/-/g; s/^-+//' | cut -c1-40 | sed -E 's/-+$//')
    # Without the number, a title with no usable characters would leave an
    # empty name, so the number is kept in that case.
    if [[ ${3:-true} == false && -n $slug ]]; then
        _GHI_BRANCH="$prefix/$slug"
    else
        _GHI_BRANCH="$prefix/$_GHI_NUMBER${slug:+-$slug}"
    fi

    # The link carries the prompt, so long bodies are cut; the issue URL is
    # always included for the full text.
    (( ${#body} > max )) && body="${body:0:max}"$'\n\n'"(Truncated. The full issue is at the link above.)"
    _GHI_PROMPT="$lead described in GitHub issue #$_GHI_NUMBER in $repo: $_GHI_TITLE"$'\n'"$_GHI_URL"
    [[ -n $body ]] && _GHI_PROMPT+=$'\n\n'"$body"
    return 0
}

# Usage: _ghwatch_repo_cfg <owner/repo>
#   Sets _GHW_PROJECT, _GHW_BASE, _GHW_MODE and _GHW_NUMBER from the repo's
#   ghwatch.json entry. Missing fields default to the repo's name, main,
#   interactive and true.
_ghwatch_repo_cfg() {
    local repo=$1 cfg="$BASH_FUNCTIONS_DIR/ghwatch.json" entry=""
    [ -f "$cfg" ] && entry=$(_gh_jq -c --arg r "${repo,,}" 'first(.[] | select((.repo | ascii_downcase) == $r)) // empty' "$cfg")
    [ -n "$entry" ] || entry='{}'
    # branch_number is tested against false explicitly: jq's // would also
    # replace a false value with the default.
    IFS=$'\t' read -r _GHW_PROJECT _GHW_BASE _GHW_MODE _GHW_NUMBER < <(
        _gh_jq -r --arg d "${repo#*/}" '[.project // $d, .base // "main", .mode // "interactive",
            (if .branch_number == false then "false" else "true" end)] | @tsv' <<< "$entry")
    [ -n "$_GHW_PROJECT" ]
}

# Usage: _ghtasks_update <jq args...>
#   Applies a jq filter to the task cache in place. The cache is read on stdin
#   so callers can end with --args.
_ghtasks_update() {
    local cache="$BASH_FUNCTIONS_DIR/ghwatch_cache.json" tmp
    [ -s "$cache" ] || printf '{"repos":{},"tasks":{}}\n' > "$cache"
    tmp=$(mktemp) || return 1
    if _gh_jq "$@" < "$cache" > "$tmp"; then
        mv "$tmp" "$cache"
    else
        rm -f "$tmp"
        return 1
    fi
}

# Usage: _ghtasks_put <owner/repo> <status> [error]
#   Records the issue last planned by _ghissue_plan.
_ghtasks_put() {
    _ghtasks_update --arg k "$1#$_GHI_NUMBER" --arg repo "$1" --argjson n "$_GHI_NUMBER" \
        --arg title "$_GHI_TITLE" --arg type "$_GHI_TYPE" --arg branch "$_GHI_BRANCH" \
        --arg url "$_GHI_URL" --arg status "$2" --arg error "${3:-}" --arg at "$(date -u +%FT%TZ)" \
        '.tasks[$k] = {repo: $repo, number: $n, title: $title, type: $type, branch: $branch,
                       url: $url, status: $status, error: $error, updated: $at}'
}

# Usage: _ghtasks_check
#   Fails, saying where, when the task cache exists but isn't a JSON object.
#   Without this every read of it prints a jq parse error, ghwatch treats each
#   repo as never checked, and no write can save anything.
_ghtasks_check() {
    local cache="$BASH_FUNCTIONS_DIR/ghwatch_cache.json" err
    [ -s "$cache" ] || return 0
    err=$(_gh_jq -e 'type == "object"' "$cache" 2>&1 >/dev/null) && return 0
    err=${err//$'\r'/}
    echo "❌ The task cache isn't valid: $cache" >&2
    echo "   ${err:-It holds JSON, but not an object.}" >&2
    echo "   Fix it by hand (a comma left before a closing } is the usual cause), or delete it to start over." >&2
    echo "   Starting over records the issues already assigned to you as seen." >&2
    return 1
}

# Usage: ghissue <owner/repo> <number>
#   Builds the branch and session for one issue, the same way ghwatch would,
#   and records it in the task cache. Ends in the new branch's folder.
ghissue() {
    [[ $# -eq 2 && $2 =~ ^[0-9]+$ ]] || { echo "usage: ghissue <owner/repo> <number>" >&2; return 1; }
    local repo=$1 json rc status
    _ghtasks_check || return 1
    json=$(gh api "repos/$repo/issues/$2") || return 1
    _ghwatch_repo_cfg "$repo" || return 1
    _ghissue_plan "$repo" "$json" "$_GHW_NUMBER" || return 1
    echo "🆕 $repo#$_GHI_NUMBER [$_GHI_TYPE] $_GHI_TITLE -> $_GHI_BRANCH"
    ghsession "$_GHW_PROJECT" "$_GHW_BASE" "$_GHI_BRANCH" "$_GHI_PROMPT" "$_GHW_MODE"
    rc=$?
    status=built; [ "$rc" -eq 0 ] || status=failed
    if _gh_lock ghwatch 60; then
        _ghtasks_put "$repo" "$status"
        _gh_unlock ghwatch
    else
        echo "⚠️  ghwatch is busy; $repo#$_GHI_NUMBER was not recorded in the task cache" >&2
    fi
    return "$rc"
}

# ---------------------------------------------------------------------------
# Watcher
# ---------------------------------------------------------------------------

# One check of every watched repo. ghwatch runs it in a subshell so the EXIT
# trap releases the lock however it ends, and ghsession's cd stays inside.
_ghwatch_poll() {
    local retry=$1 dry=$2
    local cfg="$BASH_FUNCTIONS_DIR/ghwatch.json" cache="$BASH_FUNCTIONS_DIR/ghwatch_cache.json"
    local login repo issues src seeded num issue key status rc err
    local built=0 failed=0 seen=0 unreachable=0 keys=()
    local -A st

    [ -f "$cfg" ] || { echo "ghwatch: $cfg not found. Copy ghwatch.example.json there and list your repos." >&2; return 1; }
    _gh_jq -e 'type == "array"' "$cfg" >/dev/null 2>&1 || { echo "ghwatch: $cfg must be a JSON array of {\"repo\": \"owner/name\", ...}" >&2; return 1; }
    _ghtasks_check || return 1
    command -v gh >/dev/null 2>&1 || { echo "ghwatch: gh is not installed" >&2; return 1; }
    _gh_lock ghwatch || { echo "ghwatch: another ghwatch is already checking" >&2; return 1; }
    _GHW_ERR=$(mktemp) || return 1
    trap '_gh_unlock ghwatch; rm -f "$_GHW_ERR"' EXIT

    login=$(gh api user --jq .login 2>"$_GHW_ERR") && [ -n "$login" ] ||
        { echo "ghwatch: could not get your GitHub login: $(tail -n 1 "$_GHW_ERR")" >&2; return 1; }

    echo "🔄 [$(date +%H:%M:%S)] ghwatch: checking issues assigned to $login"
    while IFS= read -r -u 7 repo; do
        [ -n "$repo" ] || continue
        _ghwatch_repo_cfg "$repo" || continue
        if ! issues=$(gh api -X GET "repos/$repo/issues" -f assignee="$login" -f state=open \
                -f per_page=100 --paginate 2>"$_GHW_ERR"); then
            # Leave this repo's cache alone: a failed fetch is not a closed issue.
            echo "⚠️  $repo: could not list issues: $(tail -n 1 "$_GHW_ERR")" >&2
            unreachable=$((unreachable + 1))
            continue
        fi

        src=$cache; [ -f "$cache" ] || src=/dev/null
        st=()
        while IFS=$'\t' read -r key status; do st[$key]=$status; done < <(
            _gh_jq -r --arg repo "$repo" '(.tasks // {})[] | select(.repo == $repo) | ["\(.repo)#\(.number)", .status] | @tsv' < "$src")
        seeded=$(_gh_jq -r --arg repo "$repo" '(.repos // {}) | has($repo)' < "$src")

        keys=()
        while IFS=$'\t' read -r -u 8 num issue; do
            key="$repo#$num"
            keys+=("$key")
            status=${st[$key]:-}

            # First check of this repo: what's already assigned is a backlog,
            # not something that just came in. Record it without building.
            if [ "$seeded" != true ]; then
                [ -n "$status" ] && continue
                _ghissue_plan "$repo" "$issue" "$_GHW_NUMBER" || continue
                seen=$((seen + 1))
                if [ "$dry" = 1 ]; then echo "👀 would record $key as already seen"; else _ghtasks_put "$repo" seen; fi
                continue
            fi

            [[ -z $status || ( $status == failed && $retry == 1 ) ]] || continue
            _ghissue_plan "$repo" "$issue" "$_GHW_NUMBER" || continue
            if [ "$dry" = 1 ]; then
                echo "🆕 would build $key [$_GHI_TYPE] $_GHI_TITLE -> $_GHI_BRANCH"
                continue
            fi

            echo "🆕 $key [$_GHI_TYPE] $_GHI_TITLE -> $_GHI_BRANCH"
            : > "$_GHW_ERR"
            # stdout goes straight through; stderr is also kept so the last
            # error line can be stored with a failed task. stdin is /dev/null
            # so nothing (a repos picker, a git prompt) can wait on input.
            {
                ( ghsession "$_GHW_PROJECT" "$_GHW_BASE" "$_GHI_BRANCH" "$_GHI_PROMPT" "$_GHW_MODE" ) \
                    </dev/null 7<&- 8<&- 2>&1 1>&3 | tee -a "$_GHW_ERR" >&2
                rc=${PIPESTATUS[0]}
            } 3>&1
            if [ "$rc" -eq 0 ]; then
                _ghtasks_put "$repo" built
                built=$((built + 1))
            else
                err=$(grep -v '^[[:space:]]*$' "$_GHW_ERR" | tail -n 1)
                _ghtasks_put "$repo" failed "$err"
                failed=$((failed + 1))
            fi
        done 8< <(_gh_jq -r '.[] | select(.pull_request | not) | "\(.number)\t\(tojson)"' <<< "$issues")

        [ "$dry" = 1 ] && continue
        [ "$seeded" = true ] || _ghtasks_update --arg repo "$repo" --arg at "$(date -u +%FT%TZ)" '.repos[$repo] = {since: $at}'
        # Only open issues assigned to you are active; drop the rest.
        _ghtasks_update --arg repo "$repo" \
            '.tasks = ((.tasks // {}) | with_entries(select(.value.repo != $repo or (.key as $k | any($ARGS.positional[]; . == $k)))))' \
            --args "${keys[@]}"
    done 7< <(_gh_jq -r '.[].repo // empty' "$cfg")

    echo "✅ ghwatch: $built built, $failed failed, $seen existing recorded as seen"
    [ "$unreachable" -gt 0 ] && echo "⚠️  $unreachable repo(s) could not be checked" >&2
    [ "$seen" -gt 0 ] && echo "   Build one of those by hand with: ghissue <owner/repo> <number>"
    [ "$failed" -eq 0 ] && [ "$unreachable" -eq 0 ]
}

# Usage: ghwatch [-w|--watch [seconds]] [-r|--retry] [-n|--dry-run]
ghwatch() {
    local every=0 retry=0 dry=0 rc
    while [ $# -gt 0 ]; do
        case $1 in
            -w|--watch)
                every=300
                [[ ${2:-} =~ ^[0-9]+$ ]] && { every=$2; shift; } ;;
            -r|--retry)   retry=1 ;;
            -n|--dry-run) dry=1 ;;
            -h|--help)
                cat <<'EOF'
Usage: ghwatch [-w|--watch [seconds]] [-r|--retry] [-n|--dry-run]

Checks the repos in ghwatch.json for open issues assigned to you. Each new one
gets a local branch and a Copilot session queued for review (see ghsession).
Nothing is pushed here: go through the queue with ghqueue, which asks before
pushing each branch and opening its session.

  -w, --watch [s]  Keep checking every s seconds (default 300) until Ctrl-C
  -r, --retry      Try failed issues again (first check only)
  -n, --dry-run    Show what would happen without building or caching
  -h, --help       Show this help

The first check of a repo records the issues already assigned to you as seen
and builds nothing. After that, only newly assigned issues get branches. Build
an older one by hand with: ghissue <owner/repo> <number>

The issue's label sets the branch prefix:
  bug, defect, regression          -> fix/<number>-<title>
  enhancement, feature             -> feat/...
  documentation, docs              -> docs/...
  chore, refactor, maintenance     -> chore/...
  anything else                    -> task/...
Set "branch_number": false on a repo in ghwatch.json to leave the issue
number out of its branch names: fix/<title>.
EOF
                return 0 ;;
            *) echo "ghwatch: unknown option: $1 (see ghwatch --help)" >&2; return 1 ;;
        esac
        shift
    done

    while true; do
        ( _ghwatch_poll "$retry" "$dry" )
        rc=$?
        [ "$every" -gt 0 ] || return "$rc"
        retry=0
        echo "💤 Next check in ${every}s (Ctrl-C to stop)"
        sleep "$every"
    done
}

# Usage: ghtasks
#   Lists the task cache: open issues assigned to you in watched repos.
#   built = local branch made and queued, opened = pushed and opened with ghqueue
ghtasks() {
    local cache="$BASH_FUNCTIONS_DIR/ghwatch_cache.json" status key type branch title err icon n=0
    _ghtasks_check || return 1
    while IFS=$'\t' read -r status key type branch title err; do
        case $status in
            built)  icon="✅" ;;
            opened) icon="🚀" ;;
            failed) icon="❌" ;;
            seen)   icon="👀" ;;
            *)      icon="• " ;;
        esac
        printf '%s %-6s %-28s %-8s %s  %s\n' "$icon" "$status" "$key" "$type" "$branch" "$title"
        [[ $status == failed && -n $err ]] && printf '   ↳ %s\n' "$err"
        n=$((n + 1))
    done < <([ -f "$cache" ] && _gh_jq -r '(.tasks // {}) | to_entries | sort_by(.value.repo, .value.number)[] | .value
        | [.status, "\(.repo)#\(.number)", .type, .branch, .title, (.error // "")] | @tsv' "$cache")
    [ "$n" -gt 0 ] || echo "📭 No tasks yet. Run ghwatch to check for assigned issues."
}

# ---------------------------------------------------------------------------
# Session queue
#
# A to-do list of sessions whose branches exist locally but haven't been
# pushed. One line per session, oldest first:
#   <ghapp:// link> TAB <branch's folder> TAB <base branch>
# Lines from older versions hold only the link; those versions pushed the
# branch when they built it.
# ---------------------------------------------------------------------------

# Usage: ghqueue [list|next|all]
#   list (default)  show the queued sessions, oldest first
#   next            review the oldest one
#   all             review each one in turn, oldest first
#   Reviewing shows the session's details, then asks before pushing its branch
#   to origin and opening the session: [y]es, [n]o (keep it for later),
#   [d]rop it from the queue (the local branch stays), or [q]uit.
ghqueue() {
    local queue=${GHSESSION_QUEUE:-$BASH_FUNCTIONS_DIR/ghsession_queue.txt}
    # The issue details shown here come from the task cache.
    _ghtasks_check || return 1
    case ${1:-list} in
        list|ls) _ghqueue_list "$queue" ;;
        next)    _ghqueue_review "$queue" 1 ;;
        all)     _ghqueue_review "$queue" 0 ;;
        *)
            echo "usage: ghqueue [list|next|all]" >&2
            return 1 ;;
    esac
}

# Reverses urlencode, which encodes every special byte as %XX.
_gh_urldecode() { printf '%b' "${1//%/\\x}"; }

# Usage: _ghqueue_read <queue-file>
#   Loads the queue's entries, oldest first, into _GHQ_ENTRIES.
_ghqueue_read() {
    _GHQ_ENTRIES=()
    [ -s "$1" ] || return 0
    _gh_lock ghqueue 10 || { echo "ghqueue: the queue is locked by another process" >&2; return 1; }
    mapfile -t _GHQ_ENTRIES < <(tr -d '\r' < "$1" | grep -v '^[[:space:]]*$')
    _gh_unlock ghqueue
}

# Usage: _ghqueue_parse <queue-line>
#   Sets _GHQ_LINK, _GHQ_FOLDER and _GHQ_BASE from the line, and _GHQ_REPO,
#   _GHQ_BRANCH, _GHQ_MODE and _GHQ_PROMPT from the link's query string.
_ghqueue_parse() {
    local kv parts=()
    IFS=$'\t' read -r _GHQ_LINK _GHQ_FOLDER _GHQ_BASE <<< "$1"
    _GHQ_REPO="" _GHQ_BRANCH="" _GHQ_MODE="" _GHQ_PROMPT=""
    IFS='&' read -ra parts <<< "${_GHQ_LINK#*\?}"
    for kv in "${parts[@]}"; do
        case ${kv%%=*} in
            repo)   _GHQ_REPO=$(_gh_urldecode "${kv#*=}") ;;
            branch) _GHQ_BRANCH=$(_gh_urldecode "${kv#*=}") ;;
            mode)   _GHQ_MODE=$(_gh_urldecode "${kv#*=}") ;;
            prompt) _GHQ_PROMPT=$(_gh_urldecode "${kv#*=}") ;;
        esac
    done
}

# Sets _GHQ_ISSUE ("#12 Title") and _GHQ_ISSUE_URL from the task cache entry
# built as the parsed entry's branch, or leaves them empty.
_ghqueue_issue() {
    local cache="$BASH_FUNCTIONS_DIR/ghwatch_cache.json"
    _GHQ_ISSUE="" _GHQ_ISSUE_URL=""
    [ -f "$cache" ] || return 0
    IFS=$'\t' read -r _GHQ_ISSUE _GHQ_ISSUE_URL < <(_gh_jq -r --arg r "$_GHQ_REPO" --arg b "$_GHQ_BRANCH" \
        'first((.tasks // {})[] | select(.repo == $r and .branch == $b)) | ["#\(.number) \(.title)", .url] | @tsv' "$cache")
    return 0
}

_ghqueue_list() {
    local i
    _ghqueue_read "$1" || return 1
    [ "${#_GHQ_ENTRIES[@]}" -gt 0 ] || { echo "📭 The session queue is empty."; return 0; }
    for i in "${!_GHQ_ENTRIES[@]}"; do
        _ghqueue_parse "${_GHQ_ENTRIES[i]}"
        _ghqueue_issue
        printf '%2d. %s  %s%s\n' "$((i + 1))" "$_GHQ_REPO" "$_GHQ_BRANCH" "${_GHQ_ISSUE:+  ($_GHQ_ISSUE)}"
    done
}

# Usage: _ghqueue_show <position> <total>
#   Prints what's needed to check the parsed entry before it's pushed: the
#   issue, the remote, the branch and its commit, whether origin already has
#   it, the folder, the Copilot mode, the start of the prompt and the link.
_ghqueue_show() {
    local f=$_GHQ_FOLDER b=$_GHQ_BRANCH remote head local_sha origin_sha ahead state current i
    local -a lines=()
    printf '\n── %s of %s ' "$1" "$2"; printf '─%.0s' {1..40}; printf '\n'
    _ghqueue_issue
    if [ -n "$_GHQ_ISSUE" ]; then
        printf '%-9s%s\n' "Issue:" "$_GHQ_ISSUE"
        printf '%-9s%s\n' "" "$_GHQ_ISSUE_URL"
    fi
    printf '%-9s%s\n' "Repo:" "$_GHQ_REPO"
    if [ -z "$f" ]; then
        printf '%-9s%s\n' "Branch:" "$b"
        printf '%-9s%s\n' "Folder:" "not recorded; queued by an older version, which already pushed the branch"
    elif [ ! -d "$f" ]; then
        printf '%-9s%s\n' "Branch:" "$b"
        printf '%-9s%s\n' "Folder:" "$f  ⚠️ missing"
    else
        remote=$(git -C "$f" remote get-url origin 2>/dev/null)
        printf '%-9s%s\n' "Remote:" "${remote:-⚠️ no origin}"
        head=$(git -C "$f" log -1 --format='%h %s' "refs/heads/$b" 2>/dev/null)
        if [ -n "$head" ]; then
            printf '%-9s%s  at %s\n' "Branch:" "$b" "$head"
            local_sha=$(git -C "$f" rev-parse -q --verify "refs/heads/$b")
            ahead=$(git -C "$f" rev-list --count "$_GHQ_BASE..refs/heads/$b" 2>/dev/null)
            if origin_sha=$(git -C "$f" ls-remote --heads origin "refs/heads/$b" 2>/dev/null); then
                origin_sha=${origin_sha%%$'\t'*}
                if [ -z "$origin_sha" ]; then
                    state="not on origin yet"
                elif [ "$origin_sha" = "$local_sha" ]; then
                    state="already on origin at the same commit"
                else
                    state="⚠️ on origin at a different commit, so the push may be refused"
                fi
            else
                state="⚠️ couldn't reach origin"
            fi
            printf '%-9s%s commit(s) ahead of %s, %s\n' "" "${ahead:-?}" "${_GHQ_BASE:-the base}" "$state"
        else
            printf '%-9s%s  ⚠️ not found locally\n' "Branch:" "$b"
        fi
        current=$(git -C "$f" branch --show-current 2>/dev/null)
        if [ -n "$current" ] && [ "$current" != "$b" ]; then
            printf '%-9s%s  (checked out there: %s)\n' "Folder:" "$f" "$current"
        else
            printf '%-9s%s\n' "Folder:" "$f"
        fi
    fi
    printf '%-9s%s\n' "Mode:" "${_GHQ_MODE:-interactive}"
    if [ -n "$_GHQ_PROMPT" ]; then
        mapfile -t lines <<< "$_GHQ_PROMPT"
        for ((i = 0; i < ${#lines[@]} && i < 4; i++)); do
            printf '%-9s%s\n' "$([ "$i" -eq 0 ] && echo "Prompt:")" "${lines[i]:0:100}"
        done
        (( ${#lines[@]} > 4 )) && printf '%-9s(%d more lines)\n' "" "$(( ${#lines[@]} - 4 ))"
    fi
    printf '%-9s%s\n' "Link:" "${_GHQ_LINK:0:100}$( (( ${#_GHQ_LINK} > 100 )) && printf '…')"
}

# Pushes the parsed entry's branch from its folder. Entries from older
# versions have no folder; those versions pushed when they built the branch.
_ghqueue_push() {
    [ -n "$_GHQ_FOLDER" ] || return 0
    [ -d "$_GHQ_FOLDER" ] || { echo "ghqueue: folder not found: $_GHQ_FOLDER" >&2; return 1; }
    git -C "$_GHQ_FOLDER" push -u origin "$_GHQ_BRANCH"
}

# Usage: _ghqueue_remove <queue-file> <line>
#   Removes the first line equal to <line>. Later lines, including any
#   ghsession appended meanwhile, are kept.
_ghqueue_remove() {
    local queue=$1 tmp rc=0
    _gh_lock ghqueue 10 || { echo "ghqueue: the queue is locked by another process" >&2; return 1; }
    tmp=$(mktemp) &&
        GHQ_LINE=$2 awk '{ l = $0; sub(/\r$/, "", l) } !done && l == ENVIRON["GHQ_LINE"] { done = 1; next } 1' "$queue" > "$tmp" &&
        mv "$tmp" "$queue" || rc=1
    _gh_unlock ghqueue
    return "$rc"
}

# Marks the task cache issue built as the parsed entry's branch as opened.
_ghqueue_mark_opened() {
    [ -f "$BASH_FUNCTIONS_DIR/ghwatch_cache.json" ] || return 0
    _gh_lock ghwatch 30 || { echo "⚠️  ghwatch is busy; ghtasks will still show this issue as built" >&2; return 0; }
    _ghtasks_update --arg r "$_GHQ_REPO" --arg b "$_GHQ_BRANCH" --arg at "$(date -u +%FT%TZ)" \
        '.tasks = ((.tasks // {}) | map_values(if .repo == $r and .branch == $b then .status = "opened" | .updated = $at else . end))'
    _gh_unlock ghwatch
}

# Usage: _ghqueue_review <queue-file> <only-first>
#   Goes through the queue oldest first, showing each session and asking
#   before it pushes the branch and opens the session.
_ghqueue_review() {
    local queue=$1 only_first=$2 n i line answer question opened=0 kept=0 dropped=0
    _ghqueue_read "$queue" || return 1
    n=${#_GHQ_ENTRIES[@]}
    [ "$n" -gt 0 ] || { echo "📭 The session queue is empty."; return 0; }
    for ((i = 0; i < n; i++)); do
        line=${_GHQ_ENTRIES[i]}
        _ghqueue_parse "$line"
        _ghqueue_show "$((i + 1))" "$n"
        if [ -n "$_GHQ_FOLDER" ]; then
            question="Push $_GHQ_BRANCH to origin and open the session?"
        else
            question="Open the session?"
        fi
        while true; do
            read -r -p "$question [y]es / [n]o, later / [d]rop / [q]uit: " answer || answer=q
            case ${answer,,} in y|yes|n|no|d|drop|q|quit) break ;; esac
            echo "Answer y, n, d or q."
        done
        case ${answer,,} in
            y|yes)
                if _ghqueue_push && echo "🚀 Opening the session" && _gh_open "$_GHQ_LINK"; then
                    _ghqueue_remove "$queue" "$line"
                    _ghqueue_mark_opened
                    opened=$((opened + 1))
                else
                    echo "⚠️  Not opened; it stays in the queue." >&2
                    kept=$((kept + 1))
                fi ;;
            n|no)
                kept=$((kept + 1)) ;;
            d|drop)
                _ghqueue_remove "$queue" "$line" &&
                    echo "🗑️  Dropped from the queue. The local branch $_GHQ_BRANCH is untouched."
                dropped=$((dropped + 1)) ;;
            q|quit)
                kept=$((kept + n - i))
                break ;;
        esac
        if [ "$only_first" = 1 ]; then
            kept=$((kept + n - i - 1))
            break
        fi
    done
    echo
    echo "📋 $opened opened, $dropped dropped, $kept still queued"
}
