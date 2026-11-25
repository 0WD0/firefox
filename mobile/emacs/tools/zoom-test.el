;;; zoom-test.el --- how large pages are  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test zoom'.  The page says how large
;; it is, the size of its text growing only with a zoom of the text, and
;; has a field of 200 by 20 pixels at the top; it
;; comes from a server that is another site as 127.0.0.1.

;;; Code:

(require 'gecko-test)

(defvar zoom-test--url nil "The address of the page.")

(defun zoom-test--is (&optional page)
  "Return how large PAGE says it is, and what its mode line says of it."
  (let ((page (or page (gecko-test-buffer))))
    (list (gecko-test-page "ratio" page) (gecko-test-page "text" page)
          (buffer-local-value 'gecko--zoom-label page))))

(defun zoom-test--field ()
  "Return how wide the copy of the field is, and how large its text is
for that of the page's frame, in percent to ten."
  (and (frame-live-p gecko--field-frame) (frame-visible-p gecko--field-frame)
       (list (frame-pixel-width gecko--field-frame)
             (* 10 (round (* 10 (plist-get
                                 (car (last (buffer-local-value
                                             'gecko--field-look
                                             (gecko--field-buffer))))
                                 :height))
                          (face-attribute 'default :height
                                          (frame-parent gecko--field-frame)))))))

(gecko-test-run
 '(;; A step of Firefox's.
   ((progn (setq zoom-test--url (gecko-test-local 'gecko--url))
           (gecko-zoom-in))
    (((zoom-test--is) . (110 100 " 110%"))))
   ;; Another page of the site has the zoom the site keeps, and the site's
   ;; pages follow it.
   ((gecko-browse (concat zoom-test--url "?another"))
    (((zoom-test--is (gecko-test-buffer 2)) . (110 100 " 110%"))))
   ((with-current-buffer (gecko-test-buffer 2) (gecko-zoom-out 2))
    (((zoom-test--is (gecko-test-buffer 2)) . (90 100 " 90%"))
     ((zoom-test--is) . (90 100 " 90%"))))
   ;; Another site keeps none, and back on this one the page has its.
   ((gecko-open (replace-regexp-in-string "localhost" "127.0.0.1"
                                          zoom-test--url))
    (((zoom-test--is (gecko-test-buffer 2)) . (100 100 nil))
     ((zoom-test--is) . (90 100 " 90%"))))
   ((gecko-open (concat zoom-test--url "?back"))
    (((zoom-test--is (gecko-test-buffer 2)) . (90 100 " 90%"))))
   ;; Back to the default, which the site keeps nothing of.
   ((gecko-zoom-reset)
    (((zoom-test--is (gecko-test-buffer 2)) . (100 100 nil))
     ((zoom-test--is) . (100 100 nil))))
   ((progn (kill-buffer (gecko-test-buffer 2))
           (gecko-browse (concat zoom-test--url "?third")))
    (((zoom-test--is (gecko-test-buffer 3)) . (100 100 nil))))
   ;; Emacs's commands to scale text zoom the page, those of
   ;; `text-scale-adjust' again.
   ((progn (kill-buffer (gecko-test-buffer 3))
           (gecko-test-feed-string (kbd "C-x C-= =")))
    (((zoom-test--is) . (120 100 " 120%"))))
   ((gecko-test-feed-string (kbd "C-x C-- C--"))
    (((zoom-test--is) . (100 100 nil))))
   ;; And a browser's keys.
   ((gecko-test-feed-string (kbd "C-= C-+"))
    (((zoom-test--is) . (120 100 " 120%"))))
   ((gecko-test-feed-string (kbd "C--"))
    (((zoom-test--is) . (110 100 " 110%"))))
   ((gecko-test-feed-string (kbd "C-0"))
    (((zoom-test--is) . (100 100 nil))))
   ;; The copy of the field, where the user types, grows with it, the
   ;; text in it too.
   ((gecko-test-click 60 20)
    (((zoom-test--field) . (200 100))))
   ((with-current-buffer (gecko-test-buffer) (gecko-zoom-set 1.5))
    (((zoom-test--field) . (300 150))))
   ;; Or only its text.
   ((with-current-buffer (gecko-test-buffer)
      (setq gecko-zoom-text-only t)
      (gecko-zoom-set 2.0))
    (((zoom-test--is) . (100 200 " 200%"))
     ((zoom-test--field) . (200 200))))))

;;; zoom-test.el ends here
