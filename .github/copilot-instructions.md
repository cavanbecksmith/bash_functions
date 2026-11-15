# Repo instructions

This repo holds modular `fn_*.sh` bash function files, sourced via `bash.sh` and exposed through the `bunk` command.

## Adding a new command

Whenever you add a new function/command to any `fn_*.sh` file (or add a new `fn_*.sh` file):

1. Add it to the `Commands` section in [readme.md](../readme.md), under the category table matching its file.
2. If no existing category fits, create a new category heading (`### Category Name`) with a `| File | Commands |` table.
3. If the command has a short alias, add it to the `Git aliases` table (or an equivalent aliases table) if applicable.

Keep the command lists in sync with the actual functions defined in each file — don't list functions prefixed with `_` (internal helpers).
