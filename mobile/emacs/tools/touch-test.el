;;; touch-test.el --- touch input-test.html through gecko-host.el  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-host-demo' on input-test.html in
;; a nested weston whose touchscreen frames/touch.so drives, as check.py
;; does with CHECK_COMPOSITOR=weston.  It touches the page, one step every
;; half second, and writes what the page and Emacs made of each step to the
;; file `input-test-out'.
;;
;;     CHECK_COMPOSITOR=weston HOST_LOAD_PATH=EVIL frames/check.py OUT \
;;       emacs EMACS file://.../input-test.html 70 \
;;       '(progn (setq input-test-out "OUT/touch") (load ".../touch-test.el"))'

;;; Code:

(defvar input-test-out nil "The file the results go to.")
(defvar touch-test--results nil)

(defun touch-test--page (name)
  "Return the page's state NAME, which it shows in its title."
  (let ((title (buffer-name (gethash "s1" gecko-host--pages))))
    (gethash name (json-parse-string
                   (substring title (length "*gecko: ") -1)))))

(defun touch-test--send (&rest commands)
  "Give the touchscreen COMMANDS, lines for frames/touch.c."
  (write-region (mapconcat (lambda (command) (concat command "\n")) commands)
                nil (getenv "TOUCH_FIFO") t 'quiet))

(defun touch-test--fingers (moves)
  "Put fingers on the page and move them as MOVES says.
MOVES is a list of steps 16 ms apart; each step lists for every finger
its X and Y on the page, nil once it is up.  The frame is taken to be in
the corner of the output, as kiosk mode puts it."
  (pcase-let ((`(,left ,top . ,_) (window-body-pixel-edges (with-current-buffer (gethash "s1" gecko-host--pages) (gecko-host--window))))
              (down nil))
    (cl-loop
     for step in moves for delay from 0 by 0.016
     do (let ((step step) (delay delay))
          (run-with-timer
           delay nil
           (lambda ()
             (apply
              #'touch-test--send
              (append
               (delq nil
                     (cl-loop
                      for at in step for id from 0
                      collect (cond ((and at (memq id down))
                                     (format "motion %d %d %d" id
                                             (+ left (car at)) (+ top (cadr at))))
                                    (at (push id down)
                                        (format "down %d %d %d" id
                                                (+ left (car at)) (+ top (cadr at))))
                                    ((memq id down) (setq down (delq id down))
                                     (format "up %d" id)))))
               '("frame")))))))))

(defun touch-test--tap (x y)
  (touch-test--fingers `(((,x ,y)) (nil))))

(defun touch-test--swipe (x y dy)
  "Swipe one finger from X, Y by DY."
  (touch-test--fingers
   (append (cl-loop for i to 20 collect `((,x ,(+ y (/ (* i dy) 20)))))
           '((nil)))))

(defun touch-test--pinch (x y from to)
  "Spread two fingers about X, Y from FROM to TO apart."
  (touch-test--fingers
   (append (cl-loop for i to 20
                    for half = (/ (+ from (/ (* i (- to from)) 20)) 2)
                    collect `((,(- x half) ,y) (,(+ x half) ,y)))
           '((nil nil)))))

(defvar touch-test-steps
  '(;; A tap on the button clicks it, with a touch.
    ((touch-test--tap 100 40)
     (((touch-test--page "clicks") . 1) ((touch-test--page "pointer") . "touch")))
    ;; A tap on the field puts the keyboard in the copy in its place.
    ((touch-test--tap 100 95)
     (((touch-test--page "focus") . "field")
      ((eq (selected-frame) gecko-host--field-frame) . t)
      ((buffer-local-value 'evil-state (gecko-host--field-buffer)) . insert)))
    ((setq unread-command-events (list ?o ?k))
     (((touch-test--page "text") . "ok")))
    ((gecko-host-leave-field)
     (((touch-test--page "focus") . "")))
    ;; A finger pans the page, and two zoom it.
    ((touch-test--swipe 200 400 -300)
     (((> (touch-test--page "scroll") 100) . t)))
    ((touch-test--pinch 300 400 100 300)
     (((> (touch-test--page "zoom") 1) . t)))))

(defun touch-test--step (steps expects)
  "Check EXPECTS of the step before, then do the first of STEPS."
  (pcase-dolist (`(,form . ,expected) expects)
    (let ((actual (condition-case error (eval form t) (error error))))
      (push (format "%s %S => %S%s" (if (equal actual expected) "ok  " "FAIL")
                    form actual
                    (if (equal actual expected) ""
                      (format ", expected %S" expected)))
            touch-test--results)))
  (write-region (concat (string-join (reverse touch-test--results) "\n") "\n")
                nil input-test-out)
  (if (not steps)
      (with-current-buffer "*Messages*"
        (write-region nil nil (concat input-test-out "-Messages")))
    (eval (caar steps) t)
    (run-with-timer 1 nil #'touch-test--step (cdr steps) (cadar steps))))

(touch-test--step touch-test-steps nil)

;;; touch-test.el ends here
