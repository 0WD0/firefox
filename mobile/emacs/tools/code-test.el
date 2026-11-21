;;; code-test.el --- fields whose text the page draws elsewhere  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-host-demo' on code-test.html, in
;; a compositor of its own, as check.py does.  It clicks the page's fields
;; with wlrctl and types, and writes what the page and Emacs made of each
;; step to the file `code-test-out'.
;;
;;     HOST_LOAD_PATH=EVIL frames/check.py OUT emacs EMACS \
;;       file://.../code-test.html 20 \
;;       '(progn (setq code-test-out "OUT/code") (load ".../code-test.el"))'

;;; Code:

(defvar code-test-out nil "The file the results go to.")
(defvar code-test--results nil)

(defun code-test--buffer ()
  (gethash "s1" gecko-host--pages))

(defun code-test--page (name)
  "Return the page's state NAME, which it shows in its title."
  (gethash name (json-parse-string
                 (substring (buffer-name (code-test--buffer))
                            (length "*gecko: ") -1))))

(defun code-test--click (x y)
  "Click at X, Y of the page; the Emacs frame is in the output's corner."
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges
                (get-buffer-window (code-test--buffer)))))
    (dolist (arguments `((move -10000 -10000) (move ,(+ left x) ,(+ top y))
                         (click)))
      (apply #'call-process "wlrctl" nil nil nil "pointer"
             (mapcar (lambda (argument) (format "%s" argument)) arguments)))))

(defun code-test--feed (&rest events)
  (setq unread-command-events (append unread-command-events events)))

(defun code-test--frame ()
  "Return whether the frame of the field's copy shows."
  (and (frame-live-p gecko-host--field-frame)
       (frame-visible-p gecko-host--field-frame)
       t))

(defconst code-test-steps
  ;; (DOES EXPECTS), as in input-test.el.
  '(;; The page draws the code in its boxes; nothing of Emacs's lies over
    ;; them, and the keys are the page's.
    ((code-test--click 40 40)
     (((code-test--page "focus") . "code") ((code-test--frame) . nil)
      ((buffer-local-value 'evil-state (code-test--buffer)) . insert)))
    ((code-test--feed ?1 ?2)
     (((code-test--page "code") . "12") ((code-test--frame) . nil)))
    ((code-test--click 100 115)
     (((code-test--page "focus") . "faint") ((code-test--frame) . nil)))
    ((code-test--feed ?3)
     (((code-test--page "faint") . "3")))
    ;; A field that shows its text has the copy in its place.
    ((code-test--click 100 175)
     (((code-test--page "focus") . "plain") ((code-test--frame) . t)))
    ((code-test--feed ?4)
     (((code-test--page "plain") . "4")))
    ((code-test--click 290 40)
     (((code-test--page "focus") . "code") ((code-test--frame) . nil)))
    ((code-test--feed ?5)
     (((code-test--page "code") . "125")))))

(defun code-test--step (steps expects)
  "Check EXPECTS of the step before, then do the first of STEPS."
  (pcase-dolist (`(,form . ,expected) expects)
    (let ((actual (condition-case error (eval form t) (error error))))
      (push (format "%s %S => %S%s" (if (equal actual expected) "ok  " "FAIL")
                    form actual
                    (if (equal actual expected) ""
                      (format ", expected %S" expected)))
            code-test--results)))
  (write-region (concat (string-join (reverse code-test--results) "\n") "\n")
                nil code-test-out)
  (when steps
    (eval (caar steps) t)
    (run-with-timer 0.5 nil #'code-test--step (cdr steps) (cadar steps))))

(code-test--step code-test-steps nil)

;;; code-test.el ends here
