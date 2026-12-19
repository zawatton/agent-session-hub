;;; agent-session-hub-wide-test.el --- Wide character handling  -*- lexical-binding: t; -*-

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

;; The cases that can hang eat run in a child Emacs that is killed after
;; a deadline, so a regression fails the test instead of hanging (and
;; eating memory in) the test run.

(require 'ert)
(require 'cl-lib)
(require 'agent-session-hub)

(defconst ash-wide-test--timeout 60
  "Seconds the child Emacs may take for all cases.")

(defun ash-wide-test--child-form (cases)
  "Return the form the child Emacs evaluates for CASES.
CASES is a list of (STRING COLUMNS CLAMP)."
  `(progn
     (require 'eat)
     (require 'agent-session-hub)
     (let ((results nil))
       (dolist (c ',cases)
         (with-temp-buffer
           (eat-mode)
           (let ((inhibit-read-only t))
             (setq eat-terminal (eat-term-make (current-buffer) (point)))
             (eat-term-resize eat-terminal (nth 1 c) 5)
             (when (nth 2 c)
               (advice-add 'char-width :around (lambda (_o &rest _a) 1)))
             (agent-session-hub--process-output eat-terminal (nth 0 c))
             (eat-term-redisplay eat-terminal)
             (push (let (chars)
                     (dotimes (i (- (point-max) (point-min)))
                       (let ((p (+ (point-min) i)))
                         (unless (get-text-property p 'eat--t-invisible-space)
                           (push (char-after p) chars))))
                     (concat (nreverse chars)))
                   results))))
       (let ((print-escape-multibyte t) (print-escape-newlines t))
         (prin1 (nreverse results))))))

(defun ash-wide-test--run (cases)
  "Return the visible buffer text of each of CASES, or `timeout'.
Runs in a child Emacs that is killed after `ash-wide-test--timeout'."
  (let* ((emacs (expand-file-name invocation-name invocation-directory))
         (dirs (mapcar (lambda (lib) (file-name-directory (locate-library lib)))
                       '("eat" "agent-session-hub")))
         (print-escape-multibyte t)
         (form (prin1-to-string (ash-wide-test--child-form cases)))
         (out (generate-new-buffer " *ash-wide*"))
         (proc (make-process
                :name "ash-wide" :buffer out :noquery t :connection-type 'pipe
                :command (append (list emacs "-Q" "--batch")
                                 (cl-mapcan (lambda (d) (list "-L" d)) dirs)
                                 (list "--eval" form))))
         (deadline (+ (float-time) ash-wide-test--timeout)))
    (unwind-protect
        (progn
          (while (and (process-live-p proc) (< (float-time) deadline))
            (accept-process-output proc 0.2))
          (if (process-live-p proc)
              'timeout
            (with-current-buffer out
              (goto-char (point-min))
              (condition-case nil (read (current-buffer))
                (error (list 'bad-output (buffer-string)))))))
      (when (process-live-p proc) (delete-process proc))
      (kill-buffer out))))

(defconst ash-wide-test--kanji (string #x6f22 #x5b57))

(ert-deftest agent-session-hub-test-wide-mid-line ()
  "Wide characters in mid-line leave no inserted spaces."
  (let ((r (ash-wide-test--run
            (list (list (concat ash-wide-test--kanji "ABC") 20 nil)
                  (list (concat "ab" ash-wide-test--kanji "c") 20 nil)))))
    (should (equal r (list (concat ash-wide-test--kanji "ABC")
                           (concat "ab" ash-wide-test--kanji "c"))))))

(ert-deftest agent-session-hub-test-wide-last-column ()
  "A wide character in the last column terminates and wraps."
  (let ((r (ash-wide-test--run
            (list (list (concat "abcd" ash-wide-test--kanji) 5 nil)
                  (list (concat "a" ash-wide-test--kanji ash-wide-test--kanji
                                ash-wide-test--kanji)
                        5 nil)
                  (list (concat "abc" ash-wide-test--kanji "X") 5 nil)))))
    (should-not (eq r 'timeout))
    ;; The unusable last cell stays blank, as on a real terminal.
    (should (equal (nth 0 r) (concat "abcd \n" ash-wide-test--kanji)))
    (should (equal (nth 1 r) (concat "a" ash-wide-test--kanji "\n"
                                     ash-wide-test--kanji " \n"
                                     ash-wide-test--kanji)))
    ;; The first character fits exactly in columns 4-5 and needs no
    ;; padding; the following one wraps.
    (should (equal (nth 2 r) (concat "abc" (substring ash-wide-test--kanji 0 1)
                                     "\n" (substring ash-wide-test--kanji 1)
                                     "X")))))

(ert-deftest agent-session-hub-test-wide-hang-guard-detects-hang ()
  "Without the hub filter the last-column case really hangs eat.
This proves the guard of the other tests can fail: the unfixed path
must time out in the child."
  (let ((ash-wide-test--timeout 8)
        (form-fn (symbol-function 'ash-wide-test--child-form)))
    (cl-letf (((symbol-function 'ash-wide-test--child-form)
               (lambda (cases)
                 (let ((form (funcall form-fn cases)))
                   ;; Feed eat directly instead of through the hub.
                   (cl-subst 'eat-term-process-output
                             'agent-session-hub--process-output form)))))
      (should (eq 'timeout
                  (ash-wide-test--run
                   (list (list (concat "abcd" ash-wide-test--kanji)
                               5 nil))))))))

(ert-deftest agent-session-hub-test-wide-ascii-passthrough ()
  "ASCII output goes to eat unchanged."
  (let (fed)
    (cl-letf (((symbol-function 'eat-term-process-output)
               (lambda (_term s) (push s fed)))
              ((symbol-function 'agent-session-hub--feed-wide)
               (lambda (&rest _) (error "wide path used for ASCII"))))
      (agent-session-hub--process-output 'term "plain \e[1mtext\e[m\r\n")
      (should (equal fed '("plain \e[1mtext\e[m\r\n"))))))

(ert-deftest agent-session-hub-test-wide-filter-drains-queue ()
  "The hub filter queues output and the drain feeds it to the terminal."
  (let* ((buf (generate-new-buffer " *ash-wide-filter*"))
         (proc (make-pipe-process :name "ash-wide-filter" :buffer buf
                                  :noquery t))
         fed)
    (unwind-protect
        (with-current-buffer buf
          (setq-local eat-terminal 'fake)
          (setq-local eat--synchronize-scroll-function #'ignore)
          (cl-letf (((symbol-function 'agent-session-hub--process-output)
                     (lambda (_t s) (push s fed)))
                    ((symbol-function 'agent-session-hub--follow-windows)
                     #'ignore)
                    ((symbol-function 'eat-term-redisplay) #'ignore))
            (agent-session-hub--filter proc "one")
            (agent-session-hub--filter proc "two")
            (should agent-session-hub--timer)
            (agent-session-hub--drain buf)
            (should (equal (reverse fed) '("onetwo")))
            (should-not agent-session-hub--queue)
            (should-not agent-session-hub--timer)))
      (delete-process proc)
      (kill-buffer buf))))

(defun ash-wide-test--screen (width &rest steps)
  "Return the visible text after STEPS on a terminal WIDTH columns wide.
A string is output; a number resizes the terminal to that width, with
the repair the hub does after a resize.  Signals if eat failed."
  (with-temp-buffer
    (eat-mode)
    (let ((inhibit-read-only t))
      (setq eat-terminal (eat-term-make (current-buffer) (point)))
      (eat-term-resize eat-terminal width 5)
      (cl-letf (((symbol-function 'agent-session-hub--recover)
                 (lambda (_terminal err) (signal (car err) (cdr err)))))
        (dolist (step steps)
          (if (stringp step)
              (agent-session-hub--process-output eat-terminal step)
            (eat-term-resize eat-terminal step 5)
            (agent-session-hub--repair-display eat-terminal 'buffer))))
      (let (chars)
        (dolist (p (number-sequence (point-min) (1- (point-max))))
          (unless (get-text-property p 'eat--t-invisible-space)
            (push (char-after p) chars)))
        (concat (nreverse chars))))))

(ert-deftest agent-session-hub-test-wide-erase-inside-character ()
  "Erasing with the cursor inside a wide character leaves no half of it."
  (let ((k (substring ash-wide-test--kanji 0 1)))
    (dolist (erase '("\e[K" "\e[J"))
      (should (equal (ash-wide-test--screen 20 k "\b" erase "x") " x")))
    (should (equal (ash-wide-test--screen 20 (concat k "b\r\nnext\e[1;2H")
                                          "\e[1Kx")
                   " xb\nnext"))
    ;; The line below survives, also with the cursor at the end of line.
    (should (equal (ash-wide-test--screen 20 (concat k "b\r\nnext\e[1;2H")
                                          "\e[1Jx")
                   " xb\nnext"))
    (should (equal (ash-wide-test--screen 20 "ab\r\nnext\e[1;3H" "\e[1Jx")
                   "  x\nnext"))))

(ert-deftest agent-session-hub-test-wide-full-line-cursor ()
  "After a full line the cursor counts as being on the last column."
  (should (equal (ash-wide-test--screen 5 "abcde" "\bX") "abcXe"))
  (should (equal (ash-wide-test--screen 5 "abcde" "\e[2DX") "abXde"))
  (should (equal (ash-wide-test--screen 5 "abcde" "\e[K") "abcd")))

(ert-deftest agent-session-hub-test-wide-any-cut ()
  "The screen does not depend on where the output is cut in two."
  (let* ((out (concat ash-wide-test--kanji "\b\e[K" "ab\e[1;2H\e[1J"
                      ash-wide-test--kanji "\e[2D\e[1@x"))
         (whole (ash-wide-test--screen 6 out)))
    (dotimes (i (length out))
      (should (equal (ash-wide-test--screen 6 (substring out 0 i)
                                            (substring out i))
                     whole)))))

(ert-deftest agent-session-hub-test-wide-resize-cuts-character ()
  "A wide character cut by a resize can be written over."
  (let ((k ash-wide-test--kanji))
    (dolist (alt '("" "\e[?1049h"))
      (should (stringp (ash-wide-test--screen
                        8 (concat alt k k) 5 (concat "\e[1;1H" k k "\e[Kx")))))))

(ert-deftest agent-session-hub-test-wide-error-does-not-cascade ()
  "A chunk eat fails on is reported once and later output still works."
  (with-temp-buffer
    (eat-mode)
    (let ((inhibit-read-only t)
          (feed (symbol-function 'eat-term-process-output))
          (messages 0))
      (setq eat-terminal (eat-term-make (current-buffer) (point)))
      (eat-term-resize eat-terminal 20 5)
      (cl-letf (((symbol-function 'agent-session-hub--message)
                 (lambda (&rest _) (cl-incf messages)))
                ((symbol-function 'eat-term-process-output)
                 (lambda (terminal out)
                   (if (not (equal out "BAD"))
                       (funcall feed terminal out)
                     ;; Fail halfway: the recorded column is now wrong.
                     (cl-incf (eat--t-cur-x (eat--t-disp-cursor
                                             (eat--t-term-display terminal)))
                              7)
                     (error "Boom")))))
        (dolist (out '("abc" "BAD" "\e[9D" "BAD" "\e[1;1Hok"))
          (agent-session-hub--process-output eat-terminal out)))
      (should (= messages 1))
      (should (string-prefix-p "okc" (buffer-string))))))

;;;; Speed

(defvar gcmh-mode)
(defvar gcmh-high-cons-threshold)
(defvar emojify-mode)

(ert-deftest agent-session-hub-test-output-raises-gc-threshold ()
  "Output raises gcmh's low threshold, and leaves it alone without gcmh."
  (let ((gc-cons-threshold 16000000)
        (gcmh-high-cons-threshold 128000000))
    (let ((gcmh-mode nil))
      (agent-session-hub--defer-gc)
      (should (= gc-cons-threshold 16000000)))
    (let ((gcmh-mode t))
      (agent-session-hub--defer-gc)
      (should (= gc-cons-threshold 128000000))
      ;; A higher value, such as during startup, stays.
      (setq gc-cons-threshold 256000000)
      (agent-session-hub--defer-gc)
      (should (= gc-cons-threshold 256000000)))))

(ert-deftest agent-session-hub-test-emojify-off ()
  "Hub buffers turn emojify off where it is on."
  (let (calls)
    (cl-letf (((symbol-function 'emojify-mode)
               (lambda (&optional arg) (push arg calls))))
      (let ((emojify-mode nil)) (agent-session-hub--disable-emojify))
      (should-not calls)
      (let ((emojify-mode t)) (agent-session-hub--disable-emojify))
      (should (equal calls '(-1))))))

;;;; Row cache with wrapping rows

(ert-deftest agent-session-hub-test-row-cache-wrapping-rows ()
  "Rows that wrap are skipped too, and a change of their layout is drawn."
  (let* ((k ash-wide-test--kanji)
         (frame (lambda (rows)
                  (concat "\e[m\e[H" (mapconcat #'identity rows "\e[K\r\n")
                          "\e[K\e[m\e[1;1H")))
         (long (concat "abcdefghi" k "jk"))
         (a (funcall frame (list long "two" "0123456789 status")))
         (b (funcall frame (list "x" long "0123456789 status")))
         (c (funcall frame (list long "\e[4X\e[31m\e[4Ctwo" "0123456789 status")))
         (fed 0)
         (feed (symbol-function 'eat-term-process-output))
         (run (lambda (cached)
                (with-temp-buffer
                  (eat-mode)
                  (let ((inhibit-read-only t) screens)
                    (setq eat-terminal (eat-term-make (current-buffer) (point)))
                    (eat-term-resize eat-terminal 10 8)
                    (dolist (out (list a a b b a c c a b c))
                      (setq fed 0)
                      (funcall (if cached #'agent-session-hub--feed-frames
                                 #'agent-session-hub--process-output)
                               eat-terminal out)
                      (push (list (buffer-string)
                                  (marker-position
                                   (eat-term-display-cursor eat-terminal)))
                            screens)
                      (when (and cached (= (length screens) 2))
                        ;; Only the last row and cursor movement.
                        (should (< fed (- (length a) (length long))))))
                    (nreverse screens))))))
    (cl-letf (((symbol-function 'eat-term-process-output)
               (lambda (terminal out)
                 (cl-incf fed (length out))
                 (funcall feed terminal out))))
      (cl-mapc (lambda (x y)
                 (should (equal-including-properties (car x) (car y)))
                 (should (equal (cdr x) (cdr y))))
               (funcall run t) (funcall run nil)))))

(ert-deftest agent-session-hub-test-plain-row ()
  "Rows are told from other output, in linear time also when they fail."
  (should (agent-session-hub--plain-row-p "a\e[1;31mb\e[K\e[3X\e[3C"))
  (should-not (agent-session-hub--plain-row-p "a\e[2J"))
  (should-not (agent-session-hub--plain-row-p "a\tb"))
  (let ((row (concat (apply #'concat (make-list 300 "text\e[m")) "\e]0;t\a")))
    (should-not (agent-session-hub--plain-row-p row))
    (should (agent-session-hub--plain-row-p row t))
    (should (= 2 (agent-session-hub--segment-span "ab\e]0;title\acd" 3)))))

;;;; Row cache age

(ert-deftest agent-session-hub-test-row-cache-heals ()
  "A row that went wrong on the screen is redrawn once the cache expired."
  (with-temp-buffer
    (eat-mode)
    (let ((inhibit-read-only t)
          (frame "\e[m\e[Hone\e[K\r\ntwo\e[K\r\nlast\e[K\e[1;1H"))
      (setq eat-terminal (eat-term-make (current-buffer) (point)))
      (eat-term-resize eat-terminal 20 5)
      (agent-session-hub--feed-frames eat-terminal frame)
      (agent-session-hub--feed-frames eat-terminal frame)
      (goto-char (point-min))
      (search-forward "two")
      (replace-match "xxx" t t)
      (agent-session-hub--feed-frames eat-terminal frame)
      (should (string-search "xxx" (buffer-string)))
      (cl-decf agent-session-hub--row-cache-since
               (1+ agent-session-hub--row-cache-max-age))
      (agent-session-hub--feed-frames eat-terminal frame)
      (should (string-search "two" (buffer-string)))
      (should-not (string-search "xxx" (buffer-string))))))

;;; agent-session-hub-wide-test.el ends here

;;;; Row cache for repaints

(defconst ash-wide-test--tail "\e[5C\e[m\e[4;3H\e[?25h\e[?25l"
  "What ConPTY puts after the last row of a repaint.")

(defun ash-wide-test--frame (rows &optional tail)
  "Return a repaint made of ROWS, a list of strings, and TAIL."
  (concat "\e[H" (mapconcat #'identity rows "\r\n")
          (or tail ash-wide-test--tail)))

(defun ash-wide-test--run-steps (cached width height steps)
  "Feed STEPS to a WIDTH by HEIGHT terminal, with the row cache if CACHED.
A string is output, (:resize W H) resizes.  Return (SCREEN CURSOR FED)
where SCREEN lists a character and its face for every position and FED
counts the characters given to eat."
  (let ((fed 0))
    (with-temp-buffer
      (eat-mode)
      (let ((inhibit-read-only t)
            (orig (symbol-function 'eat-term-process-output)))
        (setq eat-terminal (eat-term-make (current-buffer) (point)))
        (eat-term-resize eat-terminal width height)
        (cl-letf (((symbol-function 'eat-term-process-output)
                   (lambda (term s)
                     (cl-incf fed (length s))
                     (funcall orig term s))))
          (dolist (step steps)
            (cond
             ((stringp step)
              (if cached
                  (agent-session-hub--feed-frames eat-terminal step)
                (agent-session-hub--process-output eat-terminal step)))
             (t (eat-term-resize eat-terminal (nth 1 step) (nth 2 step))
                (agent-session-hub--repair-display eat-terminal 'buffer)))))
        (eat-term-redisplay eat-terminal)
        (let ((cursor (eat--t-disp-cursor (eat--t-term-display eat-terminal)))
              screen)
          (dotimes (i (- (point-max) (point-min)))
            (let ((p (+ (point-min) i)))
              (push (list (char-after p) (get-text-property p 'face)
                          (get-text-property p 'eat--t-invisible-space))
                    screen)))
          (list (nreverse screen)
                (cons (eat--t-cur-x cursor) (eat--t-cur-y cursor))
                fed))))))

(defun ash-wide-test--same (steps &optional width height)
  "Return non-nil if STEPS give the same screen with and without the cache."
  (let ((a (ash-wide-test--run-steps nil (or width 20) (or height 5) steps))
        (b (ash-wide-test--run-steps t (or width 20) (or height 5) steps)))
    (or (equal (butlast a) (butlast b))
        (progn (message "cached %S\nplain  %S" (butlast b) (butlast a)) nil))))

(defconst ash-wide-test--rows
  '("\e[1mhead\e[m line\e[K" "\e[32mgreen\e[m text\e[K" "plain row\e[K"
    "\e[7minv\e[m\e[K" "last row\e[K")
  "Five rows with SGR, each ending in an erase.")

(ert-deftest agent-session-hub-test-cache-repeat-feeds-nothing ()
  "A second identical repaint feeds almost no text and changes nothing."
  (let* ((frame (ash-wide-test--frame ash-wide-test--rows))
         (one (ash-wide-test--run-steps t 20 5 (list "\e[m" frame frame)))
         (two (ash-wide-test--run-steps t 20 5 (list "\e[m" frame frame frame)))
         (plain (ash-wide-test--run-steps nil 20 5 (list "\e[m" frame frame
                                                       frame))))
    (should (equal (butlast two) (butlast plain)))
    (should (equal (butlast one) (butlast one)))
    (should (< (- (nth 2 two) (nth 2 one)) (/ (length frame) 2)))))

(ert-deftest agent-session-hub-test-cache-one-changed-row ()
  "A changed row is fed again and the others are not."
  (let* ((frame (ash-wide-test--frame ash-wide-test--rows))
         (rows2 (copy-sequence ash-wide-test--rows))
         (_ (setf (nth 2 rows2) "other row\e[K"))
         (frame2 (ash-wide-test--frame rows2))
         (steps (list "\e[m" frame frame frame2 frame2))
         (base (ash-wide-test--run-steps t 20 5 (butlast steps)))
         (full (ash-wide-test--run-steps t 20 5 steps)))
    (should (ash-wide-test--same steps))
    (should (< (- (nth 2 full) (nth 2 base)) (/ (length frame) 2)))
    (let ((three (ash-wide-test--run-steps t 20 5 (list "\e[m" frame frame
                                                         frame2))))
      (should (< (- (nth 2 three) (nth 2 base)) (+ 15 (length "other row\e[K")
                                                    (length frame) -80))))))

(ert-deftest agent-session-hub-test-cache-same-screen-as-uncached ()
  "Things that change the screen between repaints show up as without cache."
  (let* ((f (ash-wide-test--frame ash-wide-test--rows))
         (long (ash-wide-test--frame
                (append (butlast ash-wide-test--rows 2)
                        '("a row that is much longer than the width\e[K"
                          "\e[7minv\e[m\e[K" "last row\e[K"))))
         (sgr-a (ash-wide-test--frame '("\e[1mx" "same\e[K" "y\e[K" "z\e[K"
                                        "w\e[K")))
         (sgr-b (ash-wide-test--frame '("\e[31mx" "same\e[K" "y\e[K" "z\e[K"
                                        "w\e[K"))))
    (dolist (steps
             (list
              (list "\e[m" f f "\e[3;1Hxx" f)
              (list "\e[m" f f "\e[5;1H\r\n" f f)
              (list "\e[m" f f '(:resize 30 5) f f)
              (list "\e[m" f f '(:resize 20 7) f f)
              (list "\e[m" f f "\e[2;4r" f f)
              (list "\e[m" f f "\e[4h" f f "\e[4l" f)
              (list "\e[m" long long long f long)
              (list "\e[m" sgr-a sgr-a sgr-b sgr-a sgr-b sgr-b)
              (list "\e[m" f f "\e[?1049h" f f "\e[?1049l" f)
              (list "\e[m" f f "\e[2J" f f)
              (list "\e[m" f f "\e8" f f "\ec" f)
              (list f f f)
              (list "\e[m" f (substring f 0 40) (substring f 40) f f)
              (list "\e[m" f f (concat ash-wide-test--kanji "\e[1;1H") f)))
      (should (ash-wide-test--same steps)))))

(ert-deftest agent-session-hub-test-cache-any-cut ()
  "A repaint cut at any position across two outputs gives the same screen."
  (let* ((f (ash-wide-test--frame ash-wide-test--rows))
         (g (ash-wide-test--frame
             (append (butlast ash-wide-test--rows 3)
                     '("changed\e[K" "\e[7minv\e[m\e[K" "last row\e[K"))))
         (all (concat "\e[m" f f g g)))
    (dotimes (i (1+ (length all)))
      (should (ash-wide-test--same (list (substring all 0 i)
                                         (substring all i)))))))

(ert-deftest agent-session-hub-test-cache-random-differential ()
  "Random streams give the same screen with and without the cache."
  (random "row-cache")
  (let* ((rows '("\e[1mhead\e[m line\e[K" "\e[32mgreen\e[m text\e[K"
                 "plain row\e[K" "\e[7minv\e[m\e[K" "last row\e[K" "\e[K"
                 "\e[1mbold\e[K" "carry"
                 "a row that is longer than the width of it\e[K"))
         (others '("\e[3;1Hab" "\e[2J" "\e[2;4r" "\e[r" "\e[4h" "\e[4l"
                   "\e[5;1H\r\n" "\e[m" "\e[1m" "\e[?25l" "\e8" "\e7"
                   "\e[2;3H\e[Kzz" "\e[?1049h" "\e[?1049l"))
         (n 0))
    (dotimes (_ 300)
      (let (steps)
        (dotimes (_ (1+ (random 5)))
          (push (if (< (random 10) 7)
                    (ash-wide-test--frame
                     (cl-loop repeat 5 collect (nth (random (length rows))
                                                    rows)))
                  (nth (random (length others)) others))
                steps)
          (when (= (random 12) 0)
            (push (list :resize (+ 10 (random 15)) 5) steps)))
        (setq steps (cons "\e[m" (nreverse steps)))
        ;; Repeat so that rows get skipped.
        (setq steps (append steps steps))
        (when (= (random 3) 0)
          (let* ((all (apply #'concat (cl-remove-if-not #'stringp steps)))
                 (cut (random (1+ (length all)))))
            (when (cl-every #'stringp steps)
              (setq steps (list (substring all 0 cut) (substring all cut))))))
        (unless (ash-wide-test--same steps)
          (message "failing steps: %S" steps)
          (cl-incf n))))
    (should (= n 0))))

(ert-deftest agent-session-hub-test-filter-leading-edge ()
  "The first output after a quiet time is drained at once."
  (let* ((buf (generate-new-buffer " *ash-wide-lead*"))
         (proc (make-pipe-process :name "ash-wide-lead" :buffer buf
                                  :noquery t))
         delays)
    (unwind-protect
        (with-current-buffer buf
          (cl-letf (((symbol-function 'run-with-timer)
                     (lambda (delay &rest _) (push delay delays) 'timer)))
            (setq agent-session-hub--last-drain
                  (- (float-time) (* 10 agent-session-hub--filter-interval)))
            (agent-session-hub--filter proc "a")
            (should (equal delays '(0)))
            ;; A pending timer is not replaced.
            (agent-session-hub--filter proc "b")
            (should (equal delays '(0)))
            (setq agent-session-hub--timer nil
                  agent-session-hub--last-drain (float-time))
            (agent-session-hub--filter proc "c")
            (should (equal delays (list agent-session-hub--filter-interval 0)))))
      (delete-process proc)
      (kill-buffer buf))))
