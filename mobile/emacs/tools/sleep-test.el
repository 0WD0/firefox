;;; sleep-test.el --- put sleep-test.html to sleep and wake it  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test sleep'.

;;; Code:

(require 'gecko-test)

(defun sleep-test--kinds ()
  "Return what the open pages other than the current one are offered as."
  (mapcar #'cadr (gecko--search-pages "")))

(gecko-test-run
 '(;; The page has text in its field and is scrolled.
   ((gecko-test-click 100 40)
    (((gecko-test-local 'evil-state) . insert)))
   ((gecko-test-feed ?h ?i)
    (((gecko-test-page "text") . "hi")))
   ((gecko-leave-field)
    (((gecko-test-local 'evil-state) . motion)))
   ((gecko-test-feed ?j ?j ?j)
    (((> (gecko-test-page "scroll") 0) . t)))
   ;; A page that a window shows does not sleep; one that none shows does,
   ;; and keeps its buffer.
   ((gecko-sleep-others)
    (((gecko-test-local 'gecko--asleep) . nil)))
   ((gecko-browse "about:blank")
    (((eq (window-buffer) (gecko-test-buffer 2)) . t)
     ((sleep-test--kinds) . (page))))
   ((gecko-sleep (gecko-test-buffer))
    (((gecko-test-local 'gecko--asleep) . t)
     ((gecko-test-local 'gecko--view) . nil)
     ((sleep-test--kinds) . (asleep))))
   ;; It wakes when a window shows it, as it was.
   ((switch-to-buffer (gecko-test-buffer))
    (((gecko-test-local 'gecko--asleep) . nil)
     ((gecko-test-page "text") . "hi")
     ((> (gecko-test-page "scroll") 0) . t))
    :within 15)
   ;; A page no window has shown for long sleeps by itself.
   ((progn (setq gecko-sleep-after 0)
           (gecko--sleep-idle)
           (sleep-for 0.1)
           (gecko--sleep-idle))
    (((gecko-test-local 'gecko--asleep (gecko-test-buffer 2)) . t)
     ((gecko-test-local 'gecko--asleep) . nil)))
   ;; A page that sleeps closes like any other.
   ((kill-buffer (gecko-test-buffer 2))
    (((gecko-test-buffer 2) . nil)
     ((process-status gecko--connection) . open)))
   ;; A page that is heard does not sleep by itself, but does when told.
   ((gecko-test-click 310 40)
    (((gecko-test-page "sound") . t))
    :settle 1)
   ((progn (gecko-browse "about:blank")
           (gecko--sleep-idle))
    (((eq (window-buffer) (gecko-test-buffer 3)) . t)
     ((gecko-test-local 'gecko--asleep) . nil)
     ((gecko-test-page "sound") . t))
    :settle 2)
   ((gecko-sleep (gecko-test-buffer))
    (((gecko-test-local 'gecko--asleep) . t)))))

;;; sleep-test.el ends here
