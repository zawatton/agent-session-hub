;;; agent-session-hub-e2e.el --- End-to-end checks against a real host  -*- lexical-binding: t; -*-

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

;; Run with `make e2e E2E=resize|open|restore'.  ASH_TEST_HOST is the ssh
;; destination of a host that has tmux and eat's terminfo.  Only tmux
;; sessions named ash-e2e-* are ever touched.

(require 'cl-lib)
(require 'subr-x)
(require 'eat)
(require 'agent-session-hub)
(require 'my-claude-code-ide-broker nil t)

(defconst ash-e2e--prefix "ash-e2e-")

(defvar ash-e2e--host (getenv "ASH_TEST_HOST")
  "Ssh destination of the test host; nil for scenarios that need none.")

(defvar ash-e2e--sessions nil "Probe sessions created by this run.")

(when ash-e2e--host
  (setq agent-session-hub-hosts (list (cons "e2e" ash-e2e--host))))
(setq agent-session-hub-restore-filter (concat "\\`" ash-e2e--prefix)
      agent-session-hub-retry-count 2
      agent-session-hub-retry-interval 2)
(when-let* ((js (getenv "ASH_BROKER_PATH")))
  (setq agent-session-hub-broker-path js))

(defun ash-e2e--log (fmt &rest args)
  (princ (concat (apply #'format fmt args) "\n") #'external-debugging-output))

(defun ash-e2e--guard (name)
  "Signal an error unless NAME is a probe session name."
  (unless (string-prefix-p ash-e2e--prefix name)
    (error "Refusing to touch non-probe session: %s" name)))

(defun ash-e2e--ssh (remote-command)
  "Run REMOTE-COMMAND on the host; return (STATUS . OUTPUT)."
  (with-temp-buffer
    (let ((code (call-process (agent-session-hub--ssh-program) nil t nil
                              "-o" "BatchMode=yes" "-o" "ConnectTimeout=10"
                              ash-e2e--host remote-command)))
      (cons code (string-trim (buffer-string))))))

(defun ash-e2e--new-name (tag)
  (let ((n (format "%s%s-%d" ash-e2e--prefix tag (emacs-pid))))
    (push n ash-e2e--sessions)
    n))

(defun ash-e2e--clients (name)
  "Return the client sizes of probe session NAME as a list of strings."
  (ash-e2e--guard name)
  (let ((r (ash-e2e--ssh
            (format "tmux list-clients -t %s -F '#{client_width}x#{client_height}'"
                    name))))
    (and (eq (car r) 0) (split-string (cdr r) "\n" t))))

(defun ash-e2e--wait (what timeout predicate)
  "Wait up to TIMEOUT seconds for PREDICATE; fail with WHAT otherwise."
  (let ((deadline (+ (float-time) timeout)) result)
    (while (and (not (setq result (funcall predicate)))
                (< (float-time) deadline))
      (accept-process-output nil 0.2))
    (or result (error "Timed out waiting for: %s" what))))

(defun ash-e2e--cleanup ()
  "Kill hub buffers and probe tmux sessions, whatever happened."
  (dolist (b (buffer-list))
    (when (string-prefix-p "*ash:e2e:ash-e2e-" (buffer-name b))
      (let ((kill-buffer-query-functions nil))
        (ignore-errors (kill-buffer b)))))
  (dolist (n ash-e2e--sessions)
    (ash-e2e--guard n)
    (ignore-errors (ash-e2e--ssh (format "tmux kill-session -t %s" n)))))

(defun ash-e2e--host-plist ()
  (agent-session-hub--host-by-name "e2e"))

(defun ash-e2e--buffer-text (buffer)
  (with-current-buffer buffer (buffer-substring-no-properties
                               (point-min) (point-max))))

(defun ash-e2e--strip (s)
  (replace-regexp-in-string "[ \t\r\n]+" "" s))

;;;; Scenarios

(defun ash-e2e-resize ()
  (let* ((name (ash-e2e--new-name "resize"))
         (buf (agent-session-hub--open (ash-e2e--host-plist) name))
         (proc (get-buffer-process buf))
         (initial (with-current-buffer buf (eat-term-size eat-terminal)))
         (initial-str (format "%dx%d" (car initial) (cdr initial))))
    (ash-e2e--log "initial eat size %s" initial-str)
    (ash-e2e--wait "tmux client attached with the eat size" 60
                   (lambda () (equal (ash-e2e--clients name)
                                     (list initial-str))))
    ;; Resize through the hook Emacs calls when a window changes size.
    (let ((window-adjust-process-window-size-function
           (lambda (&rest _) (cons 101 31))))
      (with-current-buffer buf
        (funcall (process-get proc 'adjust-window-size-function) proc nil)))
    (ash-e2e--wait "tmux client resized to 101x31" 30
                   (lambda () (equal (ash-e2e--clients name) '("101x31"))))
    (ash-e2e--log "resize ok")))

(defun ash-e2e--wait-ready (name buf)
  (ash-e2e--wait (format "tmux attach of %s" name) 60
                 (lambda ()
                   (and (ash-e2e--clients name)
                        (ash-e2e--strip (ash-e2e--buffer-text buf))))))

(defun ash-e2e-open ()
  (let* ((name (ash-e2e--new-name "open"))
         (buf (agent-session-hub--open (ash-e2e--host-plist) name))
         (proc (get-buffer-process buf))
         (jp (string #x65e5 #x672c #x8a9e)))
    (ash-e2e--wait-ready name buf)
    ;; Give the remote shell a moment to start reading input.
    (ash-e2e--wait "shell prompt" 20
                   (lambda () (string-match-p
                               "@[^ \n]*[$#] "
                               (ash-e2e--buffer-text buf))))
    ;; One command at a time: a burst of input is taken as a paste by
    ;; some line editors and left unexecuted.
    (process-send-string proc "echo X_$((6*7))\r")
    (ash-e2e--wait "ASCII output X_42" 30
                   (lambda () (string-match-p
                               "X_42" (ash-e2e--buffer-text buf))))
    (process-send-string proc (concat "echo $((1+1))" jp "\r"))
    (ash-e2e--wait "Japanese output" 30
                   (lambda () (string-match-p
                               (regexp-quote (concat "2" jp))
                               (ash-e2e--strip (ash-e2e--buffer-text buf)))))
    (ash-e2e--log "open ok")))

(defun ash-e2e-restore ()
  (let* ((names (list (ash-e2e--new-name "restore-a")
                      (ash-e2e--new-name "restore-b"))))
    (dolist (n names)
      (ash-e2e--guard n)
      (let ((r (ash-e2e--ssh (format "tmux new -d -s %s" n))))
        (unless (eq (car r) 0) (error "Cannot create probe %s: %s" n (cdr r)))))
    ;; Hub buffers as they would exist before a restart, then lose them.
    (dolist (n names)
      (agent-session-hub--open (ash-e2e--host-plist) n))
    (dolist (n names)
      (let ((kill-buffer-query-functions nil))
        (kill-buffer (format "*ash:e2e:%s*" n))))
    (dolist (n names)
      (ash-e2e--wait (format "client of %s gone" n) 30
                     (lambda () (null (ash-e2e--clients n)))))
    (agent-session-hub-restore-all)
    (dolist (n names)
      (let ((bname (format "*ash:e2e:%s*" n)))
        (ash-e2e--wait (format "live buffer %s" bname) 60
                       (lambda () (agent-session-hub--buffer-live-p
                                   (get-buffer bname))))
        (ash-e2e--wait (format "tmux shown in %s" bname) 60
                       (lambda () (and (ash-e2e--clients n)
                                       ;; The tmux status line shows the
                                       ;; session name, cut to 10 columns.
                                       (string-match-p
                                        (regexp-quote
                                         (concat "[" (substring n 0 9)))
                                        (ash-e2e--buffer-text
                                         (get-buffer bname))))))))
    (ash-e2e--log "restore ok")))

(defun ash-e2e-run (scenario)
  "Run SCENARIO (a symbol), clean up, and exit with a status code."
  (let ((ok nil))
    (unwind-protect
        (condition-case err
            (progn (unless (or ash-e2e--host
                               (string-prefix-p "local" (symbol-name scenario)))
                     (error "ASH_TEST_HOST is not set"))
                   (funcall (intern (format "ash-e2e-%s" scenario)))
                   (setq ok t))
          (error (ash-e2e--log "FAILED: %s" (error-message-string err))))
      (ignore-errors (ash-e2e--cleanup)))
    (kill-emacs (if ok 0 1))))

;;; agent-session-hub-e2e.el ends here
