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
#   ghqueue    A picker over the queue: choose a session to see its details,
#              then push its branch and open it, drop it, or go back.
#   ghtasks    Lists the task cache.
#   ghcopilot  Copilot app commands. ghcopilot open opens the branch you're
#              on in a session, once it's on GitHub.
#
# Files in $BASH_FUNCTIONS_DIR, all gitignored:
#   ghwatch.json         repos to watch (start from ghwatch.example.json)
#   ghwatch_cache.json   open issues assigned to you and what was done with each
#   ghsession_queue.json sessions waiting for review, oldest first
#
# Needs gh (signed in), jq, and repos/worktree from fn_git.sh.
# Guide: docs/github-issue-pipeline.md (details: docs/github-issue-pipeline-reference.md)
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

# Usage: _gh_json_update <file> <empty-value> <jq args...>
#   Applies a jq filter to <file> in place, starting from <empty-value> when
#   the file is missing or empty. The file is read on stdin so callers can end
#   with --args, and it's only replaced once jq has succeeded.
_gh_json_update() {
    local file=$1 empty=$2 tmp
    shift 2
    [ -s "$file" ] || printf '%s\n' "$empty" > "$file"
    tmp=$(mktemp) || return 1
    if _gh_jq "$@" < "$file" > "$tmp"; then
        mv "$tmp" "$file"
    else
        rm -f "$tmp"
        return 1
    fi
}

# Usage: _gh_json_check <file> <jq test> <what it should hold> <name> <what starting over does>
#   Fails, saying where, when <file> exists but isn't JSON that passes <jq
#   test>, which is usually a hand edit gone wrong.
_gh_json_check() {
    local file=$1 err
    [ -s "$file" ] || return 0
    err=$(_gh_jq -e "$2" "$file" 2>&1 >/dev/null) && return 0
    err=${err//$'\r'/}
    echo "❌ The $4 isn't valid: $file" >&2
    echo "   ${err:-It holds JSON, but not $3.}" >&2
    echo "   Fix it by hand (a comma left before a closing } or ] is the usual cause), or delete it to start over." >&2
    echo "   $5" >&2
    return 1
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

# Usage: _gh_origin_repo <caller>
#   Sets _GH_REPO to the owner/name of the current repo's origin on GitHub.
#   Fails, with a message starting "<caller>:", when there's no origin or it
#   isn't a GitHub repo.
_gh_origin_repo() {
    local url
    _GH_REPO=""
    url=$(git remote get-url origin 2>/dev/null) || { echo "$1: this repo has no remote called origin" >&2; return 1; }
    _GH_REPO=$(sed -E 's#/?$##; s#\.git$##; s#.*github\.com[:/]##' <<< "$url")
    [[ $_GH_REPO =~ ^[^/]+/[^/]+$ ]] || { echo "$1: origin is not a GitHub repo: $url" >&2; _GH_REPO=""; return 1; }
}

# Usage: _ghsession_link <owner/repo> <branch> <mode> [prompt]
#   Prints the Copilot app link that opens a session on <branch>.
_ghsession_link() {
    local link="ghapp://session/new?repo=$(urlencode "$1")&branch=$(urlencode "$2")&mode=$3"
    [[ -n ${4:-} ]] && link+="&prompt=$(urlencode "$4")"
    printf '%s\n' "$link"
}

# Usage: ghsession <project> <base-branch> <new-branch> [prompt] [mode]
#   1. finds the checkout (see above) and changes to it; stops if there is
#      none or it has uncommitted changes
#   2. stops if <new-branch> already exists, locally or on origin
#   3. worktree layout: pulls <base-branch>, runs worktree add <new-branch>
#      --nested and changes into the new worktree
#      single layout:   git switch <base-branch>, pull, git switch -c <new-branch>
#   4. adds the session to the queue; nothing is pushed until it's confirmed
#      in ghqueue
#   mode: interactive (default), plan or autopilot
#   Queue file: $GHSESSION_QUEUE, default $BASH_FUNCTIONS_DIR/ghsession_queue.json
ghsession() {
    local usage="usage: ghsession <project> <base-branch> <new-branch> [prompt] [mode]"
    [[ $# -ge 3 ]] || { echo "$usage" >&2; return 1; }
    local project=${1%/} base=$2 tip=$3 prompt=${4:-} mode=${5:-interactive}
    local queue repo link rc layout=""
    queue=$(_ghqueue_path)

    case $mode in interactive|plan|autopilot) ;; *) echo "ghsession: mode must be interactive, plan or autopilot" >&2; return 1 ;; esac
    git check-ref-format --branch "$tip" >/dev/null 2>&1 || { echo "ghsession: invalid branch name: $tip" >&2; return 1; }
    # A queue that can't be written to would strand the branch after it's built.
    _ghqueue_check "$queue" || return 1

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

    _gh_origin_repo ghsession || return 1
    repo=$_GH_REPO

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

    # 4. Queue the session for review, with the branch's folder for ghqueue
    #    to push from. The lock keeps ghqueue from rewriting the queue while
    #    this adds to it. The prompt and link go through the environment:
    #    they can be long and span lines.
    link=$(_ghsession_link "$repo" "$tip" "$mode" "$prompt")
    _gh_lock ghqueue 10 || {
        echo "ghsession: the queue is locked, so $tip was built but not queued. Push it and open this link yourself: $link" >&2
        return 1
    }
    _ghqueue_migrate "$queue" &&
        GHQ_PROMPT=$prompt GHQ_LINK=$link _gh_json_update "$queue" '[]' \
            --arg repo "$repo" --arg branch "$tip" --arg base "$base" --arg folder "$PWD" \
            --arg mode "$mode" --arg at "$(date -u +%FT%TZ)" \
            '. + [{repo: $repo, branch: $branch, base: $base, folder: $folder, mode: $mode,
                   prompt: env.GHQ_PROMPT, link: env.GHQ_LINK, queued: $at}]'
    rc=$?
    _gh_unlock ghqueue
    [ "$rc" -eq 0 ] || {
        echo "ghsession: $tip was built, but it couldn't be added to $queue. Push it and open this link yourself: $link" >&2
        return 1
    }
    echo "🧾 Queued for review. Run ghqueue to push $tip and open the session."
}

