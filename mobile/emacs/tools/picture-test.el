;;; picture-test.el --- the video of picture-test.html in a page of its own  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-host-demo' on picture-test.html,
;; in a compositor of its own, as check.py does.  It writes what Emacs
;; made of each step to the file `picture-test-out', and pictures of the
;; frame beside it.
;;
;;     HOST_LOAD_PATH=EVIL frames/check.py OUT emacs EMACS \
;;       file://.../picture-test.html 30 \
;;       '(progn (setq picture-test-out "OUT/picture") (load ".../picture-test.el"))'

;;; Code:

(defvar picture-test-out nil "The file the results go to.")
(defvar picture-test--results nil)

(defun picture-test--buffer () (gethash "s1" gecko-host--pages))

(defun picture-test--video ()
  (buffer-local-value 'gecko-host--video (picture-test--buffer)))

(defun picture-test--state ()
  "Return the name of the page of the video, and whether a window shows it."
  (let ((video (picture-test--video)))
    (and (buffer-live-p video)
         (list (buffer-name video) (and (get-buffer-window video) t)))))

(defun picture-test--toggle (buffer)
  (with-current-buffer buffer (gecko-host-picture-in-picture)))

(defun picture-test--click (x y)
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges
                (get-buffer-window (picture-test--buffer)))))
    (dolist (arguments `((move -10000 -10000) (move ,(+ left x) ,(+ top y))
                         (click)))
      (apply #'call-process "wlrctl" nil nil nil "pointer"
             (mapcar (lambda (argument) (format "%s" argument)) arguments)))))

(defconst picture-test-steps
  ;; (DOES EXPECTS), as in input-test.el.
  '(((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . ("*gecko video: film*" t))))
    ((call-process "niri" nil nil nil "msg" "action" "screenshot-window"
                   "--path" (concat picture-test-out ".png"))
     ())
    ;; The command ends it from the page of the video's.
    ((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . nil)))
    ;; From the page of the video, it goes back to the page it is in.
    ((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . ("*gecko video: film*" t))))
    ((progn (select-window (get-buffer-window (picture-test--video)))
            (picture-test--toggle (picture-test--video)))
     (((picture-test--state) . nil)
      ((window-buffer) . (picture-test--buffer))))
    ;; The page of a video that leaves its page goes with it.
    ((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . ("*gecko video: film*" t))))
    ((picture-test--click 100 175)
     (((picture-test--state) . nil)))))

(defun picture-test--step (steps expects)
  "Check EXPECTS of the step before, then do the first of STEPS."
  (pcase-dolist (`(,form . ,expected) expects)
    (let ((actual (condition-case error (eval form t) (error error)))
          (expected (if (eq (car-safe expected) 'picture-test--buffer)
                        (picture-test--buffer)
                      expected)))
      (push (format "%s %S => %S%s" (if (equal actual expected) "ok  " "FAIL")
                    form actual
                    (if (equal actual expected) ""
                      (format ", expected %S" expected)))
            picture-test--results)))
  (write-region (concat (string-join (reverse picture-test--results) "\n") "\n")
                nil picture-test-out)
  (when steps
    (eval (caar steps) t)
    (run-with-timer 2 nil #'picture-test--step (cdr steps) (cadar steps))))

(picture-test--step picture-test-steps nil)

;;; picture-test.el ends here
