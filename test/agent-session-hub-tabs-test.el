;;; agent-session-hub-tabs-test.el --- Tests for hub tabs  -*- lexical-binding: t; -*-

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
(require 'agent-session-hub-tabs)

(ert-deftest agent-session-hub-tabs-test-clean-title ()
  "Status glyphs are dropped; empty titles and program paths are not names."
  (should (equal (agent-session-hub-tabs--clean-title "\u2733 \u67ff\u539f")
                 "\u67ff\u539f"))
  (should (equal (agent-session-hub-tabs--clean-title "\u2802 dev/nelisp") "dev/nelisp"))
  (should-not (agent-session-hub-tabs--clean-title "\u2733 "))
  (should-not (agent-session-hub-tabs--clean-title "c:\\WINDOWS\\ssh.exe"))
  (should-not (agent-session-hub-tabs--clean-title nil)))

(ert-deftest agent-session-hub-tabs-test-group-order-and-name ()
  "Remote buffers come first and are named after their session."
  (let ((remote (generate-new-buffer "*ash:h:zeta*"))
        (local (generate-new-buffer "*ash-local:claude:Notes*"))
        (other (generate-new-buffer "plain")))
    (unwind-protect
        (progn
          (with-current-buffer remote
            (setq-local agent-session-hub-buffer-session
                        (agent-session-hub-session-create :host "h" :name "zeta")))
          (with-current-buffer local
            (setq-local agent-session-hub-local-buffer-record '(:agent "claude")))
          (should (equal (agent-session-hub-tabs--buffers) (list remote local)))
          (should (equal (agent-session-hub-tabs--group local) "local"))
          (should (equal (agent-session-hub-tabs--name remote) "zeta"))
          (should (equal (agent-session-hub-tabs--name local) "ash-local:claude:Notes"))
          (should-not (agent-session-hub-tabs--group other)))
      (mapc #'kill-buffer (list remote local other)))))

(ert-deftest agent-session-hub-test-tabs-show-groups ()
  (let ((tab-bar-format '(tab-bar-format-history tab-bar-format-tabs
                          tab-bar-separator)))
    (agent-session-hub-tabs--show-groups t)
    (should (equal tab-bar-format '(tab-bar-format-history
                                    tab-bar-format-tabs-groups
                                    tab-bar-separator)))
    (agent-session-hub-tabs--show-groups nil)
    (should (memq 'tab-bar-format-tabs tab-bar-format))
    (should-not (memq 'tab-bar-format-tabs-groups tab-bar-format))))

;;; agent-session-hub-tabs-test.el ends here
