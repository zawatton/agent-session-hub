;;; agent-session-hub.el --- Keep terminal agents alive in remote tmux  -*- lexical-binding: t; -*-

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
The derived path is ccih-pty-broker/broker.js below the
custom-lisp directory of `user-emacs-directory'."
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

(defun agent-session-hub--adjust-window-size (process windows)
  "Resize eat's terminal for PROCESS in WINDOWS, then the broker pty.
Return the size, as `eat--adjust-process-window-size' does."
  (let ((size (eat--adjust-process-window-size process windows)))
    (when size
      (agent-session-hub--sync-size process))
    size))

;;;; Spawning

(defun agent-session-hub--broker-js ()
  "Return the readable broker script path, or signal a user error."
  (let ((js (or agent-session-hub-broker-path
                (expand-file-name "custom-lisp/ccih-pty-broker/broker.js"
                                  user-emacs-directory))))
    (unless (file-readable-p js)
      (user-error "Broker script not found: %s (set `%s')"
                  js 'agent-session-hub-broker-path))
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
        (format "tmux new -A -s %s" session)))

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
column made Emacs scroll the window sideways and hide the line starts."
  (when (bound-and-true-p visual-line-mode)
    (visual-line-mode -1))
  (setq-local word-wrap nil)
  (setq-local truncate-lines t)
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

(defun agent-session-hub--spawn (buffer name command &optional cwd)
  "Run COMMAND (PROGRAM . ARGS) in the eat BUFFER as process NAME.
A non-nil CWD is the working directory of COMMAND."
  (with-current-buffer buffer
    (agent-session-hub--set-char-widths)
    (agent-session-hub--set-line-display)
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

(defconst agent-session-hub--filter-interval 0.02
  "Seconds between processing of queued broker output.")

(defconst agent-session-hub--hidden-filter-interval 0.5
  "Seconds between processing of the output of a buffer no window shows.
Output then piles up for longer, and the repaints that a later one
overwrites are skipped (see `agent-session-hub--skip-stale-frames').")

(defun agent-session-hub--drain-interval (buffer)
  "Return the seconds to wait before draining BUFFER's output."
  (if (get-buffer-window buffer t)
      agent-session-hub--filter-interval
    agent-session-hub--hidden-filter-interval))

(defconst agent-session-hub--drain-budget 0.05
  "Seconds one drain may spend feeding output to the terminal.
The rest waits for the next drain, so a burst of output (a full
redraw of a long conversation) cannot freeze Emacs for minutes.")

(defvar agent-session-hub--clock #'float-time
  "Function returning the current time in seconds; tests replace it.")

(defconst agent-session-hub--drain-piece 4096
  "Characters of output fed to the terminal in one step.")

(defvar-local agent-session-hub--queue nil
  "Output chunks of this buffer's process, newest first.")

(defvar-local agent-session-hub--timer nil
  "Pending timer that processes `agent-session-hub--queue'.")

(defun agent-session-hub--feed-wide (terminal str)
  "Feed STR to TERMINAL, wrapping wide characters that do not fit.
STR must contain at least one character wider than one column."
  (let* ((disp (eat--t-term-display terminal))
         (cursor (eat--t-disp-cursor disp))
         (pos 0)
         (end (length str)))
    (while (< pos end)
      (let ((next pos)
            (w 1))
        ;; Plain run up to the next wide character.
        (while (and (< next end)
                    (<= (setq w (char-width (aref str next))) 1))
          (cl-incf next))
        (when (> next pos)
          (eat-term-process-output terminal (substring str pos next)))
        (when (< next end)
          (let ((width (eat--t-disp-width disp)))
            (when (<= w width)
              ;; Pad the last column so eat wraps before the character.
              (when (and (null (eat--t-term-parser-state terminal))
                         (= (eat--t-cur-x cursor) width))
                (eat-term-process-output terminal " "))
              (eat-term-process-output
               terminal (substring str next (1+ next))))))
        (setq pos (1+ next))))))

(defun agent-session-hub--process-output (terminal output)
  "Process OUTPUT on TERMINAL without letting wide characters hang eat."
  (if (string-match-p "[^\0-\x7f]" output)
      (agent-session-hub--feed-wide terminal output)
    (eat-term-process-output terminal output)))

(defconst agent-session-hub--frame-start "\e[?25l\e[H"
  "How ConPTY starts a repaint: hide the cursor and go home.")

(defun agent-session-hub--skip-stale-frames (text rows)
  "Return TEXT without the screen repaints that a later one overwrites.
ConPTY repaints the whole screen several times a second while an agent
animates a tall screen (Claude Code's spinner over a long diff).  A
repaint starts with `agent-session-hub--frame-start' and is taken as
whole when it holds at least ROWS - 1 line feeds before the next one.
Everything before the last whole repaint is dropped, except the window
title and the private modes it set (other than cursor visibility),
which are kept in order."
  (let ((starts nil) (from 0))
    (while (setq from (string-search agent-session-hub--frame-start text from))
      (push from starts)
      (setq from (1+ from)))
    (let ((end (length text)) (cut nil))
      ;; STARTS runs from the last repaint back to the first.
      (while (and starts (not cut))
        (let ((start (pop starts)))
          (if (>= (cl-count ?\n text :start start :end end) (1- rows))
              (setq cut start)
            (setq end start))))
      (if (not (and cut (> cut 0)))
          text
        (let ((kept nil) (pos 0) (head (substring text 0 cut)))
          (while (string-match
                  "\e\\(?:\\[\\?[0-9;]*[hl]\\|\\][^\a\e]*\\(?:\a\\|\e\\\\\\)\\)"
                  head pos)
            ;; Cursor visibility is set again by the kept repaint.
            (unless (string-prefix-p "\e[?25" (match-string 0 head))
              (push (match-string 0 head) kept))
            (setq pos (match-end 0)))
          (concat (apply #'concat (nreverse kept)) (substring text cut)))))))

(defun agent-session-hub--drain (buffer)
  "Process the queued output of BUFFER and redisplay its terminal."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when agent-session-hub--timer
        (cancel-timer agent-session-hub--timer)
        (setq agent-session-hub--timer nil))
      (when (and agent-session-hub--queue eat-terminal)
        (let ((inhibit-read-only t)
              (inhibit-modification-hooks t)
              (inhibit-quit t)
              (buffer-undo-list t)
              (windows (agent-session-hub--follow-windows))
              (chunks (let ((rows (cdr (eat-term-size eat-terminal)))
                            (chunks (nreverse agent-session-hub--queue)))
                        (if (cdr chunks)
                            (list (agent-session-hub--skip-stale-frames
                                   (apply #'concat chunks) rows))
                          chunks)))
              (deadline (+ (funcall agent-session-hub--clock) agent-session-hub--drain-budget)))
          (setq agent-session-hub--queue nil)
          (save-restriction
            (widen)
            (while (and chunks (< (funcall agent-session-hub--clock) deadline))
              (let ((chunk (pop chunks))
                    (size agent-session-hub--drain-piece))
                (when (> (length chunk) size)
                  (push (substring chunk size) chunks)
                  (setq chunk (substring chunk 0 size)))
                (agent-session-hub--process-output eat-terminal chunk)))
            (eat-term-redisplay eat-terminal))
          ;; Leave the rest for a later drain, so input and redisplay
          ;; run in between.
          (when chunks
            (setq agent-session-hub--queue (nreverse chunks)
                  agent-session-hub--timer
                  (run-with-timer (agent-session-hub--drain-interval buffer)
                                  nil #'agent-session-hub--drain buffer)))
          ;; Move point and window points to the terminal cursor, as
          ;; eat's own output queue does.  Input methods draw their
          ;; preedit and candidates at point.
          (agent-session-hub--synchronize-scroll windows)
          (run-hooks 'eat-update-hook))))))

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

;;;; IME input

(declare-function eat-term-send-string "eat" (terminal string))

(defcustom agent-session-hub-pair-window 2.0
  "Seconds an IME bracket pair request and the typed opener stay valid."
  :type 'number)

(defvar-local agent-session-hub--last-input nil
  "The last text typed into this buffer's terminal, as (TEXT . TIME).")

(defvar-local agent-session-hub--pending-pair nil
  "A pair request that waits for its opener, as (OPENER CLOSER DEADLINE).")

(defun agent-session-hub--ime-char-p (event)
  "Return non-nil when EVENT is a non-ASCII character without modifiers.
An input method commits its text as a run of such events."
  (and (characterp event) (> event 127) (null (event-modifiers event))))

(defun agent-session-hub--read-ime-run ()
  "Read the queued IME characters that follow; return them as a string.
The first other event is put back."
  (let (chars)
    (catch 'done
      (dotimes (_ 256)
        (unless (input-pending-p) (throw 'done nil))
        ;; Windows Emacs can return nil at zero timeout for queued IME chars.
        (let ((event (or (read-event nil nil 0) (read-event nil nil 0.05))))
          (cond ((null event) (throw 'done nil))
                ((agent-session-hub--ime-char-p event) (push event chars))
                (t (push event unread-command-events)
                   (throw 'done nil))))))
    (apply #'string (nreverse chars))))

(defun agent-session-hub--send-pair-closer (closer)
  "Send CLOSER and move the agent's cursor back before it."
  (eat-term-send-string eat-terminal closer)
  (eat-term-input-event eat-terminal (length closer) 'left))

(defun agent-session-hub--note-input (text)
  "Record TEXT as typed, and close a pair request that waited for it."
  (setq agent-session-hub--last-input (cons text (float-time)))
  (pcase agent-session-hub--pending-pair
    (`(,opener ,closer ,deadline)
     (setq agent-session-hub--pending-pair nil)
     (when (and (<= (float-time) deadline) (string-suffix-p opener text))
       (setq agent-session-hub--last-input nil)
       (agent-session-hub--send-pair-closer closer)))))

(defun agent-session-hub--self-input (orig n &optional e)
  "Send a committed IME run in one write, then call ORIG with N and E.
Each character of an IME commit is its own command, so a run of N
characters cost N redraws of the agent's input line."
  (if (not (and agent-session-hub--hub-buffer eat-terminal
                (eq this-command 'eat-self-input) (eql n 1)
                (characterp e)))
      (funcall orig n e)
    (let ((rest (if (agent-session-hub--ime-char-p e)
                    (agent-session-hub--read-ime-run)
                  "")))
      (funcall orig n e)
      (unless (string-empty-p rest)
        (eat-term-send-string eat-terminal rest))
      (agent-session-hub--note-input (concat (string e) rest)))))

(advice-add 'eat-self-input :around #'agent-session-hub--self-input)

(defun agent-session-hub-request-pair (opener closer)
  "Insert CLOSER after OPENER in the agent's input, as an IME asked.
The current buffer is a hub buffer.  When OPENER was just typed the
closer is sent now; otherwise it waits for OPENER for
`agent-session-hub-pair-window' seconds."
  (let ((last agent-session-hub--last-input))
    (if (and last
             (<= (- (float-time) (cdr last)) agent-session-hub-pair-window)
             (string-suffix-p opener (car last)))
        (progn (setq agent-session-hub--last-input nil)
               (agent-session-hub--send-pair-closer closer))
      (setq agent-session-hub--pending-pair
            (list opener closer
                  (+ (float-time) agent-session-hub-pair-window))))))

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
          (setq agent-session-hub--timer
                (run-with-timer (agent-session-hub--drain-interval buffer)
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
  (agent-session-hub--drain (process-buffer process))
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
