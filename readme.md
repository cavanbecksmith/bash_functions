# Bash Utility & Navigation Kit

```
██████╗ ██╗   ██╗███╗   ██╗██╗  ██╗
██╔══██╗██║   ██║████╗  ██║██║ ██╔╝
██████╔╝██║   ██║██╔██╗ ██║█████╔╝ 
██╔══██╗██║   ██║██║╚██╗██║██╔═██╗ 
██████╔╝╚██████╔╝██║ ╚████║██║  ██╗
╚═════╝  ╚═════╝ ╚═╝  ╚═══╝╚═╝  ╚═╝
```

Just my personal collection of bash scripts and shortcuts.

## What's Inside

A bunch of modular `fn_*.sh` files that hold functions for Git, Docker, network, and file navigation. It scopes everything under the `bunk` command so the global namespace stays somewhat clean.

## Setup

1. **Clone it**
   ```bash
   git clone https://github.com/your-username/bash_functions.git ~/bash_functions
   ```

2. **Source it**
   Add this to your `.bashrc` or `.zshrc`:
   ```bash
   source ~/bash_functions/bash.sh
   ```

3. **Init**
   ```bash
   bunk generate_env_file
   ```

## Usage

Run `bunk` to see what functions are available:
```bash
bunk
```

**Private functions:**
If you have private scripts, you can point to them in a `.env` file:
`PRIVATE_BASH_FUNCTIONS="/path/to/your/private_repo/bash.sh"`

## Commands

Run `bunk -h` at any time for the live, auto-generated list. The tables below mirror it, grouped by category.

> **Note:** When a new command/function is added to any `fn_*.sh` file, it must also be added to the relevant category table below (or a new category created if none fits). See `.github/copilot-instructions.md`.

### Version Control

| File | Commands |
|---|---|
| `fn_git.sh` | `autocommit`, `upstream`, `downstream`, `git_reset`, `pull_git_repos`, `push_git_repos`, `repoadd`, `repos_toggle`, `repodel`, `reposopen`, `repos_del`, `repos`, `repos_ide`, `repos_git`, `rpin`, `rpin_toggle`, `reposcheck`, `gclone`, `reponew`, `lazygit`, `worktree`, `greauth`, `gits`, `gitm` |

### Containers & Infrastructure

| File | Commands |
|---|---|
| `fn_docker.sh` | `dockm`, `docker_stop_all`, `docker_networks`, `windockervolumes`, `docker_backup_volume`, `docker_restore_volume`, `docker_backup_all_volumes`, `docker_restore_all_volumes` |

### Networking & SSH

| File | Commands |
|---|---|
| `fn_networking.sh` | `cloudflare_enroll`, `ssh_tunnel`, `whois`, `whoisip`, `ufw_allow_cidr` |
| `fn_ssh.sh` | `keys`, `add_key`, `create_key`, `copy_key`, `remove_key`, `ssh_with_key`, `key_to_server`, `ssh_list` |

### Filesystem & Navigation

| File | Commands |
|---|---|
| `fn_filesystem.sh` | `find_largest_dirs`, `set_permissions`, `set_wp_permissions_strict`, `scp_upload`, `nav`, `sftp_upload`, `regex_replace` |
| `fn_linux.sh` | `findfiles`, `findfolders`, `hexrand` |

### Development Environments

| File | Commands |
|---|---|
| `fn_node.sh` | `rmnm` |
| `fn_python.sh` | `initvenv`, `loadvenv`, `pyserve` |

### AI & Automation

| File | Commands |
|---|---|
| `fn_ai.sh` | `rai`, `urlencode`, `ghsession`, `ghissue`, `ghwatch`, `ghtasks`, `ghqueue`, `ghcopilot` |
| `fn_notes.sh` | `notes`, `ask` |
| `fn_scraper.sh` | `scrape_youtube_links` |

To set up the GitHub issue commands (`ghwatch`, `ghqueue` and the rest), see the [guide](docs/github-issue-pipeline.md).

### Web Utilities

| File | Commands |
|---|---|
| `fn_web.sh` | `placehold`, `curl_request` |

### System & Misc

| File | Commands |
|---|---|
| `fn_misc.sh` | `reset_terminal`, `migration_date`, `folder_date`, `generate_string`, `generate_signature`, `emojipick`, `lsb`, `rgb2hex`, `hex2rgb`, `color_convert` |
| `fn_windows.sh` | `subl`, `set_gitbash_env`, `newtab` |

### Git aliases

Shortcuts defined at the top of `fn_git.sh`:

| Alias | Command |
|---|---|
| `status` | `git status` |
| `ac` | `autocommit` |
| `gr` | `git_reset` |
| `pullr` | `pull_git_repos` |
| `pushr` | `push_git_repos` |
| `rpoa` | `repoadd` |
| `rpod` | `repodel` |
| `rdel` | `repos_del` |
| `rpot` | `repos_toggle` |
| `rpint` | `rpin_toggle` |
| `rpo` | `repos` |
| `ride` | `repos_ide` |
| `rpoo` | `reposopen` |
| `rpc` | `reposcheck` |
| `gc` | `gclone` |
| `rpn` | `reponew` |
| `gfetch` | `git fetch --all` |