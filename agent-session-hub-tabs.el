;;; agent-session-hub-tabs.el --- Tab-bar tabs for hub buffers, grouped by host  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 zawatton

;; SPDX-License-Identifier: GPL-3.0-or-later

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (eat "0.9"))
;; Keywords: processes, terminals, tools

;;; Commentary:

;; `agent-session-hub-tabs-mode' gives every hub buffer its own tab-bar
;; tab.  Tabs are grouped by where the agent runs: the remote host name
;; for tmux sessions, `agent-session-hub-tabs-local-group' for local
;; agents.  A remote tab is named after its tmux session; a local tab
;; follows the agent's terminal title (Claude Code puts the conversation
;; title there).  A timer keeps tabs in step with the buffers: new
;; buffers get a tab, renamed titles rename their tab, and the tab of a
;; killed buffer is closed.  The selected tab never changes.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'tab-bar)
(require 'agent-session-hub)

(defvar agent-session-hub-local-buffer-record)
(defvar eat-terminal)
(declare-function eat-term-title "eat" (terminal))

(defgroup agent-session-hub-tabs nil
  "Tab-bar tabs for agent session hub buffers."
  :group 'agent-session-hub
  :prefix "agent-session-hub-tabs-")

(defcustom agent-session-hub-tabs-local-group "local"
  "Tab group name of agents that run on this machine."
  :type 'string)

(defcustom agent-session-hub-tabs-name-max 24
  "Maximum width of a hub tab name."
  :type 'natnum)

(defcustom agent-session-hub-tabs-refresh-interval 5
  "Seconds between tab refreshes while the mode is on."
  :type 'number)

(defvar agent-session-hub-tabs--timer nil
  "Refresh timer of `agent-session-hub-tabs-mode'.")

;;;; Buffers

(defun agent-session-hub-tabs--drop-glyphs (string)
  "Return STRING without its leading characters that are not letters or digits.
Agents put spinners and status symbols there.  Most non-ASCII
characters have word syntax, so Unicode categories decide."
  (let ((i 0) (n (length string)))
    (while (and (< i n)
                (not (memq (get-char-code-property (aref string i)
                                                   'general-category)
                           '(Lu Ll Lt Lm Lo Nd Nl No))))
      (setq i (1+ i)))
    (substring string i)))

(defun agent-session-hub-tabs--group (buffer)
  "Return the tab group of BUFFER, or nil if it is not a hub buffer."
  (with-current-buffer buffer
    (cond ((bound-and-true-p agent-session-hub-buffer-session)
           (agent-session-hub-session-host agent-session-hub-buffer-session))
          ((bound-and-true-p agent-session-hub-local-buffer-record)
           agent-session-hub-tabs-local-group))))

(defun agent-session-hub-tabs--clean-title (title)
  "Return TITLE without leading status glyphs, or nil if it names nothing.
A title that is an absolute file name (the launcher's program) is
not a name."
  (when (stringp title)
    (let ((s (string-trim (agent-session-hub-tabs--drop-glyphs title))))
      (unless (or (string-empty-p s) (file-name-absolute-p s))
        s))))

(defun agent-session-hub-tabs--label-name ()
  "Return the tab name made from the current buffer's given name, or nil.
Surrounding stars go, and so does a leading \"GROUP:\" (the host, or
the local group), which the tab's group already shows."
  (when-let* ((label (bound-and-true-p agent-session-hub-buffer-label)))
    (let ((name (string-trim label "\\*" "\\*"))
          (session (bound-and-true-p agent-session-hub-buffer-session)))
      (if-let* ((host (if session
                          (agent-session-hub-session-host session)
                        agent-session-hub-tabs-local-group))
                (prefix (concat host ":"))
                ((string-prefix-p prefix name)))
          (string-trim-left (substring name (length prefix)))
        name))))

(defun agent-session-hub-tabs--name (buffer)
  "Return the tab name of hub BUFFER."
  (with-current-buffer buffer
    (let ((name
           (or (agent-session-hub-tabs--label-name)
               (and (bound-and-true-p agent-session-hub-buffer-session)
                    (agent-session-hub-session-name
                     agent-session-hub-buffer-session))
               (and (bound-and-true-p eat-terminal)
                    (agent-session-hub-tabs--clean-title
                     (eat-term-title eat-terminal)))
               (string-trim (buffer-name) "\\*" "\\*\\(?:<[0-9]+>\\)?"))))
      (truncate-string-to-width name agent-session-hub-tabs-name-max
                                nil nil "…"))))

(defun agent-session-hub-tabs--buffers ()
  "Return live hub buffers, local ones last, then by buffer name."
  (let ((local agent-session-hub-tabs-local-group))
    (sort (seq-filter #'agent-session-hub-tabs--group (buffer-list))
          (lambda (a b)
            (let ((ga (agent-session-hub-tabs--group a))
                  (gb (agent-session-hub-tabs--group b)))
              (if (equal ga gb)
                  (string< (buffer-name a) (buffer-name b))
                (cond ((equal ga local) nil)
                      ((equal gb local) t)
                      (t (string< ga gb)))))))))

;;;; Tabs

(defun agent-session-hub-tabs--frame ()
  "Return the frame that holds hub tabs, or nil if there is none yet.
The daemon's initial terminal frame is never used."
  (seq-find (lambda (frame)
              (and (frame-live-p frame)
                   (frame-visible-p frame)
                   (not (and (daemonp) (eq frame terminal-frame)))))
            (cons (selected-frame) (frame-list))))

(defun agent-session-hub-tabs--known (frame)
  "Return FRAME's alist of (BUFFER . (GROUP . TAB-NAME)) for hub tabs."
  (frame-parameter frame 'agent-session-hub-tabs))

(defun agent-session-hub-tabs--find (frame group name)
  "Return the 1-based index of FRAME's tab in GROUP named NAME, or nil."
  (let ((pos (seq-position
              (funcall tab-bar-tabs-function frame)
              nil
              (lambda (tab _)
                (and (equal (alist-get 'group tab) group)
                     (equal (alist-get 'name tab) name))))))
    (and pos (1+ pos))))

(defun agent-session-hub-tabs--create (buffer)
  "Open BUFFER alone in a new last tab, so tabs keep creation order.
The selected tab stays selected.  Return the new tab's index."
  (let ((orig (1+ (tab-bar--current-tab-index)))
        (tab-bar-new-tab-to 'rightmost))
    (tab-bar-new-tab)
    (switch-to-buffer buffer)
    (delete-other-windows)
    (tab-bar-select-tab orig)
    (length (funcall tab-bar-tabs-function))))

(defun agent-session-hub-tabs-sync (&optional frame)
  "Give each hub buffer a grouped tab in FRAME, and close stale ones.
FRAME defaults to `agent-session-hub-tabs--frame'."
  (interactive)
  (when-let* ((frame (or frame (agent-session-hub-tabs--frame))))
    (with-selected-frame frame
      (let (known)
        ;; Close tabs whose buffer is gone.
        (dolist (entry (agent-session-hub-tabs--known frame))
          (let ((index (agent-session-hub-tabs--find
                        frame (cadr entry) (cddr entry))))
            (cond ((buffer-live-p (car entry)) (push entry known))
                  ((and index
                        (/= index (1+ (tab-bar--current-tab-index))))
                   (tab-bar-close-tab index)))))
        (dolist (buffer (agent-session-hub-tabs--buffers))
          (let* ((group (agent-session-hub-tabs--group buffer))
                 (name (agent-session-hub-tabs--name buffer))
                 (old (cdr (assq buffer known)))
                 (index (and old (agent-session-hub-tabs--find
                                  frame (car old) (cdr old)))))
            (unless index
              (setq index (agent-session-hub-tabs--create buffer)))
            (unless (equal (cdr old) name)
              (tab-bar-rename-tab name index))
            (unless (equal (car old) group)
              (tab-bar-change-tab-group group index))
            (setf (alist-get buffer known) (cons group name))))
        (set-frame-parameter frame 'agent-session-hub-tabs known)
        (unless tab-bar-mode (tab-bar-mode 1))))))

(defun agent-session-hub-tabs--refresh ()
  "Run `agent-session-hub-tabs-sync', reporting instead of signaling."
  (condition-case err
      (agent-session-hub-tabs-sync)
    (error (message "agent-session-hub-tabs: %s"
                    (error-message-string err)))))

;;;###autoload
(defun agent-session-hub-tabs--show-groups (on)
  "Show tab groups in the tab bar when ON is non-nil, else stop.
Tab groups are only drawn when `tab-bar-format' uses
`tab-bar-format-tabs-groups' in place of `tab-bar-format-tabs'."
  (let ((from (if on 'tab-bar-format-tabs 'tab-bar-format-tabs-groups))
        (to (if on 'tab-bar-format-tabs-groups 'tab-bar-format-tabs)))
    (when (memq from tab-bar-format)
      (setq tab-bar-format (cl-substitute to from tab-bar-format))
      (force-mode-line-update t))))

(define-minor-mode agent-session-hub-tabs-mode
  "Keep a tab-bar tab per hub buffer, grouped by host."
  :global t
  :group 'agent-session-hub-tabs
  (when agent-session-hub-tabs--timer
    (cancel-timer agent-session-hub-tabs--timer)
    (setq agent-session-hub-tabs--timer nil))
  (remove-hook 'server-after-make-frame-hook #'agent-session-hub-tabs--refresh)
  (agent-session-hub-tabs--show-groups agent-session-hub-tabs-mode)
  (when agent-session-hub-tabs-mode
    (add-hook 'server-after-make-frame-hook #'agent-session-hub-tabs--refresh)
    (agent-session-hub-tabs--refresh)
    (setq agent-session-hub-tabs--timer
          (run-with-timer agent-session-hub-tabs-refresh-interval
                          agent-session-hub-tabs-refresh-interval
                          #'agent-session-hub-tabs--refresh))))

(provide 'agent-session-hub-tabs)
;;; agent-session-hub-tabs.el ends here
