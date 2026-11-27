# meldiff Architecture

## 1. What this is

`meldiff` is a **terminal Ediff experience**, not a terminal clone of Meldroid's WebView Canvas. It tunes Emacs' existing Ediff machinery for phone-sized terminal Doom:

- two aligned buffers;
- no wrapping by default;
- keyboard/touch horizontal and vertical scrolling;
- synchronized panes;
- word-level refinement;
- hunk navigation and merge;
- folder comparison;
- a handoff to Meldroid when a pixel canvas is required.

## 2. Terminal constraints

Terminal Emacs renders character cells. This determines the design:

| Capability | Terminal Ediff | Meldroid Canvas |
| :--- | :--- | :--- |
| Continuous pinch zoom | No | Yes |
| Per-pane zoom | No; `text-scale-adjust` is stepwise and reflows | No; shared canvas |
| Inertial touch pan | Whatever the terminal forwards | Native WebView |
| Fixed 40–120 column wrap | Custom display code; not native Ediff | Yes |
| Synchronized vertical scroll | `scroll-all-mode` | Yes |
| Synchronized horizontal scroll | Custom advice/hooks | Yes |
| Word-level diff | `ediff-refine` / `diff-refine` | Yes |
| Hunk merge | Ediff/smerge (strong) | Per-block toolbar |
| Folder compare | `ztree-diff` / `diff -r` | Folder list |

The user already has touch scrolling/zooming in normal text buffers and Dired. The package must test whether Ediff's control window, overlays, or side-by-side windows preserve those gestures. It must not promise per-pane pinch.

## 3. Repository layout

```text
meldiff/
├── meldiff.el        # entry point: commands, minor mode, scrolling, folder, handoff
├── README.md
├── LICENSE
└── docs/
    └── architecture.md
```

The single file is deliberate for v1: the scrolling, folder and handoff code is
small enough that splitting it would add `require`/`provide` boilerplate
without isolation. Split it when a module grows its own dependencies.

Meldiff is an ordinary Emacs package. It is loaded from any directory on
`load-path`, or installed as a local package with `package-vc`, `straight.el`
or Doom's `package!`; there is no loader file of its own and no build step
beyond optional byte-compilation. The `;;; meldiff.el ---` header and
`(provide 'meldiff)` are what make `require` and package tooling work.

## 4. Comparison flow

`meldiff-compare` should:

1. Resolve the pair through the existing Dired/Yazi selection logic.
2. Start `ediff-files` (or `ediff-buffers` when a buffer is already open).
3. Apply meldiff settings in both Ediff buffers:
   - `truncate-lines t`
   - `word-wrap nil`
   - `hscroll-margin 0`
   - `hscroll-step 1`
   - `scroll-all-mode 1`
   - `diff-refine`/Ediff refinement on demand
4. Install the meldiff keymap:
   - `n`/`p` next/previous hunk
   - `a`/`b` copy current hunk
   - `h`/`l` horizontal scroll
   - `H`/`L` larger horizontal step
   - `t`/`g` top/bottom
   - `z` wide toggle
   - `+`/`-` text scale
   - `M` handoff to Meldroid
   - `q` quit/restore windows
5. Restore the previous window layout on quit.

## 5. Horizontal synchronization

`scroll-all-mode` synchronizes vertical scrolling. Horizontal synchronization needs a custom hook:

- advise `scroll-left`/`scroll-right` and `hscroll-mode` changes, or use a post-command hook;
- when the current window's `window-hscroll` changes and it belongs to a meldiff session, set the other Ediff window's `window-hscroll` to the same value;
- guard against recursion with a session-local flag;
- avoid syncing unrelated windows.

The implementation must be careful with Ediff's control window and with `window-start`/`window-end` changes; only mirror hscroll, not point.

## 5. Canvas view (default)

`meldiff-default-view` is `canvas`: one read-only buffer holding both files as
a two-column table.

- **Data:** the two source buffers are written to temp files and `diff -U0`
  yields `(A-START A-COUNT B-START B-COUNT)` hunks. Writing buffer text means
  unsaved edits are compared.
- **Alignment:** unchanged lines pair one-to-one; each hunk pairs
  `max(A-COUNT, B-COUNT)` rows and pads the shorter side. A pure insertion has
  `A-COUNT = 0`; its insertion point is after line `A-START`, so the common
  prefix is `A-START` lines, not `A-START - 1`.
