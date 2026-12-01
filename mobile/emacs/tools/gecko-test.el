;;; gecko-test.el --- what the tests of gecko.el share  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test is a file NAME-test.el beside this one that ends in a call of
;; `gecko-test-run' with its steps, for an Emacs that runs `gecko-demo' on
;; the test's page in a compositor of its own.  The script `test' here
;; starts all that:
;;
;;     tools/test            every test
;;     tools/test input code those two
;;
;; A step is (DOES EXPECTS [:within SECONDS] [:settle SECONDS]): DOES is a
;; form to evaluate, and EXPECTS an alist of forms and the values they come
;; to have.  The step is over once every form has its value and has kept it
;; for the time to settle, so that a step that expects something to stay as
;; it was means it; it has failed when that did not come about within the
;; time given.  Both run from timers, in the buffer of the selected window.
;;
;; The pages say how they are in their titles, as JSON, which
;; `gecko-test-page' reads.  The pointer and the keyboard are the
;; compositor's, moved with wlrctl, and what the screen shows is read with
;; grim.
;;
;; What a test leaves is in the directory `gecko-test-directory': results,
;; a line for each expectation, messages, what Emacs said, a picture
;; fail-N.png of the frame at each step that failed, and what check.py
;; keeps, which is Gecko's output with the consoles of the pages in
;; gecko.log.  Emacs leaves with status 1 if an expectation failed.

;;; Code:

(require 'cl-lib)
(require 'gecko)

(defvar gecko-test-directory (getenv "GECKO_TEST_OUT")
  "The directory the test's files go to.")
(defvar gecko-test-settle 0.2
  "Seconds what a step expects has to stay so.")
(defvar gecko-test-patience 5
  "Seconds a step has for what it expects to come about.")

(defvar gecko-test--steps nil "The steps left.")
(defvar gecko-test--results nil "A line for each expectation, latest first.")
(defvar gecko-test--failed 0 "How many expectations failed.")
(defvar gecko-test--step 0 "The number of the step at hand.")
(defvar gecko-test--running nil "Whether the steps have begun.")

;;;; What the steps use

(defun gecko-test-file (name)
  "Return the file NAME among the test's."
  (expand-file-name name gecko-test-directory))

(defun gecko-test-buffer (&optional number)
  "Return the page opened as the NUMBERth, the first by default."
  (gethash (format "s%d" (or number 1)) gecko--pages))

(defun gecko-test-local (variable &optional page)
  "Return the value VARIABLE has in PAGE, the first page by default."
  (buffer-local-value variable (or page (gecko-test-buffer))))

(defun gecko-test-page (name &optional page)
  "Return the state NAME that PAGE, the first by default, shows in its title.
Arrays are lists, and false is `:false'."
  (gethash name (json-parse-string
                 (buffer-local-value 'gecko--title (or page (gecko-test-buffer)))
                 :array-type 'list)))

(defun gecko-test-wlrctl (&rest arguments)
  "Run wlrctl with ARGUMENTS, strings or what prints as them."
  (apply #'call-process "wlrctl" nil nil nil
         (mapcar (lambda (argument) (format "%s" argument)) arguments)))

(defun gecko-test-origin (&optional page)
  "Return (LEFT TOP) of the window that shows PAGE live, in its frame.
PAGE is the first page by default; the frame need not be the selected
one, which a menu or a tooltip may be."
  (seq-take (window-body-pixel-edges
             (with-current-buffer (or page (gecko-test-buffer))
               (gecko--window)))
            2))

(defun gecko-test-move (x y &optional page)
  "Put the pointer at X, Y of PAGE, the first page by default.
The Emacs frame is taken to be in the corner of the output."
  (pcase-let ((`(,left ,top) (gecko-test-origin page)))
    (gecko-test-wlrctl 'pointer 'move -10000 -10000)
    (gecko-test-wlrctl 'pointer 'move (+ left x) (+ top y))))

