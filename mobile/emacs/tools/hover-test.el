;;; hover-test.el --- What the pointer is over  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test hover', on the page of the menu
;; test.  The link the pointer is over, or that has the keyboard focus,
;; shows in the echo area until it is left, and the title of the image as
;; help.

;;; Code:

(require 'gecko-test)

(defun hover-test--link-p ()
  "Return whether the echo area shows the address of the page's link."
  (string-suffix-p "/menu-test.html?burrow" (or (current-message) "")))

(defun hover-test--tip-at-p (x y)
  "Return whether a tooltip shows by the pointer at X, Y of the page."
  (when-let* ((tip wayland-ui--tip-frame)
              ((frame-live-p tip))
              ((frame-visible-p tip)))
    (pcase-let ((`(,left ,top . ,_)
                 (window-body-pixel-edges
                  (get-buffer-window (gecko-test-buffer))))
                (`(,tip-x . ,tip-y) (frame-position tip)))
      (and (<= 0 (- tip-x left x) 30) (<= 0 (- tip-y top y) 40)))))

(gecko-test-run
 '(((progn (delete-other-windows)
           (message "Wombats dig")
           (gecko-test-move 50 32))
    (((hover-test--link-p) . t)))
   ;; What showed before comes back.
   ((gecko-test-move 400 400)
    (((current-message) . "Wombats dig")))
   ;; Unless another came since.
   ((gecko-test-move 50 32)
    (((hover-test--link-p) . t)))
   ((progn (message "Wombats sleep") (gecko-test-move 400 400))
    (((current-message) . "Wombats sleep")))
   ((gecko-test-move 60 110)
    ((tooltip-help-message . "A wombat, asleep")
     ((hover-test--tip-at-p 60 110) . t)))
   ((gecko-test-move 400 400)
    ((tooltip-help-message . nil)))
   ;; The keyboard focus, back from the selected text.
   ((with-current-buffer (gecko-test-buffer) (gecko--keys "S-TAB"))
    (((hover-test--link-p) . t)))))

;;; hover-test.el ends here
