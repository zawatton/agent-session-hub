;;; agent-session-hub.el --- Keep terminal agents alive in remote tmux  -*- lexical-binding: t; -*-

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

;; Agent-agnostic hub for long-running terminal programs (claude, codex,
;; any CLI).  The programs live in tmux sessions on a remote Linux host,
;; so they survive Windows and Emacs restarts.  Each tmux session is
;; shown in an `eat' buffer; `agent-session-hub-restore-all' re-opens all
;; of them after Emacs restarts.
;;
;; Native Windows Emacs has no pty.  There the terminal is attached
;; through a node-pty broker (broker.js) that owns a real ConPTY.  The
;; broker pty and eat's terminal must have the same size, otherwise tmux
;; output is drawn wrongly: the broker is spawned with eat's current size
;; and every eat resize is forwarded to it as a control line.
;;
;; Nothing is installed into the user's init.  To restore at startup set
;; `agent-session-hub-restore-on-startup' (via Customize) or add
;; `agent-session-hub-maybe-restore-on-startup' to
;; `emacs-startup-hook' yourself.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'eat)

(declare-function agent-session-hub-local-restore "agent-session-hub-local")

;;;; Customization

(defgroup agent-session-hub nil
  "Remote tmux sessions for terminal agents, shown in eat buffers."
  :group 'eat
  :prefix "agent-session-hub-")

(defcustom agent-session-hub-hosts nil
  "Remote hosts that carry the tmux sessions.
Each element is either (NAME . DESTINATION) or a plist
\(:name NAME :destination DESTINATION).  DESTINATION is anything the
ssh client accepts, such as USER@HOST or a Host alias."
  :type '(repeat (choice (cons :tag "Pair" string string)
                         (plist :tag "Plist"
                                :options ((:name string)
                                          (:destination string)))))
  :group 'agent-session-hub)

(defcustom agent-session-hub-ssh-program nil
  "The ssh program, or nil to derive it.
On Windows the OpenSSH client under the system root is used, elsewhere
the first `ssh' on `exec-path'."
  :type '(choice (const :tag "Derive" nil) file)
  :group 'agent-session-hub)

