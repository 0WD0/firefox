;;; code-test.el --- fields whose text the page draws elsewhere  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test code'.  It clicks the fields of
;; code-test.html and types.

;;; Code:

(require 'gecko-test)

(defun code-test--frame ()
  "Return whether the frame of the field's copy shows."
  (and (frame-live-p gecko--field-frame)
       (frame-visible-p gecko--field-frame)
       t))

(gecko-test-run
 '(;; The page draws the code in its boxes; nothing of Emacs's lies over
   ;; them, and the keys are the page's.
   ((gecko-test-click 40 40)
    (((gecko-test-page "focus") . "code") ((code-test--frame) . nil)
     ((gecko-test-local 'evil-state) . insert)))
   ((gecko-test-feed ?1 ?2)
    (((gecko-test-page "code") . "12") ((code-test--frame) . nil)))
   ((gecko-test-click 100 115)
    (((gecko-test-page "focus") . "faint") ((code-test--frame) . nil)))
   ((gecko-test-feed ?3)
    (((gecko-test-page "faint") . "3")))
   ;; A field that shows its text has the copy in its place.
   ((gecko-test-click 100 175)
    (((gecko-test-page "focus") . "plain") ((code-test--frame) . t)))
   ((gecko-test-feed ?4)
    (((gecko-test-page "plain") . "4")))
   ((gecko-test-click 290 40)
    (((gecko-test-page "focus") . "code") ((code-test--frame) . nil)))
   ((gecko-test-feed ?5)
    (((gecko-test-page "code") . "125")))))

;;; code-test.el ends here
