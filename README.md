# meldiff

`meldiff` compares files in phone-sized **terminal** Doom Emacs. Its default
view is a single-buffer **canvas**: both files in one wide table, so the
divider scrolls with the text and panning is uniform. A tuned two-window Ediff
view is also available (`meldiff-default-view`), with mirrored panes and
hunk-level merge.

Both views share hunk navigation, A→B / B→A copy, top/bottom jumps, folder
comparison, and the Meldroid handoff.

## Status

`0.1.0` — feature-complete for its author's use and **not actively developed
further**. It byte-compiles clean and is used daily on an Android phone. Issues
and pull requests may go unanswered; the package is published because it works,
not because a roadmap is open.

## Requirements

- Emacs 29.1 or newer (developed against 31.1).
- Doom Emacs is supported but not required; any Emacs with Ediff works.
- Optional: `ztree-diff` for tree-style folder comparison.

## Install

Copy `meldiff.el` somewhere on your `load-path`, then:

```elisp
(require 'meldiff)
```

With Doom Emacs, a typical package entry is:

```elisp
;; packages.el
(package! meldiff :recipe (:local-repo "/path/to/meldiff"))

;; config.el
(use-package! meldiff
  :commands (meldiff-compare meldiff-compare-dired meldiff-canvas-compare))
```

For a one-off session, no loader is needed:

```elisp
(add-to-list 'load-path "/path/to/meldiff")
(require 'meldiff)
```

Nothing in the package hardcodes a personal path; every external command is a
`defcustom` with a sane default.

## Commands

| Command | Purpose |
| :--- | :--- |
| `meldiff-compare` | Prompt for two files and compare them. |
| `meldiff-compare-dired` | Reuse the Dired or external-mark selection and compare. |
| `meldiff-compare-buffers` | Compare two live buffers. |
| `meldiff-canvas-compare` | Force the canvas view for two files. |
| `meldiff-canvas-dired` | Force the canvas view for the Dired or external-mark selection. |
| `meldiff-ediff-compare` | Force the two-window Ediff view. |
| `meldiff-folder-compare` | Directory compare (`ztree-diff`, else `diff -r`). |

The first three follow `meldiff-default-view`, which defaults to `canvas`.

## Selecting files

`meldiff-compare` takes the two files from, in order: the two most recent
marks from your file manager, two Dired marks, or the current file plus a
prompt. Dired marks work with no setup. For a file manager that keeps its own
marks, point a variable at them:

```elisp
(setq meldiff-marked-files-function
      (lambda () (bound-and-true-p my-file-manager-marked-files)))
```

The function is called with no arguments and should return a list of file
paths; the two most recent are compared.

## Canvas view (default)

The canvas is **one read-only buffer** holding both files as a table: each row
is a left line-number gutter, the left line padded to the content width, a `│`
divider, a right line-number gutter, then the right line. The right side is not
padded, so the table ends at the text instead of trailing into empty columns.
The gutters and divider pan with the text. Because it is one buffer:

- the divider is a character, not a window border, so it scrolls with the text
  and may pass either edge without breaking anything;
- vertical scrolling is ordinary buffer scrolling (wheel and touch work);
- horizontal panning is ordinary hscroll (`h`/`l`, arrows, or horizontal wheel);
- the two sides are aligned row by row, so they always scroll together.

| Key | Action |
| :--- | :--- |
| `n` / `p` | Next / previous difference |
| `a` / `b` | Copy the difference at point A→B / B→A |
| `h` / `l` | Pan left / right one column |
| `H` / `L` | Pan left / right ten columns |
| `←` / `→` | Pan left / right ten columns |
| `↑` / `↓` | Scroll the view ten rows |
| `0` | Back to column zero |
| `t` / `g` | Top / bottom |
| `w` | Cycle content width: auto, 40, 60, 80, 100, 120 |
| `r` | Re-diff and redraw after editing or undo |
| `R` | Reload both files from disk (asks before discarding) |
| `s` | Save both files |
| `C-c m` | Open the pair in Meldroid |
| `q` | Quit, optionally save, restore the layout, and close both file buffers |

The canvas puts Doom's Evil into Emacs state in that buffer, so `n`, `a` and `q`
reach the canvas instead of Evil motions.

Merging writes to the underlying file buffer, not to the canvas. After an undo
in the source buffer, press `r` to redraw; `R` re-reads both files from disk
and asks before throwing away unsaved changes. `q` offers to save, restores the
previous window layout, and then kills both file buffers, so a comparison does
not leave them behind.

There is no underline or overlay: the red/green faces mark changed lines, and
the header shows the current difference (`1/2`). Scrolling stops at the last
full screen, so the view cannot run into blank space below the file.

## Keys in the Ediff view

The keys below are active while `meldiff-mode` is on. The buffers are normal
Ediff buffers, so turn the mode off (`M-x meldiff-mode`) before editing text
with `n`, `t`, `g`, and so on.

