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
                    ((symbol-function 'eat-term-redisplay) #'ignore)
                    ((symbol-function 'eat-term-size) (lambda (_) '(80 . 24))))
            (agent-session-hub--filter proc "one")
            (agent-session-hub--filter proc "two")
            (should agent-session-hub--timer)
            (agent-session-hub--drain buf)
            (should (equal (reverse fed) '("onetwo")))
            (should-not agent-session-hub--queue)
            (should-not agent-session-hub--timer)))
      (delete-process proc)
      (kill-buffer buf))))

(ert-deftest agent-session-hub-test-drain-budget ()
  "A drain stops at its time budget and leaves the rest queued in order."
  (let* ((buf (generate-new-buffer " *ash-budget*"))
         (fed nil)
         (clock 0.0)
         (agent-session-hub--clock (lambda () clock)))
    (unwind-protect
        (with-current-buffer buf
          (setq-local eat-terminal 'fake)
          (setq agent-session-hub--queue (list (make-string 10000 ?b)))
          (cl-letf (((symbol-function 'agent-session-hub--process-output)
                     (lambda (_term s) (push s fed) (setq clock (+ clock 0.03))))
                    ((symbol-function 'eat-term-redisplay) #'ignore)
                    ((symbol-function 'eat-term-size) (lambda (_) '(80 . 24)))
                    ((symbol-function 'agent-session-hub--follow-windows)
                     (lambda () nil))
                    ((symbol-function 'agent-session-hub--synchronize-scroll)
                     #'ignore))
            (agent-session-hub--drain buf)
            ;; Two steps fit in 0.05 s; the chunk is fed 4096 at a time.
            (should (equal (mapcar #'length (reverse fed)) '(4096 4096)))
            (should (equal (mapcar #'length agent-session-hub--queue)
                           '(1808)))
            (should (timerp agent-session-hub--timer))
            (cancel-timer agent-session-hub--timer)
            (setq agent-session-hub--timer nil)
            (agent-session-hub--drain buf)
            (should (equal (mapcar #'length (reverse fed))
                           '(4096 4096 1808)))
            (should-not agent-session-hub--queue)
            (should-not agent-session-hub--timer)))
      (kill-buffer buf))))

(ert-deftest agent-session-hub-test-skip-stale-frames ()
  (let* ((start agent-session-hub--frame-start)
         (frame (lambda (tag) (concat start (mapconcat (lambda (_) tag)
                                                       '(1 2 3) "\n"))))
         (title "\e]0;T\a")
         (text (concat "old" "\e[?2004h" (funcall frame "A") title
                       (funcall frame "B") (funcall frame "C"))))
    ;; Rows 3: each repaint holds 2 line feeds, so it is whole.
    (should (equal (agent-session-hub--skip-stale-frames text 3)
                   (concat "\e[?2004h" title (funcall frame "C"))))
    ;; A last repaint cut short keeps the whole one before it.
    (should (equal (agent-session-hub--skip-stale-frames
                    (concat (funcall frame "A") start "B") 3)
                   (concat (funcall frame "A") start "B")))
    ;; Too few line feeds for the screen: nothing is dropped.
    (should (equal (agent-session-hub--skip-stale-frames text 10) text))))

;;; agent-session-hub-wide-test.el ends here
