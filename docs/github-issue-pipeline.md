# GitHub issue pipeline

The pipeline in `fn_ai.sh` turns GitHub issues assigned to you into Copilot app sessions. Each session gets its own worktree branch.

```mermaid
flowchart LR
    A[Issue assigned to you] --> B[ghwatch notices it]
    B --> C[Label sets the branch name<br/>Issue text becomes the prompt]
    C --> D[ghsession builds the branch]
    D --> E[(Link added to the queue)]
    E --> F[ghqueue opens it in Copilot]
```

## How it works

1. **Watch.** `ghwatch` checks each repo in `ghwatch.json` for open issues assigned to you. Pull requests are skipped.
2. **Check for new issues.** Each issue is looked up in the task cache (`ghwatch_cache.json`). Issues already in the cache are skipped.
3. **Plan.** The issue's label picks the branch name (see the table below). The issue's title, link and body become the Copilot prompt. Bodies longer than 1500 characters are cut, and the link stays in the prompt so the full text is always reachable.
4. **Build.** `ghsession` does the steps you'd otherwise do by hand:
   `repos <project>/<base>` → `git pull` → `worktree add <branch> --nested` → `repos <project>/<branch>` → `git push`.
   It stops if the branch already exists, locally or on GitHub.
5. **Record.** The cache marks the issue as built, or failed with the error. Issues that are closed or unassigned are removed from the cache.
6. **Queue.** The Copilot session link is added to the end of `ghsession_queue.txt`.
7. **Open.** `ghqueue` opens links oldest first and removes each one once it has opened.

| Label | Branch |
|---|---|
| `bug`, `defect`, `regression` | `fix/<number>-<title>` |
| `enhancement`, `feature`, `feature request` | `feat/<number>-<title>` |
| `documentation`, `docs` | `docs/<number>-<title>` |
| `chore`, `refactor`, `maintenance` | `chore/<number>-<title>` |
| anything else | `task/<number>-<title>` |

The first matching row wins, so an issue labelled both `bug` and `enhancement` becomes `fix/`.

## Commands

| Command | What it does |
|---|---|
| `ghwatch [--watch [seconds]] [--retry] [--open] [--dry-run]` | Checks for new assigned issues and builds each one |
| `ghissue <owner/repo> <number>` | Builds one issue by hand, then moves you into its worktree |
| `ghsession <project> <base> <branch> [prompt] [mode]` | Builds a branch and queues its session link, without needing an issue |
| `ghtasks` | Lists the cached issues with their branch and status: built, failed (with the error) or seen |
| `ghqueue [list\|next\|all]` | Lists queued links, opens the oldest one, or opens them all in order |

## Setup

1. Sign in to the GitHub CLI: `gh auth login`.
2. Copy `ghwatch.example.json` to `ghwatch.json` and list the repos to watch. Each repo also needs an entry in `repos.json`.

   | Field | Meaning | Default |
   |---|---|---|
   | `repo` | `owner/name` on GitHub | required |
   | `project` | The folder that holds the repo's worktrees | the repo's name |
   | `base` | The branch new work starts from | `main` |
   | `mode` | Copilot mode: `interactive`, `plan` or `autopilot` | `interactive` |

3. Run `ghwatch --dry-run` to see what it would do, then run `ghwatch` once.

The first check of a repo records the issues already assigned to you as **seen** and builds nothing for them. Only issues assigned after that get branches. To build one of the earlier issues, run `ghissue <owner/repo> <number>`.

## Running it

- `ghwatch --watch` checks every 5 minutes until you press Ctrl-C. For every 2 minutes, use `ghwatch --watch 120`. Leave it running in a spare terminal tab.
- Without `--open`, opening sessions is manual: run `ghqueue next` or `ghqueue all`. With `ghwatch --watch --open`, every queued link is opened after each check.
- `ghwatch` returns non-zero when a build fails or a repo can't be checked.

Opening a link only hands it to the operating system (`Start-Process` on Windows, `xdg-open` or `open` elsewhere). The Copilot app decides what happens next. A link is removed from the queue once the open command succeeds, so it's removed even if the app didn't start a session.

## Files

All of these live in `$BASH_FUNCTIONS_DIR` and are gitignored.

| File | Holds |
|---|---|
| `ghwatch.json` | The repos to watch |
| `ghwatch_cache.json` | The open issues assigned to you, and what was done with each |
| `ghsession_queue.txt` | Session links waiting to be opened, one per line, oldest first |
| `.ghwatch.lock`, `.ghqueue.lock` | Locks that stop two runs from working on the same thing at once |

## Things to know

- **Failed issues aren't retried automatically.** Fix the cause, then run `ghwatch --retry`.
- **A half-finished build leaves things behind.** If a build stops partway (for example, the push fails), the branch and worktree it already created make every later attempt fail with "already exists". Remove them with `wtr <branch>`, also delete the branch on GitHub if it was pushed, then retry.
- **A returning issue is treated as new.** If an issue is closed or unassigned and later comes back, it's built again. That attempt fails if its old branch still exists.
- **Adding a repo to `ghwatch.json` later** records its current issues as seen, the same as a first run.
- **`ghissue` runs in your shell.** It moves you into the new worktree. If `repos` finds more than one match, it shows its picker; under `ghwatch`, the same situation fails instead.
- **Issue text becomes Copilot's instructions.** Anyone whose issue gets assigned to you is writing part of that session's prompt. Use `interactive` or `plan` rather than `autopilot` for repos where other people file issues.
