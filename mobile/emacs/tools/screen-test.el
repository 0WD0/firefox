;;; screen-test.el --- a page in fullscreen fills its window  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-demo' on screen-test.html, in
;; a compositor of its own, as check.py does.  It clicks the page's button
;; with wlrctl and writes what the page and Emacs made of each step to the
;; file `screen-test-out'.
;;
;;     HOST_LOAD_PATH=EVIL frames/check.py OUT emacs EMACS \
;;       file://.../screen-test.html 20 \
;;       '(progn (setq screen-test-out "OUT/screen") (load ".../screen-test.el"))'

;;; Code:

(defvar screen-test-out nil "The file the results go to.")
(defvar screen-test--results nil)

(defun screen-test--buffer ()
  (gethash "s1" gecko--pages))

(defun screen-test--page (name)
  "Return the page's state NAME, which it shows in its title."
  (let ((value (gethash name (json-parse-string
                              (substring (buffer-name (screen-test--buffer))
                                         (length "*gecko: ") -1)))))
    (if (vectorp value) (append value nil) value)))

(defun screen-test--window ()
  "Return the size of the page's window, as the page counts it."
  (let ((window (get-buffer-window (screen-test--buffer))))
    (list (window-body-width window t) (window-body-height window t))))

(defun screen-test--click (x y)
  "Click at X, Y of the page; the Emacs frame is in the output's corner."
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges
                (get-buffer-window (screen-test--buffer)))))
    (dolist (arguments `((move -10000 -10000) (move ,(+ left x) ,(+ top y))
                         (click)))
      (apply #'call-process "wlrctl" nil nil nil "pointer"
             (mapcar (lambda (argument) (format "%s" argument)) arguments)))))

(defconst screen-test-steps
  ;; (DOES EXPECTS), as in input-test.el.
  '((nil
     (((screen-test--page "full") . :false)
      ((screen-test--page "box") . (0 0 400 225))
      ((equal (screen-test--page "view") (screen-test--window)) . t)))
    ;; What is fullscreen fills the page's window, whatever the screen is.
    ((screen-test--click 40 30)
     (((screen-test--page "full") . t)
      ((equal (screen-test--page "view") (screen-test--window)) . t)
      ((equal (screen-test--page "box")
              (append '(0 0) (screen-test--window)))
       . t)
      ((buffer-local-value 'evil-state (screen-test--buffer)) . insert)))
    ((screen-test--click 40 30)
     (((screen-test--page "full") . :false)
      ((screen-test--page "box") . (0 0 400 225))))
    ;; So it does while other pages are open: Gecko lets only the page of
    ;; its active window, which is the one with the keyboard.
    ((gecko-browse "about:blank") ())
    ((switch-to-buffer (screen-test--buffer)) ())
    ((screen-test--click 40 30)
     (((screen-test--page "full") . t)))))

(defun screen-test--step (steps expects)
  "Check EXPECTS of the step before, then do the first of STEPS."
  (pcase-dolist (`(,form . ,expected) expects)
    (let ((actual (condition-case error (eval form t) (error error))))
      (push (format "%s %S => %S%s" (if (equal actual expected) "ok  " "FAIL")
                    form actual
                    (if (equal actual expected) ""
                      (format ", expected %S" expected)))
            screen-test--results)))
  (write-region (concat (string-join (reverse screen-test--results) "\n") "\n")
                nil screen-test-out)
  (when steps
    (eval (caar steps) t)
    (run-with-timer 1 nil #'screen-test--step (cdr steps) (cadar steps))))

(screen-test--step screen-test-steps nil)

;;; screen-test.el ends here