(defcustom agent-session-hub-node-program "node"
  "Node.js executable that runs the pty broker (Windows only)."
  :type 'string
  :group 'agent-session-hub)

(defcustom agent-session-hub-broker-path nil
  "Path of the node-pty broker script, or nil to derive it.
A script at ccih-pty-broker/broker.js below the custom-lisp directory
of `user-emacs-directory' is used if there is one, otherwise the
broker/broker.js that comes with this package."
  :type '(choice (const :tag "Derive" nil) file)
  :group 'agent-session-hub)

(defcustom agent-session-hub-connect-timeout 5
  "Seconds ssh waits for a connection when listing sessions."
  :type 'integer
  :group 'agent-session-hub)

(defcustom agent-session-hub-list-timeout 20
  "Seconds after which a session listing that has not finished is killed.
Right after a reboot the network can accept a connection and then
stall, which `agent-session-hub-connect-timeout' does not cover; the
killed listing counts as a failed attempt and is retried."
  :type 'number
  :group 'agent-session-hub)

(defcustom agent-session-hub-retry-count 30
  "How many times `agent-session-hub-restore-all' retries a host.
The retries come after the first attempt.  The default covers a few
minutes, as the network may take that long after a reboot."
  :type 'integer
  :group 'agent-session-hub)

(defcustom agent-session-hub-retry-interval 10
  "Seconds between retries of an unreachable host."
  :type 'number
  :group 'agent-session-hub)

(defcustom agent-session-hub-restore-filter nil
  "Restrict which sessions `agent-session-hub-restore-all' opens.
nil means every session.  A string is a regexp matched against the
session name.  A function is called with a session record and
returns non-nil to restore it."
  :type '(choice (const :tag "All sessions" nil)
                 (regexp :tag "Name regexp")
                 function)
  :group 'agent-session-hub)

(defcustom agent-session-hub-buffer-name-format "*ash:%s:%s*"
  "Format of buffer names; arguments are the host name and session name."
  :type 'string
  :group 'agent-session-hub)

(defcustom agent-session-hub-names-file
  (expand-file-name "agent-session-hub-names.eld" user-emacs-directory)
  "File that keeps the names given to remote sessions.
See `agent-session-hub-rename'."
  :type 'file
  :group 'agent-session-hub)

(defcustom agent-session-hub-tmux-client-features "sync"
  "Terminal features passed to the remote tmux client with -T, or nil.
With \"sync\", tmux wraps each screen update in synchronized output
marks and the hub shows only whole updates, so text being typed does
not jump while the agent redraws.  -T needs tmux 3.2 or later."
  :type '(choice (const :tag "None" nil) string)
  :group 'agent-session-hub)

(defcustom agent-session-hub-reconnect-delay 15
  "Seconds before reattaching a remote session whose ssh dropped.
nil disables reconnection."
  :type '(choice (const :tag "Never" nil) number))

(defcustom agent-session-hub-extra-environment '("FORCE_COLOR=3")
  "Environment entries (\"NAME=VALUE\") added for brokered commands.
FORCE_COLOR makes Node.js agents such as Claude Code use colours,
which they otherwise turn off behind the Windows pty broker."
  :type '(repeat string))

(defcustom agent-session-hub-terminal-mouse nil
  "Non-nil lets agents in hub buffers receive mouse events.
Claude Code turns on reporting of every mouse movement on each redraw,
so with this on, moving the mouse over a session window sends a stream
of events that the agent redraws for and that keys queue behind.  With
nil the mouse works as in any Emacs buffer."
  :type 'boolean)

(defcustom agent-session-hub-ambiguous-width 1
  "Column width of East Asian ambiguous characters in hub buffers.
Agents and tmux count box drawing, `…' and `●' as one column, but a
Japanese language environment makes Emacs count them as two, which
breaks the terminal layout.  nil keeps Emacs's global widths."
  :type '(choice (const :tag "Keep global widths" nil) natnum))

(defcustom agent-session-hub-restore-local t
  "Non-nil means `agent-session-hub-restore-all' also relaunches local agents.
Local agents are those recorded by `agent-session-hub-local-start'."
  :type 'boolean
  :group 'agent-session-hub)

(defcustom agent-session-hub-restore-on-startup nil
  "Non-nil means restore all sessions when Emacs has started.
Setting this through Customize puts
`agent-session-hub-maybe-restore-on-startup' on
`emacs-startup-hook'; the package never touches the hook otherwise."
  :type 'boolean
  :set (lambda (symbol value)
         (set-default symbol value)
         (if value
             (add-hook 'emacs-startup-hook
                       #'agent-session-hub-maybe-restore-on-startup)
           (remove-hook 'emacs-startup-hook
                        #'agent-session-hub-maybe-restore-on-startup)))
  :group 'agent-session-hub)

;;;; Session records and hosts

(cl-defstruct (agent-session-hub-session
               (:constructor agent-session-hub-session-create)
               (:copier nil))
  "A remote multiplexer session.
PROPS is a plist reserved for per-session extensions."
  host destination name attached activity props)

(defun agent-session-hub--message (format-string &rest args)
  "Show FORMAT-STRING with ARGS, prefixed with the package name."
  (apply #'message (concat "agent-session-hub: " format-string) args))

(defun agent-session-hub--send-string (process string)
  "Send STRING to PROCESS."
  (process-send-string process string))

(defun agent-session-hub--normalize-host (entry)
  "Return host ENTRY as a plist (:name NAME :destination DEST)."
  (if (and (consp entry) (keywordp (car entry)))
      (list :name (plist-get entry :name)
            :destination (plist-get entry :destination))
    (list :name (car entry) :destination (cdr entry))))

(defun agent-session-hub--hosts ()
  "Return `agent-session-hub-hosts' as a list of normalized plists."
  (mapcar #'agent-session-hub--normalize-host agent-session-hub-hosts))

(defun agent-session-hub--host-by-name (name)
  "Return the normalized host called NAME, or signal a user error."
  (or (cl-find name (agent-session-hub--hosts)
               :key (lambda (h) (plist-get h :name)) :test #'equal)
      (user-error "Unknown host: %s" name)))

(defun agent-session-hub--valid-session-name-p (name)
  "Return non-nil when NAME is safe to pass to a remote shell."
  (and (stringp name) (string-match-p "\\`[[:alnum:]_-]+\\'" name)))

(defun agent-session-hub--ssh-program ()
  "Return the ssh program to run."
  (or agent-session-hub-ssh-program
      (if (eq system-type 'windows-nt)
          (expand-file-name "System32/OpenSSH/ssh.exe"
                            (or (getenv "SystemRoot") "/Windows"))
        (or (executable-find "ssh") "ssh"))))

;;;; Parsing tmux output

(defconst agent-session-hub--list-format
  (mapconcat #'identity
             '("#S" "#{session_attached}" "#{session_activity}") "\t")
  "Format string given to `tmux ls -F'.")

(defun agent-session-hub--parse-list (output host-plist)
  "Parse tmux session list OUTPUT of the host HOST-PLIST.
Return a list of `agent-session-hub-session' records.  Lines that do
not have the three tab separated fields are ignored."
  (let (result)
    (dolist (line (split-string (or output "") "[\r\n]+" t))
      (let ((fields (split-string line "\t")))
        (when (and (= (length fields) 3)
                   (agent-session-hub--valid-session-name-p (nth 0 fields))
                   (string-match-p "\\`[0-9]+\\'" (nth 1 fields))
                   (string-match-p "\\`[0-9]+\\'" (nth 2 fields)))
          (push (agent-session-hub-session-create
                 :host (plist-get host-plist :name)
                 :destination (plist-get host-plist :destination)
                 :name (nth 0 fields)
                 :attached (string-to-number (nth 1 fields))
                 :activity (string-to-number (nth 2 fields)))
                result))))
    (nreverse result)))

(defun agent-session-hub--interpret-list (host-plist exit-code output)
  "Interpret the result of listing sessions on HOST-PLIST.
EXIT-CODE and OUTPUT come from the ssh process.  Return (ok . SESSIONS)
or (error . MESSAGE).  A host without a tmux server has no sessions."
  (cond
   ((eq exit-code 0)
    (cons 'ok (agent-session-hub--parse-list output host-plist)))
   ((and (eq exit-code 1)
         (string-match-p
          "no server running\\|error connecting to\\|No such file"
          (or output "")))
    (cons 'ok nil))
   (t (cons 'error (format "ssh/tmux failed with status %s: %s"
                           exit-code (string-trim (or output "")))))))

(defun agent-session-hub--list-args (host-plist)
  "Return the ssh arguments that list the sessions of HOST-PLIST."
  (list "-o" "BatchMode=yes"
        "-o" (format "ConnectTimeout=%d" agent-session-hub-connect-timeout)
        (plist-get host-plist :destination)
        (format "tmux ls -F '%s'" agent-session-hub--list-format)))

;;;; Listing sessions

(defun agent-session-hub--list-sync (host-plist)
  "List the sessions of HOST-PLIST synchronously.
Return (ok . SESSIONS) or (error . MESSAGE)."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (condition-case err
          (let ((code (apply #'call-process
                             (agent-session-hub--ssh-program) nil t nil
                             (agent-session-hub--list-args host-plist))))
            (agent-session-hub--interpret-list
             host-plist code (buffer-string)))
        (error (cons 'error (error-message-string err)))))))

(defun agent-session-hub--with-deadline (seconds process)
  "Kill PROCESS if it is still running after SECONDS; return PROCESS.
Killing it runs its sentinel as for any other failure."
  (run-with-timer seconds nil
                  (lambda ()
                    (when (process-live-p process)
                      (delete-process process))))
  process)

(defun agent-session-hub--list-async (host-plist callback)
  "List the sessions of HOST-PLIST without blocking.
Call CALLBACK with (ok . SESSIONS) or (error . MESSAGE) when done."
  (let ((buf (generate-new-buffer " *ash-list*")))
    (condition-case err
        (agent-session-hub--with-deadline
         agent-session-hub-list-timeout
         (make-process
         :name "ash-list" :buffer buf :noquery t
         :connection-type 'pipe :coding 'utf-8-unix
         :command (cons (agent-session-hub--ssh-program)
                        (agent-session-hub--list-args host-plist))
         :sentinel
         (lambda (proc _event)
           (when (memq (process-status proc) '(exit signal))
             (let ((out (with-current-buffer buf (buffer-string)))
                   (code (process-exit-status proc)))
               (kill-buffer buf)
               (funcall callback (agent-session-hub--interpret-list
                                  host-plist code out)))))))
      (error
       (kill-buffer buf)
       (funcall callback (cons 'error (error-message-string err)))))))

;;;; Terminal size synchronisation (broker on Windows)

(defun agent-session-hub--resize-message (cols rows)
  "Return the broker control line that resizes its pty to COLS x ROWS."
  (concat (string 0) (format "CCIH:RESIZE %d %d\n" cols rows)))

(defun agent-session-hub--sync-size (process)
  "Tell the broker of PROCESS the current size of its eat terminal.
Nothing is sent when the size did not change since the last message."
  (when (and (process-live-p process) (process-buffer process))
    (with-current-buffer (process-buffer process)
      (when (and (boundp 'eat-terminal) eat-terminal)
        (let ((size (eat-term-size eat-terminal)))
          (unless (equal size (process-get process 'agent-session-hub-size))
            (process-put process 'agent-session-hub-size size)
            (agent-session-hub--send-string
             process
             (agent-session-hub--resize-message (car size) (cdr size)))))))))

(defvar-local agent-session-hub--row-cache nil
  "Rows of the last full-screen repaints, or nil.
A vector [WIDTH HEIGHT MAIN-DISPLAY ROWS] where ROWS has one slot per
screen row: nil, or (INCOMING-SGR SEGMENT OUTGOING-SGR SPAN) of the
text last applied from that row on, which wraps over SPAN rows.
See `agent-session-hub--feed-frames'.")

(defvar-local agent-session-hub--sgr-state nil
  "The SGR sequences since the last full reset in the output, or nil.
The string is empty right after a reset.  Nil means unknown.")

(defconst agent-session-hub--row-cache-max-age 5
  "Seconds after which the remembered rows are forgotten.
The next repaint is then applied in full, so a row that ever went wrong
on the screen is put right, as it would be without the cache.")

(defvar-local agent-session-hub--row-cache-since nil
  "`float-time' at which the rows were last forgotten for their age.")

(defun agent-session-hub--expire-row-cache ()
  "Forget the rows if `agent-session-hub--row-cache-max-age' has passed."
  (let ((now (float-time)))
    (unless (and agent-session-hub--row-cache-since
                 (< (- now agent-session-hub--row-cache-since)
                    agent-session-hub--row-cache-max-age))
      (agent-session-hub--clear-row-cache)
      (setq agent-session-hub--row-cache-since now))))

(defun agent-session-hub--clear-row-cache ()
  "Forget what is known about the rows of the screen."
  (setq agent-session-hub--row-cache nil))

(defun agent-session-hub--adjust-window-size (process windows)
  "Resize eat's terminal for PROCESS in WINDOWS, then the broker pty.
Return the size, as `eat--adjust-process-window-size' does.  A resize
can cut a multi-column character in two or fail halfway, so the display
is repaired afterwards."
  (let* ((failed nil)
         (size (condition-case err
                   (eat--adjust-process-window-size process windows)
                 (error
                  (setq failed t)
                  (when (buffer-live-p (process-buffer process))
                    (with-current-buffer (process-buffer process)
                      (agent-session-hub--recover-resize err)))
                  nil))))
    (when (and (or size failed) (buffer-live-p (process-buffer process)))
      (with-current-buffer (process-buffer process)
        (agent-session-hub--clear-row-cache)
        (when (and (boundp 'eat-terminal) eat-terminal)
          (condition-case nil
              (agent-session-hub--repair-display eat-terminal 'buffer)
            (error nil)))))
    (when (or size failed)
      (agent-session-hub--sync-size process))
    size))

(defvar-local agent-session-hub--pending-escape nil
  "Incomplete escape sequence that ended the previous output, or nil.
It is put in front of the next output, so that the splitting of output
at escape sequences always sees whole sequences.")

(defvar-local agent-session-hub--error-reported nil
  "Non-nil once a terminal error was reported for this buffer.")

;;;; Spawning

(defconst agent-session-hub--directory
  (file-name-directory (or (macroexp-file-name) default-directory))
  "Directory this package was loaded from.")

(defun agent-session-hub--broker-js ()
  "Return the readable broker script path, or signal a user error."
  (let* ((own (expand-file-name "custom-lisp/ccih-pty-broker/broker.js"
                                user-emacs-directory))
         (bundled (expand-file-name "broker/broker.js"
                                    agent-session-hub--directory))
         (js (or agent-session-hub-broker-path
                 (if (file-readable-p own) own bundled))))
    (unless (file-readable-p js)
      (user-error "Broker script not found: %s (set `%s')"
                  js 'agent-session-hub-broker-path))
    (when (and (equal js bundled)
               (not (file-directory-p
                     (expand-file-name "node_modules"
                                       (file-name-directory js)))))
      (user-error "Run `npm ci' in %s first" (file-name-directory js)))
    js))

(defun agent-session-hub--node-executable ()
  "Return the absolute node executable, or signal a user error."
  (or (and (file-name-absolute-p agent-session-hub-node-program)
           (file-executable-p agent-session-hub-node-program)
           agent-session-hub-node-program)
      (executable-find agent-session-hub-node-program)
      (user-error "Node.js not found: %s" agent-session-hub-node-program)))

(defun agent-session-hub--ensure-windows-pty ()
  "Load the optional helper that routes eat through a Windows launcher."
  (require 'eat-windows-pty nil t))

(defun agent-session-hub--broker-command (node js width height command
                                               &optional cwd)
  "Return the argv that runs COMMAND inside the broker at WIDTH x HEIGHT.
NODE is the node executable and JS the broker script.  COMMAND is a
list (PROGRAM . ARGS).  A non-nil CWD becomes the broker's --cwd."
  (append (list node js
                "--cols" (number-to-string width)
                "--rows" (number-to-string height))
          (and cwd (list "--cwd" (agent-session-hub--native-dir cwd)))
          (list "--")
          command))

(defun agent-session-hub--native-dir (dir)
  "Return DIR with an upper-case Windows drive letter.
Emacs writes the drive letter of an expanded name in lower case, but
agents key per-directory state (trust, sessions) by the directory
spelled with an upper-case drive, so \"d:/x\" would look like a new,
untrusted project with no sessions to resume."
  (if (string-match-p "\\`[a-z]:" dir)
      (concat (upcase (substring dir 0 1)) (substring dir 1))
    dir))

(defun agent-session-hub--tmux-command (host-plist session)
  "Return the argv that attaches to or creates SESSION on HOST-PLIST."
  (unless (agent-session-hub--valid-session-name-p session)
    (user-error "Invalid session name: %s" session))
  (list (agent-session-hub--ssh-program) "-t"
        (plist-get host-plist :destination)
        (if agent-session-hub-tmux-client-features
            (format "tmux -T %s new -A -s %s"
                    agent-session-hub-tmux-client-features session)
          (format "tmux new -A -s %s" session))))

(defun agent-session-hub--spawn-broker (buffer name command &optional cwd)
  "Run COMMAND (PROGRAM . ARGS) in BUFFER through the pty broker.
The broker is started with the size of eat's terminal, and later eat
resizes are forwarded.  A non-nil CWD is the working directory of
COMMAND.  The current buffer must be in `eat-mode'."
  (let ((node (agent-session-hub--node-executable))
        (js (agent-session-hub--broker-js))
        (size nil))
    (agent-session-hub--ensure-windows-pty)
    ;; Force UTF-8 on the broker pipe; the locale default (for example
    ;; cp932) would corrupt the byte stream.
    (let ((coding-system-for-read 'utf-8-unix)
          (coding-system-for-write 'utf-8-unix)
          ;; Agents behind ConPTY detect no colour support and draw
          ;; everything plain, hiding dim placeholders.
          (process-environment
           (append agent-session-hub-extra-environment process-environment)))
      (cl-letf (((symbol-function 'eat--build-command)
                 (lambda (cmd switches width height)
                   (setq size (cons width height))
                   (agent-session-hub--broker-command
                    node js width height (cons cmd switches) cwd))))
        (eat-exec buffer name (car command) nil (cdr command))))
    (when-let* ((proc (get-buffer-process buffer)))
      (set-process-coding-system proc 'utf-8-unix 'utf-8-unix)
      (process-put proc 'agent-session-hub-size size)
      (process-put proc 'adjust-window-size-function
                   #'agent-session-hub--adjust-window-size)
      (agent-session-hub--install-filter proc))))

(defvar ambiguous-width-chars)

(defun agent-session-hub--set-char-widths ()
  "Give the current buffer its own ambiguous-character widths.
See `agent-session-hub-ambiguous-width'."
  (when agent-session-hub-ambiguous-width
    (let ((table (copy-sequence char-width-table)))
      ;; A char-table since Emacs 30, a list of ranges before.
      (if (char-table-p ambiguous-width-chars)
          (map-char-table
           (lambda (range value)
             (when value
               (set-char-table-range table range
                                     agent-session-hub-ambiguous-width)))
           ambiguous-width-chars)
        (dolist (range ambiguous-width-chars)
          (set-char-table-range table range
                                agent-session-hub-ambiguous-width)))
      (setq-local char-width-table table))))

(defun agent-session-hub--set-line-display ()
  "Show the current buffer's lines unwrapped.
Terminal lines already fit the window.  Text displayed at point, such
as an input method's inline preedit, would otherwise push a full line
past the window edge and wrap it, shifting every line below.
Automatic horizontal scrolling is off too: with truncated lines the
last column holds the continuation glyph, so a terminal cursor in that
column made Emacs scroll the window sideways and hide the line starts.
A buffer's own `line-spacing', even 0, keeps redisplay from reusing the
lines that did not change, so every change redrew the whole window."
  (when (bound-and-true-p visual-line-mode)
    (visual-line-mode -1))
  (setq-local word-wrap nil)
  (setq-local truncate-lines t)
  (setq-local line-spacing nil)
  (setq-local auto-hscroll-mode nil))

(defvar-local agent-session-hub--faint-cookie nil
  "Face remapping cookie of `agent-session-hub--set-faint-face'.")

(declare-function eat--grab-mouse "eat" (terminal mode))

(defun agent-session-hub--set-mouse ()
  "Apply `agent-session-hub-terminal-mouse' to the current buffer.
Also drops a mouse mode the agent already requested."
  (unless agent-session-hub-terminal-mouse
    (setq-local eat-enable-mouse nil)
    (when (bound-and-true-p eat--mouse-grabbing-type)
      (eat--grab-mouse nil nil))))

(defun agent-session-hub--set-faint-face ()
  "Draw faint (SGR 2) text in the current buffer like the `shadow' face.
eat's `eat-term-faint' has no colour of its own, so agents' dim
placeholders and suggestions looked like typed input."
  (unless agent-session-hub--faint-cookie
    (setq agent-session-hub--faint-cookie
          (face-remap-add-relative 'eat-term-faint 'shadow))))

(declare-function emojify-mode "emojify" (&optional arg))

(defun agent-session-hub--disable-emojify ()
  "Turn off `emojify-mode' in the current buffer.
It searches every changed line for emojis at each redisplay, which is
most of the redisplay time of a terminal, and its images do not have
the width the program counts with."
  (when (bound-and-true-p emojify-mode)
    (emojify-mode -1)))

(defvar agent-session-hub--hub-buffer)

(defun agent-session-hub--spawn (buffer name command &optional cwd)
  "Run COMMAND (PROGRAM . ARGS) in the eat BUFFER as process NAME.
A non-nil CWD is the working directory of COMMAND."
  (with-current-buffer buffer
    (setq agent-session-hub--pending-escape nil
          agent-session-hub--sgr-state nil)
    (agent-session-hub--clear-row-cache)
    (agent-session-hub--set-char-widths)
    (agent-session-hub--set-line-display)
    (agent-session-hub--disable-emojify)
    (agent-session-hub--set-faint-face)
    (setq agent-session-hub--hub-buffer t)
    (agent-session-hub--set-mouse)
    (agent-session-hub-buffer-mode 1)
    (agent-session-hub--init-evil-state))
  (if (eq system-type 'windows-nt)
      (agent-session-hub--spawn-broker buffer name command cwd)
    (let ((default-directory (if cwd (file-name-as-directory cwd)
                               default-directory)))
      (eat-exec buffer name (car command) nil (cdr command)))))

(defun agent-session-hub--start (buffer host-plist session)
  "Turn BUFFER into an eat buffer attached to SESSION on HOST-PLIST."
  (with-current-buffer buffer
    (unless (derived-mode-p 'eat-mode)
      (eat-mode)))
  (agent-session-hub--spawn
   buffer (buffer-name buffer)
   (agent-session-hub--tmux-command host-plist session)))

;;;; Output filter and wide characters

;; Eat's `eat--t-write' loops forever (and grows memory) when a
;; double-width character arrives with one free column left.  Clamping
;; `char-width' to 1 avoids the loop but makes eat place wide characters
;; in one column while ConPTY and tmux use two, so cursor movements that
;; skip the second cell show up as inserted spaces.
;;
;; Hub buffers keep the real width instead and prevent the loop by
;; feeding eat the way a real terminal behaves: a wide character that
;; does not fit in the last column wraps to the next line.  This cannot
;; be done by advising `eat--t-write' because eat is native-compiled
;; and its internal calls bypass advice, so hub buffers use their own
;; process filter that splits the output around wide characters.
;;
;; The same split protects eat's erase and shift sequences, which do not
;; know that a wide character is stored as an invisible space plus the
;; character, and a cursor eat counts one column too far after a full
;; line.  An error of eat is caught and the display repaired, so one bad
;; piece cannot stop the output that follows.

(defconst agent-session-hub--filter-interval 0.02
  "Seconds between processing of queued broker output.")

(defvar-local agent-session-hub--queue nil
  "Output chunks of this buffer's process, newest first.")

(defvar-local agent-session-hub--timer nil
  "Pending timer that processes `agent-session-hub--queue'.")

(defvar-local agent-session-hub--last-drain nil
  "`float-time' at which the last drain of this buffer ended, or nil.")

(defconst agent-session-hub--split-regexp
  "[^\0-\x7f]\\|\b\\|\e\\[[0-9;:]*[KJ@PXLMD]"
  "Match what output is split at before it is fed to eat.
That is a non-ASCII character (possibly wide), a backspace, or a CSI
sequence without private prefix that erases, shifts, scrolls lines or
moves the cursor left.  The last three need the cursor and the
characters around it to be in a state eat can handle.")

(defconst agent-session-hub--incomplete-escape-regexp
  "\e\\(?:\\[[0-?]*[ -/]*\\)?\\'"
  "Match an escape sequence cut short at the end of a string.")

(defun agent-session-hub--live-term-p (terminal)
  "Return non-nil if TERMINAL is an eat terminal with a live buffer."
  (and (eat--t-term-p terminal)
       (buffer-live-p (eat--t-term-buffer terminal))))

(defun agent-session-hub--blank-cells (beg end)
  "Turn the characters from BEG to END into plain spaces, in place.
Every property eat uses for multi-column characters is removed; the
face stays.  The length of the text does not change."
  (let ((inhibit-read-only t)
        (inhibit-modification-hooks t)
        (pos beg))
    (while (< pos end)
      (unless (memq (char-after pos) '(?\s ?\n))
        (let ((face (get-text-property pos 'face))
              (font-lock-face (get-text-property pos 'font-lock-face)))
          (save-excursion
            (goto-char pos)
            (delete-char 1)
            (insert (propertize " " 'face face
                                'font-lock-face font-lock-face)))))
      (cl-incf pos))
    (remove-text-properties
     beg end '(invisible nil eat--t-invisible-space nil eat--t-char-width nil))))

(defun agent-session-hub--unwide-at-point (&optional inclusive)
  "Replace the multi-column character that point is inside of by spaces.
Point is inside when it is between its invisible spaces and the
character, or between two of the invisible spaces.  With INCLUSIVE also
replace a character that starts at point.  Point and the column stay as
they are.  Eat's erase functions leave an orphan invisible space behind
in these cases, and the next write signals an error."
  (let* ((p (point))
         (inv-here (get-text-property p 'eat--t-invisible-space))
         (inv-before (and (> p (point-min))
                          (get-text-property (1- p) 'eat--t-invisible-space))))
    (cond
     ((or inv-before (and inclusive inv-here))
      (let* ((beg (previous-single-property-change
                   (if inv-here (1+ p) p) 'eat--t-invisible-space
                   nil (point-min)))
             (run-end (if inv-here
                          (next-single-property-change
                           p 'eat--t-invisible-space nil (point-max))
                        p))
             (end (if (and (< run-end (point-max))
                           (get-text-property run-end 'eat--t-char-width)
                           (not (get-text-property
                                 run-end 'eat--t-invisible-space)))
                      (1+ run-end)
                    run-end)))
        (agent-session-hub--blank-cells beg end)))
     ((and (not inv-here) (get-text-property p 'eat--t-char-width))
      ;; An orphan character, its invisible spaces are gone.
      (agent-session-hub--blank-cells p (1+ p))))))

(defun agent-session-hub--goto-column (x)
  "Move point to column X (one-based) of the current line.
Pad the line with spaces if it is shorter.  Run in `eat--t-with-env'."
  (let* ((bol (car (eat--t-bol)))
         (eol (car (eat--t-eol)))
         (target (+ bol (max x 1) -1)))
    (if (> target eol)
        (progn (goto-char eol)
               (insert (make-string (- target eol) ?\s)))
      (goto-char target))))

(defun agent-session-hub--prepare-sequence (terminal seq)
  "Make the screen of TERMINAL safe for the sequence SEQ, return what to feed.
SEQ is a backspace or a CSI sequence matched by
`agent-session-hub--split-regexp'; the parser must be idle.

A terminal keeps the cursor on the last column after a full line,
eat counts it one column further, so the cursor is stepped back first.
Erasing and shifting sequences get a multi-column character at point
replaced by spaces, and the cases where eat erases one cell too many or
too few are put right.  Line insertion and deletion get their count
clamped to the scroll region."
  (let* ((bs (eq (aref seq 0) ?\b))
         (final (unless bs (aref seq (1- (length seq)))))
         (params (unless bs (substring seq 2 -1)))
         (result seq))
    (eat--t-with-env terminal
      (let* ((disp (eat--t-term-display terminal))
             (cursor (eat--t-disp-cursor disp)))
        (when (= (eat--t-cur-x cursor) (1+ (eat--t-disp-width disp)))
          (eat--t-cur-left 1))
        (when (memq final '(?K ?J ?@ ?P ?X))
          (agent-session-hub--unwide-at-point
           (and (memq final '(?K ?J)) (= (string-to-number params) 1))))
        (cond
         ((and (eq final ?J) (= (string-to-number params) 1)
               (or (eobp) (eq (char-after) ?\n)))
          ;; Eat would erase the newline, or end one column off.
          (save-excursion (insert " ")))
         ((memq final '(?L ?M))
          (let ((y (eat--t-cur-y cursor))
                (end (eat--t-term-scroll-end terminal)))
            (when (<= (eat--t-term-scroll-begin terminal) y end)
              (let* ((rest (1+ (- end y)))
                     (n (max 1 (string-to-number params)))
                     (count (min n rest))
                     (op (if (and (eq final ?M) (= count rest)) ?L final)))
                (cond
                 ((and (= count rest)
                       (not (eat--t-face-bg (eat--t-term-face terminal))))
                  ;; Inserting or deleting every line down to the end of
                  ;; the region just empties them, which eat gets wrong
                  ;; when the region does not reach the display's end.
                  (agent-session-hub--empty-lines (- end y))
                  (setq result nil))
                 ((not (and (= count n) (eq op final)))
                  (setq result (format "\e[%d%c" count op)))))))))))
    result))

(defun agent-session-hub--empty-lines (more)
  "Empty the current line and the MORE lines after it.
Leave point at the column it was in.  Run in `eat--t-with-env'."
  (let* ((x (eat--t-cur-x (eat--t-disp-cursor
                           (eat--t-term-display eat--t-term))))
         (bol (car (eat--t-bol)))
         (eol (car (eat--t-eol more))))
    (delete-region bol eol)
    (goto-char bol)
    (when (< bol (point-max))
      (insert (make-string more ?\n))
      (goto-char bol))
    (agent-session-hub--goto-column x)))

(defun agent-session-hub--fix-wide-cells (beg end)
  "Blank the orphan parts of multi-column characters between BEG and END.
A complete character is a run of width-1 invisible spaces followed by
the character itself."
  (let ((pos beg))
    (while (< pos end)
      (cond
       ((get-text-property pos 'eat--t-invisible-space)
        (let* ((w (get-text-property pos 'eat--t-char-width))
               (run-end (or (next-single-property-change
                             pos 'eat--t-invisible-space nil end)
                            end)))
          (if (and w (= (- run-end pos) (1- w)) (< run-end end)
                   (eq (get-text-property run-end 'eat--t-char-width) w)
                   (not (get-text-property run-end 'eat--t-invisible-space)))
              (setq pos (1+ run-end))
            (agent-session-hub--blank-cells pos run-end)
            (setq pos run-end))))
       ((get-text-property pos 'eat--t-char-width)
        (agent-session-hub--blank-cells pos (1+ pos))
        (setq pos (1+ pos)))
       (t
        (setq pos (min (or (next-single-property-change
                            pos 'eat--t-char-width nil end)
                           end)
                       (or (next-single-property-change
                            pos 'eat--t-invisible-space nil end)
                           end))))))))

(defun agent-session-hub--repair-display (terminal from)
  "Repair the display of TERMINAL after an error.
Blank orphan parts of multi-column characters, then put the cursor
at a place inside the display where its recorded position and the
buffer position agree.  FROM is `recorded' to take the recorded
coordinates, or `buffer' to take the buffer position."
  (when (agent-session-hub--live-term-p terminal)
    (let ((inhibit-read-only t)
          (inhibit-modification-hooks t))
      (eat--t-with-env terminal
        (let* ((disp (eat--t-term-display terminal))
               (cursor (eat--t-disp-cursor disp))
               (width (eat--t-disp-width disp))
               (height (eat--t-disp-height disp))
               (begin (marker-position (eat--t-disp-begin disp)))
               y x)
          (agent-session-hub--fix-wide-cells begin (point-max))
          (if (and (eq from 'buffer) (>= (point) begin))
              (setq y (1+ (how-many "\n" begin (point)))
                    x (1+ (- (point) (car (eat--t-bol)))))
            (setq y (if (eq from 'buffer) 1 (eat--t-cur-y cursor))
                  x (if (eq from 'buffer) 1 (eat--t-cur-x cursor))))
          (setq y (max 1 (min (or y 1) height))
                x (max 1 (min (or x 1) (1+ width))))
          (goto-char begin)
          (dotimes (_ (1- y))
            (goto-char (car (eat--t-eol)))
            (if (eobp) (insert "\n") (forward-char)))
          (agent-session-hub--goto-column x)
          (agent-session-hub--unwide-at-point)
          (setf (eat--t-cur-y cursor) y
                (eat--t-cur-x cursor) x))))))

(defun agent-session-hub--sync-cursor (terminal)
  "Make the buffer position of TERMINAL's cursor match its recorded column."
  (let* ((cursor (eat--t-disp-cursor (eat--t-term-display terminal)))
         (x (eat--t-cur-x cursor))
         (pos (marker-position (eat--t-cur-position cursor))))
    (when (and pos
               (with-current-buffer (eat--t-term-buffer terminal)
                 (save-excursion
                   (goto-char pos)
                   (/= (1+ (eat--t-current-col)) x))))
      (let ((inhibit-read-only t)
            (inhibit-modification-hooks t))
        (eat--t-with-env terminal
          (agent-session-hub--goto-column x)
          (agent-session-hub--unwide-at-point))))))

(defun agent-session-hub--recover (terminal err)
  "Report the error ERR once, then repair the display of TERMINAL."
  (agent-session-hub--clear-row-cache)
  (unless agent-session-hub--error-reported
    (setq agent-session-hub--error-reported t)
    (agent-session-hub--message "terminal error: %S (display repaired)" err))
  (condition-case nil
      (agent-session-hub--repair-display terminal 'recorded)
    (error nil)))

(defun agent-session-hub--recover-resize (err)
  "Report the error ERR of a resize once for the current buffer."
  (agent-session-hub--clear-row-cache)
  (unless agent-session-hub--error-reported
    (setq agent-session-hub--error-reported t)
    (agent-session-hub--message "terminal resize error: %S" err)))

(defun agent-session-hub--feed-piece (terminal piece &optional sequence)
  "Feed the string PIECE to TERMINAL, surviving errors of eat.
A non-nil SEQUENCE says PIECE is one sequence for
`agent-session-hub--prepare-sequence'.  An error repairs the display
and the output goes on."
  (condition-case err
      (let ((live (agent-session-hub--live-term-p terminal)))
        (when (and sequence live (null (eat--t-term-parser-state terminal)))
          (setq piece (agent-session-hub--prepare-sequence terminal piece)))
        (when piece
          (eat-term-process-output terminal piece)))
    (error (agent-session-hub--recover terminal err))))

(defun agent-session-hub--skip-last-cell (terminal)
  "Step over the last cell of the cursor line of TERMINAL.
Leave the cursor in the pending wrap state, without writing to the
cell.  Return nil, doing nothing, if the cell is empty."
  (when (agent-session-hub--live-term-p terminal)
    (eat--t-with-env terminal
      (when (and (< (point) (point-max)) (/= (char-after) ?\n))
        (forward-char)
        (setf (eat--t-cur-x (eat--t-disp-cursor (eat--t-term-display terminal)))
              (1+ (eat--t-disp-width (eat--t-term-display terminal))))
        t))))

(defun agent-session-hub--feed-wide-char (terminal char width)
  "Feed the wide CHAR of WIDTH columns to TERMINAL, wrapping it if needed."
  (let* ((disp (eat--t-term-display terminal))
         (cursor (eat--t-disp-cursor disp))
         (columns (eat--t-disp-width disp)))
    (when (<= width columns)
      ;; Make eat wrap before the character, as a terminal does when it
      ;; does not fit: the last column is skipped, with what is in it.
      (when (and (null (eat--t-term-parser-state terminal))
                 (= (eat--t-cur-x cursor) columns))
        (unless (agent-session-hub--skip-last-cell terminal)
          (agent-session-hub--feed-piece terminal " ")))
      (agent-session-hub--feed-piece terminal (string char)))))

(defun agent-session-hub--fitting-run-end (terminal str pos)
  "Return the end of the text in STR from POS that fits TERMINAL's line.
Only printable characters of one or more columns count, so the text
cannot wrap or move the cursor elsewhere.  Return POS if nothing fits
or the parser is inside a sequence."
  (if (not (and (agent-session-hub--live-term-p terminal)
                (null (eat--t-term-parser-state terminal))))
      pos
    (let* ((disp (eat--t-term-display terminal))
           (room (- (1+ (eat--t-disp-width disp))
                    (eat--t-cur-x (eat--t-disp-cursor disp))))
           (end (length str))
           c w)
      (while (and (< pos end)
                  (>= (setq c (aref str pos)) ?\s)
                  (/= c ?\d)
                  (> (setq w (char-width c)) 0)
                  (>= (setq room (- room w)) 0))
        (cl-incf pos))
      pos)))

(defun agent-session-hub--feed-wide (terminal str)
  "Feed STR to TERMINAL, split where eat needs help.
STR must match `agent-session-hub--split-regexp'.  Wide characters
that do not fit wrap to the next line; the other split points are
described at `agent-session-hub--prepare-sequence'."
  (let ((pos 0)
        (run 0)
        (end (length str))
        (case-fold-search nil))
    (while (and (< pos end)
                (string-match agent-session-hub--split-regexp str pos))
      (let* ((mb (match-beginning 0))
             (me (match-end 0))
             (c (aref str mb))
             (w (if (< c 128) 0 (char-width c))))
        (cond
         ((< c 128)
          (when (> mb run)
            (agent-session-hub--feed-piece terminal (substring str run mb)))
          (agent-session-hub--feed-piece terminal (substring str mb me) t)
          (setq pos me run me))
         ((<= w 1)
          (setq pos me))
         (t
          (when (> mb run)
            (agent-session-hub--feed-piece terminal (substring str run mb)))
          ;; One piece for all that fits the line: a piece per wide
          ;; character makes a full repaint of CJK text slow.
          (let ((fit (agent-session-hub--fitting-run-end terminal str mb)))
            (if (> fit mb)
                (agent-session-hub--feed-piece terminal (substring str mb fit))
              (agent-session-hub--feed-wide-char terminal c w)
              (setq fit me))
            (setq pos fit run fit))))))
    (when (< run end)
      (agent-session-hub--feed-piece terminal (substring str run end)))))

(defun agent-session-hub--process-output (terminal output)
  "Process OUTPUT on TERMINAL without letting wide characters hang eat.
An escape sequence cut short at the end of OUTPUT waits for the next
output."
  (when agent-session-hub--pending-escape
    (setq output (concat agent-session-hub--pending-escape output)
          agent-session-hub--pending-escape nil))
  (when (string-match agent-session-hub--incomplete-escape-regexp output)
    (setq agent-session-hub--pending-escape (match-string 0 output)
          output (substring output 0 (match-beginning 0))))
  (cond
   ((string-empty-p output))
   ((let ((case-fold-search nil))
      (string-match-p agent-session-hub--split-regexp output))
    (agent-session-hub--feed-wide terminal output))
   (t (agent-session-hub--feed-piece terminal output)))
  ;; Once per output, not per piece: that made every repaint slower.
  (when (agent-session-hub--live-term-p terminal)
    (agent-session-hub--sync-cursor terminal)))

;; Hidden Claude sessions make ConPTY repaint the whole screen several
;; times a second, each repaint almost the same as the one before.  A
;; repaint is "\e[H", the rows separated by "\r\n", and a short tail
;; that moves the cursor.  Feeding all of it to eat dominates the time
;; Emacs spends, so rows that are the same as the row last applied are
;; not fed again; only the cursor movement (and the SGR state the row
;; would have left) is.  This is exact only when the row is applied the
;; same way at the same place, so anything that could make the screen
;; differ from what the cache assumes empties the cache.

(defconst agent-session-hub--frame-regexp "\e\\[\\(?:1;1\\)?H"
  "Match the sequence that starts a repaint of the screen.")

(defconst agent-session-hub--quiet-regexp
  (concat "\\`\\(?:\e\\[[0-9;:]*m\\|\e\\[\\?25[hl]"
          "\\|\e\\][^\a\e]*\\(?:\a\\|\e\\\\\\)"
          "\\|\e\\[[0-9]*;?[0-9]*H\\|\e\\[[0-9]*[GC]\\)*\\'")
  "Match output that changes no cell of the screen.
That is SGR, showing and hiding the cursor, a title and cursor
positioning without text.")

(defconst agent-session-hub--title-regexp "\e\\][^\a\e]*\\(?:\a\\|\e\\\\\\)"
  "Match a complete OSC sequence, such as one that sets the title.")

(defun agent-session-hub--plain-row-p (string &optional title)
  "Return non-nil if STRING is a row of a repaint that may be remembered.
That is printable text, SGR, erase to the end of line, erase characters
and cursor right, which give the same cells when applied again, and with
TITLE non-nil also OSC sequences.  This goes from one control
character to the next: a regexp for the whole row backtracks without
end on a long row with a control character in it."
  (let ((pos 0) (ok t) (case-fold-search nil)
        (allowed (if title
                     (concat "\e\\[\\(?:[0-9;:]*m\\|0?K\\|[0-9]*[CX]\\)\\|"
                             agent-session-hub--title-regexp)
                   "\e\\[\\(?:[0-9;:]*m\\|0?K\\|[0-9]*[CX]\\)")))
    (while (and ok (setq pos (string-match "[\0-\x1f\x7f]" string pos)))
      (if (eql pos (string-match allowed string pos))
          (setq pos (match-end 0))
        (setq ok nil)))
    ok))

(defconst agent-session-hub--sgr-regexp
  (concat "\e\\(?:\\[\\([0-9;:]*\\)m\\|c\\|8\\|\\[!p"
          "\\|\\[\\?\\(?:1049\\|1047\\|47\\)[hl]\\)")
  "Match an SGR sequence, or one that makes the SGR state unknown.")

(defconst agent-session-hub--sgr-max-length 400
  "Longest SGR state that is kept; a longer one counts as unknown.")

(defun agent-session-hub--sgr-scan (string state)
  "Return the SGR state after STRING, given the state STATE before it."
  (let ((pos 0) (case-fold-search nil))
    (while (string-match agent-session-hub--sgr-regexp string pos)
      (let ((params (match-string 1 string))
            (seq (match-string 0 string)))
        (setq pos (match-end 0))
        (cond ((null params) (setq state nil))
              ((member params '("" "0")) (setq state ""))
              (state
               (let ((new (concat state seq)))
                 (setq state (and (<= (length new)
                                      agent-session-hub--sgr-max-length)
                                  new)))))))
    state))

(defun agent-session-hub--note-plain (string)
  "Update the row cache and SGR state for STRING, output outside a repaint."
  (if (not (string-search "\e" string))
      (setq agent-session-hub--row-cache nil)
    (let ((case-fold-search nil))
      (unless (string-match-p agent-session-hub--quiet-regexp string)
        (setq agent-session-hub--row-cache nil))
      (setq agent-session-hub--sgr-state
            (agent-session-hub--sgr-scan string agent-session-hub--sgr-state)))))

(defun agent-session-hub--cache-usable-p (terminal)
  "Return non-nil if rows of TERMINAL may be skipped or remembered now."
  (let ((disp (eat--t-term-display terminal)))
    (and (not (eat--t-term-ins-mode terminal))
         (null (eat--t-term-parser-state terminal))
         (= (eat--t-term-scroll-begin terminal) 1)
         (= (eat--t-term-scroll-end terminal) (eat--t-disp-height disp)))))

(defun agent-session-hub--segment-span (segment width)
  "Return how many rows SEGMENT, written from column 1, takes at WIDTH.
ConPTY sends a line that fills the width without a line feed, so one
segment of a repaint can wrap over several rows."
  (let ((pos 0) (end (length segment)) (col 0) (rows 1)
        (case-fold-search nil))
    (while (< pos end)
      (let ((c (aref segment pos)))
        (if (and (= c ?\e)
                 (eql pos (string-match "\e\\[\\([0-9;:?]*\\)\\([A-Za-z]\\)"
                                        segment pos)))
            (progn
              (pcase (aref segment (match-beginning 2))
                (?C (setq col (min (1- width)
                                   (+ col (max 1 (string-to-number
                                                  (match-string 1 segment)))))))
                ;; These step back from a full line, see
                ;; `agent-session-hub--prepare-sequence'.
                ((or ?K ?X) (setq col (min col (1- width)))))
              (setq pos (match-end 0)))
          (if (and (= c ?\e)
                   (eql pos (string-match agent-session-hub--title-regexp
                                          segment pos)))
              (setq pos (match-end 0))
            (let ((w (if (< c 128) 1 (char-width c))))
              (when (> (+ col w) width)
                (setq rows (1+ rows) col 0))
              (setq col (+ col w)
                    pos (1+ pos)))))))
    rows))

(defun agent-session-hub--store-row (terminal row entry)
  "Remember ENTRY as what was applied from ROW (1-based) of TERMINAL on.
Forget the other rows it covers."
  (let ((cache agent-session-hub--row-cache)
        (disp (eat--t-term-display terminal)))
    (unless cache
      (setq cache (vector (eat--t-disp-width disp) (eat--t-disp-height disp)
                          (eat--t-term-main-display terminal)
                          (make-vector (eat--t-disp-height disp) nil))
            agent-session-hub--row-cache cache))
    (aset (aref cache 3) (1- row) entry)
    (agent-session-hub--forget-rows (1+ row) (+ row (nth 3 entry) -1))))

(defun agent-session-hub--forget-rows (from to)
  "Forget the rows FROM to TO (1-based, inclusive)."
  (when agent-session-hub--row-cache
    (let ((rows (aref agent-session-hub--row-cache 3)))
      (while (<= from (min to (length rows)))
        (aset rows (1- from) nil)
        (setq from (1+ from))))))

(defun agent-session-hub--feed-frame-whole (terminal string frame end pre)
  "Feed the repaint of STRING from FRAME to END to TERMINAL, then learn it.
PRE is the output in front of it that is fed with it, or nil.  Used when
no row is remembered: everything but the tail is fed in one piece, and
the rows are remembered if they were applied the way the cache assumes."
  (let* ((disp (eat--t-term-display terminal))
         (cursor (eat--t-disp-cursor disp))
         (height (eat--t-disp-height disp))
         (case-fold-search nil)
         (start (progn (string-match agent-session-hub--frame-regexp string
                                     frame)
                       (match-end 0)))
         (pos start)
         (rows nil)
         eol)
    (while (and (setq eol (string-search "\r\n" string pos))
                (<= (+ eol 2) end))
      (push (cons pos eol) rows)
      (setq pos (+ eol 2)))
    (setq rows (nreverse rows))
    (let* ((q (string-match "\e\\[[0-9;]*[HfG]" string pos))
           (cut (if (and q (< q end)) q end))
           (head (substring string pos cut))
           (tail (substring string cut end))
           (width (eat--t-disp-width disp))
           (spans (mapcar (lambda (r)
                            (agent-session-hub--segment-span
                             (substring string (car r) (cdr r)) width))
                          rows))
           (last (+ (apply #'+ spans)
                    (agent-session-hub--segment-span head width)))
           (b0 (marker-position (eat--t-disp-begin disp)))
           (state agent-session-hub--sgr-state)
           (ok t)
           entries)
      (agent-session-hub--process-output
       terminal (if pre
                    (concat pre (substring string frame cut))
                  (substring string frame cut)))
      (unless (and (<= last height)
                   (= (eat--t-cur-y cursor) last)
                   (eql (marker-position (eat--t-disp-begin disp)) b0)
                   (agent-session-hub--cache-usable-p terminal)
                   (agent-session-hub--plain-row-p head t)
                   (string-match-p agent-session-hub--quiet-regexp tail))
        (setq ok nil))
      (let ((row 1))
        (dolist (r rows)
          (let* ((span (pop spans))
                 (seg (substring string (car r) (cdr r)))
                 (out (if (string-search "\e" seg)
                          (agent-session-hub--sgr-scan seg state)
                        state)))
            (when ok
              (unless (agent-session-hub--plain-row-p seg)
                (setq ok nil))
              (when (and state out)
                (push (list row (list state seg out span)) entries)))
            (setq state out
                  row (+ row span)))))
      (when (string-search "\e" head)
        (setq state (agent-session-hub--sgr-scan head state)))
      (when (string-search "\e" tail)
        (setq state (agent-session-hub--sgr-scan tail state)))
      (setq agent-session-hub--sgr-state state)
      (when ok
        (dolist (e entries)
          (agent-session-hub--store-row terminal (car e) (cadr e))))
      (unless (string-empty-p tail)
        (agent-session-hub--process-output terminal tail)))))

(defun agent-session-hub--feed-frame-text (terminal string first)
  "Feed STRING, which has a repaint start at index FIRST, to TERMINAL.
See `agent-session-hub--feed-frames'."
  (let* ((len (length string))
         (disp (eat--t-term-display terminal))
         (cursor (eat--t-disp-cursor disp))
         (height (eat--t-disp-height disp))
         (case-fold-search nil)
         (batch nil)
         (pre nil)
         (frame first))
    (cl-flet ((flush ()
                (when batch
                  (let ((text (apply #'concat (nreverse batch))))
                    (setq batch nil)
                    (agent-session-hub--process-output terminal text))))
              (begin ()
                (marker-position (eat--t-disp-begin disp))))
      (when (> first 0)
        (setq pre (substring string 0 first))
        (agent-session-hub--note-plain pre))
      (while frame
        (string-match agent-session-hub--frame-regexp string frame)
        (let* ((start (match-end 0))
               (next (and (string-match agent-session-hub--frame-regexp
                                        string start)
                          (match-beginning 0)))
               (end (or next len))
               (pos start)
               (row 1)
               (b0 nil)
               (done nil))
          (let ((cache agent-session-hub--row-cache))
            (when (and cache
                       (not (and (= (aref cache 0) (eat--t-disp-width disp))
                                 (= (aref cache 1) height)
                                 (eq (aref cache 2)
                                     (eat--t-term-main-display terminal)))))
              (agent-session-hub--clear-row-cache)))
          (when (null agent-session-hub--row-cache)
            ;; Nothing to skip: feed the repaint in one piece, as it came,
            ;; and learn its rows afterwards.
            (agent-session-hub--feed-frame-whole terminal string frame end pre)
            (setq pre nil
                  done 'whole))
          (when pre
            (push pre batch)
            (flush)
            (setq pre nil))
          (unless done
            (push (substring string frame start) batch)
            (setq b0 (begin))
            (unless (agent-session-hub--cache-usable-p terminal)
              (agent-session-hub--clear-row-cache)
              (setq done t)))
          ;; Complete rows.
          (let (eol)
            (while (and (not done)
                        (setq eol (string-search "\r\n" string pos))
                        (<= (+ eol 2) end))
              (let* ((state agent-session-hub--sgr-state)
                     (entry (and state agent-session-hub--row-cache
                                 (aref (aref agent-session-hub--row-cache 3)
                                       (1- row)))))
                (cond
                 ((>= row height)
                  ;; A line feed in the last row scrolls.
                  (agent-session-hub--clear-row-cache)
                  (setq done t))
                 ((and entry
                       (string= state (nth 0 entry))
                       (eq t (compare-strings string pos eol
                                              (nth 1 entry) nil nil))
                       (agent-session-hub--cache-usable-p terminal))
                  (let ((out (nth 2 entry)))
                    (unless (string= out state)
                      (push "\e[m" batch)
                      (push out batch))
                    (dotimes (_ (nth 3 entry))
                      (push "\r\n" batch))
                    (setq agent-session-hub--sgr-state out
                          pos (+ eol 2)
                          row (+ row (nth 3 entry)))))
                 (t
                  (let* ((seg (substring string pos eol))
                         (out (if (string-search "\e" seg)
                                  (agent-session-hub--sgr-scan seg state)
                                state))
                         (span (agent-session-hub--segment-span
                                seg (eat--t-disp-width disp))))
                    (push (substring string pos (+ eol 2)) batch)
                    (flush)
                    (setq agent-session-hub--sgr-state out
                          pos (+ eol 2))
                    (cond
                     ((not (and (<= (+ row span) height)
                                (= (eat--t-cur-y cursor) (+ row span))
                                (eql (begin) b0)
                                (agent-session-hub--plain-row-p seg)))
                      (agent-session-hub--clear-row-cache)
                      (setq done t))
                     (t
                      (if (and state out
                               (agent-session-hub--cache-usable-p terminal))
                          (agent-session-hub--store-row
                           terminal row (list state seg out span))
                        (agent-session-hub--forget-rows row (+ row span -1)))
                      (setq row (+ row span))))))))))
          ;; What is left of the repaint: the last row and the tail.
          (when (and (< pos end) (not (eq done 'whole)))
            (let* ((q (string-match "\e\\[[0-9;]*[HfG]" string pos))
                   (cut (if (and q (< q end)) q end))
                   (head (substring string pos cut))
                   (tail (substring string cut end))
                   (last (+ row -1 (agent-session-hub--segment-span
                                    head (eat--t-disp-width disp)))))
              (agent-session-hub--note-plain-tail head tail)
              (unless (string-empty-p head)
                (push head batch))
              (flush)
              (cond
               (done (agent-session-hub--clear-row-cache))
               ((not (and (agent-session-hub--plain-row-p head t)
                          (string-match-p agent-session-hub--quiet-regexp tail)
                          (eql (begin) b0)
                          (<= last height)
                          (= (eat--t-cur-y cursor) last)))
                (agent-session-hub--clear-row-cache))
               (t (agent-session-hub--forget-rows row last)))
              (unless (string-empty-p tail)
                (agent-session-hub--process-output terminal tail))))
          (flush)
          (setq frame next))))))

(defun agent-session-hub--note-plain-tail (head tail)
  "Track the SGR state through HEAD and TAIL, the end of a repaint."
  (let ((state agent-session-hub--sgr-state))
    (when (string-search "\e" head)
      (setq state (agent-session-hub--sgr-scan head state)))
    (when (string-search "\e" tail)
      (setq state (agent-session-hub--sgr-scan tail state)))
    (setq agent-session-hub--sgr-state state)))

(defun agent-session-hub--feed-frames (terminal string)
  "Feed the output STRING to TERMINAL, skipping rows of repaints it has.
STRING is everything drained at once.  A repaint starts with a cursor
home and has its rows separated by CR LF.  A row that is the same text
entered with the same SGR state as the row last applied at its place is
not fed again, only the cursor movement and the SGR state it leaves.
Everything that is not a whole row of a repaint is passed to
`agent-session-hub--process-output' unchanged, and what could change
the screen behind the cache's back empties it.  See
`agent-session-hub--row-cache'."
  (when agent-session-hub--pending-escape
    (setq string (concat agent-session-hub--pending-escape string)
          agent-session-hub--pending-escape nil))
  (let ((first (and (agent-session-hub--live-term-p terminal)
                    (let ((case-fold-search nil))
                      (string-match agent-session-hub--frame-regexp
                                    string)))))
    (cond
     ((null first)
      (agent-session-hub--note-plain string)
      (agent-session-hub--process-output terminal string))
     (t
      (agent-session-hub--expire-row-cache)
      (agent-session-hub--feed-frame-text terminal string first)))))

;; A program redrawing its screen moves the cursor to each place it
;; writes and back.  Drawing half a redraw moves point, and with it the
;; cursor and an input method's preedit, to wherever the program was
;; writing, so the text being typed jumps around.  So output from the
;; start of an unfinished redraw is held back.  A redraw is marked by
;; synchronized output (tmux with -T sync, see
;; `agent-session-hub-tmux-client-features', wraps full redraws in it)
;; or by the cursor being hidden while it is drawn, which both tmux and
;; ConPTY do for every update.  ConPTY drops synchronized output marks.

(defconst agent-session-hub--update-marks
  '(("\e[?2026h" . "\e[?2026l")
    ("\e[?25l" . "\e[?25h"))
  "Pairs of strings that open and close a screen update.")

(defconst agent-session-hub--sync-max-hold 0.1
  "Seconds an unfinished screen update is held back at most.
A program that keeps the cursor hidden is shown this much late.")

(defvar-local agent-session-hub--sync-held-since nil
  "Time an unfinished screen update was first held back, or nil.")

(defun agent-session-hub--open-update-start (output)
  "Return the index in OUTPUT of a screen update it does not close.
Return nil when every update in OUTPUT is complete.  Updates are
delimited by `agent-session-hub--update-marks'."
  (let (start)
    (pcase-dolist (`(,open . ,close) agent-session-hub--update-marks)
      (let ((begin nil) (pos 0))
        (while (setq pos (string-search open output pos))
          (setq begin pos
                pos (1+ pos)))
        (when (and begin
                   (not (string-search close output begin))
                   (or (null start) (< begin start)))
          (setq start begin))))
    start))

(defun agent-session-hub--split-chunks (chunks pos)
  "Split the strings CHUNKS at index POS of their concatenation.
Return (BEFORE . AFTER), two lists of strings.  The chunks themselves
stay as they are, except the one POS falls inside."
  (let (before)
    (while (and chunks (>= pos (length (car chunks))))
      (setq pos (- pos (length (car chunks))))
      (push (pop chunks) before))
    (when (and chunks (> pos 0))
      (push (substring (car chunks) 0 pos) before)
      (setq chunks (cons (substring (car chunks) pos) (cdr chunks))))
    (cons (nreverse before) chunks)))

(defun agent-session-hub--drain (buffer &optional flush)
  "Process the queued output of BUFFER and redisplay its terminal.
A trailing synchronized update that is not complete yet stays queued
for up to `agent-session-hub--sync-max-hold' seconds, unless FLUSH."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when agent-session-hub--timer
        (cancel-timer agent-session-hub--timer)
        (setq agent-session-hub--timer nil))
      (when (and agent-session-hub--queue eat-terminal)
        (let* ((chunks (nreverse agent-session-hub--queue))
               (begin (agent-session-hub--open-update-start
                       (apply #'concat chunks))))
          (setq agent-session-hub--queue nil)
          (if (and begin (not flush)
                   (or (null agent-session-hub--sync-held-since)
                       (< (- (float-time) agent-session-hub--sync-held-since)
                          agent-session-hub--sync-max-hold)))
              (let ((split (agent-session-hub--split-chunks chunks begin)))
                (unless agent-session-hub--sync-held-since
                  (setq agent-session-hub--sync-held-since (float-time)))
                (setq agent-session-hub--queue (reverse (cdr split))
                      agent-session-hub--timer
                      (run-with-timer agent-session-hub--filter-interval nil
                                      #'agent-session-hub--drain buffer)
                      chunks (car split)))
            (setq agent-session-hub--sync-held-since nil))
          (when chunks
            (agent-session-hub--show-output chunks))))
      (setq agent-session-hub--last-drain (float-time)))))

(defvar gcmh-high-cons-threshold)

(defun agent-session-hub--defer-gc ()
  "Use gcmh's high GC threshold while a terminal produces output.
Output is processed in timers, so mostly while Emacs is idle, when gcmh
keeps its low threshold.  Eat allocates about 2 MB for one repaint of
CJK text; with a low threshold Emacs stopped to collect garbage every
few repaints.  The next idle collection of gcmh lowers it again."
  (when (and (bound-and-true-p gcmh-mode)
             (numberp (bound-and-true-p gcmh-high-cons-threshold))
             (< gc-cons-threshold gcmh-high-cons-threshold))
    (setq gc-cons-threshold gcmh-high-cons-threshold)))

(defun agent-session-hub--show-output (chunks)
  "Feed the strings CHUNKS to this buffer's terminal and redisplay it.
The chunks are joined and fed in one piece through
`agent-session-hub--feed-frames'.  Feeding chunk by chunk was needed
while eat gave a different screen for every way of cutting a stream
with wide characters; `agent-session-hub--process-output' no longer
depends on where the output is cut."
  (agent-session-hub--defer-gc)
  (let ((inhibit-read-only t)
        (inhibit-modification-hooks t)
        (inhibit-quit t)
        (buffer-undo-list t)
        (windows (agent-session-hub--follow-windows)))
    (save-restriction
      (widen)
      (agent-session-hub--feed-frames
       eat-terminal (if (cdr chunks) (apply #'concat chunks) (car chunks)))
      (eat-term-redisplay eat-terminal))
    ;; Move point and window points to the terminal cursor, as eat's
    ;; own output queue does.  Input methods draw their preedit and
    ;; candidates at point.
    (agent-session-hub--synchronize-scroll windows)
    (run-hooks 'eat-update-hook)))

(defun agent-session-hub--terminal-visible-p (window)
  "Return non-nil if WINDOW showed the whole terminal display.
Uses the window end of the last redisplay: `pos-visible-in-window-p'
costs about 13 ms on a large window.  A terminal that grew past that
end is reported as not visible, which only costs a recenter."
  (and (<= (window-start window) (eat-term-display-beginning eat-terminal))
       (>= (window-end window) (eat-term-end eat-terminal))))

(defun agent-session-hub--synchronize-scroll (windows)
  "Move point of WINDOWS (and the buffer, for `buffer') to the cursor.
Only windows that do not show the whole terminal are recentered with
`eat--synchronize-scroll-function': recentering forces a full window
redisplay (about 40 ms on a large frame), which made every keystroke
lag, while moving point alone redisplays only the changed lines."
  (let ((cursor (and windows (eat-term-display-cursor eat-terminal)))
        (recenter nil))
    (dolist (window windows)
      (cond ((eq window 'buffer) (goto-char cursor))
            ((agent-session-hub--terminal-visible-p window)
             (set-window-point window cursor))
            (t (push window recenter))))
    (when recenter
      (funcall eat--synchronize-scroll-function (nreverse recenter)))))

(defun agent-session-hub--follow-windows ()
  "Return the windows, and `buffer', whose point follows the cursor.
While keys go to the terminal (semi-char or char mode) point always
follows it, even after it drifted; otherwise eat decides, so a user
reading scrollback in emacs mode is not pulled back."
  (if (and (or (bound-and-true-p eat--semi-char-mode)
               (bound-and-true-p eat--char-mode))
           (agent-session-hub--typing-state-p))
      (cons 'buffer (get-buffer-window-list nil nil t))
    (eat--synchronize-scroll-windows)))

(defvar evil-state)

(defun agent-session-hub--typing-state-p ()
  "Return non-nil unless evil is in a state for moving around.
In evil's normal or visual state the user moves point to read the
output, so it must not be pulled back to the cursor."
  (or (not (bound-and-true-p evil-local-mode))
      (memq evil-state '(insert emacs replace))))

(defvar-local agent-session-hub--evil-initialized nil
  "Non-nil once the buffer was put in evil's initial state.")

(declare-function evil-change-to-initial-state "evil-core")

(defvar-local agent-session-hub--hub-buffer nil
  "Non-nil in buffers whose terminal the hub set up.")

(defun agent-session-hub-send-escape ()
  "Send ESC to the agent of the current hub buffer.
With evil, ESC itself leaves insert state, so agents never see it;
agents use ESC to interrupt or to go back in the conversation."
  (interactive)
  (let ((process (get-buffer-process (current-buffer))))
    (unless (process-live-p process)
      (user-error "No running session in this buffer"))
    (agent-session-hub--send-string process "\e")))

(defun agent-session-hub--line-text-end (pos)
  "Return the end of the text on POS's line, before trailing spaces."
  (save-excursion
    (goto-char pos)
    (end-of-line)
    (skip-chars-backward " " (line-beginning-position))
    (point)))

(defun agent-session-hub--terminal-width ()
  "Return the column count of the current buffer's terminal."
  (if (bound-and-true-p eat-terminal)
      (car (eat-term-size eat-terminal))
    (window-max-chars-per-line)))

(defun agent-session-hub--prompt-offset (from to &optional indent)
  "Return how many characters the agent's cursor moves from FROM to TO.
FROM and TO are buffer positions in a prompt drawn by the agent.  The
result is negative when TO is before FROM, and nil when a line of box
characters lies between them, that is, TO is outside the prompt.
Hidden fillers of wide characters and the trailing spaces of a line do
not count.  A line break counts as one character after a short line, a
typed newline, and as none after a full line, a wrap.  INDENT, default
2, columns at the start of a continuation line are the prompt's margin."
  (let* ((indent (or indent 2))
         (beg (min from to)) (end (max from to))
         (count 0) (p beg))
    (catch 'outside
      (save-excursion
        (goto-char beg)
        (when (re-search-forward "\u2500\u2500\u2500" end t)
          (throw 'outside nil)))
      (while (< p end)
        (let ((c (char-after p)))
          (cond
           ((get-text-property p 'eat--t-invisible-space))
           ((eq c ?\n)
            (let ((full (save-excursion
                          (goto-char p)
                          (>= (string-width
                               (buffer-substring-no-properties
                                (line-beginning-position)
                                (agent-session-hub--line-text-end p)))
                              (1- (agent-session-hub--terminal-width))))))
              (unless full (setq count (1+ count))))
            (let ((skip (save-excursion
                          (goto-char (1+ p))
                          (skip-chars-forward " " (min end (+ (point) indent))))))
              (setq p (+ p skip))))
           ((>= p (agent-session-hub--line-text-end p)))
           (t (setq count (1+ count)))))
        (setq p (1+ p)))
      (if (< to from) (- count) count))))

(declare-function eat-term-input-event "eat" (terminal n event &optional ref-pos))
(declare-function eat-term-display-cursor "eat" (terminal))

(defun agent-session-hub-mouse-move-cursor (event)
  "Move the agent's input cursor to where EVENT clicked.
The terminal ignores Emacs's point, so typing after a plain click would
still insert at the old place; this sends the arrow keys that take the
agent's cursor there.  Elsewhere it acts as `mouse-set-point'."
  (interactive "e")
  (mouse-set-point event)
  (let* ((posn (event-start event))
         (to (posn-point posn))
         (term (bound-and-true-p eat-terminal))
         (process (get-buffer-process (current-buffer)))
         (from (and term (eat-term-display-cursor term)))
         (offset (and from to (process-live-p process)
                      (agent-session-hub--typing-state-p)
                      (agent-session-hub--prompt-offset from to))))
    (when (and offset (/= offset 0))
      (eat-term-input-event term (abs offset) (if (< offset 0) 'left 'right))
      (agent-session-hub--correct-cursor
       (current-buffer) (copy-marker to) (abs offset) 2))))

(defcustom agent-session-hub-cursor-correct-delay 0.2
  "Seconds to wait for the agent's redraw before checking a mouse move."
  :type 'number)

(defun agent-session-hub--correct-cursor (buffer target last tries)
  "Send more arrow keys if BUFFER's cursor missed marker TARGET.
The offset estimate can be off by one at each wrapped line, so after
the agent redraws, the remaining distance is sent again, TRIES more
times at most and only while it shrinks below LAST."
  (run-at-time
   agent-session-hub-cursor-correct-delay nil
   (lambda ()
     (when (and (buffer-live-p buffer) (> tries 0))
       (with-current-buffer buffer
         (let* ((term (bound-and-true-p eat-terminal))
                (from (and term (eat-term-display-cursor term)))
                (offset (and from (marker-buffer target)
                             (agent-session-hub--prompt-offset
                              from (marker-position target)))))
           (if (and offset (/= offset 0) (< (abs offset) last))
               (progn
                 (eat-term-input-event term (abs offset)
                                       (if (< offset 0) 'left 'right))
                 (agent-session-hub--correct-cursor
                  buffer target (abs offset) (1- tries)))
             (set-marker target nil))))))))

(defvar agent-session-hub-buffer-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1] #'agent-session-hub-mouse-move-cursor)
    (define-key map (kbd "C-c <escape>") #'agent-session-hub-send-escape)
    (define-key map (kbd "C-c ESC") #'agent-session-hub-send-escape)
    (define-key map (kbd "C-c C-r") #'agent-session-hub-rename)
    map)
  "Keymap of `agent-session-hub-buffer-mode'.")

(declare-function eat-yank "eat" (&optional arg))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))

(defun agent-session-hub--bind-paste ()
  "Make the paste keys of hub buffers paste into the agent's input.
Evil's `p' would insert into the buffer text, which the terminal
redraws over, and C-y in insert state sent a raw C-y to the agent."
  (define-key agent-session-hub-buffer-mode-map (kbd "C-y") #'eat-yank)
  (when (fboundp 'evil-define-key*)
    (evil-define-key* '(normal visual) agent-session-hub-buffer-mode-map
      "p" #'eat-yank "P" #'eat-yank)
    (evil-define-key* 'insert agent-session-hub-buffer-mode-map
      (kbd "C-y") #'eat-yank)))

(with-eval-after-load 'evil (agent-session-hub--bind-paste))
(agent-session-hub--bind-paste)

(define-minor-mode agent-session-hub-buffer-mode
  "Keys of hub session buffers.
\\{agent-session-hub-buffer-mode-map}"
  :lighter nil
  :keymap agent-session-hub-buffer-mode-map
  (when (fboundp 'evil-normalize-keymaps) (evil-normalize-keymaps)))

(declare-function evil-state-property "evil-common")

(defun agent-session-hub--evil-cursor-type (spec)
  "Return the `cursor-type' that evil cursor SPEC asks for, or `t'.
Colours are ignored: setting the cursor colour is a frame-wide change."
  (let ((specs (if (and (listp spec) (null (cdr-safe (last spec))))
                   spec
                 (list spec)))
        (type t))
    (dolist (s specs type)
      (unless (or (stringp s) (functionp s))
        (setq type s)))))

(defun agent-session-hub--evil-cursor (&rest _)
  "Restore evil's cursor shape after eat set the terminal's cursor.
Agents switch the terminal cursor (often to hidden) on each redraw,
which replaced evil's insert-state bar with a box or no cursor."
  (when (and agent-session-hub--hub-buffer
             (bound-and-true-p evil-local-mode)
             (fboundp 'evil-state-property))
    (setq-local cursor-type
                (agent-session-hub--evil-cursor-type
                 (evil-state-property evil-state :cursor t)))))

(advice-add 'eat--set-cursor :after #'agent-session-hub--evil-cursor)

(defun agent-session-hub--init-evil-state ()
  "Put a new hub buffer in evil's initial state for its mode, once.
A hub buffer gets evil's default state while it is still in
`fundamental-mode', so it would start in normal state even when eat
buffers are meant to start in insert state."
  (when (and (bound-and-true-p evil-local-mode)
             (not agent-session-hub--evil-initialized))
    (setq agent-session-hub--evil-initialized t)
    (evil-change-to-initial-state)))

(defun agent-session-hub--filter (process output)
  "Process filter for hub buffers: queue OUTPUT of PROCESS and drain later."
  (let ((buffer (process-buffer process)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (push output agent-session-hub--queue)
        (unless agent-session-hub--timer
          ;; Leading edge: after a quiet time the first output is shown
          ;; at once; output that follows closely is batched.
          (setq agent-session-hub--timer
                (run-with-timer
                 (if (or (null agent-session-hub--last-drain)
                         (>= (- (float-time) agent-session-hub--last-drain)
                             agent-session-hub--filter-interval))
                     0
                   agent-session-hub--filter-interval)
                 nil #'agent-session-hub--drain buffer)))))))

(defun agent-session-hub--reconnect-p (buffer status code)
  "Return non-nil if a process of BUFFER that ended with STATUS and CODE
was a remote attach whose connection dropped.  ssh exits with code 255
for its own errors; a tmux session that the user ended or detached
exits otherwise and is left alone."
  (and agent-session-hub-reconnect-delay
       (eq status 'exit)
       (eql code 255)
       (buffer-live-p buffer)
       (buffer-local-value 'agent-session-hub-buffer-session buffer)))

(defun agent-session-hub--reconnect (buffer)
  "Reattach the remote session of BUFFER in place, unless it is live."
  (when (and (buffer-live-p buffer)
             (not (agent-session-hub--buffer-live-p buffer)))
    (let* ((session (buffer-local-value 'agent-session-hub-buffer-session
                                        buffer))
           (host (and session
                      (agent-session-hub--host-by-name
                       (agent-session-hub-session-host session)))))
      (when host
        (agent-session-hub--message "reconnecting %s" (buffer-name buffer))
        (agent-session-hub--start buffer host
                                  (agent-session-hub-session-name session))))))

(defun agent-session-hub--sentinel (process message)
  "Flush queued output of PROCESS, then run eat's sentinel with MESSAGE.
A dropped connection is reattached after
`agent-session-hub-reconnect-delay' seconds; a failed attempt drops
again and retries the same way."
  (agent-session-hub--drain (process-buffer process) t)
  ;; A sequence still cut short will never be completed.
  (when (buffer-live-p (process-buffer process))
    (with-current-buffer (process-buffer process)
      (setq agent-session-hub--pending-escape nil)))
  (eat--sentinel process message)
  (when (agent-session-hub--reconnect-p (process-buffer process)
                                        (process-status process)
                                        (process-exit-status process))
    (let ((buffer (process-buffer process)))
      (agent-session-hub--schedule
       agent-session-hub-reconnect-delay
       (lambda () (agent-session-hub--reconnect buffer))))))

(defun agent-session-hub--install-filter (process)
  "Route the output and exit of PROCESS through the hub's own handlers."
  (set-process-filter process #'agent-session-hub--filter)
  (set-process-sentinel process #'agent-session-hub--sentinel))

;;;; Buffers

(defvar-local agent-session-hub-buffer-session nil
  "The `agent-session-hub-session' shown in this buffer, if any.")

(defvar-local agent-session-hub-buffer-label nil
  "The name given to this buffer's session with `agent-session-hub-rename'.")
(put 'agent-session-hub-buffer-label 'permanent-local t)

(defun agent-session-hub--read-names ()
  "Return the alist of (\"HOST:SESSION\" . NAME) of renamed remote sessions."
  (let ((file agent-session-hub-names-file))
    (when (file-readable-p file)
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8-unix))
          (insert-file-contents file))
        (condition-case nil
            (let ((data (read (current-buffer))))
              (and (listp data) data))
          (error nil))))))

(defun agent-session-hub--write-names (names)
  "Write the alist NAMES to `agent-session-hub-names-file' atomically."
  (let* ((file agent-session-hub-names-file)
         (tmp (concat file ".tmp"))
         (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory file) t)
    (with-temp-file tmp
      (let ((print-length nil) (print-level nil))
        (insert ";; agent-session-hub session names.\n")
        (prin1 names (current-buffer))
        (insert "\n")))
    (rename-file tmp file t)))

(defun agent-session-hub--session-label (host session)
  "Return the name given to SESSION on the host named HOST, or nil."
  (cdr (assoc (format "%s:%s" host session) (agent-session-hub--read-names))))

(defun agent-session-hub--buffer-name (host-plist session)
  "Return the buffer name for SESSION on HOST-PLIST.
A name given with `agent-session-hub-rename' wins over the default."
  (or (agent-session-hub--session-label (plist-get host-plist :name) session)
      (format agent-session-hub-buffer-name-format
              (plist-get host-plist :name) session)))

(defun agent-session-hub--buffer-live-p (buffer)
  "Return non-nil when BUFFER runs a live process."
  (and (buffer-live-p buffer)
       (process-live-p (get-buffer-process buffer))))

(defun agent-session-hub--open (host-plist session &optional display)
  "Return a buffer showing SESSION on HOST-PLIST, starting it if needed.
A buffer with a live process is reused; one whose process died is
killed and replaced.  When DISPLAY is non-nil the buffer is shown
before the process starts, so eat sizes the terminal to the window."
  (let* ((name (agent-session-hub--buffer-name host-plist session))
         (old (get-buffer name)))
    (if (agent-session-hub--buffer-live-p old)
        (progn (when display (pop-to-buffer old)) old)
      (when old
        (let ((kill-buffer-query-functions nil))
          (kill-buffer old)))
      (let ((buffer (get-buffer-create name)))
        (when display (pop-to-buffer buffer))
        (agent-session-hub--start buffer host-plist session)
        (with-current-buffer buffer
          (setq agent-session-hub-buffer-session
                (agent-session-hub-session-create
                 :host (plist-get host-plist :name)
                 :destination (plist-get host-plist :destination)
                 :name session))
          (setq agent-session-hub-buffer-label
                (agent-session-hub--session-label
                 (plist-get host-plist :name) session)))
        buffer))))

(defvar agent-session-hub-rename-functions
  (list #'agent-session-hub--rename-remote)
  "Functions that store a hub buffer's new name.
Each is called in the buffer with LABEL, the new name or nil to go
back to the default, and returns the buffer name to use when the
buffer is one it handles, else nil.")

(defun agent-session-hub--rename-remote (label)
  "Store LABEL for this buffer's remote session; return the buffer name.
Return nil when the buffer shows no remote session."
  (when-let* ((session agent-session-hub-buffer-session))
    (let* ((host (agent-session-hub-session-host session))
           (name (agent-session-hub-session-name session))
           (key (format "%s:%s" host name))
           (names (cl-remove key (agent-session-hub--read-names)
                             :key #'car :test #'equal)))
      (agent-session-hub--write-names
       (if label (append names (list (cons key label))) names))
      (agent-session-hub--buffer-name (list :name host) name))))

(defun agent-session-hub-rename (label)
  "Name the session shown in this buffer LABEL and rename the buffer.
The name is kept, so the buffer gets it again after a restore.  An
empty LABEL goes back to the default name."
  (interactive
   (list (read-string "Session name (empty for the default): "
                      agent-session-hub-buffer-label)))
  (let* ((label (and label (string-trim label)))
         (label (and label (not (string-empty-p label)) label))
         (taken (and label (get-buffer label))))
    (when (and taken (not (eq taken (current-buffer))))
      (user-error "A buffer named %s already exists" label))
    (let ((new (run-hook-with-args-until-success
                'agent-session-hub-rename-functions label)))
      (unless new
        (user-error "Not an agent-session-hub session buffer"))
      (setq agent-session-hub-buffer-label label)
      (unless (equal new (buffer-name))
        (rename-buffer new))
      new)))

;;;; Commands

(defun agent-session-hub--candidates ()
  "Return an alist of \"HOST:SESSION\" strings and session records.
Unreachable hosts are reported with a message and skipped."
  (let (result)
    (dolist (host (agent-session-hub--hosts))
      (let ((reply (agent-session-hub--list-sync host)))
        (if (eq (car reply) 'ok)
            (dolist (s (cdr reply))
              (push (cons (format "%s:%s" (plist-get host :name)
                                  (agent-session-hub-session-name s))
                          s)
                    result))
          (agent-session-hub--message "%s: %s"
                   (plist-get host :name) (cdr reply)))))
    (nreverse result)))

(defun agent-session-hub--resolve-target (input candidates)
  "Resolve INPUT to (HOST-PLIST . SESSION-NAME).
CANDIDATES is the alist from `agent-session-hub--candidates'.  INPUT is
a candidate, or HOST:NAME, or a bare NAME of a new session."
  (if-let* ((hit (assoc input candidates)))
      (cons (agent-session-hub--host-by-name
             (agent-session-hub-session-host (cdr hit)))
            (agent-session-hub-session-name (cdr hit)))
    (let ((hosts (agent-session-hub--hosts)))
      (cond
       ((string-match "\\`\\([^:]+\\):\\(.+\\)\\'" input)
        (cons (agent-session-hub--host-by-name (match-string 1 input))
              (match-string 2 input)))
       ((null hosts) (user-error "No hosts configured"))
       ((null (cdr hosts)) (cons (car hosts) input))
       (t (cons (agent-session-hub--host-by-name
                 (completing-read
                  "Host: " (mapcar (lambda (h) (plist-get h :name)) hosts)
                  nil t))
                input))))))

;;;###autoload
(defun agent-session-hub-open (input &optional candidates)
  "Open a remote tmux session in an eat buffer.
INPUT is chosen among the sessions of all hosts; a name that does not
exist yet creates a new session.  CANDIDATES is the alist from
`agent-session-hub--candidates', fetched when nil."
  (interactive
   (let ((candidates (agent-session-hub--candidates)))
     (list (completing-read "Session (or new name): "
                            (mapcar #'car candidates))
           candidates)))
  (let ((target (agent-session-hub--resolve-target
                 input (or candidates (agent-session-hub--candidates)))))
    (agent-session-hub--open (car target) (cdr target) t)))

(defun agent-session-hub--restorable-p (session)
  "Return non-nil when SESSION passes `agent-session-hub-restore-filter'."
  (let ((filter agent-session-hub-restore-filter))
    (cond ((null filter) t)
          ((stringp filter)
           (string-match-p filter (agent-session-hub-session-name session)))
          (t (funcall filter session)))))

(defun agent-session-hub--schedule (seconds function)
  "Call FUNCTION after SECONDS."
  (run-with-timer seconds nil function))

(defun agent-session-hub--restore-host (host-plist attempt)
  "Restore the sessions of HOST-PLIST; ATTEMPT counts from 0.
Retry later while the host is unreachable, then give up."
  (agent-session-hub--list-async
   host-plist
   (lambda (reply)
     (pcase (car reply)
       ('ok
        (let ((opened 0))
          (dolist (s (cdr reply))
            (when (agent-session-hub--restorable-p s)
              (condition-case err
                  (progn (agent-session-hub--open
                          host-plist (agent-session-hub-session-name s))
                         (cl-incf opened))
                (error (agent-session-hub--message "%s:%s: %s"
                                (plist-get host-plist :name)
                                (agent-session-hub-session-name s)
                                (error-message-string err))))))
          (agent-session-hub--message "%s: restored %d session(s)"
                   (plist-get host-plist :name) opened)))
       (_
        (if (< attempt agent-session-hub-retry-count)
            (agent-session-hub--schedule
             agent-session-hub-retry-interval
             (lambda ()
               (agent-session-hub--restore-host host-plist (1+ attempt))))
          (agent-session-hub--message "%s unreachable after %d attempts, \
giving up (%s)"
                   (plist-get host-plist :name) (1+ attempt)
                   (cdr reply))))))))

;;;###autoload
(defun agent-session-hub-restore-all ()
  "Open every remote tmux session of every host in its own eat buffer.
Runs asynchronously.  An unreachable host is retried
`agent-session-hub-retry-count' times, `agent-session-hub-retry-interval'
seconds apart, and then given up with a message."
  (interactive)
  (dolist (host (agent-session-hub--hosts))
    (agent-session-hub--restore-host host 0))
  (when (and agent-session-hub-restore-local
             (require 'agent-session-hub-local nil t))
    (agent-session-hub-local-restore)))

;;;###autoload
(defun agent-session-hub-maybe-restore-on-startup ()
  "Run `agent-session-hub-restore-all' when the option asks for it."
  (when agent-session-hub-restore-on-startup
    (agent-session-hub-restore-all)))

;;;###autoload
(defun agent-session-hub-install-terminfo (host)
  "Install eat's terminfo entry on the remote HOST (a host name).
The entry is piped to `tic' over ssh, so the remote needs `tic'."
  (interactive
   (list (completing-read "Install eat terminfo on: "
                          (mapcar (lambda (h) (plist-get h :name))
                                  (agent-session-hub--hosts))
                          nil t)))
  (let* ((host-plist (agent-session-hub--host-by-name host))
         (lib (or (locate-library "eat") (user-error "eat not found")))
         (ti (expand-file-name "eat.ti" (file-name-directory lib)))
         (coding-system-for-write 'utf-8-unix)
         (status nil)
         (output nil))
    (unless (file-readable-p ti)
      (user-error "eat.ti not found: %s" ti))
    (with-temp-buffer
      (insert-file-contents ti)
      (let ((out (generate-new-buffer " *ash-tic*")))
        (setq status (call-process-region
                      (point-min) (point-max)
                      (agent-session-hub--ssh-program) nil out nil
                      "-o" "BatchMode=yes"
                      (plist-get host-plist :destination)
                      "tic -x -o ~/.terminfo -"))
        (setq output (with-current-buffer out (buffer-string)))
        (kill-buffer out)))
    (if (eq status 0)
        (agent-session-hub--message "terminfo installed on %s" host)
      (user-error "Installing terminfo on %s failed (%s): %s"
                  host status (string-trim output)))))

(provide 'agent-session-hub)
;;; agent-session-hub.el ends here
