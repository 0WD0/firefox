;;; input-test.el --- drive input-test.html through host.el  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-host-demo' on input-test.html.
;; It moves and clicks the compositor's pointer with wlrctl, feeds Emacs
;; the events a keyboard would produce, one step every half second, and
;; writes what the page and Emacs made of each step to the file
;; `input-test-out'.  Run it in a compositor of its own, as check.py does:
;; the pointer it moves is that compositor's.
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

(defun input-test--pointer (&rest arguments)
  (apply #'call-process "wlrctl" nil nil nil "pointer"
         (mapcar (lambda (argument) (format "%s" argument)) arguments)))

(defun input-test--move (x y)
  "Put the pointer at X, Y of the page.
The Emacs frame is taken to be in the corner of the output."
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges
                (get-buffer-window gecko-host--buffer))))
    (input-test--pointer 'move -10000 -10000)
    (input-test--pointer 'move (+ left x) (+ top y))))

(defun input-test--click (x y)
  (input-test--move x y)
  (input-test--pointer 'click))

(defun input-test--page (name)
  "Return the page's state NAME, which it shows in its title."
  (let ((title (buffer-name gecko-host--buffer)))
    (gethash name (json-parse-string
                   (substring title (length "*gecko: ") -1)))))

(defconst input-test-steps
  ;; (DOES EXPECTS): forms to evaluate, and an alist of forms and the
  ;; values they should have half a second later.
  '(((progn (split-window-below)
            (select-window (next-window))
            (switch-to-buffer "*scratch*"))
     (((eq (window-buffer) gecko-host--buffer) . nil)))
    ;; A press in the view selects its window; the click is the page's.
    ((input-test--click 100 40)
     (((eq (window-buffer) gecko-host--buffer) . t)
      ((input-test--page "clicks") . 1)
      ((input-test--page "over") . "button")))
    ((progn (input-test--pointer 'click) (input-test--pointer 'click))
     (((input-test--page "clicks") . 3) ((input-test--page "doubles") . 1)))
    ;; The click travels through the compositor; give it its own step
    ;; before typing into the field it focuses.
    ((input-test--click 100 95)
     nil)
    ((input-test--feed ?h ?i ?A ?!)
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
    ((progn (input-test--move 300 200) (input-test--pointer 'scroll 100 0))
     (((input-test--page "scroll") . 100)))
    ((input-test--pointer 'scroll -100 0)
     (((input-test--page "scroll") . 0)))
    ;; Off the view, onto the mode line below it.
    ((input-test--move 100 (window-body-height
                            (get-buffer-window gecko-host--buffer) t))
     (((input-test--page "over") . "out")))
    ;; Left over the link, so that a screenshot shows the pointer's shape.
    ((input-test--move 40 140)
     (((input-test--page "over") . "link")))))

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
