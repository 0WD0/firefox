;;; login-test.el --- save and fill logins of login-test.html  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test login'.  It signs in on the page,
;; answers the questions with keys, and has saved logins filled in.  The
;; page comes from a server, as Gecko keeps no logins for files.

;;; Code:

(require 'gecko-test)

(defvar login-test--asked nil "The prompts Gecko sent since the last step.")
(defvar login-test--answer nil "The key that answers the next question.")

(setopt gecko-field-in-page nil)

(advice-add 'gecko--prompt :before
            (lambda (data _callback)
              (push (list (gethash "type" data) (gethash "username" data)
                          (gethash "change" data))
                    login-test--asked)))
(advice-add 'gecko--login-question :before
            (lambda (&rest _)
              (gecko-test-feed login-test--answer)))

(defun login-test--state ()
  "Return what the page's fields hold: the user, and how long the password is."
  (list (gecko-test-page "user") (gecko-test-page "pass")))

(defun login-test--fill (y)
  "Return the steps that put the keyboard in the field at Y, for new text."
  `(((gecko-test-click 100 ,y)
     (((gecko-test-local 'evil-state) . insert)))
    ((gecko-test-wlrctl 'keyboard 'type "a" 'modifiers "CTRL")
     ())))

(defun login-test--submit (user password answer loads asked)
  "Return the steps that sign in as USER with PASSWORD.
USER is nil to leave the one the page has.  ANSWER is the key for the
question that follows, about the prompts ASKED, and LOADS how often the
page has loaded by then."
  `(,@(and user
           `(,@(login-test--fill 35)
             ((gecko-test-wlrctl 'keyboard 'type ,user)
              (((gecko-test-page "user") . ,user)))))
    ,@(login-test--fill 85)
    ((gecko-test-wlrctl 'keyboard 'type ,password)
     (((gecko-test-page "pass") . ,(length password))))
    ((progn (setq login-test--answer ,answer
                  login-test--asked nil)
            (gecko-test-click 100 135))
     (((gecko-test-page "loads") . ,loads)
      (login-test--asked . ,asked)))))

(defun login-test--choose (user length)
  "Return the steps that fill in the saved login of USER.
Its password is LENGTH long.  The command is run by name, as the user
does: the page has lost the keyboard to the minibuffer for a while by
then."
  `(((gecko-test-click 100 35)
     (((gecko-test-local 'evil-state) . insert)))
    ((gecko-test-feed-string (kbd "M-x"))
     (((minibufferp (window-buffer)) . t)))
    ((gecko-test-feed-string
      (kbd ,(format "gecko-fill-login RET %s RET" user)))
     (((login-test--state) . (,user ,length))))))

(gecko-test-run
 `(,@(login-test--submit "alice" "secret1" ?y 1
                         '(("Emacs:Login:Save" "alice" :false)))
   ;; The one login the page has is filled in as it loads.
   (nil
    (((login-test--state) . ("alice" 7))))
   ,@(login-test--submit "bob" "secret22" ?y 2
                         '(("Emacs:Login:Save" "bob" :false)))
   ,@(login-test--choose "bob" 8)
   ;; A new password for a login there is a change of it.
   ,@(login-test--submit nil "secret333" ?y 3
                         '(("Emacs:Login:Save" "bob" t)))
   ,@(login-test--choose "bob" 9)
   ;; Never, for a site, and still for another user of it.
   ,@(login-test--submit "carol" "secret4444" ?v 4
                         '(("Emacs:Login:Save" "carol" :false)))
   ,@(login-test--submit "dave" "secret55555" ?y 5 nil)))

;;; login-test.el ends here
