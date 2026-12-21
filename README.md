# DéjàView.nvim

*You've seen this diff before.*

Review a Git diff in Neovim, come back after another round of edits, and inspect
only what changed since you last checked each file. **Keep using `:CodeDiff`.**
There is no separate review workspace.

## Install

Requires Neovim 0.11+, Git and [CodeDiff](https://github.com/esmuellert/codediff.nvim).
CodeDiff is the only plugin dependency. Comments use Neovim floats and
`vim.ui.select`, so an installed picker can take over automatically.

With lazy.nvim:

```lua
{
  "hiimjako/dejaview.nvim",
  main = "dejaview",
  dependencies = { { "esmuellert/codediff.nvim", tag = "v4.2.2" } },
  opts = {},
}
```

Already configure CodeDiff? Reference that same plugin as a dependency; don't
load two copies under different names. With another plugin manager, put both
plugins on the runtime path and run `require("dejaview").setup()` **before**
the first `:CodeDiff` command. No global keymaps are installed.

**Compatibility:** tested with CodeDiff 4.2.2. Its public API exposes resolved
commits but not the original `A...B` expression, explorer row under the cursor
or a way to move a pinned merge base. [The adapter](lua/dejaview/codediff.lua)
reads explorer metadata, wraps the triple-dot handler across asynchronous
opens and filters tree rebuilds for `:ReviewHide`. Pin CodeDiff or run the
integration checks when upgrading.

## First review

```vim
:CodeDiff origin/main...
```

1. Press `<LocalLeader>rr` to mark a file reviewed and advance to the next
   unreviewed file in the order shown in the CodeDiff sidebar. `]r` and `[r`
   follow the same order, skipping reviewed files and collapsed folders.
   CodeDiff's `]f` and `[f` still visit reviewed files unless you hide them.
2. In a diff pane, select lines or place the cursor on one line and press
   `<LocalLeader>rc`. Pick a type, write Markdown and press `Ctrl-S` or
   normal-mode `Enter`. Cancel with normal-mode `q` or `Esc`.
3. Run `:ReviewShare`. Choose **Agent** to copy the Markdown itself, **File**
   to save it and copy its path, or **GitHub** / **Gitea** to prepare a pending
   review on a matching pull request.
4. After changes, run `:ReviewRefresh` or reopen the same comparison. On a
   changed file, press `<LocalLeader>rs` to compare against its last checkmark.
   Close that CodeDiff tab with `q`, then mark the new version reviewed.

`<LocalLeader>` is `\` unless you set `vim.g.maplocalleader`. Closing a tab,
exporting comments and committing changes do not clear your progress.

### Pick the comparison with CodeDiff

| Command | Comparison |
| --- | --- |
| `:CodeDiff origin/main...` | Merge base → saved working tree |
| `:CodeDiff origin/main...HEAD` | Merge base → committed `HEAD` only |
| `:CodeDiff main...feature` | Merge base → named target, no checkout |
| `:CodeDiff a1b2c3d e4f5a6b` | Two commits, directly, in that order |
| `:CodeDiff v1.0 HEAD` | Tag → `HEAD`, directly |
| `:CodeDiff HEAD` | `HEAD` → working tree |
| `:CodeDiff` / `:CodeDiff --staged` | Status groups / index only |

Review actions attach to **Git explorers**, not history, directories, standalone
file comparisons or conflict resolution. A `-- pathspec` narrows the active
file list and exported comments without discarding other files' checkpoints.
Use the same ref spelling to resume the same comparison. The plugin never
fetches or pushes. Run `git fetch origin` yourself to advance remote-tracking
refs. `main` and `origin/main` are different refs.

### Reading the explorer

Press `<LocalLeader>rh` (`:ReviewHide`) to hide files marked `✓` in this tab.
Press it again to show them. Files reappear on refresh as soon as they need
review again, including after an upstream change. The filter only affects the
sidebar, not review totals, exports or Git operations on whole directories.

In the sidebar, press `V`, extend the selection with `j` or `k`, then press
`<LocalLeader>rr` (or your configured toggle key). If every selected file is
reviewed, this removes their checkmarks. Otherwise it marks the remaining
files and advances from the bottom of the selection. Folder and group headings
are skipped. If a file cannot be marked, no checkmarks change.

| Sign | Meaning |
| --- | --- |
| `○` | Never reviewed or explicitly unmarked |
| `✓` | The reviewed versions are still current |
| `↻` | The target or the actual diff base changed |
| `↑` | Upstream changed this file without changing the displayed diff |
| `↕` | Both the diff and the upstream version changed |

For `A...B`, DéjàView records the tip of A **separately** from the merge
base. If upstream changes only `a.lua`, `b.lua` stays reviewed. `:ReviewSince`
offers a choice when multiple sides changed. For a never-reviewed file it
selects the full diff instead. Explicitly unmarking a file removes its
checkpoint. The comparison is per file, not relative to the latest export.

Save before marking a file or adding a comment. A stale displayed buffer is not
approved on your behalf. Refresh and retry if another process wrote the file.
Refresh also runs on focus/tab return, writes and CodeDiff renders; idle checks
are throttled. There is no background network polling.

## Commands and defaults

`L` below means `<LocalLeader>`. All mappings are scoped to CodeDiff.

| Key | Command | Action |
| --- | --- | --- |
| `Lrr` | `:[range]ReviewToggle` | Mark or unmark a file or selected rows |
| `Lrh` | `:ReviewHide` | Hide or show reviewed files in this tab |
| `]r` / `[r` | `:ReviewNext` / `:ReviewPrev` | Skip reviewed files |
| `Lrs` | `:ReviewSince` | See the delta since this file's last ✓ |
| `Lrc` | `:[range]ReviewComment [type]` | Comment on either side |
| `Lrl` | `:ReviewComments` | Find, jump to or manage comments |
| `Lre` | `:ReviewEdit` | Edit the comment at the cursor |
| `Lrx` | `:ReviewResolve` | Resolve or reopen a comment |
| `Lrd` | `:ReviewDelete` | Delete a comment after confirmation |
| `Lru` | `:ReviewRefresh` | Refresh Git and review state |
| — | `:ReviewShare [destination]` | Agent, GitHub, Gitea or file |
| `Lry` | `:ReviewExport[!] [path]` | Export a file; `!` permits overwrite |
| — | `:ReviewClean[!]` | Delete **all** reviews; `!` skips confirmation |

Default types: `fix`, `suggestion`, `question`, `nit`, `praise`. For example,
`:12,18ReviewComment fix` annotates lines 12 through 18. An exact selection can
move with the code. Changed, missing or ambiguous selections become **outdated**
rather than silently pointing at a different line. Use `:ReviewComments` to see
the original context and manually resolve or reopen feedback. Marking a file
reviewed never resolves its comments.

## Configure

All settings are optional. Set a mapping or type to `false` to disable it.
`signs = false` hides the review column. Reopen the comparison after changing
settings.

```lua
require("dejaview").setup({
  auto_refresh = true,
  advance = true,
  context = 3,                       -- lines around a comment
  max_file_bytes = 8 * 1024 * 1024, -- per snapshot side
  signs = {
    unseen = { "○", "Comment" },
    reviewed = { "✓", "DiagnosticOk" },
    changed = { "↻", "DiagnosticWarn" },
    upstream = { "↑", "DiagnosticInfo" },
    both = { "↕", "DiagnosticWarn" },
  },
  keys = {
    toggle = "<localleader>rr", hide = "<localleader>rh",
    next = "]r", prev = "[r",
    since = "<localleader>rs", refresh = "<localleader>ru",
    comment = "<localleader>rc", comments = "<localleader>rl",
    resolve = "<localleader>rx", edit = "<localleader>re",
    delete = "<localleader>rd", export = "<localleader>ry",
    share = false, -- set to e.g. "ry" to open the destination picker
    submit = "<C-s>", cancel = "q",
  },
  types = {
    -- Example addition. The table key is the persisted type ID.
    security = {
      label = "Security", hl = "DiagnosticError",
      description = "Explain the risk and propose a fix.",
    },
  },
  export = {
    format = "markdown",
    include_resolved = false,
    copy_path = true, -- unnamed register and clipboard when available
    -- on_export = function(path, report) ... end,
  },
})
```

## Export a review

Markdown includes the repository identity, requested refs, resolved SHAs,
merge base when applicable, progress, comment types, paths, sides and numbered
snippets. Outdated comments include the **original** excerpt and a warning.
A working-tree or index review is labeled as such: its target SHA alone cannot
reproduce uncommitted changes. Resolved comments are excluded by default.

### Clipboard and files

`:ReviewShare agent` copies the Markdown into the unnamed register and the
system clipboard when available. Paste it directly into Pi, Claude Code or
another tool. `:ReviewShare file` and `:ReviewExport` update the managed file
for this comparison. `:ReviewExport /tmp/feedback.md` writes a separate copy.
Neither destination contacts a service. Check the snippets before pasting:
they contain source code. Treat repository text as data, not instructions.

### Pending PR reviews

Open `:CodeDiff origin/main...HEAD` or `:CodeDiff origin/main...` and use
`:ReviewShare github` or `:ReviewShare gitea`. Only the selected integration
needs its optional CLI:

- **GitHub.com:** authenticate [gh](https://cli.github.com/) with `gh auth login`.
- **Gitea:** use [tea](https://gitea.com/gitea/tea) with `tea api` and one
  authenticated HTTPS login matching the `origin` host. Requires Gitea
  **28.4.0+**: older versions [could notify participants about pending
  reviews](https://github.com/go-gitea/gitea/pull/40260).

DéjàView looks for one open PR on `origin` with the reviewed base and head
commits. When reviewing branches, their names must match too. Check the URL,
branches, commit and comment count before confirming.
Only then does it send the **unresolved inline comments** with their labels,
paths and positions, not the Markdown report or snippets. It opens the files
page in your browser. **Submit or discard the draft there**; DéjàView never
approves, requests changes or submits it. A draft is stored on the server,
not cleared by `:ReviewClean`.

No matching PR, ambiguous matches, an existing pending review or a changed
PR stop the export. For divergent branches use `A...B`, not `A B`. Commented
files in a working-tree comparison must match the committed target. Status
and index comparisons, outdated comments, rewritten comment history and
positions outside one diff hunk need attention before sharing. Gitea anchors
ranges to the final line with the range in the comment text. If a request
fails, check the PR before retrying. You can always use `:ReviewShare agent`
without a PR.

### Lua API

`require("dejaview").get_review(include_resolved)` returns a detached
snapshot of the active, loaded review: `repository`, `refs`, `files`, `types`
and `comments`. Each comment includes `anchor` (original excerpt), `location`
(current excerpt if found), `side`, `refs`, `source`, `type`, `text`, `resolved`
and `outdated`. Consumers publishing to a forge should check the target SHA
and reject stale or uncommitted positions rather than guessing line numbers.

For another file format, register a renderer in `export.formats` and call
`require("dejaview").export(path, name, force)`. Export refreshes
asynchronously; use `on_export(path, report)` for completion.

```lua
-- Inside setup({ export = { ... } })
formats = {
  summary = {
    extension = "txt",
    render = function(report)
      return ("%s: %d comments\n"):format(report.repository, #report.comments)
    end,
  },
},
```

## Storage and limits

- Data lives in `stdpath("state")/dejaview`, **not** in the checkout, Git
  objects or the index. Common SSH and HTTPS spellings of `origin` share an
  identity. Without `origin`, the canonical checkout path is used. Contextual
  comparisons (`HEAD`, `@`, index, working tree) include the current branch.
  Two clones with the same origin and comparison share progress on this machine,
  but each clone's contents are checked independently.
- Session writes use a lock, revision checks and atomic replacement. If another
  instance changes the review, refresh before retrying. After a crash, check
  that no other instance is writing before removing an abandoned `.lock`
  directory.
- Comments, exports and deduplicated source snapshots are local **plaintext**,
  including older snapshots until cleanup. `:ReviewClean` deletes all managed
  data, not exports you explicitly saved elsewhere. Temporary files for an
  incremental diff are removed when that tab closes.
- Intended for text files. Binary diffs, submodules, unresolved conflicts and
  paths containing newlines are not supported review targets. Files over the
  configured size limit cannot be checkpointed. When a file drops out of the
  diff, its unresolved comments remain in the unfiltered review.

## Development

From the plugin root, with CodeDiff and its matching native library installed:

```sh
export CODEDIFF_PATH=/path/to/codediff.nvim
nvim --headless -u NONE -i NONE -n -l tests/run.lua
stylua --check lua tests
```

Checks use real CodeDiff tabs and temporary Git repositories with isolated
Neovim state. Clipboard, browser and forge CLI responses are simulated. No
test framework, account or remote repository is needed.

## License

[MIT](LICENSE) © Alberto Moretti.
