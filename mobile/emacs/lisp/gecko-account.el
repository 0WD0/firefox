;;; gecko-account.el --- The Mozilla account Gecko syncs with  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; The user's Mozilla account and what it syncs are Gecko's, as on the
;; desktop; see EmacsAccount.sys.mjs.  Signing in is a page of the account
;; server: `gecko-sign-in', `gecko-sign-out', `gecko-manage-account',
;; `gecko-sync', and `gecko-account' to say how it stands.

;;; Code:

(require 'gecko)

(defvar gecko--account nil
  "The state of the account as Gecko last told it, a hash table, or nil.")

(defun gecko--account-text (state)
  "Return a line that says STATE, the account's."
  (let ((email (gethash "email" state))
        (last (gethash "lastSync" state)))
    (pcase (gethash "status" state)
      ("not_configured" "No account")
      ("not_verified" (format "%s: not confirmed yet" email))
      ("login_failed" (format "%s: has to sign in again" email))
      (_ (concat email ", " (gethash "device" state) ": "
                 (cond ((eq (gethash "syncing" state) t) "syncing")
                       (last (format-time-string "synced %F %R" (/ last 1000)))
                       (t "not synced yet"))
                 (format " (%s)"
                         (mapconcat #'identity (gethash "engines" state)
                                    " "))
                 (and-let* ((problem (gethash "problem" state)))
                   (format "; failed: %s" problem)))))))

(defun gecko--account-changed (state)
  "Take the account's STATE from Gecko, and say what is new about it."
  (let ((before (and gecko--account
                     (list (gethash "status" gecko--account)
                           (gethash "syncing" gecko--account)))))
    (setq gecko--account state)
    (unless (equal before (list (gethash "status" state)
                                (gethash "syncing" state)))
      (message "%s" (gecko--account-text state)))))

(gecko--on "Emacs:Account"
           (lambda (_event data _message) (gecko--account-changed data)))

(defun gecko--account-request (event what &optional done)
  "Ask Gecko for the account's EVENT, doing WHAT.
DONE gets the answer if it succeeds; otherwise say why WHAT failed."
  (gecko--request
   event nil
   (lambda (answer ok)
     (cond ((not ok) (message "%s failed: %s" what answer))
           (done (funcall done answer))))))

(defun gecko-account ()
  "Say which account Gecko is signed in to and when it last synced."
  (interactive)
  (gecko--account-request
   "Emacs:Account:State" "Asking for the account"
   (lambda (state)
     (setq gecko--account state)
     (message "%s" (gecko--account-text state)))))

(defun gecko-sign-in ()
  "Open the page that signs Gecko in to a Mozilla account.
Gecko keeps the account in its profile; signed in, only say so."
  (interactive)
  (gecko--account-request
   "Emacs:Account:State" "Asking for the account"
   (lambda (state)
     (setq gecko--account state)
     (if (equal (gethash "status" state) "signed_in")
         (message "%s" (gecko--account-text state))
       (gecko--account-request
        "Emacs:Account:SignIn" "Signing in"
        (lambda (answer) (gecko-browse (gethash "uri" answer))))))))

(defun gecko-manage-account ()
  "Open the account's settings at its server."
  (interactive)
  (gecko--account-request
   "Emacs:Account:Manage" "Opening the account"
   (lambda (answer) (gecko-browse (gethash "uri" answer)))))

(defun gecko-sync ()
  "Sync with the account now."
  (interactive)
  (gecko--account-request "Emacs:Account:Sync" "Syncing"))

(defun gecko-sign-out ()
  "Disconnect Gecko from its account; what was synced stays."
  (interactive)
  (when (yes-or-no-p "Sign out of the account? ")
    (gecko--account-request "Emacs:Account:SignOut" "Signing out")))

(provide 'gecko-account)
;;; gecko-account.el ends here
