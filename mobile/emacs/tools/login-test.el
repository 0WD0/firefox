;;; login-test.el --- save and fill logins of login-test.html  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-host-demo' on login-test.html,
;; served over HTTP as Gecko keeps no logins for files.  Like
;; input-test.el it clicks and types with wlrctl in a compositor of its
;; own, a step at a time, answers
;; the questions with keys, and writes what the page's fields held after each step to
;; the file `login-test-out'.
;;
;;     python3 -m http.server -d .../tools 8765 &
;;     HOST_LOAD_PATH=EVIL frames/check.py OUT emacs EMACS \
;;       http://localhost:8765/login-test.html 60 \
;;       '(progn (setq login-test-out "OUT/login") (load ".../login-test.el"))'

;;; Code:

(defvar login-test-out nil "The file the results go to.")
(defvar login-test--asked nil "The prompts Gecko sent since the last step.")
(defvar login-test--answer nil "The key that answers the next question.")
(defvar login-test--results nil)

(setopt gecko-host-field-in-page nil)

(advice-add 'gecko-host--prompt :before
            (lambda (data _callback)
              (push (list (gethash "type" data) (gethash "username" data)
                          (gethash "change" data)
                          (length (gethash "options" data)))
                    login-test--asked)))
(advice-add 'gecko-host--question :before
            (lambda (&rest _)
              (setq unread-command-events (list login-test--answer))))

(defun login-test--buffer () (gethash "s1" gecko-host--pages))

(defun login-test--wlrctl (&rest arguments)
  (apply #'call-process "wlrctl" nil nil nil
         (mapcar (lambda (argument) (format "%s" argument)) arguments)))

(defun login-test--click (y)
  "Click the page's field or button at Y."
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges
                (get-buffer-window (login-test--buffer)))))
    (login-test--wlrctl 'pointer 'move -10000 -10000)
    (login-test--wlrctl 'pointer 'move (+ left 100) (+ top y))
    (login-test--wlrctl 'pointer 'click)))

(defun login-test--fill (y text)
  "Return steps that replace what the field at Y holds with TEXT."
  `((nil . ,(lambda () (login-test--click y)))
    (nil . ,(lambda () (login-test--wlrctl 'keyboard 'type "a" 'modifiers "CTRL")))
    (nil . ,(lambda () (login-test--wlrctl 'keyboard 'type text)))))

(defun login-test--submit (name user password answer)
  "Return steps that sign in as USER with PASSWORD, the last one called NAME.
ANSWER is the key for the question that follows."
  `(,@(and user (login-test--fill 35 user))
    ,@(login-test--fill 85 password)
    (nil . ,(lambda ()
              (setq login-test--answer answer)
              (login-test--click 135)))
    (,name . ignore)))

(defun login-test--choose (name user)
  "Return steps that fill in the saved login of USER, the last one called NAME."
  `((nil . ,(lambda () (login-test--click 35)))
    (,(concat name ", offered") . ignore)
    ;; As the user runs it, by name: the page has lost the keyboard to the
    ;; minibuffer for a while by then.
    (nil . ,(lambda ()
              (setq unread-command-events (listify-key-sequence (kbd "M-x")))))
    (,name . ,(lambda ()
                (setq unread-command-events
                      (listify-key-sequence
                       (kbd (format "gecko-host-fill-login RET %s RET"
                                    user))))))))

(defvar login-test--steps
  `(,@(login-test--submit "alice signs in" "alice" "secret1" ?y)
    ("alice is filled in" . ignore)
    ,@(login-test--submit "bob signs in" "bob" "secret22" ?y)
    ,@(login-test--choose "fill in bob" "bob")
    ,@(login-test--submit "bob has a new password" nil "secret333" ?y)
    ,@(login-test--choose "fill in bob again" "bob")
    ,@(login-test--submit "carol signs in, never" "carol" "secret4444" ?v)
    ,@(login-test--submit "dave signs in" "dave" "secret55555" ?y)))

(defun login-test--step ()
  (pcase-let ((`(,name . ,function) (pop login-test--steps)))
    (condition-case error
        (funcall function)
      (error (push (list 'error error) login-test--asked)))
    (run-with-timer
     0.8 nil
     (lambda ()
       (when name
         (push (list name (reverse login-test--asked)
                     (buffer-name (login-test--buffer)))
               login-test--results)
         (setq login-test--asked nil)
         (with-temp-file login-test-out
           (dolist (result (reverse login-test--results))
             (prin1 result (current-buffer))
             (insert "\n"))))
       (when login-test--steps (login-test--step))))))

(run-with-timer 1 nil #'login-test--step)

;;; login-test.el ends here
