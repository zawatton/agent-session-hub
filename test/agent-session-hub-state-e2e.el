;;; agent-session-hub-state-e2e.el --- E2E: poll and classify a fake agent  -*- lexical-binding: t; -*-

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

(require 'agent-session-hub-state)

(defconst ash-e2e-state--dir
  (file-name-directory (or load-file-name buffer-file-name)))

(defun ash-e2e-state--base64 (file)
  "Return FILE's contents base64 encoded without line breaks."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (base64-encode-region (point-min) (point-max) t)
    (buffer-string)))

(defun ash-e2e-state ()
  "Poll the host and classify a fake waiting agent and a plain shell."
  (let* ((agent (ash-e2e--new-name "state"))
         (plain (ash-e2e--new-name "stateplain"))
         (dir (format "/tmp/ash-e2e-state-%d" (emacs-pid)))
         (fixture (expand-file-name "fixtures/claude-permission-synthetic.txt"
                                    ash-e2e-state--dir)))
    (unwind-protect
        (progn
          ;; The fake agent is a process called "claude" (a renamed sleep)
          ;; that prints a permission prompt and then waits.
          (ash-e2e--guard agent)
          (ash-e2e--guard plain)
          (let ((r (ash-e2e--ssh
                    (format "mkdir -p %s && ln -sf $(command -v sleep) %s/claude \
&& echo %s | base64 -d > %s/prompt.txt \
&& tmux new-session -d -s %s 'cat %s/prompt.txt; exec %s/claude 600' \
&& tmux new-session -d -s %s"
                            dir dir (ash-e2e-state--base64 fixture) dir
                            agent dir dir plain))))
            (unless (eq (car r) 0) (error "Setup failed: %S" r)))
          (sleep-for 1)
          (let ((table (make-hash-table :test #'equal)))
            (setq agent-session-hub-state--table table)
            (agent-session-hub-state-poll-host (ash-e2e--host-plist))
            (ash-e2e--wait "poll result" 30
                           (lambda () (gethash (cons "e2e" plain) table)))
            (let ((a (gethash (cons "e2e" agent) table))
                  (p (gethash (cons "e2e" plain) table)))
              (unless a (error "Agent session missing from poll"))
              (ash-e2e--log "agent props: %S"
                            (agent-session-hub-session-props a))
              (ash-e2e--log "plain props: %S"
                            (agent-session-hub-session-props p))
              (unless (eq 'waiting (agent-session-hub-state-session-state a))
                (error "Fake agent not waiting: %S"
                       (agent-session-hub-session-props a)))
              (unless (eq 'claude (plist-get
                                   (agent-session-hub-session-props a) :agent))
                (error "Agent not detected as claude"))
              (unless (memq (agent-session-hub-state-session-state p)
                            '(idle exited))
                (error "Plain shell not idle/exited: %S"
                       (agent-session-hub-session-props p)))))
          (ash-e2e--log "state ok"))
      (ignore-errors
        (ash-e2e--ssh (format "case %s in /tmp/ash-e2e-state-*) rm -rf %s;; esac"
                              dir dir))))))

;;; agent-session-hub-state-e2e.el ends here
