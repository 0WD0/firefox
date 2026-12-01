;;; touch-test.el --- touch input-test.html through gecko.el  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test touch'.  It touches
;; input-test.html in a nested weston whose touchscreen frames/touch.so
;; drives, as check.py has it with CHECK_COMPOSITOR=weston.

;;; Code:

(require 'gecko-test)

(defun touch-test--send (&rest commands)
  "Give the touchscreen COMMANDS, lines for frames/touch.c."
  (write-region (mapconcat (lambda (command) (concat command "\n")) commands)
                nil (getenv "TOUCH_FIFO") t 'quiet))

(defun touch-test--fingers (moves)
  "Put fingers on the page and move them as MOVES says.
MOVES is a list of steps 16 ms apart; each step lists for every finger
its X and Y on the page, nil once it is up.  The frame is taken to be in
the corner of the output, as kiosk mode puts it."
  (pcase-let ((`(,left ,top . ,_) (window-body-pixel-edges (with-current-buffer (gecko-test-buffer) (gecko--window))))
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
  '(;; A touch right after the page loaded may not reach it as one.
    (nil () :settle 1)
    ;; A tap on the button clicks it, with a touch.
    ((touch-test--tap 100 40)
     (((gecko-test-page "clicks") . 1) ((gecko-test-page "pointer") . "touch")))
    ;; A tap on the field puts the keyboard in the copy in its place.
    ((touch-test--tap 100 95)
     (((gecko-test-page "focus") . "field")
      ((eq (selected-frame) gecko--field-frame) . t)
      ((buffer-local-value 'evil-state (gecko--field-buffer)) . insert)))
    ((setq unread-command-events (list ?o ?k))
     (((gecko-test-page "text") . "ok")))
    ((gecko-leave-field)
     (((gecko-test-page "focus") . "")))
    ;; A finger pans the page, and two zoom it.
    ;; The finger is up before the next ones are down.
    ((touch-test--swipe 200 400 -300)
     (((> (gecko-test-page "scroll") 100) . t))
     :settle 0.6)
    ((touch-test--pinch 300 400 100 300)
     (((> (gecko-test-page "zoom") 1) . t)))))

(gecko-test-run touch-test-steps)

;;; touch-test.el ends here
