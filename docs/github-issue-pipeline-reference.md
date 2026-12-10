# GitHub issue pipeline: reference

The full detail on how the pipeline in `fn_ai.sh` works. To install it and get going, start with the [guide](github-issue-pipeline.md).

The pipeline turns GitHub issues assigned to you into Copilot app sessions. Each issue gets its own local branch and a place in a queue. You pick sessions from the queue like a to-do list, and nothing is pushed until you say yes to it there.

```mermaid
flowchart LR
    A[Issue assigned to you] --> B[ghwatch notices it]
    B --> C[Label sets the branch name<br/>Issue text becomes the prompt]
    C --> D[ghsession builds the branch locally]
    D --> E[(Queued for review)]
    E --> F[Pick a session in ghqueue<br/>to see its details]
    F -->|yes| G[Push the branch<br/>and open it in Copilot]
    F -->|back / drop| E
```

## How it works

1. **Watch.** `ghwatch` checks each repo in `ghwatch.json` for open issues assigned to you. Pull requests are skipped.
2. **Check for new issues.** Each issue is looked up in the task cache (`ghwatch_cache.json`). Any issue that hasn't been built yet is new, including ones assigned before you started watching the repo. Issues already built, opened or failed are skipped.
3. **Plan.** The issue's label picks the branch name (see the table below). The issue's title, link and body become the Copilot prompt. Bodies longer than 1500 characters are cut, and the link stays in the prompt so the full text is always reachable.
4. **Build.** `ghsession` finds the repo's checkout and creates the branch in one of two ways, depending on how the repo is laid out (see [Checkout layouts](#checkout-layouts)):
   - **Worktree:** `git pull` → `worktree add <branch> --nested` → move into the new worktree
   - **Single:** `git switch <base>` → `git pull` → `git switch -c <branch>`

   It stops if the checkout has uncommitted changes, or the branch already exists locally or on GitHub.
