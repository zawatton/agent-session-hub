;;; agent-session-hub-local.el --- Restartable local terminal agents  -*- lexical-binding: t; -*-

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

;; Companion of `agent-session-hub' for agents that run on this machine
;; (claude, codex, any command) instead of in remote tmux.  A local
;; process dies with Emacs, so each launch is recorded (directory,
;; agent, session id, buffer name) in a state file.
;; `agent-session-hub-local-restore' relaunches every recorded agent
;; whose buffer is gone, with the agent's own resume command, in its
;; directory.  `agent-session-hub-restore-all' calls it too when
;; `agent-session-hub-restore-local' is non-nil.
;;
;; A record is deleted when the user kills the buffer or the agent exits
;; with status 0.  It is kept when Emacs exits, so the agent comes back
;; at the next start.
;;
;; Agents are described by profiles (see
;; `agent-session-hub-local-register-profile'), so other agents can be
;; added.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'eat)
(require 'agent-session-hub)

;;;; Customization

(defgroup agent-session-hub-local nil
  "Local terminal agents that are relaunched after Emacs restarts."
  :group 'agent-session-hub
  :prefix "agent-session-hub-local-")

(defcustom agent-session-hub-local-state-file
  (expand-file-name "agent-session-hub-local.eld" user-emacs-directory)
  "File that records the local agents to relaunch."
  :type 'file
  :group 'agent-session-hub-local)

(defcustom agent-session-hub-local-buffer-name-format "*ash-local:%s:%s*"
  "Format of local agent buffer names; arguments are agent and directory."
  :type 'string
  :group 'agent-session-hub-local)

;;;; Profiles

(defvar agent-session-hub-local-profiles nil
  "Alist of (NAME . PLIST) describing the agents that can be started.
PLIST keys:
  :program      program name, or a function of the record returning it
  :start-args   function of the record returning the first-launch args
  :resume-args  function of the record returning the relaunch args
  :new-session-id  function of no args returning a session id, or nil
                   when the agent cannot be given an id up front")

;;;###autoload
(defun agent-session-hub-local-register-profile (name &rest plist)
  "Register or replace the agent profile NAME with PLIST.
See `agent-session-hub-local-profiles' for the keys."
  (setf (alist-get name agent-session-hub-local-profiles nil nil #'equal)
        plist))

(defun agent-session-hub-local--uuid ()
  "Return a random version 4 UUID string."
  (let ((hex (apply #'concat
                    (cl-loop repeat 32 collect (format "%x" (random 16))))))
    (format "%s-%s-4%s-%x%s-%s"
            (substring hex 0 8) (substring hex 8 12) (substring hex 13 16)
            (+ 8 (random 4)) (substring hex 17 20) (substring hex 20 32))))

(defun agent-session-hub-local--command-argv (record)
  "Return the argv of the :command string of RECORD."
  (let ((command (plist-get record :command)))
    (unless (and (stringp command) (not (string-empty-p command)))
      (user-error "No command recorded for the generic agent"))
    (split-string-and-unquote command)))

(agent-session-hub-local-register-profile
 "claude"
 :program "claude"
 :new-session-id #'agent-session-hub-local--uuid
 :start-args (lambda (r) (list "--session-id" (plist-get r :session-id)))
 :resume-args (lambda (r) (list "--resume" (plist-get r :session-id))))

;; Codex picks its own session id, so the newest session of the recorded
;; directory is resumed (`codex resume --last' filters by cwd).
(agent-session-hub-local-register-profile
 "codex"
 :program "codex"
 :new-session-id nil
 :start-args (lambda (_r) nil)
 :resume-args (lambda (_r) (list "resume" "--last")))

(agent-session-hub-local-register-profile
 "generic"
 :program (lambda (r) (car (agent-session-hub-local--command-argv r)))
 :new-session-id nil
 :start-args (lambda (r) (cdr (agent-session-hub-local--command-argv r)))
 :resume-args (lambda (r) (cdr (agent-session-hub-local--command-argv r))))

(defun agent-session-hub-local--profile (agent)
  "Return the profile plist of AGENT, or signal a user error."
  (or (cdr (assoc agent agent-session-hub-local-profiles))
      (user-error "Unknown local agent: %s" agent)))

(defun agent-session-hub-local--resolve-program (program)
  "Return the argv prefix that runs PROGRAM.
On Windows a .cmd or .bat shim is run through cmd.exe, because a pty
cannot execute it directly."
  (let ((path (or (executable-find program) program)))
    (if (and (eq system-type 'windows-nt)
             (string-match-p "\\.\\(cmd\\|bat\\)\\'" path))
        (list (or (getenv "COMSPEC") "cmd.exe") "/c" path)
      (list path))))

(defun agent-session-hub-local--argv (record mode)
  "Return the command (PROGRAM . ARGS) for RECORD.
MODE is `start' for a first launch or `resume' for a relaunch.  The
program is not resolved to a path here."
  (let* ((profile (agent-session-hub-local--profile (plist-get record :agent)))
         (program (plist-get profile :program))
         (args (funcall (plist-get profile (if (eq mode 'resume)
                                               :resume-args
                                             :start-args))
                        record)))
    (cons (if (functionp program) (funcall program record) program)
          (append (plist-get record :extra-args) args))))

;;;; State file

(defun agent-session-hub-local--read-records ()
  "Return the recorded agents (a list of plists) from the state file."
  (let ((file agent-session-hub-local-state-file))
    (when (file-readable-p file)
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8-unix))
          (insert-file-contents file))
        (condition-case nil
            (let ((data (read (current-buffer))))
              (and (listp data) data))
          (error nil))))))