# ---------------------------------------------------------------------------
# Copilot app
# ---------------------------------------------------------------------------

# Usage: ghcopilot <command>
#   open [--local]  open the branch you're on in a Copilot app session
#   help   show the help; so does no command, -h or --help
ghcopilot() {
    case ${1:-} in
        open) shift; _ghcopilot_open "$@" ;;
        help|-h|--help) _ghcopilot_help ;;
        "") _ghcopilot_help; return 1 ;;
        *)
            echo "ghcopilot: unknown command: $1" >&2
            echo
            _ghcopilot_help
            return 1 ;;
    esac
}

# The help for ghcopilot and all of its commands. Add a line here for each
# new command.
_ghcopilot_help() {
    cat <<'EOF'
Usage: ghcopilot <command>

Commands:
  open [--local]
         Open the branch you're on in a Copilot app session. The branch must
         be on GitHub. It shows the repo and branch, with links, first.
         --local skips all of that and just opens the session link, without
         contacting GitHub.
  help   Show this help
EOF
}

# Usage: _ghcopilot_open [--local]
#   Opens the current folder's branch in a Copilot app session, in
#   interactive mode. Fails, and opens nothing, unless the branch is on
#   GitHub. The session works from GitHub's copy, so it warns when that
#   differs from the local branch or there are uncommitted changes.
#   --local only builds the link and opens it. The repo and branch names
#   come from local git config, so the remote isn't contacted at all.
_ghcopilot_open() {
    local local_only=0 branch local_sha origin_sha="" sha ref heads rc n part web_branch=""
    local -a parts=()
    while [ "$#" -gt 0 ]; do
        case $1 in
            --local) local_only=1 ;;
            *) echo "usage: ghcopilot open [--local]" >&2; return 1 ;;
        esac
        shift
    done
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "ghcopilot: $PWD is not inside a git repo" >&2; return 1; }
    branch=$(git branch --show-current)
    [ -n "$branch" ] || { echo "ghcopilot: not on a branch (detached HEAD). Switch to one first." >&2; return 1; }
    _gh_origin_repo ghcopilot || return 1

    if [ "$local_only" = 1 ]; then
        echo "🚀 Opening $_GH_REPO $branch in a Copilot session"
        _gh_open "$(_ghsession_link "$_GH_REPO" "$branch" interactive)"
        return
    fi

    heads=$(git ls-remote --heads origin "refs/heads/$branch"); rc=$?
    [ "$rc" -eq 0 ] || { echo "ghcopilot: couldn't reach origin to check $branch" >&2; return 1; }
    # ls-remote matches the end of a ref name, so look for this exact one.
    while IFS=$'\t' read -r sha ref; do
        [ "$ref" = "refs/heads/$branch" ] && origin_sha=$sha
    done <<< "$heads"
    [ -n "$origin_sha" ] || { echo "ghcopilot: $branch isn't on GitHub yet. Push it first: git push -u origin $branch" >&2; return 1; }

    # Each part of the branch name is encoded for the GitHub link, so a name
    # with # or % in it still points at the branch.
    IFS=/ read -ra parts <<< "$branch"
    for part in "${parts[@]}"; do web_branch+="/$(urlencode "$part")"; done

    local_sha=$(git rev-parse HEAD)
    printf '%-9s%s\n' "Repo:" "$_GH_REPO"
    printf '%-9s%s\n' "" "https://github.com/$_GH_REPO"
    printf '%-9s%s  at %s\n' "Branch:" "$branch" "$(git log -1 --format='%h %s')"
    printf '%-9s%s\n' "" "https://github.com/$_GH_REPO/tree${web_branch}"
    if [ "$origin_sha" = "$local_sha" ]; then
        printf '%-9s%s\n' "GitHub:" "same commit as here"
    elif git merge-base --is-ancestor "$origin_sha" HEAD 2>/dev/null; then
        n=$(git rev-list --count "$origin_sha..HEAD")
        printf '%-9s%s\n' "GitHub:" "⚠️ $n commit(s) here aren't on GitHub yet, so the session won't have them"
    elif git merge-base --is-ancestor HEAD "$origin_sha" 2>/dev/null; then
        n=$(git rev-list --count "HEAD..$origin_sha")
        printf '%-9s%s\n' "GitHub:" "⚠️ has $n newer commit(s) than here. The session starts from GitHub's copy."
    else
        printf '%-9s%s\n' "GitHub:" "⚠️ at ${origin_sha:0:7}, not ${local_sha:0:7}. The session uses GitHub's copy."
    fi
    if [ -n "$(git status --porcelain)" ]; then
        printf '%-9s%s\n' "Folder:" "$PWD  ⚠️ has uncommitted changes, which the session won't have"
    else
        printf '%-9s%s\n' "Folder:" "$PWD"
    fi
    printf '%-9s%s\n' "Mode:" "interactive"

    echo "🚀 Opening the session"
    _gh_open "$(_ghsession_link "$_GH_REPO" "$branch" interactive)"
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
#   Applies a jq filter to the task cache in place.
_ghtasks_update() { _gh_json_update "$BASH_FUNCTIONS_DIR/ghwatch_cache.json" '{"tasks":{}}' "$@"; }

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
#   Fails, saying where, when the task cache isn't valid. Without this every
#   read of it prints a jq parse error, ghwatch treats every issue as new, and
#   no write can save anything.
_ghtasks_check() {
    _gh_json_check "$BASH_FUNCTIONS_DIR/ghwatch_cache.json" 'type == "object"' "an object" "task cache" \
        "Starting over treats every issue assigned to you as new, so ones already built fail with \"already exists\"."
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
    local login repo issues src num issue key status rc err
    local built=0 failed=0 unreachable=0 keys=()
    local -A st

    [ -f "$cfg" ] || { echo "ghwatch: $cfg not found. Copy ghwatch.example.json there and list your repos." >&2; return 1; }
    _gh_jq -e 'type == "array"' "$cfg" >/dev/null 2>&1 || { echo "ghwatch: $cfg must be a JSON array of {\"repo\": \"owner/name\", ...}" >&2; return 1; }
    _ghtasks_check || return 1
    _ghqueue_check "$(_ghqueue_path)" || return 1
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

        keys=()
        while IFS=$'\t' read -r -u 8 num issue; do
            key="$repo#$num"
            keys+=("$key")
            status=${st[$key]:-}

            # Every assigned issue gets built once. "seen" comes from older
            # versions, which only noted the issues already assigned when a
            # repo was first checked.
            [[ -z $status || $status == seen || ( $status == failed && $retry == 1 ) ]] || continue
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
        # Only open issues assigned to you are active; drop the rest.
        _ghtasks_update --arg repo "$repo" \
            '.tasks = ((.tasks // {}) | with_entries(select(.value.repo != $repo or (.key as $k | any($ARGS.positional[]; . == $k)))))' \
            --args "${keys[@]}"
    done 7< <(_gh_jq -r '.[].repo // empty' "$cfg")

    echo "✅ ghwatch: $built built, $failed failed"
    [ "$unreachable" -gt 0 ] && echo "⚠️  $unreachable repo(s) could not be checked" >&2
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

Every open issue assigned to you gets a branch once, including issues assigned
before you started watching the repo. Run --dry-run first to see which.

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
# pushed, kept oldest first in ghsession_queue.json:
#   [{"repo": "owner/name", "branch": "fix/12-...", "base": "main",
#     "folder": "/c/Users/you/repos/widget/fix/12-...", "mode": "interactive",
#     "prompt": "...", "link": "ghapp://session/new?...", "queued": "2026-...Z"}]
# folder is where ghqueue pushes the branch from, and link is what it opens.
# Sessions moved over from the first version's text queue have no folder:
# that version pushed the branch when it built it.
# ---------------------------------------------------------------------------

_ghqueue_path() { printf '%s' "${GHSESSION_QUEUE:-$BASH_FUNCTIONS_DIR/ghsession_queue.json}"; }

# Usage: _ghqueue_check <queue>
_ghqueue_check() {
    _gh_json_check "$1" 'type == "array" and all(.[]; type == "object")' "a list of sessions" "session queue" \
        "Starting over empties the queue. The branches stay on your machine."
}

# Usage: ghqueue [list]
#   With no argument, opens a picker over the queued sessions, oldest first.
#   Choosing one shows its details: the issue, the branch and its commit,
#   whether origin has it, the folder, the mode and the prompt. Then:
#     y          push the branch from its folder and open the session
#     d          drop it from the queue (the local branch stays)
#     Backspace  go back to the list (b works too)
#     q          quit
#   list  prints the queue instead.
ghqueue() {
    local queue rc
    queue=$(_ghqueue_path)
    # The issue details shown here come from the task cache.
    _ghtasks_check || return 1
    _ghqueue_check "$queue" || return 1
    case ${1:-pick} in
        pick)
            _ghqueue_pick "$queue"; rc=$?
            # A no-op unless the picker was interrupted.
            _repos_pick_cleanup
            return "$rc" ;;
        list|ls) _ghqueue_list "$queue" ;;
        next|all)
            echo "ghqueue: '$1' was replaced by the picker; run ghqueue on its own" >&2
            return 1 ;;
        *)
            echo "usage: ghqueue [list]" >&2
            return 1 ;;
    esac
}