- **Row format:** left text padded to `W`, `│`, right text padded to `W`. Every
  row is exactly `2W + 1` display columns; long lines are hard-wrapped into
  continuation rows on each side.
- **Width:** `W` is the p90 line length clamped 40–120, or a fixed value chosen
  with `w` (40/60/80/100/120/auto). Re-wrapping re-renders the table.
- **Panning:** the buffer uses `truncate-lines` and hscroll, so the divider is a
  character that moves with the text and can leave either edge. There is no
  window resizing and no pane synchronization code in this view.
- **Merging:** `a`/`b` replace the target's line range with the source's text;
  for a zero count the insertion point is after line `START`. The merge edits
  the real buffer, then the canvas re-diffs and redraws.
- **Evil:** the buffer uses `evil-emacs-state`, so the mode map is not shadowed
  by Evil's normal-state motions.
- **Not org-mode:** org re-aligns tables and parses markup on display; a
  `special-mode` buffer with text properties gives the same visual table with
  deterministic columns and speed.

The Ediff view below is kept for word-level refinement and the conventional
two-pane workflow.

## 5a. The divider as a moving gutter (Ediff view)

Meldroid draws both sides on one canvas, so its divider is a content element and
moves with the page. A terminal has one window per side, and a window border is
frame geometry.

meldiff emulates the canvas:

- content width `W` = p90 line length of both files, clamped to 40–120;
- divider column = `W - pan` when a terminal can hold `2W + 1` columns;
  otherwise it moves toward `W` but keeps a third of the screen for the right
  pane, and never starts left of the middle;
- the left pane is resized to that column with `window-resize`; the right pane
  takes the remaining columns;
- both panes keep the same `window-hscroll`, so the divider stays at the same
  logical column while the text moves under it;
- the divider stops at `meldiff-min-pane-width` (default 10), because a window
  cannot shrink to zero.

Consequence: while panned, the panes are unequal. A pixel canvas keeps them
equal because it has one surface. On the current 64-column phone pane, 40-column
panes plus a divider (81 columns) do not fit, so the divider starts at half; a
wider terminal shows it at the smart column.

`meldiff-divider-follows-pan` turns the motion off, and `0` restores both the
pan and the split.

## 6. Wide mode

Two modes:

- **Wide/no-wrap** (default): `truncate-lines t`, `word-wrap nil`, horizontal scrolling; line starts remain aligned.
- **Wrap**: `visual-line-mode`/`word-wrap` at the window width. This is a readability mode, not a fixed-column canvas; long lines wrap independently and line alignment may be less exact.

A true fixed 40–120 column wrap with continuation rows would require a custom rendering layer. Do not build that first; use truncate/hscroll and evaluate whether terminal width is enough.

## 7. Touch behavior

The package should not add its own touch overlay. Test:

1. Open a normal text buffer, pinch/scroll; note what actually changes (font size, scroll, terminal zoom).
2. Open Ediff with meldiff, repeat.
3. If Ediff's control window consumes gestures, move/disable it or provide a command to hide it.
4. If horizontal touch scroll is not delivered to a specific window, make the active pane explicit and use `h`/`l`/`t`/`g` keys as a reliable fallback.

## 8. Folder comparison

Two options:

- `ztree-diff` for an expandable tree.
- `diff -r`/`diff --brief -r` in a dedicated buffer for a flat list.

Selecting a changed file pair should open `meldiff-compare` on the two paths. Use the package's file-pair command rather than spawning a separate app.

## 9. Meldroid handoff

`meldiff-open-in-meldroid` should pass the current two file paths to:

```text
~/bin/open-with-meldroid.sh <left> <right>
```

This is the escape hatch for pinch zoom, Canvas/WebView speed, and full paths. It should work for files; directories have their own launcher path.

## 10. Keybindings

Meldiff binds nothing globally. A common setup gives Dired a single entry
point:

```elisp
(with-eval-after-load 'dired
  (define-key dired-mode-map (kbd "e") #'meldiff-compare-dired))
```

`use-package` users get the same with `:bind (:map dired-mode-map ("e" . meldiff-compare-dired))`.
Further bindings (`C-e` for Meldroid, another key for a second diff app) are the
user's own, and the selection precedence in §6 already accepts marks from
whichever file manager you use: set `meldiff-marked-files-function` to a
function returning your marks, and meldiff compares the two most recent.

## 11. Non-goals

- WebView/xwidget in terminal Emacs.
- Replacing Ediff's merge engine.
- Pixel-exact zoom.
- Rebuilding Meldroid's Canvas in Elisp.
