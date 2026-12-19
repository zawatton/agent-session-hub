;;; agent-session-hub-local-test.el --- Local agent records and restore  -*- lexical-binding: t; -*-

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
(require 'agent-session-hub-local)

(defmacro ash-local-test--with-state (&rest body)
  "Run BODY with a temporary state file and no real process spawning."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "ash-local-" t))
          (agent-session-hub-local-state-file (expand-file-name "s.eld" dir))
          (agent-session-hub-local--preserve-records nil)
          (spawned nil))
     (unwind-protect
         (cl-letf (((symbol-function 'agent-session-hub-local--resolve-program)
                    #'list)
                   ((symbol-function 'agent-session-hub--spawn)
                    (lambda (_b name command cwd)
                      (push (list name command cwd) spawned))))
           ,@body)
       (dolist (b (buffer-list))
         (when (string-prefix-p "*ash-local:test" (buffer-name b))
           (let ((agent-session-hub-local--preserve-records t)
                 (kill-buffer-query-functions nil))
             (kill-buffer b))))
       (delete-directory dir t))))

(defun ash-local-test--record (n &optional agent)
  (list :dir (format "/work/p%d" n) :agent (or agent "claude")
        :session-id (format "id-%d" n) :command nil
        :buffer (format "*ash-local:test%d*" n)))

(ert-deftest agent-session-hub-test-local-record-round-trip ()
  (ash-local-test--with-state
    (let ((r1 (ash-local-test--record 1))
          (r2 (list :dir (concat "/w/" (string #x65e5 #x672c))
                    :agent "generic" :session-id nil
                    :command "node \"a b.js\"" :buffer "*ash-local:test2*")))
      (should-not (agent-session-hub-local--read-records))
      (agent-session-hub-local--add-record r1)
      (agent-session-hub-local--add-record r2)
      (should (equal (agent-session-hub-local--read-records) (list r1 r2)))
      ;; Adding the same buffer again replaces the record.
      (let ((r1b (plist-put (copy-sequence r1) :session-id "new")))
        (agent-session-hub-local--add-record r1b)
        (should (equal (agent-session-hub-local--read-records) (list r2 r1b))))
      (agent-session-hub-local--remove-record "*ash-local:test2*")
      (should (= 1 (length (agent-session-hub-local--read-records))))
      ;; The write is atomic: no temporary file is left behind.
      (should-not (file-exists-p
                   (concat agent-session-hub-local-state-file ".tmp"))))))

(ert-deftest agent-session-hub-test-local-corrupt-state-is-empty ()
  (ash-local-test--with-state
    (with-temp-file agent-session-hub-local-state-file (insert "(((broken"))
    (should-not (agent-session-hub-local--read-records))))

(ert-deftest agent-session-hub-test-local-resume-argv-per-profile ()
  (let ((claude (list :agent "claude" :session-id "U-1"))
        (codex (list :agent "codex"))
        (generic (list :agent "generic"
                       :command "node \"my agent.js\" --flag")))
    (should (equal (agent-session-hub-local--argv claude 'start)
                   '("claude" "--session-id" "U-1")))
    (should (equal (agent-session-hub-local--argv claude 'resume)
                   '("claude" "--resume" "U-1")))
    (should (equal (agent-session-hub-local--argv codex 'start) '("codex")))
    (should (equal (agent-session-hub-local--argv codex 'resume)
                   '("codex" "resume" "--last")))
    (dolist (mode '(start resume))
      (should (equal (agent-session-hub-local--argv generic mode)
                     '("node" "my agent.js" "--flag"))))
    (should-error (agent-session-hub-local--argv
                   (list :agent "nope") 'resume)
                  :type 'user-error)
    (should-error (agent-session-hub-local--argv
                   (list :agent "generic") 'resume)
                  :type 'user-error)))

(ert-deftest agent-session-hub-test-local-profile-registry ()
  (let ((agent-session-hub-local-profiles
         (copy-tree agent-session-hub-local-profiles)))
    (agent-session-hub-local-register-profile
     "mine" :program "mine-cli" :new-session-id nil
     :start-args (lambda (_r) nil)
     :resume-args (lambda (_r) '("--again")))
    (should (equal (agent-session-hub-local--argv (list :agent "mine") 'resume)
                   '("mine-cli" "--again")))))

(ert-deftest agent-session-hub-test-local-uuid-format ()
  (should (string-match-p
           "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-4[0-9a-f]\\{3\\}-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}\\'"
           (agent-session-hub-local--uuid))))

(ert-deftest agent-session-hub-test-local-start-records-and-spawns ()
  (ash-local-test--with-state
    (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
      (let* ((dir (expand-file-name "proj" temporary-file-directory))
             (buf (agent-session-hub-local-start dir "claude"))
             (rec (car (agent-session-hub-local--read-records))))
        (should (buffer-live-p buf))
        (should (equal (plist-get rec :agent) "claude"))
        (should (equal (plist-get rec :buffer) (buffer-name buf)))
        (should (equal (plist-get rec :dir) (directory-file-name dir)))
        (should (plist-get rec :session-id))
        (let ((call (car spawned)))
          (should (equal (nth 2 call) (directory-file-name dir)))
          (should (member (plist-get rec :session-id) (nth 1 call)))
          (should (member "--session-id" (nth 1 call))))
        ;; Killing the buffer on purpose forgets the agent.
        (let ((kill-buffer-query-functions nil)) (kill-buffer buf))
        (should-not (agent-session-hub-local--read-records))))))

(ert-deftest agent-session-hub-test-local-rename ()
  (ash-local-test--with-state
    (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
      (let* ((dir (expand-file-name "proj" temporary-file-directory))
             (buf (agent-session-hub-local-start dir "claude"))
             (key (buffer-name buf)))
        (with-current-buffer buf
          (agent-session-hub-rename "*ash-local:test-named*"))
        (should (equal (buffer-name buf) "*ash-local:test-named*"))
        (let ((rec (car (agent-session-hub-local--read-records))))
          (should (equal (plist-get rec :buffer) key))
          (should (equal (plist-get rec :label) "*ash-local:test-named*")))
        ;; A new agent in the same directory does not take the old key.
        (should-not (equal (agent-session-hub-local--free-name key) key))
        ;; Restore relaunches under the given name.
        (let ((agent-session-hub-local--preserve-records t)
              (kill-buffer-query-functions nil))
          (kill-buffer buf))
        (setq spawned nil)
        (should (= 1 (agent-session-hub-local-restore)))
        (should (equal (car (car spawned)) "*ash-local:test-named*"))
        (with-current-buffer "*ash-local:test-named*"
          (should (equal agent-session-hub-buffer-label
                         "*ash-local:test-named*")))))))

(ert-deftest agent-session-hub-test-local-restore-skips-live-buffers ()
  (ash-local-test--with-state
    (let ((live (ash-local-test--record 1))
          (gone (ash-local-test--record 2 "codex")))
      (agent-session-hub-local--add-record live)
      (agent-session-hub-local--add-record gone)
      (let ((live-buf (get-buffer-create (plist-get live :buffer))))
        (cl-letf (((symbol-function 'agent-session-hub--buffer-live-p)
                   (lambda (b) (eq b live-buf))))
          (should (= 1 (agent-session-hub-local-restore))))
        (should (= 1 (length spawned)))
        (let ((call (car spawned)))
          (should (equal (car call) (plist-get gone :buffer)))
          (should (equal (nth 2 call) (plist-get gone :dir)))
          (should (equal (cdr (nth 1 call)) '("resume" "--last"))))
        ;; Restoring keeps every record.
        (should (= 2 (length (agent-session-hub-local--read-records))))))))

(ert-deftest agent-session-hub-test-local-restore-replaces-dead-buffer-keeps-record ()
  (ash-local-test--with-state
    (let ((r (ash-local-test--record 3)))
      (agent-session-hub-local--add-record r)
      (get-buffer-create (plist-get r :buffer))
      (should (= 1 (agent-session-hub-local-restore)))
      (should (equal (agent-session-hub-local--read-records) (list r)))
      (should (equal (cdr (nth 1 (car spawned))) '("--resume" "id-3"))))))

(ert-deftest agent-session-hub-test-local-emacs-exit-keeps-record ()
  (ash-local-test--with-state
    (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
      (let ((buf (agent-session-hub-local-start "/w/x" "codex")))
        (agent-session-hub-local--note-exit)
        (let ((kill-buffer-query-functions nil)) (kill-buffer buf))
        (should (= 1 (length (agent-session-hub-local--read-records))))))))

(defun ash-local-test--exited-process (buffer code)
  "Return a finished child process of BUFFER that exited with CODE."
  (let ((proc (make-process
               :name "ash-local-exit" :buffer buffer :noquery t
               :sentinel #'ignore :connection-type 'pipe
               :command (list (expand-file-name invocation-name
                                                invocation-directory)
                              "-Q" "--batch" "--eval"
                              (format "(kill-emacs %d)" code))))
        (deadline (+ (float-time) 30)))
    (while (and (process-live-p proc) (< (float-time) deadline))
      (accept-process-output proc 0.1))
    proc))

(ert-deftest agent-session-hub-test-local-normal-exit-removes-record ()
  (ash-local-test--with-state
    (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
              ((symbol-function 'agent-session-hub--sentinel) #'ignore))
      (let* ((buf (agent-session-hub-local-start "/w/x" "codex"))
             (crash (ash-local-test--exited-process buf 1))
             (clean (ash-local-test--exited-process buf 0)))
        ;; A crash keeps the record, a clean exit drops it.
        (agent-session-hub-local--sentinel crash "exited abnormally")
        (should (= 1 (length (agent-session-hub-local--read-records))))
        (agent-session-hub-local--sentinel clean "finished")
        (should-not (agent-session-hub-local--read-records))))))

(ert-deftest agent-session-hub-test-local-restore-all-integration ()
  (let ((agent-session-hub-hosts nil) (calls 0))
    (cl-letf (((symbol-function 'agent-session-hub-local-restore)
               (lambda () (cl-incf calls))))
      (let ((agent-session-hub-restore-local t))
        (agent-session-hub-restore-all))
      (should (= calls 1))
      (let ((agent-session-hub-restore-local nil))
        (agent-session-hub-restore-all))
      (should (= calls 1)))))

;; Extra args recorded on adoption are passed in both modes, before
;; the profile's own arguments.
(ert-deftest agent-session-hub-test-local-adopt-extra-args ()
  (ash-local-test--with-state
    (let* ((name (agent-session-hub-local-adopt
                  dir "claude" "abc-123"
                  '("--dangerously-skip-permissions")))
           (name2 (agent-session-hub-local-adopt dir "claude" "def-456"))
           (record (agent-session-hub-local--record-for name)))
      (should-not (equal name name2))
      (should (equal (agent-session-hub-local--argv record 'resume)
                     '("claude" "--dangerously-skip-permissions"
                       "--resume" "abc-123")))
      (should (equal (agent-session-hub-local--argv record 'start)
                     '("claude" "--dangerously-skip-permissions"
                       "--session-id" "abc-123"))))))

;;; agent-session-hub-local-test.el ends here