5. **Record.** The cache marks the issue as built, or failed with the error. Issues that are closed or unassigned are removed from the cache.
6. **Queue.** The session is added to the end of `ghsession_queue.json`, with the branch's folder, base, mode, prompt and link. Nothing has been pushed yet.
7. **Review.** `ghqueue` opens a picker over the queue, oldest first. Choosing a session shows its details, then asks before pushing the branch and opening the session (see [Reviewing the queue](#reviewing-the-queue)).

| Label | Branch |
|---|---|
| `bug`, `defect`, `regression` | `fix/<number>-<title>` |
| `enhancement`, `feature`, `feature request` | `feat/<number>-<title>` |
| `documentation`, `docs` | `docs/<number>-<title>` |
| `chore`, `refactor`, `maintenance` | `chore/<number>-<title>` |
| anything else | `task/<number>-<title>` |

Set `"branch_number": false` on a repo in `ghwatch.json` to leave the number out: `fix/<title>`. The second entry in `ghwatch.example.json` shows this. If the title has no letters or digits to use, the number is kept so the branch still has a name.

The first matching row wins, so an issue labelled both `bug` and `enhancement` becomes `fix/`.

## Commands

| Command | What it does |
|---|---|
| `ghwatch [--watch [seconds]] [--retry] [--dry-run]` | Checks for new assigned issues and builds a local branch for each one |
| `ghissue <owner/repo> <number>` | Builds one issue by hand, then leaves you in the new branch's folder |
| `ghsession <project> <base> <branch> [prompt] [mode]` | Builds a local branch and queues its session, without needing an issue |
| `ghtasks` | Lists the cached issues with their branch and status: built (local, queued), opened (pushed and opened) or failed (with the error) |
| `ghqueue [list]` | Opens a picker over the queue to review sessions one at a time, or just prints it with `list` |
| `ghcopilot open` | Opens the branch you're on in a Copilot session, without the queue. It fails unless the branch is on GitHub, and first shows the repo and branch with links, warning if GitHub's copy differs from yours or you have uncommitted changes. With `--local` it doesn't contact GitHub at all: it builds the session link from the branch name and origin's URL, and opens it. `ghcopilot` on its own lists its commands |

## Configuration

Installing is covered in the [guide](github-issue-pipeline.md#install). Each repo in `ghwatch.json` can set these fields, and each repo's checkout needs to be registered with `repos` (see [Checkout layouts](#checkout-layouts)):

| Field | Meaning | Default |
|---|---|---|
| `repo` | `owner/name` on GitHub | required |
| `project` | The checkout's folder name, or a longer path ending such as `repos/widget` | the repo's name |
| `base` | The branch new work starts from | `main` |
| `mode` | Copilot mode: `interactive`, `plan` or `autopilot` | `interactive` |
| `branch_number` | Put the issue number in branch names | `true` |

Every open issue assigned to you gets a branch, including issues that were assigned before you added the repo. If a repo has a lot of them, the dry run shows each branch it would make.

## Checkout layouts

`ghsession` works out the layout from the folders registered with `repos` (`repos.json` and `worktrees.json`):

| Layout | Registered folder | Where new branches go | Set up with |
|---|---|---|---|
| Worktree | ends in `<project>/<base>`, e.g. `~/repos/widget/main` | a new worktree beside it, e.g. `~/repos/widget/fix/login-crash` | `worktree clone <url>`, which names the folder after the default branch |
| Single | ends in `<project>`, e.g. `~/repos/widget` | the same folder, switched with `git switch -c` | `gclone <url>`, or `repoadd` on an existing clone |

The worktree layout is checked first. Folders are matched on whole names at the end of the path, so `widget` doesn't match `old-widget`. If more than one registered folder matches, for example `~/widget` and `~/repos/widget`, the build stops and lists them. Set `project` to a longer ending such as `repos/widget` to pick one.

With the single layout, every build switches that folder to the new branch, and it stays there afterwards. The next build switches it back to `base` first, so it fails while you have uncommitted work in that folder. Use the worktree layout if you also work in the repo yourself.

## Reviewing the queue

`ghqueue` opens a picker over the sessions waiting for review, oldest first:

```
🧾 Sessions waiting for review, oldest first
 1. your-user/widget  fix/12-login-crashes-on-safari  (#12 Login crashes on Safari)
 2. your-user/widget  feat/14-dark-mode  (#14 Dark mode)
↑↓ move · Enter or a number for details · q quit
```

Move with the arrow keys, or type a session's number, and press Enter to see its details:

```
── 1 of 2 ────────────────────────────────────────
Issue:   #12 Login crashes on Safari
         https://github.com/your-user/widget/issues/12
Repo:    your-user/widget
Remote:  https://github.com/your-user/widget.git
Branch:  fix/12-login-crashes-on-safari  at 1a2b3c4 Merge pull request #11
         0 commit(s) ahead of main, not on origin yet
Folder:  /c/Users/you/repos/widget/fix/12-login-crashes-on-safari
Mode:    interactive
Queued:  2026-12-05 14:31
Prompt:  Fix the bug described in GitHub issue #12 in your-user/widget: Login crashes on Safari
         https://github.com/your-user/widget/issues/12
         (6 more lines)
Link:    ghapp://session/new?repo=your-user%2Fwidget&branch=fix%2F12-login-crashes-on-safari&mode=…
Push fix/12-login-crashes-on-safari to origin and open the session? [y]es · [d]rop · [b]ack (Backspace) · [q]uit:
```

| Answer | What happens |
|---|---|
| `y` | Pushes the branch from its folder (`git push -u origin <branch>`), then opens the session and removes it from the queue. If the push or the open fails, it stays queued. |
| `d` | Removes it from the queue. The local branch stays. |
| Backspace, `b` or Escape | Goes back to the list, with the same session still highlighted. It stays queued. |
| `q` | Stops; everything left stays queued. |

After `y` or `d` you're back at the list, until the queue is empty or you quit. A key answers straight away, without Enter. In a terminal that can't show the picker, or with `REPOS_TUI=0`, you type the session's number and your answer, each followed by Enter, and `b` goes back.

Warnings appear in the details when something looks wrong: the folder or branch is missing, origin already has the branch at a different commit, or origin can't be reached.

## Running it

- `ghwatch --watch` checks every 5 minutes until you press Ctrl-C. For every 2 minutes, use `ghwatch --watch 120`. Leave it running in a spare terminal tab.
- Sessions are never pushed or opened automatically. Work through them with `ghqueue` when you're ready.
- `ghwatch` returns non-zero when a build fails or a repo can't be checked.

Opening a session only hands its link to the operating system (`Start-Process` on Windows, `xdg-open` or `open` elsewhere). On Linux, an app installed as an AppImage needs a one-time setup before `xdg-open` knows about it; see [Linux: let links open the app](github-issue-pipeline.md#linux-let-links-open-the-app). The Copilot app decides what happens next. A session leaves the queue once the push and the open command both succeed, even if the app didn't start a session.

## Files

All of these live in `$BASH_FUNCTIONS_DIR` and are gitignored.

| File | Holds |
|---|---|
| `ghwatch.json` | The repos to watch |
| `ghwatch_cache.json` | The open issues assigned to you, and what was done with each |
| `ghsession_queue.json` | Sessions waiting for review, oldest first (see below) |
| `.ghwatch.lock`, `.ghqueue.lock` | Locks that stop two runs from working on the same thing at once |

Each session in `ghsession_queue.json` looks like this:

```json
{
	"repo": "your-user/widget",
	"branch": "fix/12-login-crashes-on-safari",
	"base": "main",
	"folder": "/c/Users/you/repos/widget/fix/12-login-crashes-on-safari",
	"mode": "interactive",
	"prompt": "Fix the bug described in GitHub issue #12 in your-user/widget: …",
	"link": "ghapp://session/new?repo=your-user%2Fwidget&branch=…",
	"queued": "2026-12-05T14:31:07Z"
}
```

`folder` is where the branch is pushed from, and `link` is what opens the session. Earlier versions kept the queue as lines of text in `ghsession_queue.txt`. The first `ghqueue` or `ghsession` after updating moves those sessions to the front of `ghsession_queue.json` and deletes the text file.

## Things to know

- **Failed issues aren't retried automatically.** Fix the cause, then run `ghwatch --retry`.
- **A half-finished build leaves things behind.** If a build stops after creating the branch, that branch makes every later attempt fail with "already exists". Remove it, then retry:
  - Worktree layout: `wtr <branch>` from the base checkout
  - Single layout: `git switch <base> && git branch -D <branch>`
- **Dropping a session keeps its branch.** `d` only removes it from the queue. Delete the branch the same way as above if you don't want it.
- **Without the issue number, matching titles collide.** With `"branch_number": false`, two issues titled the same get the same branch name, and the second fails with "already exists".
- **A returning issue is treated as new.** If an issue is closed or unassigned and later comes back, it's built again. That attempt fails if its old branch still exists.
- **Adding a repo to `ghwatch.json` later** builds a branch for every issue already assigned to you there.
- **Editing the cache or the queue by hand.** If `ghwatch_cache.json` or `ghsession_queue.json` stops being valid JSON, for example because a comma was left before a closing `}` or `]`, every command stops and names the broken line. Fix that line, or delete the file to start over. Starting over on the cache treats every issue assigned to you as new, so the ones already built fail with "already exists". Starting over on the queue empties it; the branches stay on your machine.
- **`ghissue` runs in your shell.** It leaves you in the new branch's folder. `ghwatch` runs each build separately, so your terminal stays where it was.
- **Issue text becomes Copilot's instructions.** Anyone whose issue gets assigned to you is writing part of that session's prompt. Use `interactive` or `plan` rather than `autopilot` for repos where other people file issues.
