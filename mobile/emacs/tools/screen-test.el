;;; screen-test.el --- a page in fullscreen fills its window  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test screen'.  It clicks the button of
;; screen-test.html, which makes its player fullscreen and back.

;;; Code:

(require 'gecko-test)

(defun screen-test--window ()
  "Return the size of the page's window, as the page counts it."
  (let ((window (get-buffer-window (gecko-test-buffer))))
    (list (window-body-width window t) (window-body-height window t))))

(gecko-test-run
 '((nil
    (((gecko-test-page "full") . :false)
     ((gecko-test-page "box") . (0 0 400 225))
     ((equal (gecko-test-page "view") (screen-test--window)) . t)))
   ;; What is fullscreen fills the page's window, whatever the screen is.
   ((gecko-test-click 40 30)
    (((gecko-test-page "full") . t)
     ((equal (gecko-test-page "view") (screen-test--window)) . t)
     ((equal (gecko-test-page "box") (append '(0 0) (screen-test--window)))
      . t)
     ((gecko-test-local 'evil-state) . insert)))
   ;; The keys of insert state reach it.
   ((gecko-test-feed 'left ?x)
    (((gecko-test-page "keys") . (("ArrowLeft" 37) ("x" 88)))))
   ;; It stays so, and still fills the window, when the window's size changes.
   ((split-window-right)
    (((gecko-test-page "full") . t)
     ((equal (gecko-test-page "box") (append '(0 0) (screen-test--window)))
      . t)))
   ((delete-other-windows)
    (((gecko-test-page "full") . t)
     ((equal (gecko-test-page "box") (append '(0 0) (screen-test--window)))
      . t)))
   ((gecko-test-click 40 30)
    (((gecko-test-page "full") . :false)
     ((gecko-test-page "box") . (0 0 400 225))))
   ;; So it does while other pages are open: Gecko lets only the page of
   ;; its active window, which is the one with the keyboard.
   ((gecko-browse "about:blank")
    (((buffer-live-p (gecko-test-buffer 2)) . t)))
   ((switch-to-buffer (gecko-test-buffer))
    (((gecko-test-local 'gecko--focused) . t)))
   ((gecko-test-click 40 30)
    (((gecko-test-page "full") . t)))))

;;; screen-test.el ends here