| Key | Action |
| :--- | :--- |
| `n` / `p` | Next / previous difference |
| `a` / `b` | Copy this difference A→B / B→A |
| `h` / `l` | Pan left / right one column |
| `H` / `L` | Pan left / right ten columns |
| `0` | Back to column zero |
| `t` / `g` | Top / bottom |
| `z` | Toggle no-wrap ↔ visual-line wrapping |
| `*` | Refine this difference word by word |
| `+` / `-` | Text scale (terminal support varies) |
| `C-c C-p` | Show/hide the Ediff control panel |
| `C-c m` | Open in Meldroid |
| `q` | Quit without the confirmation prompt |

Ediff's own control-panel keys (`v`, `<`, `>`, `a`, `b`, `*`, `q`) still work.

## How the panes stay together

- **Horizontal:** after each command, the selected pane's `window-hscroll` is
  copied to its partner. A recursion guard prevents feedback.
- **Vertical:** the line delta of the selected pane's `window-start` is applied
  to the partner with `scroll-up`/`scroll-down`. If Ediff already recentered
  both panes (hunk navigation), the partner's own movement is detected and the
  mirror is skipped.
- Only windows tagged with the `meldiff-partner` window parameter are touched.

## Smart width and the moving divider (Ediff view)

At session start meldiff measures both files (p90 line length, clamped to
40–120) and stores that as the content width.

- If two panes plus a divider can fit that width, the divider starts at the
  smart column instead of the middle.
- Otherwise the divider still moves right of the middle, toward the smart
  column, stopping where the right pane would get less than a third of the
  screen (and never below `meldiff-min-pane-width`).  A 64-column terminal
  cannot hold two 40-column panes plus a divider (81 columns), so the smart
  column is approximated rather than reached.
- While you pan right, the divider slides left by the same amount, like the
  gutter on a canvas: the divider stays at the same *logical* column, so it
  moves under the text. It stops when either pane reaches
  `meldiff-min-pane-width` (default 10), because a terminal window cannot
  shrink to nothing.
- `0` resets the pan and restores the divider. Set
  `meldiff-divider-follows-pan` to nil for a fixed divider.

## Horizontal touch

Termux may report a horizontal swipe as a tilt-wheel (`wheel-left`,
`wheel-right`, `mouse-6`, `mouse-7`) or as shift+wheel. All of those are bound
in a meldiff pane to pan and mirror. If the direction feels inverted, set
`meldiff-wheel-invert` to t.

If a horizontal swipe still does nothing, the terminal is not sending an event
at all: run `C-h l` right after the swipe, and the last event name says what to
bind (for example a drag event).

## Folder comparison

`meldiff-folder-compare` uses `ztree-diff` when it is installed. Otherwise it
runs `diff -r --brief` and presents each differing pair as a button that opens
that pair in `meldiff-compare`.

## Meldroid handoff

`C-c m` runs `meldiff-meldroid-command` with the two file paths. The default
matches the wrapper installed by the Meldroid project
(`~/bin/open-with-meldroid.sh`); set the variable to nil if you do not use
Meldroid. The handoff is enabled on Android by default; see
`meldiff-meldroid-enabled`.

## Honest limits

- Terminal Emacs renders a character grid: there is no per-pane pixel pinch
  zoom, no inertial panning, and no continuous zoom.
- **Canvas:** it is read-only and rebuilt as a whole on `r`, on a width change,
  and after each merge. Merges modify the underlying buffers; `s` saves them and
  `q` closes them. After an undo in a source buffer, press `r`.
- **Canvas:** highlighting is hunk-level (`diff-removed` / `diff-added`); there
  is no word-level refinement in the canvas yet. Every row is rendered up front:
  measured 0.47 s for 1,200 lines and 2.1 s for 5,000 on a phone; scrolling
  afterwards is ordinary buffer motion.
- **Canvas:** Evil runs in Emacs state in that buffer, so Evil motions such as
  `j`/`k` are not active there; use arrows, wheel, or `n`/`p`.
- **Canvas:** the line-number gutters are part of each row, so they scroll off
  when you pan far enough right. That is deliberate: they stay aligned with the
  text instead of becoming a fixed column.
- **Ediff view:** the divider moves by resizing the two windows, so the panes
  become unequal while panned. On a 64-column phone, the smart width never
  wins: two 40-column panes need 81 columns.
- Termux pinch zooms the entire terminal, not one pane.
- `text-scale-adjust` only has a visible effect where the terminal renders
  variable font heights; on a TTY it usually does nothing.
- The Ediff view cannot do fixed-width wrapping; the canvas does, via `w`.

## Documentation

- `docs/architecture.md` — canvas layout, scrolling mirroring, the moving
  divider, and why the package is a thin layer over Ediff rather than a
  replacement.

## Development

```sh
emacs -Q --batch -L . -f batch-byte-compile meldiff.el
```

Byte-compiling clean is the current quality gate; there is no test suite yet.

## License

Meldiff is free software, licensed under the **GNU General Public License,
version 3 or later** (GPL-3.0-or-later). See `LICENSE`.