# Reverses urlencode, which encodes every special byte as %XX.
_gh_urldecode() { printf '%b' "${1//%/\\x}"; }

# Usage: _ghqueue_migrate <queue>
#   Earlier versions kept the queue as lines of text in ghsession_queue.txt:
#   the link, then the folder and the base, separated by tabs (just the link
#   in the first version). This moves those sessions in front of the JSON
#   queue's, oldest first, then deletes the text file. Call it with the
#   ghqueue lock held.
_ghqueue_migrate() {
    local queue=$1 old="$BASH_FUNCTIONS_DIR/ghsession_queue.txt" tmp n=0
    local link folder base kv repo branch mode prompt
    local -a parts=()
    [ -f "$old" ] || return 0
    tmp=$(mktemp) || return 1
    while IFS=$'\t' read -r link folder base || [ -n "$link" ]; do
        link=${link%$'\r'} folder=${folder%$'\r'} base=${base%$'\r'}
        [[ $link == ghapp://* ]] || continue
        repo="" branch="" mode="" prompt=""
        IFS='&' read -ra parts <<< "${link#*\?}"
        for kv in "${parts[@]}"; do
            case ${kv%%=*} in
                repo)   repo=$(_gh_urldecode "${kv#*=}") ;;
                branch) branch=$(_gh_urldecode "${kv#*=}") ;;
                mode)   mode=$(_gh_urldecode "${kv#*=}") ;;
                prompt) prompt=$(_gh_urldecode "${kv#*=}") ;;
            esac
        done
        GHQ_PROMPT=$prompt GHQ_LINK=$link _gh_jq -n -c --arg repo "$repo" --arg branch "$branch" \
            --arg base "$base" --arg folder "$folder" --arg mode "${mode:-interactive}" \
            '{repo: $repo, branch: $branch, base: $base, folder: $folder, mode: $mode,
              prompt: env.GHQ_PROMPT, link: env.GHQ_LINK, queued: ""}' >> "$tmp" || { rm -f "$tmp"; return 1; }
        n=$((n + 1))
    done < "$old"
    if [ "$n" -gt 0 ]; then
        _gh_json_update "$queue" '[]' --slurpfile old "$tmp" '$old + .' || { rm -f "$tmp"; return 1; }
        echo "🧾 Moved $n queued session(s) from ghsession_queue.txt to $(basename "$queue")" >&2
    fi
    rm -f "$tmp" "$old"
}

