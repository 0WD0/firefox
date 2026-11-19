;;; input-test.el --- drive input-test.html through host.el  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-host-demo' on input-test.html.
;; It feeds Emacs the events a user's mouse and keyboard would produce,
;; one step every half second, and writes what the page and Emacs made of
;; each step to the file `input-test-out'.
;;
;;     frames/check.py OUT emacs EMACS file://.../input-test.html 30 \
;;       '(progn (setq input-test-out "OUT/input") (load ".../input-test.el"))'

;;; Code:

(defvar input-test-out nil "The file the results go to.")
(defvar input-test--ran nil "Emacs commands the test's keys ran, latest first.")
(defvar input-test--results nil)

(global-set-key [f9] (lambda () (interactive) (push 'f9 input-test--ran)))
(global-set-key [f8 ?a] (lambda () (interactive) (push 'f8-a input-test--ran)))

(defun input-test--feed (&rest events)
  (setq unread-command-events (append unread-command-events events)))

(defun input-test--at (x y)
  (posn-at-x-y x y (get-buffer-window gecko-host--buffer)))

(defun input-test--click (x y &rest count)
  (let ((position (input-test--at x y)))
    (input-test--feed
     (list (event-convert-list `(,@count down mouse-1)) position)
     (list (event-convert-list `(,@count mouse-1)) position))))

(defun input-test--page (name)
  "Return the page's state NAME, which it shows in its title."
  (let ((title (buffer-name gecko-host--buffer)))
    (gethash name (json-parse-string
                   (substring title (length "*gecko: ") -1)))))

(defconst input-test-steps
  ;; (DOES EXPECTS): forms to evaluate, and an alist of forms and the
  ;; values they should have half a second later.
  '(((input-test--click 100 40)
     (((input-test--page "clicks") . 1)))
    ((progn (input-test--click 100 40) (input-test--click 100 40 'double))
     (((input-test--page "clicks") . 3) ((input-test--page "doubles") . 1)))
    ((progn (input-test--click 100 95) (input-test--feed ?h ?i ?A ?!))
     (((input-test--page "text") . "hiA!")))
    ;; A key the page consumes.
    ((input-test--feed ?j)
     (((input-test--page "taken") . "j") ((input-test--page "text") . "hiA!")))
    ;; A key the page leaves alone runs its Emacs binding.
    ((input-test--feed 'f9)
     ((input-test--ran . (f9))))
    ;; So does a key sequence, whose second key must not reach the field.
    ((input-test--feed 'f8 ?a)
     ((input-test--ran . (f8-a f9)) ((input-test--page "text") . "hiA!")))
    ((input-test--feed 'backspace)
     (((input-test--page "text") . "hiA")))
    ;; Control-A selects the field's text.
    ((input-test--feed ?\C-a ?x)
     (((input-test--page "text") . "x")))
    ((input-test--feed ?中)
     (((input-test--page "text") . "x中")))
    ((input-test--feed (list 'mouse-movement (input-test--at 40 140)))
     (((get-text-property 1 'pointer gecko-host--buffer) . hand)))
    ((input-test--feed (list 'mouse-movement (input-test--at 100 40)))
     (((get-text-property 1 'pointer gecko-host--buffer) . arrow)))
    ;; One notch of a wheel, then a touchpad's hundred pixels.
    ((input-test--feed (list 'wheel-down (input-test--at 300 300) 1 1 '(0 . -15)))
     (((> (input-test--page "scroll") 20) . t)))
    ((progn (setq input-test--before (input-test--page "scroll"))
            (input-test--feed
             (list 'wheel-down (input-test--at 300 300) 1 nil '(0 . -100))))
     (((- (input-test--page "scroll") input-test--before) . 100)))))

(defvar input-test--before nil)

(defun input-test--step (steps expects)
  "Check EXPECTS of the step before, then do the first of STEPS."
  (pcase-dolist (`(,form . ,expected) expects)
    (let ((actual (condition-case error (eval form t) (error error))))
      (push (format "%s %S => %S%s" (if (equal actual expected) "ok  " "FAIL")
                    form actual
                    (if (equal actual expected) ""
                      (format ", expected %S" expected)))
            input-test--results)))
  (write-region (concat (string-join (reverse input-test--results) "\n") "\n")
                nil input-test-out)
  (when steps
    (eval (caar steps) t)
    (run-with-timer 0.5 nil #'input-test--step (cdr steps) (cadar steps))))

(input-test--step input-test-steps nil)

;;; input-test.el ends here
