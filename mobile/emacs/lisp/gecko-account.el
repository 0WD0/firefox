;;; gecko-account.el --- The Mozilla account Gecko syncs with  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; The user's Mozilla account and what it syncs are Gecko's, as on the
;; desktop; see EmacsAccount.sys.mjs.  Signing in is a page of the account
;; server: `gecko-sign-in', `gecko-sign-out', `gecko-manage-account',
;; `gecko-sync', and `gecko-account' to say how it stands.
;; `gecko-send-tab-to-device' sends a page to another device on the
;; account.  Tabs those devices send here open in the background.

;;; Code:

(require 'gecko)

(declare-function gecko-app "gecko-app" ())
(declare-function gecko-app-current "gecko-app" ())
(declare-function gecko-app-ask "gecko-app" (key event data success failure))
(declare-function gecko-app-effect "gecko-app" (key function &rest args))
(declare-function gecko-share--notice "gecko-share" (format-string &rest args))
(declare-function appkit-app-send "appkit-app" (app message))
(declare-function appkit-app-post "appkit-app" (app message))
(declare-function appkit-next "appkit-command" (&rest args))
(declare-function appkit-next-reject "appkit-command" (reason))
(declare-function appkit-command-start-effect "appkit-command" (effect))
(declare-function appkit-command-cancel-effect "appkit-command" (key))
(defvar appkit-render-none)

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

(defconst gecko-account--requests
  '((show "State" "Asking for the account")
    (sign-in "State" "Checking the account")
    (connect "SignIn" "Signing in")
    (manage "Manage" "Opening the account")
    (sync "Sync" "Syncing")
    (sign-out "SignOut" "Signing out"))
  "Account commands, their Gecko request suffixes and their failure contexts.")

(defun gecko-account--follow-up (action answer)
  "Return the next step for ACTION after Gecko's ANSWER.
`connect' requests the sign-in URL.  A list is a UI call."
  (pcase action
    ((or 'show 'sign-in)
     (if (and (eq action 'sign-in)
              (not (equal (gethash "status" answer) "signed_in")))
         'connect
       (list #'message "%s" (gecko--account-text answer))))
    ((or 'connect 'manage) (list #'gecko-browse (gethash "uri" answer)))))

(defun gecko-account--ask (action state)
  "Return the App command that requests ACTION while STATE is current."
  (pcase-let ((`(,suffix ,what) (alist-get action gecko-account--requests)))
    (appkit-command-start-effect
     (gecko-app-ask
      (list 'account action) (concat "Emacs:Account:" suffix) nil
      (lambda (answer) (list 'account 'answer action state answer))
      (lambda (reason) (list 'account 'failed action what reason))))))

(defun gecko-account--switched-p (old new)
  "Whether account work started under OLD no longer belongs to NEW."
  (and old new
       (or (not (equal (gethash "email" old) (gethash "email" new)))
           (not (equal (gethash "uid" old) (gethash "uid" new)))
           (and (equal (gethash "status" old) "signed_in")
                (not (equal (gethash "status" new) "signed_in"))))))

(defun gecko-account--notice-fields (state)
  "Return the fields of STATE whose changes should be announced."
  (when state
    (mapcar (lambda (key) (gethash key state))
            '("status" "email" "uid" "syncing" "problem"))))

(cl-defun gecko-account--update (model message)
  "Reduce the account's MESSAGE against Gecko's App MODEL."
  (let ((previous (plist-get model :account)) state commands)
    (pcase message
      (`(account changed ,incoming)
       (setq state incoming)
       (unless (equal (gecko-account--notice-fields previous)
                      (gecko-account--notice-fields state))
         (push (appkit-command-start-effect
                (gecko-app-effect 'account-notice #'message "%s"
                                  (gecko--account-text state)))
               commands)))
      (`(account answer ,action ,origin ,answer)
       ;; A push can carry fresher state while a State request is in flight.
       (when (memq action '(show sign-in))
         (setq state (if (eq origin previous) answer previous))
         (setq answer state))
       (pcase (gecko-account--follow-up action answer)
         ('connect (push (gecko-account--ask 'connect state) commands))
         (`(,function . ,args)
          (push (appkit-command-start-effect
                 (apply #'gecko-app-effect (list 'account action) function args))
                commands))))
      (`(account failed ,action ,what ,reason)
       (push (appkit-command-start-effect
              (gecko-app-effect (list 'account action) #'message
                                "%s failed: %s" what reason))
             commands))
      ((and `(account ,action) (guard (assq action gecko-account--requests)))
       (push (gecko-account--ask action previous) commands))
      (_ (cl-return-from gecko-account--update
           (appkit-next-reject (format "Unknown account message %S" message)))))
    (when state
      (setq model (plist-put (copy-sequence model) :account state))
      (when (gecko-account--switched-p previous state)
        (when (plist-get model :tab-sends)
          (push (appkit-command-start-effect
                 (gecko-app-effect 'tab-sends-cancelled #'gecko-share--notice
                                   "Tab sharing stopped because the account changed"))
                commands))
        (dolist (request gecko-account--requests)
          (push (appkit-command-cancel-effect (list 'account (car request)))
                commands))
        (dolist (send (plist-get model :tab-sends))
          (push (appkit-command-cancel-effect (car send)) commands))
        (setq model (plist-put model :tab-sends nil))))
    (appkit-next :model model :render appkit-render-none :commands commands)))

(gecko--on "Emacs:Account"
           (lambda (_event state _message)
             (if (featurep 'gecko-app)
                 (when-let* ((app (gecko-app-current)))
                   (appkit-app-post app (list 'account 'changed state)))
               (when (process-live-p gecko--connection)
                 (let ((fields (gecko-account--notice-fields state)))
                   (unless (equal fields (process-get gecko--connection 'account-notice))
                     (process-put gecko--connection 'account-notice fields)
                     (message "%s" (gecko--account-text state))))))))

(defun gecko-account--run (action)
  "Run ACTION in Gecko's App, or directly when using Gecko without Appkit."
  (if (featurep 'gecko-app)
      (appkit-app-send (gecko-app) (list 'account action))
    (pcase-let ((`(,suffix ,what) (alist-get action gecko-account--requests)))
      (gecko--request
       (concat "Emacs:Account:" suffix) nil
       (lambda (answer ok)
         (if (not ok)
             (message "%s failed: %s" what answer)
           (pcase (gecko-account--follow-up action answer)
             ('connect (gecko-account--run 'connect))
             (`(,function . ,args) (apply function args)))))))))

(defun gecko-account ()
  "Say which account Gecko is signed in to and when it last synced."
  (interactive)
  (gecko-account--run 'show))

(defun gecko-sign-in ()
  "Open the page that signs Gecko in to a Mozilla account.
Gecko keeps the account in its profile; signed in, only say so."
  (interactive)
  (gecko-account--run 'sign-in))

(defun gecko-manage-account ()
  "Open the account's settings at its server."
  (interactive)
  (gecko-account--run 'manage))

(defun gecko-sync ()
  "Sync with the account now."
  (interactive)
  (gecko-account--run 'sync))

(defun gecko--tab-url-p (url &optional reader)
  "Return non-nil for a web URL, or a Reader View URL when READER is non-nil."
  (let ((case-fold-search t))
    (and (stringp url)
         (or (string-match-p "\\`https?://" url)
             (and reader (string-prefix-p "about:reader?" url t))))))

(defun gecko-send-tab-to-device (url &optional title)
  "Send URL, with TITLE, to a device on this Mozilla account.
Interactively, send the current Gecko page or the address on a history line.
Elsewhere, read an address as for `gecko-browse'."
  (interactive
   (if (derived-mode-p 'gecko-mode)
       (list gecko--url gecko--title)
     (let ((url (gecko--read-url "Send to device: ")))
       (list url (gecko--place-title url)))))
  (unless (gecko--tab-url-p url t)
    (user-error "Choose a web page or link to send"))
  (when (string-empty-p (or title "")) (setq title url))
  (if (featurep 'gecko-app)
      (appkit-app-send (gecko-app) (list 'share 'request url title gecko--private))
    (gecko-share--standalone url title gecko--private)))

(defun gecko-sign-out ()
  "Disconnect Gecko from its account; what was synced stays."
  (interactive)
  (when (yes-or-no-p "Sign out of the account? ")
    (gecko-account--run 'sign-out)))

(provide 'gecko-account)
;;; gecko-account.el ends here
