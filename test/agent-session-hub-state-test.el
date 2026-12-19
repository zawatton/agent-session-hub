;;; agent-session-hub-state-test.el --- State, overview and notification tests  -*- lexical-binding: t; -*-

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

;; Stubs only, no network.  Pane fixtures live in test/fixtures; the files
;; without "synthetic" in their name are anonymised captures of real
;; claude panes, the synthetic ones are hand-written look-alikes.

(require 'ert)
(require 'cl-lib)
(require 'agent-session-hub)
(require 'agent-session-hub-state)
(require 'agent-session-hub-overview)

(defconst ash-state-test--dir
  (file-name-directory (or load-file-name buffer-file-name)))

(defconst ash-state-test--host '(:name "h1" :destination "dest1"))

(defun ash-state-test--fixture (name)
  "Return the text of fixture NAME."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents
       (expand-file-name (concat "fixtures/" name) ash-state-test--dir)))
    (buffer-string)))

(defmacro ash-state-test--isolated (&rest body)
  "Run BODY with an empty session table, no poll state and no hooks."
  `(let ((agent-session-hub-state--table (make-hash-table :test #'equal))
         (agent-session-hub-state--in-flight nil)
         (agent-session-hub-state--timer nil)
         (agent-session-hub-state-after-poll-hook nil)
         (agent-session-hub-state-change-functions nil)
         (agent-session-hub-state-mode-line-string ""))
     ,@body))

(defun ash-state-test--state (command fixture &optional previous)
  (plist-get (agent-session-hub-state-classify
              command (ash-state-test--fixture fixture) previous)
             :state))

;;;; S4.1 classification

(ert-deftest agent-session-hub-test-state-claude-real-captures ()
  (should (eq 'waiting (ash-state-test--state "claude" "claude-idle-prompt.txt")))
  (should (eq 'waiting (ash-state-test--state "claude" "claude-idle-prompt2.txt")))
  (should (eq 'working (ash-state-test--state "claude" "claude-working.txt"))))

(ert-deftest agent-session-hub-test-state-claude-permission ()
  (should (eq 'waiting (ash-state-test--state
                        "claude" "claude-permission-synthetic.txt"))))

(ert-deftest agent-session-hub-test-state-codex ()
  (should (eq 'waiting (ash-state-test--state
                        "codex" "codex-permission-synthetic.txt")))
  (should (eq 'working (ash-state-test--state
                        "codex" "codex-working-synthetic.txt")))
  (should (eq 'waiting (ash-state-test--state
                        "codex" "codex-idle-synthetic.txt"))))

(ert-deftest agent-session-hub-test-state-detect-agent ()
  (let ((text (ash-state-test--fixture "claude-idle-prompt.txt")))
    (should (eq 'claude (plist-get (agent-session-hub-state-classify
                                    "claude" text)
                                   :agent)))
    ;; Claude's process title can be its version number.
    (should (eq 'claude (plist-get (agent-session-hub-state-classify
                                    "2.1.122" text)
                                   :agent)))
    (should (eq 'codex (plist-get (agent-session-hub-state-classify
                                   "codex" "x")
                                  :agent)))
    ;; Plain shell: no agent.
    (should-not (plist-get (agent-session-hub-state-classify "bash" "$ ")
                           :agent))
    ;; Unknown program: the generic profile reports the command.
    (should (equal "make" (plist-get (agent-session-hub-state-classify
                                      "make" "x")
                                     :agent)))))

(ert-deftest agent-session-hub-test-state-shell-prompt ()
  (let ((text (ash-state-test--fixture "shell-prompt-synthetic.txt")))
    (should (eq 'idle (plist-get (agent-session-hub-state-classify
                                  "bash" text)
                                 :state)))
    ;; A shell where an agent ran before means the agent exited.
    (should (eq 'exited (plist-get (agent-session-hub-state-classify
                                    "bash" text '(:agent-seen claude))
                                   :state)))))

(ert-deftest agent-session-hub-test-state-generic-unchanged-polls ()
  (let* ((text (ash-state-test--fixture "generic-output-synthetic.txt"))
         (agent-session-hub-state-idle-polls 2)
         (r (agent-session-hub-state-classify "make" text)))
    (should (eq 'unknown (plist-get r :state)))
    (setq r (agent-session-hub-state-classify "make" text r))
    (should (eq 'working (plist-get r :state)))
    (setq r (agent-session-hub-state-classify "make" text r))
    (should (eq 'idle (plist-get r :state)))
    ;; Output changed again: back to working.
    (setq r (agent-session-hub-state-classify "make" "other" r))
    (should (eq 'working (plist-get r :state)))))

(ert-deftest agent-session-hub-test-state-custom-profile ()
  (let ((agent-session-hub-state-profiles
         (copy-tree agent-session-hub-state-profiles)))
    (agent-session-hub-state-register-profile
     'aider :detect-agent "\\`aider\\'"
     :classify (lambda (text _ctx) (and (string-match-p "y/n" text) 'waiting)))
    (should (eq 'aider (plist-get (agent-session-hub-state-classify
                                   "aider" "Run? y/n")
                                  :agent)))
    (should (eq 'waiting (plist-get (agent-session-hub-state-classify
                                     "aider" "Run? y/n")
                                    :state)))
    ;; The profile gives no answer: the generic profile decides.
    (should (eq 'unknown (plist-get (agent-session-hub-state-classify
                                     "aider" "thinking")
                                    :state)))))

