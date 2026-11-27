;;; gecko-logins.el --- Saved logins  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Gecko keeps the logins of pages and asks, in the minibuffer, whether to
;; save one a form sent.  `gecko-fill-login' fills one in for the form of
;; the field used last; the echo area tells when a field has some.

;;; Code:

(require 'gecko)
(require 'gecko-prompts)

(defun gecko--login-names (logins)
  "Name each of LOGINS, a sequence of Gecko's login entries, apart."
  (let ((names (seq-map (lambda (login)
                          (let ((name (gethash "username" login)))
                            (if (member name '(nil "")) "(no username)" name)))
                        logins)))
    (seq-mapn (lambda (name login)
                (if (= (seq-count (lambda (other) (equal other name)) names) 1)
                    name
                  (format "%s (%s)" name (gethash "origin" login))))
              names logins)))

(defun gecko-fill-login ()
  "Fill in one of the saved logins for the form of the field used last."
  (interactive)
  (with-current-buffer (or gecko--page (current-buffer))
    (let* ((logins (or (append (gecko--query "logins") nil)
                       (user-error "No saved login goes with this page")))
           (names (gecko--login-names logins))
           (name (if (cdr names)
                     (completing-read "Login: " names nil t)
                   (car names))))
      (gecko--page
       "fillLogin"
       `((guid . ,(gethash "guid" (nth (seq-position names name) logins))))))))

(defun gecko--login-offer (data callback)
  "Tell that Gecko offers the logins in DATA for the page's field.
Gecko takes its offer back as soon as the field loses the keyboard, to
the minibuffer say, so CALLBACK gets none of them; the command asks for
the logins itself."
  ;; Not the passwords Gecko makes up, nor Relay's addresses.
  (let ((options (seq-filter (lambda (option)
                               (zerop (logand (gethash "hint" option) 17)))
                             (gethash "options" data))))
    (gecko--answer callback :null)
    (when options
      (message (substitute-command-keys
                "%d saved login%s for this field; \\[gecko-fill-login] fills one in")
               (length options) (if (cdr options) "s" "")))))

(defun gecko--login-ask (data callback)
  "Ask what Gecko's login manager asks in DATA, in turn, for CALLBACK."
  (gecko--later (gethash "id" data) (lambda () (gecko--login-question data))
                callback))

(setf (alist-get "Autocomplete:Select:Login" gecko--prompts nil nil #'equal)
      #'gecko--login-offer
      (alist-get "Emacs:Login:Save" gecko--prompts nil nil #'equal)
      #'gecko--login-ask
      (alist-get "Emacs:Login:Choose" gecko--prompts nil nil #'equal)
      #'gecko--login-ask)

(defun gecko--login-question (data)
  "Ask what Gecko's login manager asks in the prompt DATA; return the answer."
  (let ((origin (gethash "origin" data)))
    (if (equal (gethash "type" data) "Emacs:Login:Choose")
        (let ((names (gecko--login-names
                      (seq-map (lambda (name)
                                 (let ((login (make-hash-table :test 'equal)))
                                   (puthash "username" name login)
                                   login))
                               (gethash "usernames" data)))))
          `((index . ,(seq-position
                       names
                       (completing-read
                        (format "Change whose password for %s: " origin)
                        names nil t)))))
      (let ((name (gethash "username" data)))
        (pcase (car (read-multiple-choice
                     (format (if (eq (gethash "change" data) t)
                                 "Update the password of %s for %s?"
                               "Save the password of %s for %s?")
                             (if (equal name "") "no username" name)
                             origin)
                     '((?y "yes") (?n "not now")
                       (?v "never" "Never ask for this site"))))
          (?y '((save . t)))
          (?v '((never . t))))))))

(provide 'gecko-logins)
;;; gecko-logins.el ends here
