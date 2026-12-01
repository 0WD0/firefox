;;; responsive-test.el --- pages as on other devices  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test responsive'.  The page says what
;; it takes the device for, and where it was clicked last.

;;; Code:

(require 'gecko-test)

(defun responsive-test--shown ()
  "Return the size the page shows at, and how far in from the left."
  (with-current-buffer (gecko-test-buffer)
    (let ((display (get-text-property (point-min) 'display))
          (prefix (get-text-property (point-min) 'line-prefix)))
      (list (plist-get (cdr display) :width) (plist-get (cdr display) :height)
            (if prefix (car (plist-get (cdr prefix) :width)) 0)))))

(defun responsive-test--click (x y)
  "Click at X, Y of the picture of the page, which may be shrunk."
  (pcase-let ((`(,_ ,_ ,left) (responsive-test--shown)))
    (gecko-test-click (+ left x) y)))

(defun responsive-test--near (point x y)
  "Return whether POINT is within 3 pixels of X, Y."
  (and point (<= (abs (- (nth 0 point) x)) 3) (<= (abs (- (nth 1 point) y)) 3)))

(defun responsive-test--window ()
  "Return the size of the page's window."
  (with-current-buffer (gecko-test-buffer)
    (gecko--window-size)))

(gecko-test-run
 '(;; A device smaller than the window: the page is as large, and shows
   ;; so in the middle.
   ((gecko-responsive-size 400 300)
    (((gecko-test-page "size") . (400 300))
     ((gecko-test-page "narrow") . t)
     ((gecko-test-local 'gecko-responsive-mode) . t)
     ((car (responsive-test--shown)) . 400)
     ((= (nth 2 (responsive-test--shown))
         (/ (- (car (responsive-test--window)) 400) 2))
      . t)))
   ;; A larger one shows shrunk, and a click lands where it is on the
   ;; picture.
   ((gecko-responsive-size 2000 1500)
    (((gecko-test-page "size") . (2000 1500))
     ((let ((shown (responsive-test--shown)))
        (and (< (nth 0 shown) 2000)
             (<= (abs (- (* 1500 (nth 0 shown)) (* 2000 (nth 1 shown)))) 2000)))
      . t)))
   ((pcase-let ((`(,width ,height ,_) (responsive-test--shown)))
      (responsive-test--click (/ width 2) (/ height 4)))
    (((responsive-test--near (gecko-test-page "click") 1000 375) . t)))
   ;; The rest of the device.
   ((gecko-responsive-pixel-ratio 2)
    (((gecko-test-page "ratio") . 200)))
   ((gecko-responsive-touch 1)
    (((gecko-test-page "points") . 1)))
   ((progn (gecko-responsive-user-agent "Wombat/1.0")
           (gecko-reload))
    (((gecko-test-page "agent") . "Wombat/1.0")
     ((gecko-test-page "touch") . t)
     ((gecko-test-page "size") . (2000 1500))))
   ;; A device of Firefox's catalog, turned.
   ((gecko-responsive-device "iPhone 16 Pro Max")
    (((gecko-test-page "size") . (440 956))
     ((gecko-test-page "ratio") . 300)
     ((gecko-test-page "orientation") . ("portrait-primary" 0))
     ((gecko-test-local 'gecko-responsive--device) . "iPhone 16 Pro Max"))
    :within 15)
   ((gecko-responsive-rotate)
    (((gecko-test-page "size") . (956 440))
     ((gecko-test-page "orientation") . ("landscape-primary" 90))))
   ;; Off, the page is as large as its window again, and as Gecko is.
   ((progn (gecko-responsive-mode -1)
           (gecko-reload))
    (((equal (gecko-test-page "size") (let ((size (responsive-test--window)))
                                         (list (car size) (cdr size))))
      . t)
     ((gecko-test-page "ratio") . 100)
     ((gecko-test-page "points") . 0)
     ((string-match-p "iPhone" (gecko-test-page "agent")) . nil)
     ((nth 2 (responsive-test--shown)) . 0)))))

;;; responsive-test.el ends here