(ert-deftest agent-session-hub-test-state-parse-poll-output ()
  (let ((entries (agent-session-hub-state--parse
                  (concat "@@ASH-BEGIN s1 1700000000 claude\n"
                          "line one\nline two\n@@ASH-END\n"
                          "@@ASH-BEGIN bad;name 1 bash\nx\n@@ASH-END\n"
                          "@@ASH-BEGIN s2 1700000005 bash\n$ \n@@ASH-END\n"))))
    (should (equal (mapcar #'car entries) '("s1" "s2")))
    (should (equal (cadr (car entries)) 1700000000))
    (should (equal (nth 2 (car entries)) "claude"))
    (should (equal (nth 3 (car entries)) "line one\nline two"))))

(ert-deftest agent-session-hub-test-state-poll-script-and-interpret ()
  (let ((script (agent-session-hub-state--poll-script)))
    (should (string-match-p "pane_current_command" script))
    (should (string-match-p "capture-pane" script))
    ;; No double quotes: they would need escaping on Windows.
    (should-not (string-match-p "\"" script)))
  (should (eq 'error (car (agent-session-hub-state--interpret 255 "boom"))))
  (should (equal '(ok) (agent-session-hub-state--interpret 0 ""))))

(ert-deftest agent-session-hub-test-state-apply-stores-props ()
  (ash-state-test--isolated
   (agent-session-hub-state--apply
    ash-state-test--host
    (list (list "s1" 10 "claude"
                (ash-state-test--fixture "claude-working.txt"))))
   (let* ((s (car (agent-session-hub-state-sessions)))
          (p (agent-session-hub-session-props s)))
     (should (equal "dest1" (agent-session-hub-session-destination s)))
     (should (eq 'working (plist-get p :state)))
     (should (eq 'claude (plist-get p :agent)))
     (should (equal "claude" (plist-get p :command))))
   ;; A session that disappeared from the host is forgotten.
   (agent-session-hub-state--apply ash-state-test--host nil)
   (should-not (agent-session-hub-state-sessions))))

(ert-deftest agent-session-hub-test-state-polling-lifecycle ()
  (ash-state-test--isolated
   (let ((polled nil))
     (cl-letf (((symbol-function 'agent-session-hub-state--poll-async)
                (lambda (host _cb) (push (plist-get host :name) polled)))
               (agent-session-hub-hosts '(("h1" . "d1") ("h2" . "d2"))))
       ;; One poll per host, and none while a poll is in flight.
       (agent-session-hub-state-poll-all)
       (agent-session-hub-state-poll-all)
       (should (equal (sort (copy-sequence polled) #'string<) '("h1" "h2")))
       ;; Nothing needs the data: a tick stops the timer.
       (setq agent-session-hub-state--timer (run-with-timer 1000 1000 #'ignore))
       (agent-session-hub-state--tick)
       (should-not agent-session-hub-state--timer)
       ;; An overview buffer keeps polling wanted; disabling overrides it.
       (with-temp-buffer
         (setq agent-session-hub-state-keep-polling t)
         (should (agent-session-hub-state--wanted-p))
         (let ((agent-session-hub-state-polling-enabled nil))
           (should-not (agent-session-hub-state--wanted-p))
           (agent-session-hub-state-start-polling)
           (should-not agent-session-hub-state--timer)))))))

;;;; S4.3 notification

(ert-deftest agent-session-hub-test-notify-once-per-transition ()
  (ash-state-test--isolated
   (let* ((calls nil)
          (agent-session-hub-state-change-functions
           (list (lambda (s old new)
                   (push (list (agent-session-hub-session-name s) old new)
                         calls))))
          (busy (ash-state-test--fixture "claude-working.txt"))
          (ask (ash-state-test--fixture "claude-permission-synthetic.txt")))
     (cl-flet ((poll (text)
                 (agent-session-hub-state--apply
                  ash-state-test--host (list (list "s1" 1 "claude" text)))))
       (poll busy)                      ; first observation: baseline only
       (should-not calls)
       (poll busy)
       (should-not calls)
       (poll ask)                       ; working -> waiting
       (poll ask)                       ; still waiting: silent
       (poll ask)
       (should (equal calls '(("s1" working waiting))))
       (poll busy)
       (poll ask)
       (should (= 3 (length calls)))))))

(ert-deftest agent-session-hub-test-notify-default-and-mode-line ()
  (ash-state-test--isolated
   (let ((messages nil) (os nil)
         (agent-session-hub-state-change-functions
          '(agent-session-hub-state-default-notify))
         (busy (ash-state-test--fixture "claude-working.txt"))
         (ask (ash-state-test--fixture "claude-permission-synthetic.txt")))
     (cl-letf (((symbol-function 'agent-session-hub-state--os-notify)
                (lambda (&rest args) (push args os)))
               ((symbol-function 'agent-session-hub--message)
                (lambda (fmt &rest args)
                  (push (apply #'format fmt args) messages))))
       (cl-flet ((poll (text)
                   (agent-session-hub-state--apply
                    ash-state-test--host (list (list "s1" 1 "claude" text)))))
         (poll busy)
         (should (equal "" agent-session-hub-state-mode-line-string))
         (poll ask)
         (poll ask)
         (should (= 1 (length messages)))
         (should (string-match-p "h1:s1 is waiting" (car messages)))
         (should (= 1 (length os)))
         (should (string-match-p "waiting:1"
                                 agent-session-hub-state-mode-line-string))
         (poll busy)
         (should (equal "" agent-session-hub-state-mode-line-string)))))))

(ert-deftest agent-session-hub-test-notify-no-os-without-w32 ()
  (let ((messages nil)
        (session (agent-session-hub-session-create :host "h" :name "s")))
    (cl-letf (((symbol-function 'agent-session-hub--message)
               (lambda (fmt &rest args)
                 (push (apply #'format fmt args) messages))))
      (unless (fboundp 'w32-notification-notify)
        (agent-session-hub-state-default-notify session 'working 'waiting)
        (should (= 1 (length messages))))
      (agent-session-hub-state-default-notify session 'waiting 'working)
      (should (<= (length messages) 1)))))

(defvar ash-state-test--shown nil)

(ert-deftest agent-session-hub-test-os-notify-keeps-one-icon ()
  "Each OS notification replaces the previous one instead of adding a tray icon."
  (setq ash-state-test--shown nil)
  (let* ((agent-session-hub-state-os-notification t)
         (agent-session-hub-state--os-notification-id nil)
         (next 0)
        (agent-session-hub-state--os-notify-functions
         (cons (lambda (&rest _)
                 (setq next (1+ next))
                 (push next ash-state-test--shown) next)
               (lambda (id)
                 (setq ash-state-test--shown
                       (delq id ash-state-test--shown))))))
    (dotimes (_ 5) (agent-session-hub-state--os-notify "t" "b"))
    (should (equal ash-state-test--shown '(5)))
    (agent-session-hub-state--os-notify-close)
    (should (null ash-state-test--shown))))

;;;; S4.2 overview

(ert-deftest agent-session-hub-test-overview-lists-and-opens ()
  (ash-state-test--isolated
   (let ((agent-session-hub-hosts '(("h1" . "dest1")))
         (opened nil) (polled 0))
     (agent-session-hub-state--apply
      ash-state-test--host
      (list (list "alpha" 100 "claude"
                  (ash-state-test--fixture "claude-permission-synthetic.txt"))
            (list "beta" 0 "bash"
                  (ash-state-test--fixture "shell-prompt-synthetic.txt"))))
     (cl-letf (((symbol-function 'agent-session-hub--open)
                (lambda (host session &optional display)
                  (push (list (plist-get host :name) session display) opened)
                  (current-buffer)))
               ((symbol-function 'agent-session-hub-state-poll-all)
                (lambda () (cl-incf polled)))
               ((symbol-function 'pop-to-buffer) #'ignore))
       (unwind-protect
           (with-current-buffer
               (progn (agent-session-hub-overview)
                      (get-buffer agent-session-hub-overview-buffer-name))
             (should (derived-mode-p 'agent-session-hub-overview-mode))
             (let ((text (buffer-string)))
               (should (string-match-p "alpha.*claude.*waiting" text))
               (should (string-match-p "beta.*idle" text)))
             (goto-char (point-min))
             (should (search-forward "alpha" nil t))
             (agent-session-hub-overview-open)
             (should (equal opened '(("h1" "alpha" t))))
             (setq polled 0)
             (call-interactively (key-binding (kbd "g")))
             (should (= 1 polled))
             (should (eq (key-binding (kbd "RET"))
                         #'agent-session-hub-overview-open)))
         (when-let* ((b (get-buffer agent-session-hub-overview-buffer-name)))
           (kill-buffer b))
         (remove-hook 'agent-session-hub-state-after-poll-hook
                      #'agent-session-hub-overview--render)
         (agent-session-hub-state-stop-polling))))))

(provide 'agent-session-hub-state-test)
;;; agent-session-hub-state-test.el ends here
