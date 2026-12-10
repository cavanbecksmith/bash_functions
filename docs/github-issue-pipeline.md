# GitHub issues to Copilot sessions

When a GitHub issue is assigned to you, this makes a branch for it on your computer and adds it to a to-do list. You pick from the list, check the details, and say yes. Only then is the branch pushed and opened in the Copilot app.

For everything in more detail, see the [reference](github-issue-pipeline-reference.md).

## Install

You need this repo loaded in your shell (through `bash.sh`), and a computer with the Copilot app installed.

1. **Sign in to GitHub** with the GitHub CLI:

   ```bash
   gh auth login
   ```

2. **Get jq**, if you don't have it yet:

   ```bash
   jq_install
   ```

3. **Register each repo's clone** with `repos`, so the pipeline can find it. Pick one:

   ```bash
   gclone https://github.com/you/widget              # new clone in ~/repos/widget
   worktree clone https://github.com/you/widget      # new clone, worktree style: ~/repos/widget/main
   cd ~/code/widget && repoadd                       # a clone you already have
   ```

   With the worktree style, each issue gets its own folder next to `main`. Otherwise the branches are made in the one folder.

4. **List the repos to watch.** Copy the example file and edit it:

   ```bash
   cd "$BASH_FUNCTIONS_DIR"
   cp ghwatch.example.json ghwatch.json
   ```

   ```json
   [
   	{ "repo": "you/widget" },
   	{ "repo": "you/other-repo", "branch_number": false }
   ]
   ```

   Each entry needs only `repo`. You can also add:

   | Field | What it does | Default |
   |---|---|---|
   | `base` | The branch new work starts from | `main` |
   | `mode` | How Copilot starts: `interactive`, `plan` or `autopilot` | `interactive` |
   | `branch_number` | Put the issue number in the branch name (`fix/12-login-bug`) | `true` |
   | `project` | The clone's folder name, if it's not the repo's name | the repo's name |

5. **On Linux,** set up the app link once (see [below](#linux-let-links-open-the-app)).

6. **Check it** without changing anything:

   ```bash
   ghwatch --dry-run
   ```

   It lists the branches it would make for the issues assigned to you.

## Use

1. **Assign an issue to yourself** on GitHub. Its label picks the start of the branch name: `bug` makes `fix/…`, `enhancement` makes `feat/…`, and no label makes `task/…`. The [reference](github-issue-pipeline-reference.md#how-it-works) lists the rest.

2. **Let it check for issues.** Leave this running in a spare terminal:

   ```bash
   ghwatch --watch
   ```

   It checks every 5 minutes. Each new issue gets a branch and goes on the to-do list. Nothing is pushed.

3. **Go through the to-do list:**

   ```bash
   ghqueue
   ```

   Move with the arrow keys, or type a number, and press Enter to see a session's details. Then press:

   | Key | What happens |
   |---|---|
   | `y` | Push the branch and open the session in Copilot |
   | `d` | Take it off the list (the branch stays on your computer) |
   | Backspace | Go back to the list |
   | `q` | Stop |

### Other commands

| Command | What it does |
|---|---|
| `ghwatch` | Check for new issues once |
| `ghtasks` | Show every issue it's tracking, and what happened to each |
| `ghqueue list` | Print the to-do list |
| `ghissue you/widget 12` | Build issue 12 straight away |
| `ghcopilot open` | Open the branch you're on in a Copilot session. It must be on GitHub already. Add `--local` to skip that check and just open it |

## Linux: let links open the app

`ghqueue` opens a session by handing a `ghapp://` link to `xdg-open`. Your desktop then needs to know which app opens those links. Apps installed from a `.deb`, `.rpm` or Flatpak usually set this up themselves. An AppImage doesn't, so you set it up once.

First check whether it's already set up:

```bash
xdg-mime query default x-scheme-handler/ghapp
```

If that prints a name ending in `.desktop`, you're done. If it prints nothing:

1. **Keep the AppImage somewhere it'll stay,** such as `~/Applications`, and make it runnable:

   ```bash
   chmod +x ~/Applications/YourApp.AppImage
   ```

2. **Tell your desktop about it.** Change the `Exec=` path to your AppImage's:

   ```bash
   mkdir -p ~/.local/share/applications
   cat > ~/.local/share/applications/ghapp-handler.desktop <<EOF
   [Desktop Entry]
   Type=Application
   Name=Copilot sessions (ghapp links)
   Exec=$HOME/Applications/YourApp.AppImage %u
   MimeType=x-scheme-handler/ghapp;
   NoDisplay=true
   EOF
   ```

   `%u` is where the link is passed to the app. If the path has spaces, put it in double quotes on the `Exec=` line.

3. **Make it the app for `ghapp://` links:**

   ```bash
   update-desktop-database ~/.local/share/applications
   xdg-mime default ghapp-handler.desktop x-scheme-handler/ghapp
   ```

4. **Test it.** This should start the app:

   ```bash
   xdg-open 'ghapp://session/new?repo=you%2Fwidget&branch=main&mode=interactive'
   ```

If you move or rename the AppImage, change the `Exec=` line to match.

## If something goes wrong

| What you see | What to do |
|---|---|
| An issue never gets a branch | Check it's assigned to you and its repo is in `ghwatch.json`, then run `ghwatch --dry-run` |
| `could not list issues: HTTP 404` | GitHub can't see the repo with your login. For a private repo, run `gh auth refresh -s repo` |
| `no checkout registered with repos` | Register the clone: `cd` into it and run `repoadd` |
| `has uncommitted changes` | Commit or stash your work in that clone, then run `ghwatch --retry` |
| `already exists` | That branch is already there. Delete it, then run `ghwatch --retry`: with the worktree style, `wtr <branch>` from the `main` folder; otherwise `git switch main && git branch -D <branch>` |
| `isn't valid` | One of the files in `$BASH_FUNCTIONS_DIR` was edited by hand. Fix the line it names, or delete the file |
| The session doesn't open on Linux | Follow [Linux: let links open the app](#linux-let-links-open-the-app) |

`ghtasks` shows the last error for any issue that failed.
