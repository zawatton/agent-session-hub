;;; agent-session-hub-overview.el --- Overview buffer for agent-session-hub  -*- lexical-binding: t; -*-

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
;; Keywords: processes, tools

;;; Commentary:

;; `agent-session-hub-overview' lists every polled tmux session with its
;; agent, detected state and last activity.  RET opens the session at
;; point, g polls again.

;;; Code:

(require 'cl-lib)
(require 'tabulated-list)
(require 'agent-session-hub)
(require 'agent-session-hub-state)

(defconst agent-session-hub-overview-buffer-name "*ash-overview*"
  "Name of the overview buffer.")

(defun agent-session-hub-overview--age (activity)
  "Return a short age string for the epoch ACTIVITY, or \"-\"."
  (if (and (numberp activity) (> activity 0))
      (let ((s (max 0 (- (float-time) activity))))
        (cond ((< s 60) (format "%ds" s))
              ((< s 3600) (format "%dm" (/ s 60)))
              ((< s 86400) (format "%dh" (/ s 3600)))
              (t (format "%dd" (/ s 86400)))))
    "-"))

(defun agent-session-hub-overview--entry (session)
  "Return the `tabulated-list-entries' element for SESSION."
  (let* ((props (agent-session-hub-session-props session))
         (state (plist-get props :state))
         (face (pcase state
                 ('waiting 'warning) ('working 'success)
                 ('exited 'shadow) (_ nil))))
    (list session
          (vector (or (agent-session-hub-session-host session) "")
                  (or (agent-session-hub-session-name session) "")
                  (let ((a (plist-get props :agent))) (if a (format "%s" a) "-"))
                  (let ((s (if state (symbol-name state) "?")))
                    (if face (propertize s 'face face) s))
                  (agent-session-hub-overview--age
                   (agent-session-hub-session-activity session))))))

(defvar agent-session-hub-overview-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "RET") #'agent-session-hub-overview-open)
    (define-key map (kbd "g") #'agent-session-hub-overview-refresh)
    map)
  "Keymap of `agent-session-hub-overview-mode'.")

(define-derived-mode agent-session-hub-overview-mode tabulated-list-mode
  "ASH-Overview"
  "Major mode listing remote tmux sessions and their agent states."
  (setq tabulated-list-format
        [("Host" 12 t) ("Session" 24 t) ("Agent" 10 t)
         ("State" 9 t) ("Last activity" 14 nil)])
  (setq tabulated-list-padding 1)
  (setq tabulated-list-sort-key '("Host" . nil))
  (setq-local agent-session-hub-state-keep-polling t)
  (setq-local revert-buffer-function
              (lambda (&rest _) (agent-session-hub-overview-refresh)))
  (tabulated-list-init-header))

(defun agent-session-hub-overview--render ()
  "Redraw every live overview buffer from the polled data."
  (dolist (buf (buffer-list))
    (when (and (buffer-live-p buf)
               (eq (buffer-local-value 'major-mode buf)
                   'agent-session-hub-overview-mode))
      (with-current-buffer buf
        (setq tabulated-list-entries
              (mapcar #'agent-session-hub-overview--entry
                      (agent-session-hub-state-sessions)))
        (tabulated-list-print t)))))

(defun agent-session-hub-overview-refresh ()
  "Redraw the overview and poll every host again."
  (interactive)
  (agent-session-hub-overview--render)
  (agent-session-hub-state-poll-all))

(defun agent-session-hub-overview-open ()
  "Open the session at point in its eat buffer."
  (interactive)
  (let ((session (tabulated-list-get-id)))
    (unless session (user-error "No session at point"))
    (agent-session-hub--open
     (agent-session-hub--host-by-name
      (agent-session-hub-session-host session))
     (agent-session-hub-session-name session)
     t)))

;;;###autoload
(defun agent-session-hub-overview ()
  "Show the overview of all remote sessions and start polling."
  (interactive)
  (let ((buf (get-buffer-create agent-session-hub-overview-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'agent-session-hub-overview-mode)
        (agent-session-hub-overview-mode)))
    (add-hook 'agent-session-hub-state-after-poll-hook
              #'agent-session-hub-overview--render)
    (agent-session-hub-overview--render)
    (pop-to-buffer buf)
    (agent-session-hub-state-poll-all)
    (agent-session-hub-state-start-polling)))

(provide 'agent-session-hub-overview)
;;; agent-session-hub-overview.el ends here