(defun gecko-test-click (x y &optional button page)
  "Click BUTTON, the left one by default, at X, Y of PAGE."
  (gecko-test-move x y page)
  (gecko-test-wlrctl 'pointer 'click (or button 'left)))

(defun gecko-test-feed (&rest events)
  "Give Emacs EVENTS as a keyboard would."
  (setq unread-command-events (append unread-command-events events)))

(defun gecko-test-feed-string (keys)
  "Give Emacs the events of KEYS, a string or vector of keys."
  (apply #'gecko-test-feed (listify-key-sequence keys)))

(defun gecko-test-screenshot (name)
  "Take a picture of the compositor's focused window into NAME.png."
  (call-process "niri" nil nil nil "msg" "action" "screenshot-window"
                "--path" (gecko-test-file (concat name ".png"))))

(defun gecko-test-pixel (x y)
  "Return the colour the screen shows at X, Y, as (RED GREEN BLUE) of 255.
The Emacs frame is taken to be in the corner of the output."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((coding-system-for-read 'binary))
      (call-process "grim" nil t nil "-g" (format "%d,%d 1x1" x y)
                    "-t" "ppm" "-"))
    ;; The picture's one pixel ends it.
    (append (buffer-substring (- (point-max) 3) (point-max)) nil)))

(defun gecko-test-page-pixel (x y &optional page)
  "Return the colour the screen shows at X, Y of PAGE, the first by default."
  (pcase-let ((`(,left ,top) (gecko-test-origin page)))
    (gecko-test-pixel (+ left x) (+ top y))))

;;;; The steps

(defun gecko-test--eval (form)
  "Return the value of FORM, or the error it signals."
  (with-current-buffer (window-buffer)
    (condition-case error (eval form t) (error error))))

(defun gecko-test--record (form actual &optional expected)
  "Note that FORM came to ACTUAL; with EXPECTED, that it should not have."
  (push (if expected
            (format "FAIL %S => %S, expected %S" form actual (car expected))
          (format "ok   %S => %S" form actual))
        gecko-test--results)
  (when expected
    (cl-incf gecko-test--failed)))

(defun gecko-test--write (&rest lines)
  "Write the results so far, and LINES after them."
  (write-region (mapconcat (lambda (line) (concat line "\n"))
                           (append (reverse gecko-test--results) lines))
                nil (gecko-test-file "results") nil 'quiet))

(defun gecko-test--next ()
  "Do the next step, or end the test."
  (if (null gecko-test--steps)
      (gecko-test--end)
    (pcase-let ((`(,does ,expects . ,options) (pop gecko-test--steps))
                (failed gecko-test--failed))
      (cl-incf gecko-test--step)
      (with-current-buffer (window-buffer)
        (condition-case error
            (eval does t)
          (error (gecko-test--record does error '(done)))))
      (gecko-test--await expects
                         (+ (float-time)
                            (or (plist-get options :within)
                                gecko-test-patience))
                         (or (plist-get options :settle) gecko-test-settle)
                         nil failed))))

(defun gecko-test--await (expects deadline settle since failed)
  "Go on once EXPECTS has held for SETTLE seconds, or at DEADLINE.
SINCE is the time from which it has held, if it does, and FAILED the
count of failures before the step."
  (let* ((values (mapcar (lambda (expect) (gecko-test--eval (car expect)))
                         expects))
         (holds (cl-every (lambda (expect value) (equal value (cdr expect)))
                          expects values))
         (now (float-time)))
    (if (not (if holds
                 (and since (>= (- now since) settle))
               (>= now deadline)))
        (run-with-timer 0.05 nil #'gecko-test--await expects deadline settle
                        (and holds (or since now)) failed)
      (cl-mapc (lambda (expect value)
                 (if (equal value (cdr expect))
                     (gecko-test--record (car expect) value)
                   (gecko-test--record (car expect) value
                                       (list (cdr expect)))))
               expects values)
      (when (> gecko-test--failed failed)
        (gecko-test-screenshot (format "fail-%d" gecko-test--step)))
      (gecko-test--write)
      (gecko-test--next))))

(defun gecko-test--end ()
  "Write what the test leaves, and leave Emacs."
  (gecko-test--write (format "done: %d ok, %d failed"
                             (- (length gecko-test--results)
                                gecko-test--failed)
                             gecko-test--failed))
  (with-current-buffer (messages-buffer)
    (write-region nil nil (gecko-test-file "messages") nil 'quiet))
  ;; What Gecko still has to say.
  (accept-process-output nil 0.2)
  (kill-emacs (min gecko-test--failed 1)))

(defun gecko-test-run (steps)
  "Run STEPS once the first page has loaded, then leave Emacs."
  (setq gecko-test--steps steps)
  (gecko-test--write)
  (gecko--on "GeckoView:PageStop" #'gecko-test--loaded))

(defun gecko-test--loaded (&rest _)
  "Begin the steps, if this is the first page having loaded.
The about:blank that GeckoView says every session loads first is not it:
the test's page may still be on its way."
  (when (and (zerop gecko-test--step) (not gecko-test--running)
             (eq (current-buffer) (gecko-test-buffer))
             (not (equal gecko--url "about:blank")))
    (setq gecko-test--running t)
    ;; Its script has yet to say how the page is.
    (run-with-timer 0.2 nil #'gecko-test--next)))

(provide 'gecko-test)

;;; gecko-test.el ends here