# Usage: _ghqueue_load <queue>
#   Reads the queue, oldest first, into the _GHQ_L_* arrays, with each
#   session's issue looked up in the task cache. Sessions left in an earlier
#   version's text queue are moved over first.
_ghqueue_load() {
    local queue=$1 cache="$BASH_FUNCTIONS_DIR/ghwatch_cache.json" rc
    local repo branch base folder mode queued issue url
    local -a tasks=(--argjson c '[{}]')
    _GHQ_L_REPO=() _GHQ_L_BRANCH=() _GHQ_L_BASE=() _GHQ_L_FOLDER=()
    _GHQ_L_MODE=() _GHQ_L_QUEUED=() _GHQ_L_ISSUE=() _GHQ_L_URL=()
    if [ -f "$BASH_FUNCTIONS_DIR/ghsession_queue.txt" ]; then
        _gh_lock ghqueue 10 || { echo "ghqueue: the queue is locked by another process" >&2; return 1; }
        _ghqueue_migrate "$queue"; rc=$?
        _gh_unlock ghqueue
        [ "$rc" -eq 0 ] || return 1
    fi
    [ -s "$queue" ] || return 0
    [ -s "$cache" ] && tasks=(--slurpfile c "$cache")
    # One line per session, fields split by the unit separator (\x1f): unlike
    # a tab, it doesn't merge empty fields when read splits the line.
    while IFS=$'\x1f' read -r repo branch base folder mode queued issue url; do
        _GHQ_L_REPO+=("$repo") _GHQ_L_BRANCH+=("$branch") _GHQ_L_BASE+=("$base")
        _GHQ_L_FOLDER+=("$folder") _GHQ_L_MODE+=("$mode") _GHQ_L_QUEUED+=("$queued")
        _GHQ_L_ISSUE+=("$issue") _GHQ_L_URL+=("$url")
    done < <(_gh_jq -r "${tasks[@]}" '.[] | . as $e
        | (first(($c[0].tasks // {})[] | select(.repo == $e.repo and .branch == $e.branch)) // {}) as $t
        | [.repo, .branch, .base, .folder, .mode, .queued,
           (if $t.number then "#\($t.number) \($t.title)" else "" end), $t.url]
        | map(. // "" | tostring | gsub("[\r\n\u001f]"; " ")) | join("\u001f")' "$queue")
}

# Usage: _ghqueue_select <index> <queue>
#   Sets the _GHQ_* details of loaded session <index>, reading its prompt and
#   link from the queue. Fails if the session has left the queue since.
_ghqueue_select() {
    local i=$1
    _GHQ_REPO=${_GHQ_L_REPO[i]} _GHQ_BRANCH=${_GHQ_L_BRANCH[i]} _GHQ_BASE=${_GHQ_L_BASE[i]}
    _GHQ_FOLDER=${_GHQ_L_FOLDER[i]} _GHQ_MODE=${_GHQ_L_MODE[i]} _GHQ_QUEUED=${_GHQ_L_QUEUED[i]}
    _GHQ_ISSUE=${_GHQ_L_ISSUE[i]} _GHQ_ISSUE_URL=${_GHQ_L_URL[i]}
    _GHQ_LINK="" _GHQ_PROMPT=""
    # The link is one line; the prompt is everything after it.
    {
        IFS= read -r _GHQ_LINK
        _GHQ_PROMPT=$(cat)
    } < <(_gh_jq -r --arg r "$_GHQ_REPO" --arg b "$_GHQ_BRANCH" \
        'first(.[] | select(.repo == $r and .branch == $b)) | (.link // ""), (.prompt // "")' "$2")
    [ -n "$_GHQ_LINK" ]
}

_ghqueue_list() {
    local i
    _ghqueue_load "$1" || return 1
    [ "${#_GHQ_L_REPO[@]}" -gt 0 ] || { echo "📭 The session queue is empty."; return 0; }
    for i in "${!_GHQ_L_REPO[@]}"; do
        printf '%2d. %s  %s%s\n' "$((i + 1))" "${_GHQ_L_REPO[i]}" "${_GHQ_L_BRANCH[i]}" \
            "${_GHQ_L_ISSUE[i]:+  (${_GHQ_L_ISSUE[i]})}"
    done
}

# Usage: _ghqueue_pick <queue>
#   The list, then the chosen session's details and what to do with it, then
#   back to the list, until the queue is empty or you quit.
_ghqueue_pick() {
    local queue=$1 n i rc text want="" question tui=0 opened=0 dropped=0 shown=0
    _repos_tui_capable && tui=1
    _TERM_COLS=$(_repos_term_cols)
    _PICK_PENDING=""
    while true; do
        _ghqueue_load "$queue" || return 1
        n=${#_GHQ_L_REPO[@]}
        [ "$n" -gt 0 ] || { echo "📭 The session queue is empty."; break; }
        shown=1

        _rl_reset
        _rl_blank
        _rl_line "🧾 Sessions waiting for review, oldest first"
        for ((i = 0; i < n; i++)); do
            printf -v text '%2d. %s  %s%s' "$((i + 1))" "${_GHQ_L_REPO[i]}" "${_GHQ_L_BRANCH[i]}" \
                "${_GHQ_L_ISSUE[i]:+  (${_GHQ_L_ISSUE[i]})}"
            _PICK_PATHS[i]="${_GHQ_L_REPO[i]} ${_GHQ_L_BRANCH[i]}"
            _rl_item "$i" "$text"
        done
        # Coming back from a session's details keeps it highlighted.
        _PICK_WANT=$want want=""
        _PICK_PROMPT='↑↓ move · Enter or a number for details · q quit  '
        _repos_pick; rc=$?
        _PICK_PROMPT=""
        # The details screen reads its own keys, so the terminal goes back to
        # normal first. In repos, p pins an entry; here it just picks it.
        _repos_pick_cleanup
        _PICK_RAW_ON=0 _PICK_STTY=""
        [ "$rc" -eq 0 ] && [ "$_PICK_INDEX" -ge 0 ] || break

        if ! _ghqueue_select "$_PICK_INDEX" "$queue"; then
            echo "⚠️  That session has just left the queue." >&2
            continue
        fi
        _ghqueue_show "$((_PICK_INDEX + 1))" "$n"
        if [ -n "$_GHQ_FOLDER" ]; then
            question="Push $_GHQ_BRANCH to origin and open the session?"
        else
            question="Open the session?"
        fi
        printf '%s [y]es · [d]rop · [b]ack (Backspace) · [q]uit: ' "$question"
        while _ghqueue_key "$tui"; [ -z "$_GHQ_KEY" ]; do
            [ "$tui" = 1 ] || printf 'Answer y, d, b or q: '
        done
        if [ "$tui" = 1 ]; then
            case $_GHQ_KEY in y) echo "yes" ;; d) echo "drop" ;; b) echo "back" ;; q) echo "quit" ;; esac
        fi

        case $_GHQ_KEY in
            y)
                if _ghqueue_push && echo "🚀 Opening the session" && _gh_open "$_GHQ_LINK"; then
                    _ghqueue_remove "$queue"
                    _ghqueue_mark_opened
                    opened=$((opened + 1))
                else
                    echo "⚠️  Not opened; it stays in the queue." >&2
                    want="$_GHQ_REPO $_GHQ_BRANCH"
                fi ;;
            d)
                if _ghqueue_remove "$queue"; then
                    echo "🗑️  Dropped from the queue. The local branch $_GHQ_BRANCH is untouched."
                    dropped=$((dropped + 1))
                fi ;;
            b) want="$_GHQ_REPO $_GHQ_BRANCH" ;;
            q) break ;;
        esac
    done
    [ "$shown" = 1 ] || return 0
    echo
    echo "📋 $opened opened, $dropped dropped, $n still queued"
}

