;;; meldiff.el --- Fast, tuned Ediff for terminal Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Mythings

;; Author: Mythings
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: convenience, tools
;; URL: https://github.com/sameepvicky/meldiff

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify it
;; under the terms of the GNU General Public License as published by the Free
;; Software Foundation, either version 3 of the License, or (at your option)
;; any later version.
;;
;; This program is distributed in the hope that it will be useful, but WITHOUT
;; ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
;; FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
;; more details.
;;
;; You should have received a copy of the GNU General Public License along with
;; this program.  If not, see <https://www.gnu.org/licenses/>.
;;
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; meldiff is a thin, opinionated layer over Ediff for phone-sized terminal
;; Emacs.  It keeps Ediff's diff engine and merge commands, and adds:
;;
;;   - no-wrap display by default (truncate-lines, hscroll-margin 0);
;;   - one-column horizontal panning, mirrored between the two panes;
;;   - vertical scrolling mirrored between the two panes, including wheel
;;     and touch scrolling;
;;   - a wide toggle (no-wrap <-> visual-line wrapping);
;;   - top/bottom jumps, hunk navigation, and hunk copy keys available from
;;     the diff buffers themselves, not only the control panel;
;;   - folder comparison (ztree-diff when available, `diff -r' otherwise);
;;   - a handoff of the current pair to Meldroid's Canvas on Android.
;;
;; Terminal Emacs cannot do per-pane pixel pinch zoom.  Termux pinch zooms the
;; whole terminal; text-scale only works where the terminal renders variable
;; font heights.

;;; Code:

(require 'cl-lib)
(require 'dired)
(require 'dired-aux)
(require 'ediff)
(require 'seq)
(require 'subr-x)

(defvar meldiff-mode)

(defgroup meldiff nil
  "Fast, focused Ediff sessions."
  :group 'tools
  :prefix "meldiff-")

(defcustom meldiff-split-function #'split-window-horizontally
  "Function used to split the frame for a meldiff session.
The default puts the two files side by side.  Set it to
`split-window-vertically' for stacked panes on a narrow screen."
  :type 'function)

(defcustom meldiff-restore-windows t
  "Whether to restore the window configuration when a session quits."
  :type 'boolean)

(defcustom meldiff-sync-horizontal t
  "Whether horizontal scrolling is mirrored between the two panes."
  :type 'boolean)

(defcustom meldiff-sync-vertical t
  "Whether vertical scrolling is mirrored between the two panes.
This covers wheel/touch scrolling as well as keyboard scrolling."
  :type 'boolean)

(defcustom meldiff-initial-width-mode 'no-wrap
  "Initial width mode: `no-wrap' or `wrap'."
  :type '(choice (const :tag "No wrapping" no-wrap)
                 (const :tag "Visual-line wrapping" wrap)))

(defcustom meldiff-marked-files-function nil
  "Function returning files marked in an external file manager, or nil.
It is called with no arguments and should return a list of file
paths; meldiff compares the two most recent marks.  Set this when
your file manager keeps its marks in a variable of its own — for
example a function that returns that variable — and leave it nil
to use only Dired marks."
  :type '(choice (const :tag "None" nil) function)
  :group 'meldiff)

(defcustom meldiff-meldroid-command "~/bin/open-with-meldroid.sh"
  "Command used by `meldiff-open-in-meldroid'.
The default matches the wrapper installed by the Meldroid project;
set it to nil if you do not use Meldroid."
  :type '(choice (const :tag "Disabled" nil) string))

(defcustom meldiff-meldroid-enabled (eq system-type 'android)
  "Whether the Meldroid handoff is offered."
  :type 'boolean)

(defcustom meldiff-divider-follows-pan t
  "Whether the divider moves with horizontal panning.
This emulates a canvas: the divider is fixed at a logical column,
so it slides left as the view pans right.  It stops at
`meldiff-min-pane-width' because terminal windows cannot shrink to
nothing."
  :type 'boolean)

(defcustom meldiff-min-pane-width 10
  "Minimum width, in columns, kept for each pane while the divider moves."
  :type 'integer)

(defcustom meldiff-min-content-width 40
  "Lower bound for the smart content width, in columns."
  :type 'integer)

(defcustom meldiff-max-content-width 120
  "Upper bound for the smart content width, in columns."
  :type 'integer)

(defcustom meldiff-wheel-invert nil
  "Invert the direction of horizontal wheel/touch panning."
  :type 'boolean)

(defcustom meldiff-default-view 'canvas
  "Presentation used by `meldiff-compare' and `meldiff-compare-dired'.
`canvas' renders both files into one wide, read-only buffer, so the
divider can scroll off-screen and panning is uniform.  `ediff' keeps
the two-window Ediff view."
  :type '(choice (const :tag "Canvas table" canvas)
                 (const :tag "Ediff windows" ediff)))

(defcustom meldiff-canvas-widths '(auto 40 60 80 100 120)
  "Widths cycled by `meldiff-canvas-cycle-width'."
  :type '(repeat (choice (const auto) integer)))

(defvar meldiff--pending nil
  "Non-nil while a meldiff session is being started.")

(defvar meldiff--pending-files nil
  "The (LEFT RIGHT) file names of the session being started.")

(defvar meldiff--pending-buffers nil
  "The (A B) buffers of an `ediff-buffers' session being started.")

(defvar meldiff--saved-window-config nil
  "Window configuration to restore after the current session quits.")

(defvar meldiff--inhibit-sync nil
  "Non-nil while meldiff itself is moving a window.")

(defvar meldiff--active-buffers nil
  "Buffers whose `meldiff-mode' was enabled by the current session.")

(defvar meldiff--current-control nil
  "Control buffer of the most recent meldiff session.
Ediff commands run from an arbitrary buffer need this fallback.")

(defvar-local meldiff--control nil
  "Control buffer of the meldiff session this buffer belongs to.")

(defvar-local meldiff--session nil
  "Non-nil in a control buffer that meldiff created.")

(defvar-local meldiff--files nil
  "The (LEFT RIGHT) files of this session.")

(defvar-local meldiff--wrapped nil
  "Non-nil when this session uses visual-line wrapping.")

(defvar-local meldiff--content-width nil
  "Smart content width for this session, before screen clamping.")

(defvar-local meldiff--saved-settings nil
  "Display settings saved before `meldiff-mode' changed them.")

;;; Display settings

(defun meldiff--apply-display-settings ()
  "Apply meldiff's no-wrap display settings in the current buffer."
  (unless meldiff--saved-settings
    (setq meldiff--saved-settings
          (list truncate-lines word-wrap hscroll-margin hscroll-step
                (bound-and-true-p visual-line-mode))))
  (setq truncate-lines t
        word-wrap nil
        hscroll-margin 0
        hscroll-step 1)
  (when (fboundp 'visual-line-mode)
    (visual-line-mode -1)))

(defun meldiff--restore-display-settings ()
  "Restore the display settings saved by `meldiff--apply-display-settings'."
  (when meldiff--saved-settings
    (pcase-let ((`(,truncate ,wrap ,margin ,step ,visual) meldiff--saved-settings))
      (setq truncate-lines truncate
            word-wrap wrap
            hscroll-margin margin
            hscroll-step step)
      (when (fboundp 'visual-line-mode)
        (visual-line-mode (if visual 1 -1))))
    (setq meldiff--saved-settings nil)))

;;; Session lookup

(defun meldiff--control-buffer ()
  "Return the control buffer of the meldiff session at point, or nil."
  (cond
   ((and (local-variable-p 'meldiff--control)
         meldiff--control
         (buffer-live-p meldiff--control))
    meldiff--control)
   ((and meldiff--current-control
         (buffer-live-p meldiff--current-control)
         (with-current-buffer meldiff--current-control
           (bound-and-true-p meldiff--session)))
    meldiff--current-control)
   ((and (boundp 'ediff-control-buffer)
         ediff-control-buffer
         (buffer-live-p ediff-control-buffer))
    ediff-control-buffer)
   ((bound-and-true-p ediff-this-buffer-ediff-sessions)
    (seq-find #'buffer-live-p ediff-this-buffer-ediff-sessions))))

(defun meldiff--in-session-p ()
  "Return non-nil when point is in a live meldiff session."
  (and (meldiff--control-buffer)
       (with-current-buffer (meldiff--control-buffer)
         (bound-and-true-p meldiff--session))))

(defun meldiff--session-buffers ()
  "Return the live (A B) buffers of the current session."
  (let ((control (meldiff--control-buffer)))
    (when control
      (with-current-buffer control
        (delq nil (list ediff-buffer-A ediff-buffer-B))))))

(defun meldiff--session-windows ()
  "Return the live (A B) windows of the current session."
  (let ((control (meldiff--control-buffer)))
    (when control
      (with-current-buffer control
        (delq nil (list ediff-window-A ediff-window-B))))))

(defun meldiff--call (function &rest args)
  "Call FUNCTION with ARGS in the Ediff control buffer, then return."
  (let ((control (meldiff--control-buffer))
        (window (selected-window)))
    (unless control
      (user-error "No meldiff session at point"))
    (with-current-buffer control
      (apply function args))
    (when (and (window-live-p window)
               (window-frame window)
               (eq (window-frame window) (selected-frame)))
      (ignore-errors (select-window window)))))

;;; Smart width and the moving divider

(defun meldiff--percentile (sorted fraction)
  "Return the FRACTION percentile of SORTED, a list of numbers."
  (if (null sorted)
      0
    (nth (min (1- (length sorted))
              (floor (* fraction (length sorted))))
         sorted)))

(defun meldiff--line-lengths (buffers)
  "Return the length of every line in BUFFERS."
  (let (lengths)
    (dolist (buffer buffers)
      (with-current-buffer buffer
        (save-excursion
          (goto-char (point-min))
          (while (not (eobp))
            (push (- (line-end-position) (line-beginning-position)) lengths)
            (forward-line 1)))))
    lengths))

(defun meldiff--smart-width (buffers)
  "Return a p90-based content width for BUFFERS, clamped to 40-120."
  (let* ((sorted (sort (meldiff--line-lengths buffers) #'<))
         (p90 (meldiff--percentile sorted 0.9)))
    (max meldiff-min-content-width
         (min meldiff-max-content-width p90))))

(defun meldiff--base-divider (smart total)
  "Return the divider column for SMART content in TOTAL columns.
When two panes plus a divider fit, the divider sits exactly at the
smart width.  Otherwise it moves as far toward it as it can while
keeping a third of the screen (and at least `meldiff-min-pane-width')
for the right pane, and never left of the middle."
  (let ((min-right (max meldiff-min-pane-width (/ total 3)))
        (half (/ total 2)))
    (if (<= (+ (* 2 smart) 1) total)
        smart
      (max half (min smart (- total min-right))))))

(defun meldiff--side-by-side-p (left right)
  "Return non-nil when LEFT and RIGHT are side-by-side in one combination."
  (and (window-live-p left)
       (window-live-p right)
       (window-combined-p left t)
       (window-combined-p right t)
       (eq (window-parent left) (window-parent right))))

(defun meldiff--update-divider ()
  "Move the divider so it stays at a fixed logical column while panning."
  (when (and meldiff-divider-follows-pan (meldiff--in-session-p))
    (let* ((windows (meldiff--session-windows))
           (left (nth 0 windows))
           (right (nth 1 windows)))
      (when (meldiff--side-by-side-p left right)
        (let* ((control (meldiff--control-buffer))
               (smart (with-current-buffer control
                        (or meldiff--content-width
                            meldiff-min-content-width)))
               (pan (window-hscroll left))
               (total (+ (window-width left) (window-width right)))
               (min-left (min meldiff-min-pane-width (/ total 3)))
               (min-right (min meldiff-min-pane-width (/ total 3)))
               (base (meldiff--base-divider smart total))
               (target (max min-left
                            (min (- total min-right)
                                 (- base pan)))))
          (unless (= target (window-width left))
            (let ((meldiff--inhibit-sync t))
              (condition-case nil
                  (window-resize left (- target (window-width left)) t)
                (error nil))))
          ;; Resizing can recenter; do not turn that into a vertical mirror.
          (when (window-live-p left)
            (set-window-parameter left 'meldiff-last-start (window-start left)))
          (when (window-live-p right)
            (set-window-parameter right 'meldiff-last-start (window-start right))))))))

;;; Scrolling

(defun meldiff--sync-hscroll (window partner)
  "Mirror WINDOW's horizontal scroll to PARTNER."
  (when meldiff-sync-horizontal
    (let ((column (window-hscroll window)))
      (unless (= column (window-hscroll partner))
        (let ((meldiff--inhibit-sync t))
          (condition-case nil
              (set-window-hscroll partner column)
            (error nil)))))))

(defun meldiff--line-delta (old new)
  "Return the signed number of lines between OLD and NEW."
  (cond ((= old new) 0)
        ((< old new) (count-lines old new))
        (t (- (count-lines new old)))))

(defun meldiff--sync-vscroll (window partner)
  "Mirror WINDOW's vertical scroll to PARTNER.
Ediff itself recenters both panes for hunk navigation, so a partner
that moved on its own is left alone."
  (let ((new (window-start window))
        (old (window-parameter window 'meldiff-last-start))
        (partner-new (window-start partner))
        (partner-old (window-parameter partner 'meldiff-last-start)))
    (when (and old (/= new old))
      (unless (and partner-old (/= partner-new partner-old))
        (let ((delta (meldiff--line-delta old new)))
          (when (/= delta 0)
            (let ((meldiff--inhibit-sync t))
              (condition-case nil
                  (with-selected-window partner
                    (if (> delta 0)
                        (scroll-up delta)
                      (scroll-down (- delta))))
                (error nil)))))))
    (set-window-parameter window 'meldiff-last-start (window-start window))
    (set-window-parameter partner 'meldiff-last-start (window-start partner))))

(defun meldiff--sync-scroll ()
  "Mirror scrolling between the two meldiff panes."
  (unless meldiff--inhibit-sync
    (let* ((window (selected-window))
           (partner (window-parameter window 'meldiff-partner)))
      (when (and (window-live-p partner)
                 (eq (window-buffer window) (current-buffer)))
        (meldiff--sync-hscroll window partner)
        (when meldiff-sync-vertical
          (meldiff--sync-vscroll window partner))
        (meldiff--update-divider)))))

(defun meldiff-scroll-left (&optional arg)
  "Pan the view left by ARG columns (default 1).
`scroll-right' decreases `window-hscroll', which reveals the
earlier columns; this is the direction a leftward pan moves."
  (interactive "p")
  (condition-case nil
      (scroll-right (or arg 1))
    (error (message "Already at the left edge"))))

(defun meldiff-scroll-right (&optional arg)
  "Pan the view right by ARG columns (default 1).
`scroll-left' increases `window-hscroll', which reveals the later
columns; this is the direction a rightward pan moves."
  (interactive "p")
  (condition-case nil
      (scroll-left (or arg 1))
    (error (message "Already at the right edge"))))

(defun meldiff-scroll-left-fast (&optional arg)
  "Scroll the current pane left by 10 columns, or ARG times that."
  (interactive "p")
  (meldiff-scroll-left (* 10 (or arg 1))))

(defun meldiff-scroll-right-fast (&optional arg)
  "Scroll the current pane right by 10 columns, or ARG times that."
  (interactive "p")
  (meldiff-scroll-right (* 10 (or arg 1))))

(defun meldiff-wheel-left ()
  "Pan for a leftward horizontal wheel/touch event.
A leftward finger drag moves the text left, revealing later columns,
so this pans right.  Set `meldiff-wheel-invert' to reverse it."
  (interactive)
  (if meldiff-wheel-invert
      (meldiff-scroll-left)
    (meldiff-scroll-right)))

(defun meldiff-wheel-right ()
  "Pan for a rightward horizontal wheel/touch event.
A rightward finger drag moves the text right, revealing earlier
columns, so this pans left.  Set `meldiff-wheel-invert' to reverse it."
  (interactive)
  (if meldiff-wheel-invert
      (meldiff-scroll-right)
    (meldiff-scroll-left)))

(defun meldiff-reset-hscroll ()
  "Return both panes to column zero and restore the divider."
  (interactive)
  (let ((meldiff--inhibit-sync t))
    (dolist (window (meldiff--session-windows))
      (when (window-live-p window)
        (set-window-hscroll window 0))))
  (meldiff--update-divider)
  (message "meldiff: column 0"))

(defun meldiff-goto-top ()
  "Move both panes to the top of their buffers."
  (interactive)
  (let ((meldiff--inhibit-sync t))
    (dolist (window (meldiff--session-windows))
      (when (window-live-p window)
        (with-selected-window window
          (goto-char (point-min))
          (recenter 0))
        (set-window-parameter window 'meldiff-last-start (window-start window))))))

(defun meldiff-goto-bottom ()
  "Move both panes to the bottom of their buffers."
  (interactive)
  (let ((meldiff--inhibit-sync t))
    (dolist (window (meldiff--session-windows))
      (when (window-live-p window)
        (with-selected-window window
          (goto-char (point-max))
          (recenter -1))
        (set-window-parameter window 'meldiff-last-start (window-start window))))))

;;; Width

(defun meldiff--wrapped-p ()
  "Return non-nil when the current session uses visual-line wrapping."
  (let ((control (meldiff--control-buffer)))
    (and control
         (with-current-buffer control
           (bound-and-true-p meldiff--wrapped)))))

(defun meldiff-toggle-width ()
  "Toggle between no-wrap and visual-line wrapping in both panes."
  (interactive)
  (let ((control (meldiff--control-buffer)))
    (unless control
      (user-error "No meldiff session at point"))
    (let* ((wrap (not (with-current-buffer control
                        (bound-and-true-p meldiff--wrapped))))
           (buffers (meldiff--session-buffers)))
      (dolist (buffer buffers)
        (with-current-buffer buffer
          (if wrap
              (progn
                (setq truncate-lines nil
                      word-wrap t)
                (when (fboundp 'visual-line-mode)
                  (visual-line-mode 1)))
            (when (fboundp 'visual-line-mode)
              (visual-line-mode -1))
            (setq truncate-lines t
                  word-wrap nil))))
      (with-current-buffer control
        (setq meldiff--wrapped wrap))
      (meldiff-reset-hscroll)
      (message "meldiff: %s" (if wrap "wrapped" "no-wrap (h/l to pan)")))))

;;; Ediff commands from the diff buffers

(defun meldiff-next-change (&optional arg)
  "Go to the next difference, ARG times."
  (interactive "p")
  (meldiff--call #'ediff-next-difference (or arg 1)))

(defun meldiff-previous-change (&optional arg)
  "Go to the previous difference, ARG times."
  (interactive "p")
  (meldiff--call #'ediff-previous-difference (or arg 1)))

(defun meldiff-copy-a-to-b ()
  "Copy the current difference from A to B."
  (interactive)
  (meldiff--call #'ediff-copy-A-to-B nil))

(defun meldiff-copy-b-to-a ()
  "Copy the current difference from B to A."
  (interactive)
  (meldiff--call #'ediff-copy-B-to-A nil))

(defun meldiff-refine ()
  "Refine (or un-refine) the current difference word by word."
  (interactive)
  (meldiff--call #'ediff-make-or-kill-fine-diffs))

(defun meldiff-zoom-in ()
  "Increase text scale in both panes.
Terminal Emacs usually renders one font height, so this may have no
visible effect there; Termux pinch zooms the whole terminal instead."
  (interactive)
  (meldiff--text-scale 1))

(defun meldiff-zoom-out ()
  "Decrease text scale in both panes.
See `meldiff-zoom-in' for the terminal caveat."
  (interactive)
  (meldiff--text-scale -1))

(defun meldiff--text-scale (delta)
  "Adjust text scale by DELTA in both panes."
  (dolist (buffer (meldiff--session-buffers))
    (with-current-buffer buffer
      (text-scale-adjust delta))))

;;; Control panel

(defun meldiff-toggle-control-panel ()
  "Show or hide the Ediff control panel window."
  (interactive)
  (let ((control (meldiff--control-buffer)))
    (unless control
      (user-error "No meldiff session at point"))
    (let ((window (get-buffer-window control)))
      (if window
          (condition-case nil
              (delete-window window)
            (error (message "Cannot hide the only window")))
        (display-buffer control)))))

;;; Meldroid handoff

(defun meldiff--session-files ()
  "Return the (LEFT RIGHT) file names of the current session."
  (let ((control (meldiff--control-buffer)))
    (cond
     ((and control
           (with-current-buffer control
             (bound-and-true-p meldiff--files)))
      (with-current-buffer control meldiff--files))
     ((meldiff--session-buffers)
      (mapcar (lambda (buffer)
                (with-current-buffer buffer
                  (or buffer-file-name
                      (bound-and-true-p ediff-file-name))))
              (meldiff--session-buffers))))))

(defun meldiff-open-in-meldroid ()
  "Open the current file pair in Meldroid's Canvas."
  (interactive)
  (unless meldiff-meldroid-enabled
    (user-error "Meldroid handoff is disabled (see `meldiff-meldroid-enabled')"))
  (let ((files (meldiff--session-files)))
    (unless (and files (car files) (cadr files))
      (user-error "The session is not visiting two files"))
    (unless meldiff-meldroid-command
      (user-error "Set `meldiff-meldroid-command' to the Meldroid launcher"))
    (let ((script (expand-file-name meldiff-meldroid-command)))
      (unless (file-executable-p script)
        (user-error "Meldroid launcher not found: %s" script))
      (let ((process (start-process "meldiff-meldroid" nil
                                    script (car files) (cadr files))))
        (set-process-query-on-exit-flag process nil)
        (message "meldiff: opening in Meldroid")))))

;;; Quit

(defun meldiff-quit ()
  "Quit the session without the confirmation prompt."
  (interactive)
  (let ((control (meldiff--control-buffer)))
    (unless control
      (user-error "No meldiff session at point"))
    (with-current-buffer control
      (setq-local ediff-keep-variants t))
    (meldiff--call #'ediff-really-quit nil)))

;;; Setup and teardown

(defun meldiff--restore-windows ()
  "Restore the window configuration saved for this session."
  (remove-hook 'ediff-after-quit-hook-internal #'meldiff--restore-windows)
  (dolist (buffer meldiff--active-buffers)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when meldiff-mode
          (meldiff-mode -1)))))
  (setq meldiff--active-buffers nil)
  (setq meldiff--current-control nil)
  (when (and meldiff-restore-windows
             meldiff--saved-window-config
             (window-configuration-p meldiff--saved-window-config))
    (set-window-configuration meldiff--saved-window-config))
  (setq meldiff--saved-window-config nil))

(defun meldiff--setup-session ()
  "Finish setting up a session started through meldiff."
  (when meldiff--pending
    (setq meldiff--pending nil)
    (let ((control (current-buffer))
          (buffers (delq nil (list ediff-buffer-A ediff-buffer-B)))
          (windows (delq nil (list ediff-window-A ediff-window-B)))
          (files (or meldiff--pending-files
                     (mapcar (lambda (buffer)
                               (with-current-buffer buffer
                                 buffer-file-name))
                             meldiff--pending-buffers))))
      (setq-local meldiff--session t)
      (setq meldiff--current-control control)
      (setq-local meldiff--files files)
      (setq-local meldiff--content-width
                  (when buffers (meldiff--smart-width buffers)))
      (setq-local meldiff--wrapped (eq meldiff-initial-width-mode 'wrap))
      (setq-local ediff-keep-variants t)
      (setq-local ediff-auto-refine 'on)
      (setq meldiff--active-buffers buffers)
      ;; Enable the tuned mode in both panes.
      (dolist (buffer buffers)
        (with-current-buffer buffer
          (setq-local meldiff--control control)
          (meldiff-mode 1)
          (setq truncate-lines (not (eq meldiff-initial-width-mode 'wrap))
                word-wrap (eq meldiff-initial-width-mode 'wrap))
          (when (and (eq meldiff-initial-width-mode 'wrap)
                     (fboundp 'visual-line-mode))
            (visual-line-mode 1))))
      ;; Pair the windows.
      (when (= (length windows) 2)
        (let ((a (nth 0 windows))
              (b (nth 1 windows)))
          (set-window-parameter a 'meldiff-partner b)
          (set-window-parameter b 'meldiff-partner a)
          (set-window-parameter a 'meldiff-last-start (window-start a))
          (set-window-parameter b 'meldiff-last-start (window-start b))
          (set-window-parameter a 'meldiff-side 'A)
          (set-window-parameter b 'meldiff-side 'B)
          (meldiff--update-divider)))
      ;; The control panel is often too small to be useful on a phone, but
      ;; it is left visible: it is Ediff's own discoverable surface.
      (message "meldiff: %s | n/p hunk, h/l pan, t/g ends, z wrap, q quit"
               (if (and files (car files))
                   (format "%s vs %s"
                           (file-name-nondirectory (car files))
                           (file-name-nondirectory (cadr files)))
                 "Ediff session")))))

(defun meldiff--start (starter)
  "Run STARTER (a function) as a meldiff session."
  (setq meldiff--saved-window-config (current-window-configuration))
  (add-hook 'ediff-after-quit-hook-internal #'meldiff--restore-windows)
  (let ((meldiff--pending t)
        (ediff-split-window-function meldiff-split-function)
        (ediff-window-setup-function #'ediff-setup-windows-plain))
    (condition-case err
        (funcall starter)
      (error
       (remove-hook 'ediff-after-quit-hook-internal #'meldiff--restore-windows)
       (setq meldiff--saved-window-config nil)
       (signal (car err) (cdr err))))))

;;; Entry points and selection

(defun meldiff--external-pair ()
  "Return the last two regular files marked externally, or nil."
  (let ((marks (and (functionp meldiff-marked-files-function)
                    (ignore-errors (funcall meldiff-marked-files-function))))
        (files nil))
    (setq files (seq-filter (lambda (path)
                              (and (stringp path) (file-regular-p path)))
                            marks))
    (when (>= (length files) 2)
      (list (nth 1 files) (nth 0 files)))))

(defun meldiff--select-pair ()
  "Return two files from external marks, Dired marks, windows, or a prompt.
The precedence is the one used by common Dired/Ediff wrappers: the
two most recent external marks, then two Dired marks, then the
current file plus a prompt."
  (let* ((yazi (meldiff--external-pair))
         (dired-files (ignore-errors (dired-get-marked-files)))
         (file-a nil)
         (file-b nil))
    (cond
     (yazi
      (setq file-a (nth 0 yazi)
            file-b (nth 1 yazi)))
     ((>= (length dired-files) 2)
      (setq file-a (nth 0 dired-files)
            file-b (nth 1 dired-files)))
     (t
      (setq file-a (car dired-files))
      (let ((other (next-window)))
        (when (and (not (eq other (selected-window)))
                   (with-current-buffer (window-buffer other)
                     (derived-mode-p 'dired-mode)))
          (with-current-buffer (window-buffer other)
            (setq file-b (car (dired-get-marked-files))))))
      (unless file-b
        (setq file-b (read-file-name
                      "Compare with: "
                      (and (fboundp 'dired-dwim-target-directory)
                           (dired-dwim-target-directory)))))))
    (unless (and file-a file-b)
      (user-error "Could not determine two files to compare"))
    (when (or (file-directory-p file-a) (file-directory-p file-b))
      (user-error "Both selections must be files; use `meldiff-folder-compare'"))
    (list file-a file-b)))

(defun meldiff--present (left right)
  "Show LEFT and RIGHT using `meldiff-default-view'."
  (if (eq meldiff-default-view 'canvas)
      (meldiff-canvas-compare left right)
    (meldiff--compare-files left right)))

(defun meldiff--present-buffers (buffer-a buffer-b)
  "Show BUFFER-A and BUFFER-B using `meldiff-default-view'."
  (if (eq meldiff-default-view 'canvas)
      (meldiff-canvas--start buffer-a buffer-b)
    (let ((meldiff--pending-buffers (list buffer-a buffer-b)))
      (meldiff--start
       (lambda ()
         (ediff-buffers buffer-a buffer-b))))))

;;;###autoload
(defun meldiff-compare (left right)
  "Compare two files with meldiff."
  (interactive
   (list (read-file-name "Compare A: " nil nil t)
         (read-file-name "Compare B: " nil nil t)))
  (meldiff--present left right))

(defun meldiff--compare-files (left right)
  "Compare LEFT and RIGHT with the tuned meldiff Ediff setup."
  (let ((left (expand-file-name left))
        (right (expand-file-name right)))
    (unless (file-readable-p left)
      (user-error "Not a readable file: %s" left))
    (unless (file-readable-p right)
      (user-error "Not a readable file: %s" right))
    (when (or (file-directory-p left) (file-directory-p right))
      (user-error "Use `meldiff-folder-compare' for directories"))
    (let ((meldiff--pending-files (list left right)))
      (meldiff--start
       (lambda ()
         (ediff-files left right))))))

;;;###autoload
(defun meldiff-ediff-compare (left right)
  "Compare LEFT and RIGHT in the two-window Ediff view."
  (interactive
   (list (read-file-name "Compare A: " nil nil t)
         (read-file-name "Compare B: " nil nil t)))
  (meldiff--compare-files left right))

;;;###autoload
(defun meldiff-compare-buffers (buffer-a buffer-b)
  "Compare BUFFER-A and BUFFER-B with meldiff."
  (interactive
   (list (read-buffer "Buffer A: " (other-buffer) t)
         (read-buffer "Buffer B: " (other-buffer) t)))
  (let ((buffer-a (get-buffer buffer-a))
        (buffer-b (get-buffer buffer-b)))
    (unless (and buffer-a buffer-b)
      (user-error "Both arguments must be live buffers"))
    (meldiff--present-buffers buffer-a buffer-b)))

;;;###autoload
(defun meldiff-compare-dired ()
  "Compare the Dired/Yazi selection with meldiff."
  (interactive)
  (let ((pair (meldiff--select-pair)))
    (meldiff--present (nth 0 pair) (nth 1 pair))))

;;;###autoload
(defun meldiff-canvas-dired ()
  "Compare the Dired/Yazi selection in the meldiff canvas."
  (interactive)
  (let ((pair (meldiff--select-pair)))
    (meldiff-canvas-compare (nth 0 pair) (nth 1 pair))))

;;; Canvas view --- one buffer, two sides, free panning

(declare-function evil-emacs-state "evil" (&optional arg))
(declare-function evil-set-initial-state "evil" (mode state))

(defface meldiff-canvas-separator
  '((t :inherit shadow))
  "Face for the divider in the canvas view.")

(defface meldiff-canvas-line-number
  '((t :inherit shadow))
  "Face for the line-number gutters in the canvas view.")

(defvar-local meldiff-canvas--left nil
  "Left source buffer of the canvas.")

(defvar-local meldiff-canvas--right nil
  "Right source buffer of the canvas.")

(defvar-local meldiff-canvas--width nil
  "Fixed content width, or nil for the smart width.")

(defvar-local meldiff-canvas--width-current nil
  "Content width used by the last render.")

(defvar-local meldiff-canvas--number-width nil
  "Line-number gutter width used by the last render.")

(defvar-local meldiff-canvas--hunks nil
  "Diff hunks as (A-START A-COUNT B-START B-COUNT).")

(defvar-local meldiff-canvas--hunk-positions nil
  "Alist of (HUNK-INDEX . START-POSITION) in the canvas buffer.")

(defvar-local meldiff-canvas--current nil
  "Current hunk index, or nil when there are no differences.")

(defvar-local meldiff-canvas--return-config nil
  "Window configuration to restore when the canvas quits.")

(defun meldiff-canvas--short-name (buffer)
  "Return a short display name for BUFFER."
  (if (buffer-live-p buffer)
      (file-name-nondirectory
       (or (buffer-file-name buffer) (buffer-name buffer)))
    "?"))

(defun meldiff-canvas--buffer-name (left right)
  "Return the canvas buffer name for LEFT and RIGHT."
  (format "*meldiff: %s | %s*"
          (meldiff-canvas--short-name left)
          (meldiff-canvas--short-name right)))

(defun meldiff-canvas--expand-tabs (string)
  "Expand tabs in STRING using `tab-width'."
  (let ((width (max 1 (default-value 'tab-width)))
        (column 0)
        (parts nil))
    (dolist (char (string-to-list string))
      (if (eq char ?\t)
          (let ((spaces (- width (% column width))))
            (push (make-string spaces ?\s) parts)
            (setq column (+ column spaces)))
        (push (char-to-string char) parts)
        (setq column (+ column (char-width char)))))
    (apply #'concat (nreverse parts))))

(defun meldiff-canvas--chunks (string width)
  "Split STRING into display-width chunks of at most WIDTH columns."
  (if (or (null string) (string-empty-p string))
      (list "")
    (let ((chunks nil)
          (current nil)
          (used 0))
      (dolist (char (string-to-list string))
        (let ((char-width (char-width char)))
          (when (and (> used 0) (> (+ used char-width) width))
            (push (apply #'string (nreverse current)) chunks)
            (setq current nil used 0))
          (push char current)
          (setq used (+ used char-width))))
      (push (apply #'string (nreverse current)) chunks)
      (nreverse chunks))))

(defun meldiff-canvas--lines (buffer)
  "Return BUFFER's lines as tab-expanded strings."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (let (lines)
        (while (not (eobp))
          (push (meldiff-canvas--expand-tabs
                 (buffer-substring-no-properties
                  (line-beginning-position) (line-end-position)))
                lines)
          (forward-line 1))
        (nreverse lines)))))

(defun meldiff-canvas--parse-range (token)
  "Parse TOKEN like \"-2\" or \"-2,3\" into (START COUNT)."
  (let* ((body (if (and (stringp token) (> (length token) 1))
                   (substring token 1)
                 "0"))
         (comma (string-match "," body)))
    (if comma
        (list (string-to-number (substring body 0 comma))
              (string-to-number (substring body (1+ comma))))
      (list (string-to-number body) 1))))

(defun meldiff-canvas--parse-hunks (output)
  "Parse unified-diff OUTPUT into hunk ranges."
  (let (hunks)
    (dolist (line (split-string output "\n" t))
      (when (string-prefix-p "@@ " line)
        (let* ((end (string-match " @@" line 3))
               (body (if end (substring line 3 end) (substring line 3)))
               (parts (split-string body " " t)))
          (when (>= (length parts) 2)
            (let ((a (meldiff-canvas--parse-range (nth 0 parts)))
                  (b (meldiff-canvas--parse-range (nth 1 parts))))
              (push (list (nth 0 a) (nth 1 a) (nth 0 b) (nth 1 b))
                    hunks))))))
    (nreverse hunks)))

(defun meldiff-canvas--diff (left right)
  "Return the hunks between buffers LEFT and RIGHT.
Each hunk is (A-START A-COUNT B-START B-COUNT), 1-based."
  (let ((file-a (make-temp-file "meldiff-a-"))
        (file-b (make-temp-file "meldiff-b-"))
        (coding-system-for-write 'utf-8-unix)
        (output nil))
    (unwind-protect
        (progn
          (with-current-buffer left
            (write-region (point-min) (point-max) file-a nil 'silent))
          (with-current-buffer right
            (write-region (point-min) (point-max) file-b nil 'silent))
          (with-temp-buffer
            (process-file "diff" nil t nil "-U0" "--text" file-a file-b)
            (setq output (buffer-string))))
      (ignore-errors (delete-file file-a))
      (ignore-errors (delete-file file-b)))
    (meldiff-canvas--parse-hunks output)))

(defun meldiff-canvas--align (a-lines b-lines hunks)
  "Return aligned rows (LEFT RIGHT HUNK LEFT-LINE RIGHT-LINE)."
  (let ((rows nil)
        (a-pos 1)
        (b-pos 1)
        (index 0))
    (dolist (hunk hunks)
      (pcase-let ((`(,a-start ,a-count ,b-start ,b-count) hunk))
        (let* ((a-prefix (if (> a-count 0) (1- a-start) a-start))
               (common (- a-prefix (1- a-pos))))
          (dotimes (_ (max 0 common))
            (push (list (or (nth (1- a-pos) a-lines) "")
                        (or (nth (1- b-pos) b-lines) "")
                        nil a-pos b-pos)
                  rows)
            (setq a-pos (1+ a-pos)
                  b-pos (1+ b-pos)))
          (dotimes (i (max a-count b-count))
            (push (list (if (< i a-count)
                            (or (nth (+ a-start i -1) a-lines) "")
                          "")
                        (if (< i b-count)
                            (or (nth (+ b-start i -1) b-lines) "")
                          "")
                        index
                        (and (< i a-count) (+ a-start i))
                        (and (< i b-count) (+ b-start i)))
                  rows)))
        (setq a-pos (if (> a-count 0) (+ a-start a-count) (1+ a-start)))
        (setq b-pos (if (> b-count 0) (+ b-start b-count) (1+ b-start)))
        (setq index (1+ index))))
    (while (and (<= a-pos (length a-lines))
                (<= b-pos (length b-lines)))
      (push (list (nth (1- a-pos) a-lines) (nth (1- b-pos) b-lines)
                  nil a-pos b-pos)
            rows)
      (setq a-pos (1+ a-pos)
            b-pos (1+ b-pos)))
    (while (<= a-pos (length a-lines))
      (push (list (nth (1- a-pos) a-lines) "" nil a-pos nil) rows)
      (setq a-pos (1+ a-pos)))
    (while (<= b-pos (length b-lines))
      (push (list "" (nth (1- b-pos) b-lines) nil nil b-pos) rows)
      (setq b-pos (1+ b-pos)))
    (nreverse rows)))

(defun meldiff-canvas--gutter (number width)
  "Return a line-number gutter for NUMBER padded to WIDTH digits."
  (if number
      (format (format "%%%dd " width) number)
    (make-string (1+ width) ?\s)))

(defun meldiff-canvas--width-value ()
  "Return the content width for the current canvas."
  (or meldiff-canvas--width
      (max meldiff-min-content-width
           (meldiff--smart-width
            (list meldiff-canvas--left meldiff-canvas--right)))))

(defun meldiff-canvas--header ()
  "Return the canvas header line."
  (let* ((left (meldiff-canvas--short-name meldiff-canvas--left))
         (right (meldiff-canvas--short-name meldiff-canvas--right))
         (status (cond ((null meldiff-canvas--hunks) "identical")
                       (meldiff-canvas--current
                        (format "%d/%d"
                                (1+ meldiff-canvas--current)
                                (length meldiff-canvas--hunks)))
                       (t (format "%d differences"
                                  (length meldiff-canvas--hunks))))))
    (propertize
     (format " meldiff  L:%s  R:%s  %s  w%d "
             (truncate-string-to-width left 12 nil nil "…")
             (truncate-string-to-width right 12 nil nil "…")
             status
             (or meldiff-canvas--width-current 0))
     'face 'mode-line)))

(defun meldiff-canvas--hunk-range (index)
  "Return (START . END) in the canvas for hunk INDEX."
  (let ((entry (assoc index meldiff-canvas--hunk-positions)))
    (when entry
      (cons (nth 1 entry) (nth 2 entry)))))

(defun meldiff-canvas--render (&optional hunk)
  "Render the canvas, keeping HUNK current when possible."
  (let* ((width (meldiff-canvas--width-value))
         (a-lines (meldiff-canvas--lines meldiff-canvas--left))
         (b-lines (meldiff-canvas--lines meldiff-canvas--right))
         (hunks (meldiff-canvas--diff meldiff-canvas--left meldiff-canvas--right))
         (rows (meldiff-canvas--align a-lines b-lines hunks))
         (number-width (max 3 (length (number-to-string
                                       (max 1 (length a-lines) (length b-lines))))))
         (gutter-width (1+ number-width)))
    (setq meldiff-canvas--width-current width
          meldiff-canvas--number-width number-width
          meldiff-canvas--hunks hunks)
    (let ((inhibit-read-only t)
          (inhibit-modification-hooks t)
          (positions nil))
      (erase-buffer)
      (dolist (row rows)
        (let* ((left-text (nth 0 row))
               (right-text (nth 1 row))
               (hunk (nth 2 row))
               (left-number (nth 3 row))
               (right-number (nth 4 row))
               (left-chunks (meldiff-canvas--chunks left-text width))
               (right-chunks (meldiff-canvas--chunks right-text width))
               (height (max 1 (length left-chunks) (length right-chunks))))
          (dotimes (i height)
            (let* ((start (point))
                   (left-chunk (or (nth i left-chunks) ""))
                   (right-chunk (or (nth i right-chunks) ""))
                   (left-face (and hunk 'diff-removed))
                   (right-face (and hunk 'diff-added)))
              (insert (propertize
                       (if (= i 0)
                           (meldiff-canvas--gutter left-number number-width)
                         (make-string gutter-width ?\s))
                       'face 'meldiff-canvas-line-number))
              (insert (if left-face
                          (propertize left-chunk 'face left-face)
                        left-chunk))
              (insert (make-string (max 0 (- width (string-width left-chunk)))
                                   ?\s))
              (insert (propertize "│" 'face 'meldiff-canvas-separator))
              (insert (propertize
                       (if (= i 0)
                           (meldiff-canvas--gutter right-number number-width)
                         (make-string gutter-width ?\s))
                       'face 'meldiff-canvas-line-number))
              (insert (if right-face
                          (propertize right-chunk 'face right-face)
                        right-chunk))
              (insert "\n")
              (when hunk
                (let ((entry (assoc hunk positions)))
                  (if entry
                      ;; Subsequent rows of the same hunk extend its end.
                      (setcar (cddr entry) (point))
                    (push (list hunk start (point)) positions))))
              (add-text-properties start (point)
                                   (list 'meldiff-canvas-hunk hunk))))))
      (setq meldiff-canvas--hunk-positions (nreverse positions)))
    (setq meldiff-canvas--current
          (when hunks
            (max 0 (min (or hunk 0) (1- (length hunks))))))
    (force-mode-line-update t)
    (goto-char (point-min))
    nil))

(defun meldiff-canvas--hunk-at-point ()
  "Return the hunk index at point, or the current hunk."
  (let ((at (get-text-property (point) 'meldiff-canvas-hunk)))
    (cond (at at)
          (meldiff-canvas--current meldiff-canvas--current)
          (t (user-error "Move to a difference first")))))

(defun meldiff-canvas--goto-hunk (index &optional no-recenter)
  "Move to hunk INDEX, unless NO-RECENTER."
  (unless meldiff-canvas--hunks
    (user-error "No differences"))
  (setq meldiff-canvas--current
        (max 0 (min index (1- (length meldiff-canvas--hunks)))))
  (force-mode-line-update t)
  (let ((range (meldiff-canvas--hunk-range meldiff-canvas--current)))
    (when range
      (goto-char (car range))
      (unless no-recenter
        (recenter 2)))))

(defun meldiff-canvas-next-hunk (&optional arg)
  "Move to the next difference, ARG times."
  (interactive "p")
  (unless meldiff-canvas--hunks
    (user-error "No differences"))
  (let* ((last (1- (length meldiff-canvas--hunks)))
         (next (+ (or meldiff-canvas--current 0) (or arg 1))))
    (if (> next last)
        (user-error "At the last difference")
      (meldiff-canvas--goto-hunk next))))

(defun meldiff-canvas-previous-hunk (&optional arg)
  "Move to the previous difference, ARG times."
  (interactive "p")
  (unless meldiff-canvas--hunks
    (user-error "No differences"))
  (let ((next (- (or meldiff-canvas--current 0) (or arg 1))))
    (if (< next 0)
        (user-error "At the first difference")
      (meldiff-canvas--goto-hunk next))))

(defun meldiff-canvas--line-pos (line)
  "Return the position of the start of 1-based LINE; 0 means point-min."
  (save-excursion
    (goto-char (point-min))
    (forward-line (max 0 (1- line)))
    (point)))

(defun meldiff-canvas--text (buffer start count)
  "Return COUNT lines from BUFFER starting at 1-based START.
A trailing newline is added when the last line of the file lacks one,
so a copied range always ends on a line boundary."
  (with-current-buffer buffer
    (if (<= count 0)
        ""
      (let ((text (buffer-substring-no-properties
                   (meldiff-canvas--line-pos start)
                   (meldiff-canvas--line-pos (+ start count)))))
        (if (or (string-empty-p text) (string-suffix-p "\n" text))
            text
          (concat text "\n"))))))

(defun meldiff-canvas--replace (buffer start count text)
  "Replace COUNT lines at START in BUFFER with TEXT.
When COUNT is zero, insert after line START."
  (with-current-buffer buffer
    (let* ((beg (if (> count 0)
                    (meldiff-canvas--line-pos start)
                  (meldiff-canvas--line-pos (1+ start))))
           (end (if (> count 0)
                    (meldiff-canvas--line-pos (+ start count))
                  beg)))
      (goto-char beg)
      (delete-region beg end)
      (insert text))))

(defun meldiff-canvas-copy-a-to-b ()
  "Copy the difference at point from the left file to the right."
  (interactive)
  (let* ((index (meldiff-canvas--hunk-at-point))
         (hunk (nth index meldiff-canvas--hunks)))
    (unless hunk
      (user-error "No difference at point"))
    (pcase-let ((`(,a-start ,a-count ,b-start ,b-count) hunk))
      (meldiff-canvas--replace
       meldiff-canvas--right b-start b-count
       (meldiff-canvas--text meldiff-canvas--left a-start a-count)))
    (meldiff-canvas--render index)
    (if meldiff-canvas--current
        (meldiff-canvas--goto-hunk meldiff-canvas--current)
      (goto-char (point-min)))
    (message "meldiff: copied A to B")))

(defun meldiff-canvas-copy-b-to-a ()
  "Copy the difference at point from the right file to the left."
  (interactive)
  (let* ((index (meldiff-canvas--hunk-at-point))
         (hunk (nth index meldiff-canvas--hunks)))
    (unless hunk
      (user-error "No difference at point"))
    (pcase-let ((`(,a-start ,a-count ,b-start ,b-count) hunk))
      (meldiff-canvas--replace
       meldiff-canvas--left a-start a-count
       (meldiff-canvas--text meldiff-canvas--right b-start b-count)))
    (meldiff-canvas--render index)
    (if meldiff-canvas--current
        (meldiff-canvas--goto-hunk meldiff-canvas--current)
      (goto-char (point-min)))
    (message "meldiff: copied B to A")))

(defun meldiff-canvas-refresh ()
  "Recompute the diff and redraw the canvas."
  (interactive)
  (meldiff-canvas--render meldiff-canvas--current)
  (if meldiff-canvas--current
      (meldiff-canvas--goto-hunk meldiff-canvas--current)
    (goto-char (point-min)))
  (message "meldiff: refreshed"))

(defun meldiff-canvas-cycle-width ()
  "Cycle the canvas content width, re-wrapping both sides."
  (interactive)
  (let* ((options meldiff-canvas-widths)
         (current (or meldiff-canvas--width 'auto))
         (position (cl-position current options :test #'equal))
         (next (nth (mod (1+ (or position 0)) (length options)) options)))
    (setq meldiff-canvas--width (unless (eq next 'auto) next))
    (meldiff-canvas--render meldiff-canvas--current)
    (if meldiff-canvas--current
        (meldiff-canvas--goto-hunk meldiff-canvas--current t)
      (goto-char (point-min)))
    (message "meldiff width: %s" (or next "auto"))))

(defun meldiff-canvas-reset-hscroll ()
  "Return the canvas to column zero."
  (interactive)
  (set-window-hscroll (selected-window) 0)
  (message "meldiff: column 0"))

(defun meldiff-canvas-goto-top ()
  "Go to the top of the canvas."
  (interactive)
  (goto-char (point-min))
  (recenter 0))

(defun meldiff-canvas-goto-bottom ()
  "Go to the bottom of the canvas."
  (interactive)
  (goto-char (point-max))
  (recenter -1))

(defun meldiff-canvas-scroll-backward (&optional arg)
  "Scroll the canvas view up ten times ARG lines."
  (interactive "p")
  (condition-case nil
      (scroll-down (* 10 (or arg 1)))
    (beginning-of-buffer
     (goto-char (point-min))
     (recenter 0))
    (error (message "At the beginning of the canvas"))))

(defun meldiff-canvas-scroll-forward (&optional arg)
  "Scroll the canvas view down ten times ARG lines."
  (interactive "p")
  (condition-case nil
      (scroll-up (* 10 (or arg 1)))
    (end-of-buffer
     ;; Do not leave blank rows below the last line.
     (goto-char (point-max))
     (recenter -1))
    (error (message "At the end of the canvas"))))

(defun meldiff-canvas-reload ()
  "Re-read both files from disk, asking before discarding changes."
  (interactive)
  (let ((buffers (list meldiff-canvas--left meldiff-canvas--right)))
    (when (seq-some (lambda (buffer)
                      (and (buffer-live-p buffer)
                           (buffer-modified-p buffer)))
                    buffers)
      (unless (y-or-n-p "Discard unsaved changes and reload both files? ")
        (user-error "Reload cancelled")))
    (dolist (buffer buffers)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (if (buffer-file-name buffer)
              (condition-case err
                  (revert-buffer t t t)
                (error
                 (message "meldiff: could not reload %s: %s"
                          (buffer-name buffer)
                          (error-message-string err))))
            (message "meldiff: %s is not visiting a file"
                     (buffer-name buffer))))))
    (meldiff-canvas--render meldiff-canvas--current)
    (if meldiff-canvas--current
        (meldiff-canvas--goto-hunk meldiff-canvas--current)
      (goto-char (point-min)))
    (message "meldiff: reloaded from disk")))

(defun meldiff-canvas-save ()
  "Save both files of the canvas."
  (interactive)
  (dolist (buffer (list meldiff-canvas--left meldiff-canvas--right))
    (when (and (buffer-live-p buffer)
               (buffer-modified-p buffer)
               (buffer-file-name buffer))
      (with-current-buffer buffer
        (save-buffer))))
  (message "meldiff: saved"))

(defun meldiff-canvas-open-in-meldroid ()
  "Open the canvas pair in Meldroid's Canvas."
  (interactive)
  (unless meldiff-meldroid-enabled
    (user-error "Meldroid handoff is disabled"))
  (let ((left (and (buffer-live-p meldiff-canvas--left)
                   (buffer-file-name meldiff-canvas--left)))
        (right (and (buffer-live-p meldiff-canvas--right)
                    (buffer-file-name meldiff-canvas--right))))
    (unless (and left right)
      (user-error "The canvas pair is not visiting two files"))
    (when (or (buffer-modified-p meldiff-canvas--left)
              (buffer-modified-p meldiff-canvas--right))
      (when (y-or-n-p "Save changes before opening Meldroid? ")
        (meldiff-canvas-save)))
    (let ((script (expand-file-name meldiff-meldroid-command)))
      (unless (file-executable-p script)
        (user-error "Meldroid launcher not found: %s" script))
      (let ((process (start-process "meldiff-meldroid" nil script left right)))
        (set-process-query-on-exit-flag process nil)
        (message "meldiff: opening in Meldroid")))))

(defun meldiff-canvas-quit ()
  "Quit the canvas, optionally save, restore the layout, and close the pair.
Both file buffers opened for the comparison are killed afterwards, so
a diff does not leave buffers behind."
  (interactive)
  (let ((left meldiff-canvas--left)
        (right meldiff-canvas--right)
        (config meldiff-canvas--return-config))
    (when (or (and (buffer-live-p left) (buffer-modified-p left))
              (and (buffer-live-p right) (buffer-modified-p right)))
      (if (y-or-n-p "Save changes before quitting? ")
          (progn
            (meldiff-canvas-save)
            (when (or (and (buffer-live-p left) (buffer-modified-p left))
                      (and (buffer-live-p right) (buffer-modified-p right)))
              (user-error "Save failed; quit cancelled")))
        ;; Explicit discard: clear the flag so kill-buffer does not ask again.
        (dolist (buffer (list left right))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer
              (set-buffer-modified-p nil))))))
    (set-buffer-modified-p nil)
    (kill-buffer (current-buffer))
    (when (and config (window-configuration-p config))
      (set-window-configuration config))
    (dolist (buffer (list left right))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(defvar meldiff-canvas-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "n") #'meldiff-canvas-next-hunk)
    (define-key map (kbd "p") #'meldiff-canvas-previous-hunk)
    (define-key map (kbd "a") #'meldiff-canvas-copy-a-to-b)
    (define-key map (kbd "b") #'meldiff-canvas-copy-b-to-a)
    (define-key map (kbd "h") #'meldiff-scroll-left)
    (define-key map (kbd "l") #'meldiff-scroll-right)
    (define-key map (kbd "H") #'meldiff-scroll-left-fast)
    (define-key map (kbd "L") #'meldiff-scroll-right-fast)
    (define-key map (kbd "0") #'meldiff-canvas-reset-hscroll)
    ;; Arrows move the viewport by ten columns or rows, not one.
    (define-key map [up] #'meldiff-canvas-scroll-backward)
    (define-key map [down] #'meldiff-canvas-scroll-forward)
    (define-key map [left] #'meldiff-scroll-left-fast)
    (define-key map [right] #'meldiff-scroll-right-fast)
    (define-key map (kbd "R") #'meldiff-canvas-reload)
    (define-key map [wheel-left] #'meldiff-wheel-left)
    (define-key map [wheel-right] #'meldiff-wheel-right)
    (define-key map [mouse-6] #'meldiff-wheel-left)
    (define-key map [mouse-7] #'meldiff-wheel-right)
    (define-key map [S-wheel-up] #'meldiff-wheel-left)
    (define-key map [S-wheel-down] #'meldiff-wheel-right)
    (define-key map [S-mouse-4] #'meldiff-wheel-left)
    (define-key map [S-mouse-5] #'meldiff-wheel-right)
    (define-key map (kbd "t") #'meldiff-canvas-goto-top)
    (define-key map (kbd "g") #'meldiff-canvas-goto-bottom)
    (define-key map (kbd "w") #'meldiff-canvas-cycle-width)
    (define-key map (kbd "r") #'meldiff-canvas-refresh)
    (define-key map (kbd "s") #'meldiff-canvas-save)
    (define-key map (kbd "C-c m") #'meldiff-canvas-open-in-meldroid)
    (define-key map (kbd "q") #'meldiff-canvas-quit)
    map)
  "Keymap for `meldiff-canvas-mode'.")

(define-derived-mode meldiff-canvas-mode special-mode "Meldiff"
  "Major mode for the meldiff canvas table.
\\{meldiff-canvas-mode-map}"
  (setq-local truncate-lines t
              word-wrap nil
              hscroll-margin 0
              hscroll-step 1
              show-trailing-whitespace nil
              buffer-read-only t)
  (setq-local header-line-format '(:eval (meldiff-canvas--header)))
  ;; Evil's normal-state map would shadow n/p/h/l/a/b/g/t/q.  The canvas is a
  ;; read-only viewer, so Emacs state (Evil off for this buffer) is correct.
  (when (fboundp 'evil-emacs-state)
    (evil-emacs-state 1)))

(when (fboundp 'evil-set-initial-state)
  (evil-set-initial-state 'meldiff-canvas-mode 'emacs))

(defun meldiff-canvas--start (left right)
  "Render LEFT and RIGHT in a canvas buffer."
  (let ((left (get-buffer left))
        (right (get-buffer right))
        (config (current-window-configuration)))
    (unless (and (buffer-live-p left) (buffer-live-p right))
      (user-error "Both arguments must be live buffers"))
    (let ((buffer (get-buffer-create (meldiff-canvas--buffer-name left right))))
      (with-current-buffer buffer
        (meldiff-canvas-mode)
        (setq meldiff-canvas--left left
              meldiff-canvas--right right
              meldiff-canvas--return-config config
              meldiff-canvas--width nil)
        (meldiff-canvas--render))
      (switch-to-buffer buffer)
      (goto-char (point-min))
      (when meldiff-canvas--hunks
        (meldiff-canvas--goto-hunk 0 t)))))

;;;###autoload
(defun meldiff-canvas-compare (left right)
  "Compare two files in the meldiff canvas."
  (interactive
   (list (read-file-name "Compare A: " nil nil t)
         (read-file-name "Compare B: " nil nil t)))
  (meldiff-canvas--start (find-file-noselect left)
                         (find-file-noselect right)))

;;;###autoload
(defun meldiff-canvas-buffers (buffer-a buffer-b)
  "Compare two live buffers in the meldiff canvas."
  (interactive
   (list (read-buffer "Buffer A: " (other-buffer) t)
         (read-buffer "Buffer B: " (other-buffer) t)))
  (meldiff-canvas--start (get-buffer buffer-a) (get-buffer buffer-b)))

;;; Folder comparison

(defun meldiff--folder-diff-buffer (left right)
  "Show a buttonised `diff -r --brief' of LEFT and RIGHT."
  (let ((buffer (get-buffer-create "*meldiff folder diff*"))
        (output (shell-command-to-string
                 (format "diff -r --brief %s %s 2>&1"
                         (shell-quote-argument left)
                         (shell-quote-argument right)))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Folder comparison\n  A: %s\n  B: %s\n\n" left right))
        (dolist (line (split-string output "\n" t))
          (if (string-match "\\`Files \\(.*\\) and \\(.*\\) differ\\'" line)
              (let ((file-a (match-string 1 line))
                    (file-b (match-string 2 line)))
                (insert-text-button
                 line
                 'follow-link t
                 'action (lambda (_button)
                           (meldiff--present file-a file-b))
                 'help-echo "Open this pair in meldiff")
                (insert "\n"))
            (insert line "\n"))))
      (goto-char (point-min))
      (special-mode))
    (display-buffer buffer)))

;;;###autoload
(defun meldiff-folder-compare (left right)
  "Compare directories LEFT and RIGHT.
Uses `ztree-diff' when installed, otherwise a buttonised
`diff -r --brief' buffer."
  (interactive
   (list (read-directory-name "Directory A: ")
         (read-directory-name "Directory B: ")))
  (let ((left (expand-file-name left))
        (right (expand-file-name right)))
    (unless (and (file-directory-p left) (file-directory-p right))
      (user-error "Both arguments must be directories"))
    (if (and (require 'ztree-diff nil t)
             (fboundp 'ztree-diff))
        (ztree-diff left right)
      (meldiff--folder-diff-buffer left right))))

;;; Mode and keys

(defvar meldiff-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "n") #'meldiff-next-change)
    (define-key map (kbd "p") #'meldiff-previous-change)
    (define-key map (kbd "a") #'meldiff-copy-a-to-b)
    (define-key map (kbd "b") #'meldiff-copy-b-to-a)
    (define-key map (kbd "h") #'meldiff-scroll-left)
    (define-key map (kbd "l") #'meldiff-scroll-right)
    (define-key map (kbd "H") #'meldiff-scroll-left-fast)
    (define-key map (kbd "L") #'meldiff-scroll-right-fast)
    (define-key map (kbd "0") #'meldiff-reset-hscroll)
    ;; Horizontal touch: Termux may send tilt-wheel or shift-wheel events.
    (define-key map [wheel-left] #'meldiff-wheel-left)
    (define-key map [wheel-right] #'meldiff-wheel-right)
    (define-key map [mouse-6] #'meldiff-wheel-left)
    (define-key map [mouse-7] #'meldiff-wheel-right)
    (define-key map [S-wheel-up] #'meldiff-wheel-left)
    (define-key map [S-wheel-down] #'meldiff-wheel-right)
    (define-key map [S-mouse-4] #'meldiff-wheel-left)
    (define-key map [S-mouse-5] #'meldiff-wheel-right)
    (define-key map (kbd "t") #'meldiff-goto-top)
    (define-key map (kbd "g") #'meldiff-goto-bottom)
    (define-key map (kbd "z") #'meldiff-toggle-width)
    (define-key map (kbd "*") #'meldiff-refine)
    (define-key map (kbd "+") #'meldiff-zoom-in)
    (define-key map (kbd "-") #'meldiff-zoom-out)
    (define-key map (kbd "C-c C-p") #'meldiff-toggle-control-panel)
    (define-key map (kbd "C-c m") #'meldiff-open-in-meldroid)
    (define-key map (kbd "q") #'meldiff-quit)
    map)
  "Keymap used in meldiff panes.")

;;;###autoload
(define-minor-mode meldiff-mode
  "Tuned, no-wrap comparison keys for a meldiff pane.

The diff buffers are normally read-only for browsing.  Disable this
mode (\\[meldiff-mode]) before editing text, so that `n', `t', `g'
and friends insert characters again."
  :lighter " MelDiff"
  :keymap meldiff-mode-map
  (if meldiff-mode
      (progn
        (meldiff--apply-display-settings)
        (add-hook 'post-command-hook #'meldiff--sync-scroll nil t))
    (remove-hook 'post-command-hook #'meldiff--sync-scroll t)
    (meldiff--restore-display-settings)))

(add-hook 'ediff-startup-hook #'meldiff--setup-session)

(provide 'meldiff)
;;; meldiff.el ends here
