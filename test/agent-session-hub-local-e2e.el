;;; agent-session-hub-local-e2e.el --- Local agent relaunch, wide characters  -*- lexical-binding: t; -*-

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

;; `ash-e2e-local' needs only node and the broker.  `ash-e2e-wide' needs
;; ASH_TEST_HOST.  No real claude or codex is ever started.

(require 'cl-lib)
(require 'subr-x)
(require 'agent-session-hub-local)

(defconst ash-e2e-local--marker "ASH-LOCAL-MARKER-4711")

(defvar ash-e2e-local--tmp nil "Temporary directory of the local scenario.")

(defun ash-e2e-local--cleanup ()
  "Kill local probe buffers without touching records, then delete files."
  (let ((agent-session-hub-local--preserve-records t)
        (kill-buffer-query-functions nil))
    (dolist (b (buffer-list))
      (when (string-prefix-p "*ash-local:generic:ash-e2e-local" (buffer-name b))
        (ignore-errors (kill-buffer b)))))
  (when (and ash-e2e-local--tmp (file-directory-p ash-e2e-local--tmp))
    (ignore-errors (delete-directory ash-e2e-local--tmp t))))

(add-hook 'kill-emacs-hook #'ash-e2e-local--cleanup)

(defun ash-e2e-local ()
  "Start a fake agent, lose its buffer like a restart, restore it."
  (setq ash-e2e-local--tmp
        (make-temp-file "ash-e2e-local-" t))
  (let* ((dir (expand-file-name "ash-e2e-local-proj" ash-e2e-local--tmp))
         (js (expand-file-name "agent.js" ash-e2e-local--tmp))
         (agent-session-hub-local-state-file
          (expand-file-name "state.eld" ash-e2e-local--tmp))
         (cmd (format "%s \"%s\"" agent-session-hub-node-program js)))
    (make-directory dir t)
    (with-temp-file js
      (insert (format "console.log('%s ' + process.cwd());\nsetInterval(() => {}, 1000);\n"
                      ash-e2e-local--marker)))
    (let* ((buf (agent-session-hub-local-start dir "generic" cmd))
           (name (buffer-name buf)))
      (ash-e2e--wait "marker in the first launch" 60
                     (lambda () (string-match-p
                                 ash-e2e-local--marker
                                 (ash-e2e--buffer-text buf))))
      (unless (= 1 (length (agent-session-hub-local--read-records)))
        (error "Expected one record after start"))
      ;; Lose the buffer as an Emacs restart would: the record stays.
      (let ((agent-session-hub-local--preserve-records t)
            (kill-buffer-query-functions nil))
        (kill-buffer buf))
      (ash-e2e--wait "process gone" 10
                     (lambda () (null (get-buffer name))))
      (unless (= 1 (length (agent-session-hub-local--read-records)))
        (error "Record lost when the buffer was killed for a restart"))
      (unless (= 1 (agent-session-hub-local-restore))
        (error "Restore did not relaunch the agent"))
      (let ((new (get-buffer name)))
        (unless (agent-session-hub--buffer-live-p new)
          (error "No live buffer after restore"))
        (ash-e2e--wait "marker after restore" 60
                       (lambda () (string-match-p
                                   ash-e2e-local--marker
                                   (ash-e2e--buffer-text new))))
        ;; The agent runs in its recorded directory.
        (unless (string-match-p "ash-e2e-local-proj"
                                (ash-e2e--strip (ash-e2e--buffer-text new)))
          (error "Agent did not start in its directory: %S" (ash-e2e--buffer-text new)))
        ;; Killing on purpose forgets it.
        (let ((kill-buffer-query-functions nil)) (kill-buffer new))
        (when (agent-session-hub-local--read-records)
          (error "Record survived an intentional kill"))))
    (ash-e2e--log "local ok")))

(defun ash-e2e--visible-text (buffer)
  "Return BUFFER's text without eat's invisible padding of wide characters."
  (with-current-buffer buffer
    (let (chars)
      (dotimes (i (- (point-max) (point-min)))
        (let ((p (+ (point-min) i)))
          (unless (get-text-property p 'eat--t-invisible-space)
            (push (char-after p) chars))))
      (concat (nreverse chars)))))

(defun ash-e2e-wide ()
  "Remote Japanese output renders with no inserted spaces."
  (let* ((name (ash-e2e--new-name "wide"))
         (buf (agent-session-hub--open (ash-e2e--host-plist) name))
         (proc (get-buffer-process buf))
         (jp (string #x6f22 #x5b57 ?A ?B ?C)))
    (ash-e2e--wait-ready name buf)
    (ash-e2e--wait "shell prompt" 20
                   (lambda () (string-match-p
                               "@[^ \n]*[$#] " (ash-e2e--buffer-text buf))))
    (process-send-string proc (concat "echo " jp "\r"))
    ;; The output line must equal the text exactly; the echoed command
    ;; line starts with the prompt and is not matched.
    (ash-e2e--wait "exact output line" 30
                   (lambda ()
                     (cl-some (lambda (l) (equal l jp))
                              (split-string (ash-e2e--visible-text buf)
                                            "\n"))))
    (ash-e2e--log "wide ok")))

;;; agent-session-hub-local-e2e.el ends here