# Usage: _ghqueue_key <tui>
#   Reads one answer on the details screen into _GHQ_KEY: y, d, b (back), q,
#   or "" for anything else. In a terminal (<tui> is 1) a single keypress
#   answers, and Backspace or Escape mean back. Otherwise it reads a line.
_ghqueue_key() {
    local c="" seq="" ch
    if [ "$1" = 1 ]; then
        IFS= read -rsn1 -d '' c || c=q
        if [ "$c" = $'\e' ]; then
            # Arrows and other keys send Escape followed by more bytes; only
            # Escape on its own means back.
            while IFS= read -rsn1 -t 0.05 ch; do
                seq+=$ch
                [[ $ch == [A-Za-z~] ]] && break
            done
            [ -z "$seq" ] && c=b || c=""
        fi
    else
        IFS= read -r c || c=q
        c=${c%$'\r'}
        c=${c:0:1}
    fi
    case $c in
        y|Y) _GHQ_KEY=y ;;
        d|D) _GHQ_KEY=d ;;
        b|B|n|N|$'\177'|$'\b') _GHQ_KEY=b ;;
        q|Q|$'\004') _GHQ_KEY=q ;;
        *) _GHQ_KEY="" ;;
    esac
}

# Usage: _ghqueue_show <position> <total>
#   Prints what's needed to check the selected session before it's pushed:
#   the issue, the remote, the branch and its commit, whether origin already
#   has it, the folder, the Copilot mode, the start of the prompt and the link.
_ghqueue_show() {
    local f=$_GHQ_FOLDER b=$_GHQ_BRANCH remote head local_sha origin_sha ahead state current i
    local -a lines=()
    printf '\n── %s of %s ' "$1" "$2"; printf '─%.0s' {1..40}; printf '\n'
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
    # Shown in local time where date can convert it (GNU date, as in Git Bash).
    [ -n "$_GHQ_QUEUED" ] && printf '%-9s%s\n' "Queued:" \
        "$(date -d "$_GHQ_QUEUED" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '%s' "$_GHQ_QUEUED")"
    if [ -n "$_GHQ_PROMPT" ]; then
        mapfile -t lines <<< "$_GHQ_PROMPT"
        for ((i = 0; i < ${#lines[@]} && i < 4; i++)); do
            printf '%-9s%s\n' "$([ "$i" -eq 0 ] && echo "Prompt:")" "${lines[i]:0:100}"
        done
        if (( ${#lines[@]} == 5 )); then
            printf '%-9s(1 more line)\n' ""
        elif (( ${#lines[@]} > 5 )); then
            printf '%-9s(%d more lines)\n' "" "$(( ${#lines[@]} - 4 ))"
        fi
    fi
    printf '%-9s%s\n' "Link:" "${_GHQ_LINK:0:100}$( (( ${#_GHQ_LINK} > 100 )) && printf '…')"
}

# Pushes the selected session's branch from its folder. Sessions from the
# first version have no folder; it pushed when it built the branch.
_ghqueue_push() {
    [ -n "$_GHQ_FOLDER" ] || return 0
    [ -d "$_GHQ_FOLDER" ] || { echo "ghqueue: folder not found: $_GHQ_FOLDER" >&2; return 1; }
    git -C "$_GHQ_FOLDER" push -u origin "$_GHQ_BRANCH"
}

# Usage: _ghqueue_remove <queue>
#   Removes the selected session. Sessions ghsession added meanwhile stay.
_ghqueue_remove() {
    local rc
    _gh_lock ghqueue 10 || { echo "ghqueue: the queue is locked by another process" >&2; return 1; }
    _gh_json_update "$1" '[]' --arg r "$_GHQ_REPO" --arg b "$_GHQ_BRANCH" \
        'map(select(.repo != $r or .branch != $b))'
    rc=$?
    _gh_unlock ghqueue
    return "$rc"
}

# Marks the task cache issue built as the selected session's branch as opened.
_ghqueue_mark_opened() {
    [ -f "$BASH_FUNCTIONS_DIR/ghwatch_cache.json" ] || return 0
    _gh_lock ghwatch 30 || { echo "⚠️  ghwatch is busy; ghtasks will still show this issue as built" >&2; return 0; }
    _ghtasks_update --arg r "$_GHQ_REPO" --arg b "$_GHQ_BRANCH" --arg at "$(date -u +%FT%TZ)" \
        '.tasks = ((.tasks // {}) | map_values(if .repo == $r and .branch == $b then .status = "opened" | .updated = $at else . end))'
    _gh_unlock ghwatch
}
