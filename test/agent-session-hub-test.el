;;; agent-session-hub-test.el --- Unit tests (stubs only, no network)  -*- lexical-binding: t; -*-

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

(require 'ert)
(require 'cl-lib)
(require 'agent-session-hub)

(defconst ash-test--host '(:name "h1" :destination "dest1"))

;;;; Resize

(ert-deftest agent-session-hub-test-resize-message ()
  (should (equal (agent-session-hub--resize-message 100 30)
                 (concat (string 0) "CCIH:RESIZE 100 30\n"))))

(defun ash-test--with-fake-process (size-fn body)
  "Run BODY with a pipe process whose terminal size comes from SIZE-FN.
BODY receives the process and the list of sent strings (a cons cell
whose car collects them)."
  (let* ((buf (generate-new-buffer " *ash-test*"))
         (proc (make-pipe-process :name "ash-test" :buffer buf :noquery t))
         (sent (list nil)))
    (unwind-protect
        (with-current-buffer buf
          (setq-local eat-terminal 'fake)
          (cl-letf (((symbol-function 'eat-term-size)
                     (lambda (_t) (funcall size-fn)))
                    ((symbol-function 'agent-session-hub--send-string)
                     (lambda (_p s) (push s (car sent)))))
            (funcall body proc sent)))
      (delete-process proc)
      (kill-buffer buf))))

(ert-deftest agent-session-hub-test-resize-sync-sends-on-change ()
  (let ((size (cons 80 24)))
    (ash-test--with-fake-process
     (lambda () size)
     (lambda (proc sent)
       (process-put proc 'agent-session-hub-size '(80 . 24))
       (agent-session-hub--sync-size proc)
       (should (null (car sent)))          ; unchanged: nothing sent
       (setq size (cons 120 40))
       (agent-session-hub--sync-size proc)
       (should (equal (car sent)
                      (list (agent-session-hub--resize-message 120 40))))
       (agent-session-hub--sync-size proc) ; same size again
       (should (= (length (car sent)) 1))))))

(ert-deftest agent-session-hub-test-resize-dispatch ()
  "The adjust hook resizes eat first, then forwards the new size."
  (let ((size (cons 80 24)))
    (ash-test--with-fake-process
     (lambda () size)
     (lambda (proc sent)
       (process-put proc 'agent-session-hub-size '(80 . 24))
       (cl-letf (((symbol-function 'eat--adjust-process-window-size)
                  (lambda (_p _w) (setq size (cons 90 33)))))
         (should (equal (agent-session-hub--adjust-window-size proc nil)
                        '(90 . 33))))
       (should (equal (car sent)
                      (list (agent-session-hub--resize-message 90 33))))))))

;;;; Spawn

(ert-deftest agent-session-hub-test-spawn-size-argv ()
  (should (equal (agent-session-hub--broker-command
                  "node" "b.js" 132 41 '("ssh" "-t" "h" "tmux"))
                 '("node" "b.js" "--cols" "132" "--rows" "41"
                   "--" "ssh" "-t" "h" "tmux"))))

(ert-deftest agent-session-hub-test-ambiguous-width-buffer-local ()
  "Ambiguous characters are narrow in a hub buffer and unchanged elsewhere."
  (let ((cjk-ambiguous-chars-are-wide t)
        (char-width-table (copy-sequence char-width-table))
        (buf (generate-new-buffer " *ash-width*")))
    (set-char-table-range char-width-table ?\u2500 2)
    (unwind-protect
        (progn
          (with-current-buffer buf
            (agent-session-hub--set-char-widths)
            (should (= (char-width ?\u2500) 1))
            (should (= (char-width ?\u2026) 1))
            (should (= (char-width ?\u67ff) 2)))
          (should (= (char-width ?\u2500) 2)))
      (kill-buffer buf))))

(ert-deftest agent-session-hub-test-reconnect-only-on-ssh-error ()
  "Only an ssh error (255) in a hub buffer triggers a reconnect."
  (let ((buf (generate-new-buffer " *ash-reconnect*"))
        (agent-session-hub-reconnect-delay 15))
    (unwind-protect
        (progn
          (should-not (agent-session-hub--reconnect-p buf 'exit 255))
          (with-current-buffer buf
            (setq agent-session-hub-buffer-session
                  (agent-session-hub-session-create :host "h" :name "s")))
          (should (agent-session-hub--reconnect-p buf 'exit 255))
          (should-not (agent-session-hub--reconnect-p buf 'exit 0))
          (should-not (agent-session-hub--reconnect-p buf 'signal 9))
          (let ((agent-session-hub-reconnect-delay nil))
            (should-not (agent-session-hub--reconnect-p buf 'exit 255))))
      (kill-buffer buf))
    (should-not (agent-session-hub--reconnect-p buf 'exit 255))))

(ert-deftest agent-session-hub-test-drain-moves-point-to-cursor ()
  "After a drain in semi-char mode, point sits on the terminal cursor,
even when it had drifted away before."
  (with-temp-buffer
    (eat-mode)
    (setq-local eat--semi-char-mode t)
    (let ((inhibit-read-only t))
      (setq eat-terminal (eat-term-make (current-buffer) (point)))
      (eat-term-resize eat-terminal 20 5)
      (eat-term-process-output eat-terminal "hello\r\n> ")
      (eat-term-redisplay eat-terminal))
    (goto-char (point-min))
    (setq agent-session-hub--queue (list "\e[1;3Habc"))
    (agent-session-hub--drain (current-buffer))
    (should (= (point) (eat-term-display-cursor eat-terminal)))
    (should (= (point) (+ (point-min) 5)))))

(ert-deftest agent-session-hub-test-open-update-start ()
  "Only a trailing synchronized update without its end mark is found."
  (should-not (agent-session-hub--open-update-start "ab"))
  (should-not (agent-session-hub--open-update-start
               "a\e[?2026hb\e[?2026lc"))
  (should (eql (agent-session-hub--open-update-start
                "a\e[?2026hb\e[?2026lc\e[?2026hd")
               19))
  ;; The cursor hidden while drawing marks an update too.
  (should-not (agent-session-hub--open-update-start "\e[?25lab\e[?25h"))
  (should (eql (agent-session-hub--open-update-start "a\e[?25lb") 1))
  ;; The earliest open update wins.
  (should (eql (agent-session-hub--open-update-start
                "a\e[?25lb\e[?2026hc")
               1)))

(ert-deftest agent-session-hub-test-split-chunks ()
  "Chunks are kept whole except the one the split falls inside."
  (should (equal (agent-session-hub--split-chunks '("ab" "cd" "ef") 3)
                 '(("ab" "c") "d" "ef")))
  (should (equal (agent-session-hub--split-chunks '("ab" "cd") 2)
                 '(("ab") "cd")))
  (should (equal (agent-session-hub--split-chunks '("ab" "cd") 0)
                 '(nil "ab" "cd"))))

(ert-deftest agent-session-hub-test-drain-holds-open-update ()
  "An unfinished synchronized update is not drawn until its end arrives,
and is drawn anyway once held too long or on FLUSH."
  (with-temp-buffer
    (eat-mode)
    (let ((inhibit-read-only t))
      (setq eat-terminal (eat-term-make (current-buffer) (point)))
      (eat-term-resize eat-terminal 20 3)
      (eat-term-redisplay eat-terminal))
    (unwind-protect
        (progn
          (setq agent-session-hub--queue (list "\e[?2026hab" "x"))
          (agent-session-hub--drain (current-buffer))
          (should (string-prefix-p "x" (buffer-string)))
          (should-not (string-search "ab" (buffer-string)))
          (should agent-session-hub--timer)
          (push "cd\e[?2026l" agent-session-hub--queue)
          (agent-session-hub--drain (current-buffer))
          (should (string-prefix-p "xabcd" (buffer-string)))
          (should-not agent-session-hub--sync-held-since)
          ;; Held too long.
          (setq agent-session-hub--queue (list "\e[?2026he"))
          (agent-session-hub--drain (current-buffer))
          (should-not (string-search "e" (buffer-string)))
          (setq agent-session-hub--sync-held-since
                (- (float-time) 1.0))
          (agent-session-hub--drain (current-buffer))
          (should (string-prefix-p "xabcde" (buffer-string)))
          ;; FLUSH draws at once.
          (setq agent-session-hub--queue (list "\e[?2026hf"))
          (agent-session-hub--drain (current-buffer) t)
          (should (string-prefix-p "xabcdef" (buffer-string))))
      (when agent-session-hub--timer
        (cancel-timer agent-session-hub--timer)))))

(ert-deftest agent-session-hub-test-line-display-unwrapped ()
  "Hub buffers truncate instead of wrapping, even under visual-line-mode."
  (with-temp-buffer
    (visual-line-mode 1)
    (setq line-spacing 1)
    (agent-session-hub--set-line-display)
    (should (local-variable-p 'line-spacing))
    (should-not line-spacing)
    (should-not visual-line-mode)
    (should-not word-wrap)
    (should truncate-lines)
    (should (local-variable-p 'auto-hscroll-mode))
    (should-not auto-hscroll-mode)))

(ert-deftest agent-session-hub-test-list-deadline-kills-stalled ()
  "A listing still running at its deadline is killed and reported."
  (let* ((reply nil)
         (agent-session-hub-list-timeout 0.5)
         (agent-session-hub-ssh-program
          (expand-file-name invocation-name invocation-directory)))
    (cl-letf (((symbol-function 'agent-session-hub--list-args)
               (lambda (_) (list "-Q" "--batch" "--eval" "(sleep-for 30)"))))
      (agent-session-hub--list-async '(:name "h" :destination "d")
                                     (lambda (r) (setq reply r)))
      (with-timeout (10 nil)
        (while (not reply) (accept-process-output nil 0.1)))
      (should (eq (car reply) 'error)))))

(defvar evil-local-mode)
(defvar evil-state)

(ert-deftest agent-session-hub-test-follow-respects-evil-state ()
  "Point follows the cursor in evil insert state but not in normal state."
  (with-temp-buffer
    (setq-local eat--semi-char-mode t)
    (let ((evil-local-mode t) (evil-state 'insert))
      (should (agent-session-hub--typing-state-p)))
    (let ((evil-local-mode t) (evil-state 'normal))
      (should-not (agent-session-hub--typing-state-p)))
    (let ((evil-local-mode nil))
      (should (agent-session-hub--typing-state-p)))))

(ert-deftest agent-session-hub-test-evil-cursor-type ()
  "Evil cursor specs map to a cursor type without colours."
  (should (equal (agent-session-hub--evil-cursor-type '(bar . 2)) '(bar . 2)))
  (should (eq (agent-session-hub--evil-cursor-type 'box) 'box))
  (should (eq (agent-session-hub--evil-cursor-type '("red" box)) 'box))
  (should (eq (agent-session-hub--evil-cursor-type nil) t))
  (should (eq (agent-session-hub--evil-cursor-type '("red")) t)))

(ert-deftest agent-session-hub-test-send-escape-key ()
  "C-c ESC in a hub buffer sends ESC to its process."
  (let* ((buf (generate-new-buffer " *ash-esc*"))
         (proc (make-pipe-process :name "ash-esc" :buffer buf :noquery t))
         sent)
    (unwind-protect
        (with-current-buffer buf
          (agent-session-hub-buffer-mode 1)
          (should (eq (key-binding (kbd "C-c <escape>"))
                      #'agent-session-hub-send-escape))
          (cl-letf (((symbol-function 'agent-session-hub--send-string)
                     (lambda (_p s) (setq sent s))))
            (agent-session-hub-send-escape))
          (should (equal sent "\e")))
      (delete-process proc)
      (kill-buffer buf))))

(ert-deftest agent-session-hub-test-mouse-reporting-off ()
  "Hub buffers ignore an agent's request to report all mouse motion."
  (with-temp-buffer
    (eat-mode)
    (setq-local eat--semi-char-mode t)
    (let ((agent-session-hub-terminal-mouse nil))
      (agent-session-hub--set-mouse))
    (eat--grab-mouse nil :all)
    (should-not track-mouse)
    (should-not (bound-and-true-p eat--mouse-movement-mode))))

(ert-deftest agent-session-hub-test-prompt-offset ()
  "Character offsets inside a drawn prompt."
  (with-temp-buffer
    (cl-letf (((symbol-function 'agent-session-hub--terminal-width) (lambda () 10)))
      ;; Line 1 is full (a wrap), line 2 ends short (a typed newline).
      (insert "> abcdefgh\n  ijk     \n  lm")
      (let ((a (+ (point-min) 2))     ; on "a"
            (i (+ (point-min) 13))    ; on "i"
            (k (+ (point-min) 15))    ; on "k"
            (l (+ (point-min) 24)))   ; on "l"
        (should (= 2 (agent-session-hub--prompt-offset a (+ a 2))))
        (should (= -2 (agent-session-hub--prompt-offset (+ a 2) a)))
        (should (= 8 (agent-session-hub--prompt-offset a i)))
        ;; Past the text end clamps to it, then the newline counts once.
        (should (= 4 (agent-session-hub--prompt-offset i l)))
        (should (= 1 (agent-session-hub--prompt-offset k (+ k 3))))))
    ;; Wide char: its hidden filler does not count.
    (erase-buffer)
    (insert "x\u3042 y")
    (put-text-property 3 4 'eat--t-invisible-space t)
    (should (= 2 (agent-session-hub--prompt-offset 1 4)))
    ;; A box line between the positions means outside the prompt.
    (erase-buffer)
    (insert "out\n\u2500\u2500\u2500\u2500\n> in")
    (should-not (agent-session-hub--prompt-offset 2 (point-max)))))

(ert-deftest agent-session-hub-test-paste-keys ()
  "C-y in hub buffers pastes into the agent's input."
  (with-temp-buffer
    (agent-session-hub-buffer-mode 1)
    (should (eq (key-binding (kbd "C-y")) #'eat-yank))))

(ert-deftest agent-session-hub-test-broker-lookup ()
  "The user's own broker wins over the bundled one, which needs npm."
  (let* ((root (file-name-as-directory (make-temp-file "ash-broker-" t)))
         (user-emacs-directory (expand-file-name "emacs/" root))
         (agent-session-hub--directory (expand-file-name "pkg/" root))
         (agent-session-hub-broker-path nil)
         (own (expand-file-name "custom-lisp/ccih-pty-broker/broker.js"
                                user-emacs-directory))
         (bundled (expand-file-name "broker/broker.js"
                                    agent-session-hub--directory)))
    (unwind-protect
        (progn
          (should-error (agent-session-hub--broker-js) :type 'user-error)
          (make-directory (file-name-directory bundled) t)
          (write-region "" nil bundled nil 'quiet)
          (should (string-match-p
                   "npm ci" (cadr (should-error (agent-session-hub--broker-js)
                                                :type 'user-error))))
          (make-directory (expand-file-name
                           "node_modules" (file-name-directory bundled)))
          (should (equal (agent-session-hub--broker-js) bundled))
          (make-directory (file-name-directory own) t)
          (write-region "" nil own nil 'quiet)
          (should (equal (agent-session-hub--broker-js) own))
          (let ((agent-session-hub-broker-path bundled))
            (should (equal (agent-session-hub--broker-js) bundled))))
      (delete-directory root t))))

(ert-deftest agent-session-hub-test-broker-cwd-upcases-drive ()
  "A lower-case drive letter in the cwd reaches the broker upper-cased."
  (should (equal (agent-session-hub--broker-command
                  "node" "b.js" 80 24 '("claude") "d:/work/proj")
                 '("node" "b.js" "--cols" "80" "--rows" "24"
                   "--cwd" "D:/work/proj" "--" "claude")))
  (should (equal (agent-session-hub--native-dir "/home/u") "/home/u")))

(ert-deftest agent-session-hub-test-spawn-size-uses-eat-size ()
  "The broker gets the size eat computed when it builds the command."
  (let (argv (buf (generate-new-buffer " *ash-spawn*")))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-session-hub--node-executable)
                   (lambda () "node"))
                  ((symbol-function 'agent-session-hub--broker-js)
                   (lambda () "b.js"))
                  ((symbol-function 'agent-session-hub--ensure-windows-pty)
                   #'ignore)
                  ((symbol-function 'eat-exec)
                   (lambda (_b _n cmd _s switches)
                     ;; Eat calls this with the size of its terminal.
                     (setq argv (eat--build-command cmd switches 111 37)))))
          (agent-session-hub--spawn-broker buf "n" '("ssh" "-t" "h" "x"))
          (should (equal argv '("node" "b.js" "--cols" "111" "--rows" "37"
                                "--" "ssh" "-t" "h" "x"))))
      (kill-buffer buf))))

(ert-deftest agent-session-hub-test-spawn-size-recorded ()
  "The spawn size is remembered so an equal resize sends nothing."
  (let ((buf (generate-new-buffer " *ash-spawn2*")) proc)
    (unwind-protect
        (progn
          (setq proc (make-pipe-process :name "ash-spawn2" :buffer buf
                                        :noquery t))
          (cl-letf (((symbol-function 'agent-session-hub--node-executable)
                     (lambda () "node"))
                    ((symbol-function 'agent-session-hub--broker-js)
                     (lambda () "b.js"))
                    ((symbol-function 'agent-session-hub--ensure-windows-pty)
                     #'ignore)
                    ((symbol-function 'eat-exec)
                     (lambda (_b _n cmd _s switches)
                       (eat--build-command cmd switches 100 30))))
            (agent-session-hub--spawn-broker buf "n" '("ssh")))
          (should (equal (process-get proc 'agent-session-hub-size)
                         '(100 . 30)))
          (should (eq (process-get proc 'adjust-window-size-function)
                      'agent-session-hub--adjust-window-size)))
      (when proc (delete-process proc))
      (kill-buffer buf))))

(ert-deftest agent-session-hub-test-spawn-size-tmux-command ()
  (let ((agent-session-hub-ssh-program "ssh"))
    (should (equal (agent-session-hub--tmux-command ash-test--host "s-1")
                   '("ssh" "-t" "dest1" "tmux -T sync new -A -s s-1")))
    (let ((agent-session-hub-tmux-client-features nil))
      (should (equal (agent-session-hub--tmux-command ash-test--host "s-1")
                     '("ssh" "-t" "dest1" "tmux new -A -s s-1"))))
    (should-error (agent-session-hub--tmux-command ash-test--host "a b;x")
                  :type 'user-error)))

;;;; Parsing

(ert-deftest agent-session-hub-test-parse-list ()
  (let ((l (agent-session-hub--parse-list
            "claude-1\t1\t1700000000\nnelisp\t0\t1700000100\n"
            ash-test--host)))
    (should (= (length l) 2))
    (should (equal (agent-session-hub-session-name (car l)) "claude-1"))
    (should (= (agent-session-hub-session-attached (car l)) 1))
    (should (= (agent-session-hub-session-activity (cadr l)) 1700000100))
    (should (equal (agent-session-hub-session-host (car l)) "h1"))
    (should (equal (agent-session-hub-session-destination (car l)) "dest1"))))

(ert-deftest agent-session-hub-test-parse-ignores-noise ()
  (should (null (agent-session-hub--parse-list
                 "Warning: something\r\nbad line\nx\ty\n\n" ash-test--host)))
  (should (null (agent-session-hub--parse-list nil ash-test--host)))
  (should (= 1 (length (agent-session-hub--parse-list
                        "Warning\r\ns\t0\t5\r\n" ash-test--host)))))

(ert-deftest agent-session-hub-test-parse-interpret ()
  (should (eq (car (agent-session-hub--interpret-list ash-test--host 0 "a\t0\t1\n"))
              'ok))
  (should (equal (agent-session-hub--interpret-list
                  ash-test--host 1 "no server running on /tmp/tmux-1/default")
                 '(ok)))
  (should (eq (car (agent-session-hub--interpret-list
                    ash-test--host 255 "ssh: connect to host: timed out"))
              'error)))

(ert-deftest agent-session-hub-test-parse-hosts ()
  (let ((agent-session-hub-hosts '(("a" . "u@a") (:name "b" :destination "b")))
        )
    (should (equal (agent-session-hub--hosts)
                   '((:name "a" :destination "u@a")
                     (:name "b" :destination "b"))))))

;;;; Buffers

(defmacro ash-test--with-stubbed-start (&rest body)
  "Run BODY with `agent-session-hub--start' replaced by a pipe process."
  `(let ((agent-session-hub-buffer-name-format "*ash-test:%s:%s*")
         (starts 0))
     (cl-letf (((symbol-function 'agent-session-hub--start)
                (lambda (buffer _h _s)
                  (cl-incf starts)
                  (make-pipe-process :name "ash-test-proc" :buffer buffer
                                     :noquery t))))
       (unwind-protect (progn ,@body)
         (dolist (b (buffer-list))
           (when (string-prefix-p "*ash-test:" (buffer-name b))
             (let ((kill-buffer-query-functions nil))
               (kill-buffer b))))))))

(ert-deftest agent-session-hub-test-buffer-name ()
  (let ((agent-session-hub-names-file (make-temp-name "/nonexistent/ash-")))
    (should (equal (agent-session-hub--buffer-name ash-test--host "s1")
                   "*ash:h1:s1*"))))

(ert-deftest agent-session-hub-test-rename-remote ()
  (let* ((dir (make-temp-file "ash-names-" t))
         (agent-session-hub-names-file (expand-file-name "n.eld" dir)))
    (unwind-protect
        (ash-test--with-stubbed-start
          (let ((buf (agent-session-hub--open ash-test--host "s1")))
            (with-current-buffer buf
              (should (equal (agent-session-hub-rename "my work")
                             "my work"))
              (should (equal agent-session-hub-buffer-label "my work")))
            (should (equal (buffer-name buf) "my work"))
            ;; A restore finds the session under its given name.
            (should (equal (agent-session-hub--buffer-name ash-test--host "s1")
                           "my work"))
            (should (eq (agent-session-hub--open ash-test--host "s1") buf))
            ;; A taken name is refused; an empty one goes back.
            (with-temp-buffer
              (rename-buffer "*ash-test:taken*" t)
              (let ((other (current-buffer)))
                (with-current-buffer buf
                  (should-error (agent-session-hub-rename
                                 (buffer-name other))
                                :type 'user-error))))
            (with-current-buffer buf (agent-session-hub-rename ""))
            (should (equal (buffer-name buf) "*ash-test:h1:s1*"))
            (should-not (agent-session-hub--read-names))
            (let ((kill-buffer-query-functions nil)) (kill-buffer buf))))
      (delete-directory dir t))))

(ert-deftest agent-session-hub-test-buffer-reuse-live ()
  (ash-test--with-stubbed-start
   (let ((b1 (agent-session-hub--open ash-test--host "s1"))
         (b2 (agent-session-hub--open ash-test--host "s1")))
     (should (eq b1 b2))
     (should (= starts 1))
     (should (equal (agent-session-hub-session-name
                     (buffer-local-value 'agent-session-hub-buffer-session b1))
                    "s1")))))

(ert-deftest agent-session-hub-test-buffer-replace-dead ()
  (ash-test--with-stubbed-start
   (let* ((b1 (agent-session-hub--open ash-test--host "s1")))
     (delete-process (get-buffer-process b1))
     (let ((b2 (agent-session-hub--open ash-test--host "s1")))
       (should-not (eq b1 b2))
       (should-not (buffer-live-p b1))
       (should (agent-session-hub--buffer-live-p b2))
       (should (= starts 2))))))

(ert-deftest agent-session-hub-test-buffer-resolve-target ()
  (let ((agent-session-hub-hosts '(("h1" . "d1") ("h2" . "d2")))
        (cands (list (cons "h2:x" (agent-session-hub-session-create
                                   :host "h2" :name "x")))))
    (should (equal (agent-session-hub--resolve-target "h2:x" cands)
                   '((:name "h2" :destination "d2") . "x")))
    (should (equal (agent-session-hub--resolve-target "h1:new" cands)
                   '((:name "h1" :destination "d1") . "new")))
    (let ((agent-session-hub-hosts '(("only" . "d"))))
      (should (equal (agent-session-hub--resolve-target "fresh" nil)
                     '((:name "only" :destination "d") . "fresh"))))))

;;;; Restore

(defmacro ash-test--with-listing (replies &rest body)
  "Run BODY with async listing answering from REPLIES (a function of host).
Opened sessions are collected in the variable `opened'."
  (declare (indent 1))
  `(let ((opened nil) (calls 0) (scheduled nil) (messages nil))
     (cl-letf (((symbol-function 'agent-session-hub--list-async)
                (lambda (host cb) (cl-incf calls)
                  (funcall cb (funcall ,replies host))))
               ((symbol-function 'agent-session-hub--open)
                (lambda (host session &optional _d)
                  (push (cons (plist-get host :name) session) opened)))
               ((symbol-function 'agent-session-hub--schedule)
                (lambda (secs fn) (push secs scheduled) (funcall fn)))
               ((symbol-function 'agent-session-hub--message)
                (lambda (fmt &rest args)
                  (push (apply #'format fmt args) messages))))
       ,@body)))

(defun ash-test--sessions (host &rest names)
  (cons 'ok (mapcar (lambda (n) (agent-session-hub-session-create
                                 :host (plist-get host :name) :name n))
                    names)))

(ert-deftest agent-session-hub-test-restore-opens-each-session ()
  (let ((agent-session-hub-hosts '(("h1" . "d1") ("h2" . "d2")))
        (agent-session-hub-restore-filter nil))
    (ash-test--with-listing
        (lambda (h) (if (equal (plist-get h :name) "h1")
                        (ash-test--sessions h "a" "b")
                      (ash-test--sessions h "c")))
      (agent-session-hub-restore-all)
      (should (equal (sort (copy-sequence opened)
                           (lambda (x y) (string< (cdr x) (cdr y))))
                     '(("h1" . "a") ("h1" . "b") ("h2" . "c")))))))

(ert-deftest agent-session-hub-test-restore-filter ()
  (let ((agent-session-hub-hosts '(("h1" . "d1")))
        (agent-session-hub-restore-filter "\\`keep-"))
    (ash-test--with-listing
        (lambda (h) (ash-test--sessions h "keep-1" "other" "keep-2"))
      (agent-session-hub-restore-all)
      (should (= (length opened) 2))
      (should-not (assoc "other" (mapcar (lambda (c) (cons (cdr c) 1)) opened))))))

(ert-deftest agent-session-hub-test-restore-one-bad-session-does-not-stop ()
  (let ((agent-session-hub-hosts '(("h1" . "d1")))
        (agent-session-hub-restore-filter nil))
    (ash-test--with-listing (lambda (h) (ash-test--sessions h "a" "b"))
      (let ((orig (symbol-function 'agent-session-hub--open)))
        (cl-letf (((symbol-function 'agent-session-hub--open)
                   (lambda (h s &optional d)
                     (if (equal s "a") (error "boom") (funcall orig h s d)))))
          (agent-session-hub-restore-all)
          (should (equal opened '(("h1" . "b")))))))))

;;;; Retry

(ert-deftest agent-session-hub-test-retry-then-give-up ()
  (let ((agent-session-hub-hosts '(("h1" . "d1")))
        (agent-session-hub-retry-count 3)
        (agent-session-hub-retry-interval 7))
    (ash-test--with-listing (lambda (_h) '(error . "unreachable"))
      (agent-session-hub-restore-all)
      (should (= calls 4))                ; first attempt plus 3 retries
      (should (equal scheduled '(7 7 7)))
      (should (null opened))
      (should (cl-some (lambda (m) (string-match-p "giving up" m)) messages)))))

(ert-deftest agent-session-hub-test-retry-succeeds-later ()
  (let ((agent-session-hub-hosts '(("h1" . "d1")))
        (agent-session-hub-retry-count 5)
        (agent-session-hub-restore-filter nil)
        (n 0))
    (ash-test--with-listing
        (lambda (h) (if (< (cl-incf n) 3)
                        '(error . "down")
                      (ash-test--sessions h "a")))
      (agent-session-hub-restore-all)
      (should (= calls 3))
      (should (equal opened '(("h1" . "a"))))
      (should-not (cl-some (lambda (m) (string-match-p "giving up" m))
                           messages)))))

(ert-deftest agent-session-hub-test-retry-hosts-are-independent ()
  (let ((agent-session-hub-hosts '(("down" . "d1") ("up" . "d2")))
        (agent-session-hub-retry-count 1)
        (agent-session-hub-restore-filter nil))
    (ash-test--with-listing
        (lambda (h) (if (equal (plist-get h :name) "down")
                        '(error . "x")
                      (ash-test--sessions h "a")))
      (agent-session-hub-restore-all)
      (should (equal opened '(("up" . "a")))))))

(provide 'agent-session-hub-test)
;;; agent-session-hub-test.el ends here
