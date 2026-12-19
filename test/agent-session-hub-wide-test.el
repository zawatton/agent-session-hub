;;; agent-session-hub-wide-test.el --- Wide character handling  -*- lexical-binding: t; -*-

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
            (should (equal (reverse fed) '("one" "two")))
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

;;; agent-session-hub-wide-test.el ends here
