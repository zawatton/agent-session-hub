;;; agent-session-hub-state.el --- Agent state detection for agent-session-hub  -*- lexical-binding: t; -*-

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

;; Detects what the program in each remote tmux session is doing.  One ssh
;; call per host returns, for every session, the foreground command and
;; the tail of the active pane.  Pluggable agent profiles turn that into
;; one of the states `working', `waiting' (needs user input), `idle',
;; `exited' or `unknown'.  The result lives in the `props' slot of the
;; `agent-session-hub-session' record.  Transitions run
;; `agent-session-hub-state-change-functions'; by default entering
;; `waiting' produces a notification.
;;
;; Polling is asynchronous, runs every
;; `agent-session-hub-state-poll-interval' seconds and stops by itself
;; when no hub buffer or overview exists.  Start it with
;; `agent-session-hub-state-start-polling' or `agent-session-hub-overview'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'agent-session-hub)

;;;; Customization

(defgroup agent-session-hub-state nil
  "Agent state detection and notification for agent-session-hub."
  :group 'agent-session-hub
  :prefix "agent-session-hub-state-")

(defcustom agent-session-hub-state-poll-interval 10
  "Seconds between polls of every host."
  :type 'number
  :group 'agent-session-hub-state)

(defcustom agent-session-hub-state-polling-enabled t
  "Non-nil means polling may run.  Setting it to nil stops the timer."
  :type 'boolean
  :group 'agent-session-hub-state)

(defcustom agent-session-hub-state-capture-lines 30
  "How many pane lines each poll fetches per session."
  :type 'integer
  :group 'agent-session-hub-state)

(defcustom agent-session-hub-state-classify-lines 15
  "How many non-blank bottom lines the profile rules look at."
  :type 'integer
  :group 'agent-session-hub-state)

(defcustom agent-session-hub-state-idle-polls 3
  "Unchanged polls after which the generic profile reports `idle'."
  :type 'integer
  :group 'agent-session-hub-state)

(defcustom agent-session-hub-state-shell-commands
  '("bash" "zsh" "sh" "fish" "dash" "ksh" "tcsh" "csh")
  "Foreground commands that mean a plain shell, that is, no program."
  :type '(repeat string)
  :group 'agent-session-hub-state)

(defcustom agent-session-hub-state-os-notification t
  "Non-nil means the default notification also uses the OS when possible.
Only `w32-notification-notify' is supported, and only when available."
  :type 'boolean
  :group 'agent-session-hub-state)

(defcustom agent-session-hub-state-change-functions
  '(agent-session-hub-state-default-notify)
  "Hook run when a session changes state.
Each function is called with (SESSION OLD NEW) where OLD and NEW are
states.  It runs only on transitions, never while the state stays the
same, and not for the first observation of a session."
  :type 'hook
  :group 'agent-session-hub-state)

(defvar agent-session-hub-state-after-poll-hook nil
  "Hook run after the results of a host poll have been applied.")

;;;; Profiles

(defvar agent-session-hub-state-profiles nil
  "Registry of agent profiles, an alist (NAME . PLIST).
PLIST has `:detect-agent' and `:classify'.  The first profile whose
detector matches wins; the entry named `generic' is the fallback.")

(defun agent-session-hub-state-register-profile (name &rest plist)
  "Register or replace the agent profile NAME with PLIST.
`:detect-agent' is a regexp matched against the foreground command, or a
function called with (COMMAND TEXT) that returns non-nil for a match.
`:classify' is a list of rules (STATE REGEXP), tried in order against the
bottom of the pane text, or a function called with (TEXT CONTEXT)
that returns a state or nil.  CONTEXT is a plist with `:command',
`:same-polls', `:first' and `:agent-seen'.  When the rules or the
function return nil the generic profile decides."
  (let ((cell (assoc name agent-session-hub-state-profiles)))
    (if cell
        (setcdr cell plist)
      (setq agent-session-hub-state-profiles
            (append agent-session-hub-state-profiles
                    (list (cons name plist)))))
    name))

(defun agent-session-hub-state--shell-p (command)
  "Return non-nil when COMMAND is a plain shell."
  (and command
       (member (string-remove-prefix "-" command)
               agent-session-hub-state-shell-commands)))

(defun agent-session-hub-state--tail (text)
  "Return the bottom non-blank lines of TEXT joined by newlines."
  (let ((lines (split-string (or text "") "\n")))
    (setq lines (nreverse (cl-remove-if
                           (lambda (l) (string-blank-p l)) lines)))
    (mapconcat #'identity
               (nreverse
                (seq-take lines agent-session-hub-state-classify-lines))
               "\n")))

(defun agent-session-hub-state--run-rules (rules text)
  "Return the state of the first rule in RULES whose regexp matches TEXT."
  (let ((case-fold-search nil))
    (cl-loop for (state regexp) in rules
             when (string-match-p regexp text) return state)))

(defun agent-session-hub-state--profile-detects-p (profile command text)
  "Return non-nil when PROFILE (NAME . PLIST) matches COMMAND or TEXT."
  (let ((detect (plist-get (cdr profile) :detect-agent)))
    (cond ((stringp detect) (and command (string-match-p detect command)))
          ((functionp detect) (funcall detect command text)))))

(defun agent-session-hub-state--find-profile (command text)
  "Return the first specific profile that detects COMMAND or TEXT."
  (cl-find-if (lambda (p)
                (and (not (eq (car p) 'generic))
                     (agent-session-hub-state--profile-detects-p
                      p command text)))
              agent-session-hub-state-profiles))

(defun agent-session-hub-state--profile-classify (profile tail context)
  "Classify TAIL with PROFILE (NAME . PLIST) in CONTEXT; may return nil."
  (let ((classify (plist-get (cdr profile) :classify)))
    (cond ((functionp classify) (funcall classify tail context))
          ((consp classify)
           (agent-session-hub-state--run-rules classify tail)))))

(defun agent-session-hub-state-classify (command text &optional previous)
  "Classify the pane TEXT of a session whose foreground command is COMMAND.
PREVIOUS is the props plist from the last poll, or nil.  Return a plist
with `:agent', `:state', `:hash', `:same-polls' and `:agent-seen'."
  (let* ((hash (md5 (or text "")))
         (first (null (plist-get previous :hash)))
         (same (cond (first 0)
                     ((equal hash (plist-get previous :hash))
                      (1+ (or (plist-get previous :same-polls) 0)))
                     (t 0)))
         (profile (agent-session-hub-state--find-profile command text))
         (agent (cond (profile (car profile))
                      ((agent-session-hub-state--shell-p command) nil)
                      (t command)))
         (seen (or (and profile (car profile))
                   (plist-get previous :agent-seen)))
         (context (list :command command :same-polls same :first first
                        :agent-seen seen))
         (tail (agent-session-hub-state--tail text))
         (state (or (and profile
                         (agent-session-hub-state--profile-classify
                          profile tail context))
                    (agent-session-hub-state--profile-classify
                     (assq 'generic agent-session-hub-state-profiles)
                     tail context)
                    'unknown)))
    (list :agent agent :state state :hash hash :same-polls same
          :agent-seen seen)))

(defun agent-session-hub-state--generic-classify (_text context)
  "Classify by shell prompt and by how long the pane stayed unchanged.
CONTEXT is the plist described in
`agent-session-hub-state-register-profile'."
  (cond
   ((agent-session-hub-state--shell-p (plist-get context :command))
    (if (plist-get context :agent-seen) 'exited 'idle))
   ((plist-get context :first) 'unknown)
   ((>= (plist-get context :same-polls) agent-session-hub-state-idle-polls)
    'idle)
   (t 'working)))

(agent-session-hub-state-register-profile
 'claude
 :detect-agent (lambda (command text)
                 (or (and command
                          (string-match-p
                           "\\`\\(claude\\|[0-9]+\\.[0-9]+\\.[0-9]+\\)\\'"
                           command))
                     (and text (string-match-p "bypass permissions on\\|\
accept edits on\\|plan mode on\\|[?] for shortcuts" text)
                          (string-match-p "^[ ]*❯" text))))
 :classify '((waiting "^[│ ]*❯ *[0-9]\\. \\(Yes\\|Allow\\)\\|Esc to cancel")
             (working "esc to interrupt\\|^[✻✽✢✳·*] .*… ([0-9]+")
             (waiting "^❯\\|^> \\|bypass permissions on\\|accept edits on\
\\|plan mode on\\|[?] for shortcuts")))

(agent-session-hub-state-register-profile
 'codex
 :detect-agent "\\`codex"
 :classify '((waiting "Would you like to\\|Yes, proceed\\|(y/n)\
\\|Press enter to confirm")
             (working "esc to interrupt")
             (waiting "context left\\|^[›▌] ")))

(agent-session-hub-state-register-profile
 'generic
 :detect-agent (lambda (&rest _) t)
 :classify #'agent-session-hub-state--generic-classify)

;;;; Session registry

(defvar agent-session-hub-state--table (make-hash-table :test #'equal)
  "Sessions seen by polling, keyed by (HOST . NAME).")

(defun agent-session-hub-state-sessions ()
  "Return the polled sessions as a list of session records."
  (let (result)
    (maphash (lambda (_k v) (push v result)) agent-session-hub-state--table)
    (sort result
          (lambda (a b)
            (string< (format "%s\0%s" (agent-session-hub-session-host a)
                             (agent-session-hub-session-name a))
                     (format "%s\0%s" (agent-session-hub-session-host b)
                             (agent-session-hub-session-name b)))))))

(defun agent-session-hub-state-session-state (session)
  "Return the detected state of SESSION, or nil."
  (plist-get (agent-session-hub-session-props session) :state))

(defun agent-session-hub-state-waiting-count ()
  "Return how many polled sessions wait for user input."
  (let ((n 0))
    (maphash (lambda (_k s)
               (when (eq (agent-session-hub-state-session-state s) 'waiting)
                 (cl-incf n)))
             agent-session-hub-state--table)
    n))

(defun agent-session-hub-state--share-props (session)
  "Copy the props of SESSION to the hub buffer showing it, if any."
  (dolist (buf (buffer-list))
    (let ((other (buffer-local-value 'agent-session-hub-buffer-session buf)))
      (when (and other (not (eq other session))
                 (equal (agent-session-hub-session-host other)
                        (agent-session-hub-session-host session))
                 (equal (agent-session-hub-session-name other)
                        (agent-session-hub-session-name session)))
        (setf (agent-session-hub-session-props other)
              (agent-session-hub-session-props session))))))

;;;; Applying poll results

(defun agent-session-hub-state--apply (host-plist entries &optional now)
  "Store the poll ENTRIES of HOST-PLIST in the session props.
Each entry is (NAME ACTIVITY COMMAND TEXT).  NOW is the time as a float.
Runs `agent-session-hub-state-change-functions' on transitions."
  (let* ((now (or now (float-time)))
         (host (plist-get host-plist :name))
         (names (mapcar #'car entries))
         (transitions nil))
    ;; Forget sessions that no longer exist.
    (maphash (lambda (key _s)
               (when (and (equal (car key) host)
                          (not (member (cdr key) names)))
                 (remhash key agent-session-hub-state--table)))
             agent-session-hub-state--table)
    (dolist (entry entries)
      (cl-destructuring-bind (name activity command text) entry
        (let* ((key (cons host name))
               (session (or (gethash key agent-session-hub-state--table)
                            (puthash key
                                     (agent-session-hub-session-create
                                      :host host
                                      :destination
                                      (plist-get host-plist :destination)
                                      :name name)
                                     agent-session-hub-state--table)))
               (props (agent-session-hub-session-props session))
               (old (plist-get props :state))
               (result (agent-session-hub-state-classify
                        command text props))
               (new (plist-get result :state)))
          (setf (agent-session-hub-session-activity session) activity)
          (setq props (plist-put props :command command))
          (setq props (plist-put props :polled-at now))
          (dolist (k '(:agent :state :hash :same-polls :agent-seen))
            (setq props (plist-put props k (plist-get result k))))
          (unless (eq old new)
            (setq props (plist-put props :changed-at now)))
          (setf (agent-session-hub-session-props session) props)
          (agent-session-hub-state--share-props session)
          (when (and old (not (eq old new)))
            (push (list session old new) transitions)))))
    (agent-session-hub-state--update-mode-line)
    (dolist (tr (nreverse transitions))
      (with-demoted-errors "agent-session-hub-state hook: %S"
        (apply #'run-hook-with-args
               'agent-session-hub-state-change-functions tr)))
    (run-hooks 'agent-session-hub-state-after-poll-hook)))

;;;; Notification

(defvar agent-session-hub-state-mode-line-string ""
  "Mode line text showing how many sessions wait for input.")
(put 'agent-session-hub-state-mode-line-string 'risky-local-variable t)

(defun agent-session-hub-state--update-mode-line ()
  "Refresh `agent-session-hub-state-mode-line-string'."
  (let ((n (agent-session-hub-state-waiting-count)))
    (when (zerop n) (agent-session-hub-state--os-notify-close))
    (setq agent-session-hub-state-mode-line-string
          (if (> n 0) (format " [ASH waiting:%d]" n) ""))
    (force-mode-line-update t)))

;;;###autoload
(define-minor-mode agent-session-hub-state-mode-line-mode
  "Show the number of sessions waiting for input in the mode line."
  :global t :group 'agent-session-hub-state
  (setq global-mode-string
        (remq 'agent-session-hub-state-mode-line-string
              (or global-mode-string '(""))))
  (when agent-session-hub-state-mode-line-mode
    (setq global-mode-string
          (append (or global-mode-string '(""))
                  '(agent-session-hub-state-mode-line-string)))))

(defvar agent-session-hub-state--os-notification-id nil
  "Id of the OS notification currently shown, or nil.")

(defvar agent-session-hub-state--os-notify-functions
  '(w32-notification-notify . w32-notification-close)
  "Cons of the functions that show and remove an OS notification.")

(defun agent-session-hub-state--os-notify-close ()
  "Remove the OS notification currently shown, if any.
Each `w32-notification-notify' call adds its own tray icon, which stays
until closed, so leaving them open fills the notification area."
  (when (and agent-session-hub-state--os-notification-id
             (functionp (cdr agent-session-hub-state--os-notify-functions)))
    (ignore-errors
      (funcall (cdr agent-session-hub-state--os-notify-functions)
               agent-session-hub-state--os-notification-id)))
  (setq agent-session-hub-state--os-notification-id nil))

(defun agent-session-hub-state--os-notify (title body)
  "Show an OS notification with TITLE and BODY when one is available.
It replaces the previous one, so at most one tray icon exists."
  (when (and agent-session-hub-state-os-notification
             (functionp (car agent-session-hub-state--os-notify-functions)))
    (agent-session-hub-state--os-notify-close)
    (setq agent-session-hub-state--os-notification-id
          (funcall (car agent-session-hub-state--os-notify-functions)
                   :title title :body body))))

(defun agent-session-hub-state-default-notify (session _old new)
  "Notify the user when SESSION enters the `waiting' state NEW."
  (when (eq new 'waiting)
    (let ((text (format "%s:%s is waiting for input"
                        (agent-session-hub-session-host session)
                        (agent-session-hub-session-name session))))
      (agent-session-hub--message "%s" text)
      (agent-session-hub-state--os-notify "agent-session-hub" text))))

;;;; Polling

(defconst agent-session-hub-state--begin-marker "@@ASH-BEGIN"
  "Line prefix that opens one session block in the poll output.")

(defconst agent-session-hub-state--end-marker "@@ASH-END"
  "Line that closes one session block in the poll output.")

(defun agent-session-hub-state--poll-script ()
  "Return the remote shell command that dumps every session's pane tail.
It prints, per session, a header line with the session name, activity
time and foreground command, the last pane lines, and an end marker."
  (format (concat "tmux ls -F '#S' | while read -r s; do "
                  "printf '%s %%s ' $s; "
                  "tmux display -p -t =$s: "
                  "'#{session_activity} #{pane_current_command}'; "
                  ;; Drop trailing blank rows first: a tall pane keeps its
                  ;; text at the top, so a plain `tail' would miss it.
                  "tmux capture-pane -p -t =$s: | awk -v n=%d '{l[NR]=$0} "
                  "END{e=NR; while(e>0 && l[e]~/^[[:space:]]*$/) e--; "
                  "b=e-n+1; if(b<1) b=1; for(i=b;i<=e;i++) print l[i]}'; "
                  "echo '%s'; done")
          agent-session-hub-state--begin-marker
          agent-session-hub-state-capture-lines
          agent-session-hub-state--end-marker))

(defun agent-session-hub-state--poll-args (host-plist)
  "Return the ssh arguments that poll HOST-PLIST."
  (list "-o" "BatchMode=yes"
        "-o" (format "ConnectTimeout=%d" agent-session-hub-connect-timeout)
        (plist-get host-plist :destination)
        (agent-session-hub-state--poll-script)))

(defun agent-session-hub-state--parse (output)
  "Parse the poll OUTPUT into a list of (NAME ACTIVITY COMMAND TEXT)."
  (let (result current lines)
    (dolist (line (split-string (or output "") "\n"))
      (setq line (string-remove-suffix "\r" line))
      (cond
       ((string-prefix-p agent-session-hub-state--begin-marker line)
        (let ((fields (split-string line " " t)))
          (setq current
                (list (nth 1 fields)
                      (string-to-number (or (nth 2 fields) "0"))
                      (mapconcat #'identity (nthcdr 3 fields) " "))
                lines nil)))
       ((and current (equal line agent-session-hub-state--end-marker))
        (when (agent-session-hub--valid-session-name-p (car current))
          (push (append current
                        (list (mapconcat #'identity (nreverse lines) "\n")))
                result))
        (setq current nil))
       (current (push line lines))))
    (nreverse result)))

(defun agent-session-hub-state--interpret (exit-code output)
  "Interpret a poll result: return (ok . ENTRIES) or (error . MESSAGE)."
  (if (eq exit-code 0)
      (cons 'ok (agent-session-hub-state--parse output))
    (cons 'error (format "poll failed with status %s: %s" exit-code
                         (string-trim (or output ""))))))

(defun agent-session-hub-state--poll-async (host-plist callback)
  "Poll HOST-PLIST without blocking and call CALLBACK with the reply.
The reply is (ok . ENTRIES) or (error . MESSAGE)."
  (let ((buf (generate-new-buffer " *ash-poll*")))
    (condition-case err
        (make-process
         :name "ash-poll" :buffer buf :noquery t
         :connection-type 'pipe :coding 'utf-8-unix
         :command (cons (agent-session-hub--ssh-program)
                        (agent-session-hub-state--poll-args host-plist))
         :sentinel
         (lambda (proc _event)
           (when (memq (process-status proc) '(exit signal))
             (let ((out (with-current-buffer buf (buffer-string)))
                   (code (process-exit-status proc)))
               (kill-buffer buf)
               (funcall callback
                        (agent-session-hub-state--interpret code out))))))
      (error
       (kill-buffer buf)
       (funcall callback (cons 'error (error-message-string err)))))))

(defvar agent-session-hub-state--in-flight nil
  "Names of hosts whose poll has not finished yet.")

(defun agent-session-hub-state-poll-host (host-plist)
  "Poll HOST-PLIST once, unless a poll of it is still running."
  (let ((name (plist-get host-plist :name)))
    (unless (member name agent-session-hub-state--in-flight)
      (push name agent-session-hub-state--in-flight)
      (agent-session-hub-state--poll-async
       host-plist
       (lambda (reply)
         (setq agent-session-hub-state--in-flight
               (delete name agent-session-hub-state--in-flight))
         (if (eq (car reply) 'ok)
             (agent-session-hub-state--apply host-plist (cdr reply))
           (agent-session-hub--message "%s: %s" name (cdr reply))))))))

;;;###autoload
(defun agent-session-hub-state-poll-all ()
  "Poll every configured host once, asynchronously."
  (interactive)
  (dolist (host (agent-session-hub--hosts))
    (agent-session-hub-state-poll-host host)))

(defvar-local agent-session-hub-state-keep-polling nil
  "Non-nil in buffers (such as the overview) that need fresh states.")

(defvar agent-session-hub-state--timer nil
  "The repeating polling timer, or nil.")

(defun agent-session-hub-state--wanted-p ()
  "Return non-nil when some buffer still needs polled states."
  (and agent-session-hub-state-polling-enabled
       (cl-some (lambda (buf)
                  (and (buffer-live-p buf)
                       (or (buffer-local-value
                            'agent-session-hub-state-keep-polling buf)
                           (buffer-local-value
                            'agent-session-hub-buffer-session buf))))
                (buffer-list))))

(defun agent-session-hub-state--tick ()
  "Poll all hosts, or stop the timer when nothing needs it."
  (if (agent-session-hub-state--wanted-p)
      (agent-session-hub-state-poll-all)
    (agent-session-hub-state-stop-polling)))

;;;###autoload
(defun agent-session-hub-state-start-polling ()
  "Start the polling timer; do nothing when it already runs."
  (interactive)
  (when (and agent-session-hub-state-polling-enabled
             (not (timerp agent-session-hub-state--timer)))
    (setq agent-session-hub-state--timer
          (run-with-timer agent-session-hub-state-poll-interval
                          agent-session-hub-state-poll-interval
                          #'agent-session-hub-state--tick))))

(defun agent-session-hub-state-stop-polling ()
  "Stop the polling timer."
  (interactive)
  (when (timerp agent-session-hub-state--timer)
    (cancel-timer agent-session-hub-state--timer))
  (setq agent-session-hub-state--timer nil))

(provide 'agent-session-hub-state)
;;; agent-session-hub-state.el ends here