(defun agent-session-hub-local--write-records (records)
  "Write RECORDS to the state file atomically."
  (let* ((file agent-session-hub-local-state-file)
         (tmp (concat file ".tmp"))
         (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory file) t)
    (with-temp-file tmp
      (let ((print-length nil) (print-level nil))
        (insert ";; agent-session-hub local agent records.\n")
        (prin1 records (current-buffer))
        (insert "\n")))
    (rename-file tmp file t)))

(defun agent-session-hub-local--record-for (buffer-name)
  "Return the record whose buffer is BUFFER-NAME, or nil."
  (cl-find buffer-name (agent-session-hub-local--read-records)
           :key (lambda (r) (plist-get r :buffer)) :test #'equal))

(defun agent-session-hub-local--add-record (record)
  "Add RECORD, replacing any record of the same buffer name."
  (agent-session-hub-local--write-records
   (append (cl-remove (plist-get record :buffer)
                      (agent-session-hub-local--read-records)
                      :key (lambda (r) (plist-get r :buffer))
                      :test #'equal)
           (list record))))

(defun agent-session-hub-local--remove-record (buffer-name)
  "Remove the record of BUFFER-NAME if there is one."
  (when (agent-session-hub-local--record-for buffer-name)
    (agent-session-hub-local--write-records
     (cl-remove buffer-name (agent-session-hub-local--read-records)
                :key (lambda (r) (plist-get r :buffer)) :test #'equal))))

;;;; Names

(defvar agent-session-hub-local-buffer-record)

(defun agent-session-hub-local--free-name (base)
  "Return BASE, or BASE<N>, that no buffer and no record uses yet.
A renamed agent keeps its old name as its record key, so live buffer
names alone do not tell which names are free."
  (let ((taken (mapcan (lambda (r) (list (plist-get r :buffer)
                                         (plist-get r :label)))
                       (agent-session-hub-local--read-records)))
        (name base)
        (n 1))
    (while (or (member name taken) (get-buffer name))
      (setq n (1+ n)
            name (format "%s<%d>" base n)))
    name))

(defun agent-session-hub-local--buffer-name (record)
  "Return the buffer name of RECORD: its given name, else its key.
The :buffer entry stays the record's key after a rename."
  (or (plist-get record :label) (plist-get record :buffer)))

(defun agent-session-hub-local--rename (label)
  "Store LABEL in this buffer's record; return the buffer name.
Return nil when the buffer runs no recorded local agent."
  (when-let* ((record agent-session-hub-local-buffer-record))
    (let ((new (plist-put (copy-sequence record) :label label)))
      (when (agent-session-hub-local--record-for (plist-get record :buffer))
        (agent-session-hub-local--add-record new))
      (setq agent-session-hub-local-buffer-record new)
      (agent-session-hub-local--buffer-name new))))

(add-hook 'agent-session-hub-rename-functions
          #'agent-session-hub-local--rename)

;;;; Launching

(defvar agent-session-hub-local--preserve-records nil
  "Non-nil while buffers are killed without forgetting their agents.
Bound by restore, and set when Emacs is exiting.")

(defvar-local agent-session-hub-local-buffer-record nil
  "The record of the local agent that runs in this buffer.")

(defun agent-session-hub-local--note-exit ()
  "Keep the records while Emacs exits."
  (setq agent-session-hub-local--preserve-records t))

(defun agent-session-hub-local--kill-buffer-function ()
  "Forget the agent of the buffer being killed, unless records are kept."
  (when (and agent-session-hub-local-buffer-record
             (not agent-session-hub-local--preserve-records))
    (agent-session-hub-local--remove-record
     (plist-get agent-session-hub-local-buffer-record :buffer))))

(defun agent-session-hub-local--sentinel (process message)
  "Run the hub sentinel, then drop the record when PROCESS exited with 0.
MESSAGE is passed on to the hub sentinel."
  (let ((buffer (process-buffer process)))
    (agent-session-hub--sentinel process message)
    (when (and (eq (process-status process) 'exit)
               (eql (process-exit-status process) 0)
               (buffer-live-p buffer))
      (when-let* ((record (buffer-local-value
                           'agent-session-hub-local-buffer-record buffer)))
        (agent-session-hub-local--remove-record (plist-get record :buffer))))))

(defun agent-session-hub-local--launch (record mode &optional display)
  "Start the agent of RECORD in its buffer and return the buffer.
MODE is `start' or `resume'.  A buffer of that name is replaced.  When
DISPLAY is non-nil the buffer is shown first so eat sizes its terminal
to the window."
  (let* ((name (agent-session-hub-local--buffer-name record))
         (dir (plist-get record :dir))
         (command (agent-session-hub-local--argv record mode))
         (full (append (agent-session-hub-local--resolve-program
                        (car command))
                       (cdr command)))
         (old (get-buffer name)))
    (when old
      (let ((agent-session-hub-local--preserve-records t)
            (kill-buffer-query-functions nil))
        (kill-buffer old)))
    (add-hook 'kill-emacs-hook #'agent-session-hub-local--note-exit)
    (let ((buffer (get-buffer-create name)))
      (when display (pop-to-buffer buffer))
      (with-current-buffer buffer
        (unless (derived-mode-p 'eat-mode) (eat-mode))
        (setq agent-session-hub-local-buffer-record record)
        (setq agent-session-hub-buffer-label (plist-get record :label))
        (add-hook 'kill-buffer-hook
                  #'agent-session-hub-local--kill-buffer-function nil t)
        (setq default-directory (file-name-as-directory dir)))
      (agent-session-hub--spawn buffer name full dir)
      (when-let* ((proc (get-buffer-process buffer)))
        (set-process-sentinel proc #'agent-session-hub-local--sentinel))
      buffer)))

;;;###autoload
(defun agent-session-hub-local-start (dir agent &optional command)
  "Start AGENT in directory DIR in an eat buffer and record it.
AGENT is the name of a profile in `agent-session-hub-local-profiles'.
COMMAND is the command line of the generic agent.  Return the buffer."
  (interactive
   (let* ((dir (read-directory-name "Agent directory: " nil nil t))
          (agent (completing-read
                  "Agent: " (mapcar #'car agent-session-hub-local-profiles)
                  nil t))
          (command (and (equal agent "generic")
                        (read-string "Command: "))))
     (list dir agent command)))
  (let* ((profile (agent-session-hub-local--profile agent))
         (dir (directory-file-name (expand-file-name dir)))
         (new-id (plist-get profile :new-session-id))
         (name (agent-session-hub-local--free-name
                (format agent-session-hub-local-buffer-name-format
                        agent (file-name-nondirectory dir))))
         (record (list :dir dir :agent agent
                       :session-id (and new-id (funcall new-id))
                       :command command :buffer name)))
    (agent-session-hub-local--add-record record)
    (condition-case err
        (agent-session-hub-local--launch record 'start t)
      (error (agent-session-hub-local--remove-record name)
             (signal (car err) (cdr err))))))

;;;###autoload
(defun agent-session-hub-local-adopt (dir agent session-id &optional extra-args)
  "Record an agent that already runs outside the hub, without launching it.
DIR is its working directory, AGENT a profile name, SESSION-ID the id
its resume command needs (nil when the profile does not use one), and
EXTRA-ARGS a list of options to pass on every launch (for example
\"--dangerously-skip-permissions\").  The next restore resumes it in a
hub buffer, so stop the outside process first.  Return the buffer name."
  (let* ((dir (directory-file-name (expand-file-name dir)))
         (name (agent-session-hub-local--free-name
                (format agent-session-hub-local-buffer-name-format
                        agent (file-name-nondirectory dir)))))
    (agent-session-hub-local--profile agent)
    (agent-session-hub-local--add-record
     (list :dir dir :agent agent :session-id session-id
           :extra-args extra-args :buffer name))
    name))

;;;###autoload
(defun agent-session-hub-local-restore ()
  "Relaunch every recorded local agent whose buffer is not live.
Each is resumed in its directory.  Return the number relaunched."
  (interactive)
  (let ((count 0))
    (dolist (record (agent-session-hub-local--read-records))
      (unless (agent-session-hub--buffer-live-p
               (get-buffer (agent-session-hub-local--buffer-name record)))
        (condition-case err
            (progn (agent-session-hub-local--launch record 'resume)
                   (cl-incf count))
          (error (agent-session-hub--message
                  "%s: %s" (plist-get record :buffer)
                  (error-message-string err))))))
    (agent-session-hub--message "restored %d local agent(s)" count)
    count))

(provide 'agent-session-hub-local)
;;; agent-session-hub-local.el ends here
