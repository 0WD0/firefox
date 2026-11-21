;;; gecko-webauthn.el --- Requests of pages to security keys  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A page's request to a security key (WebAuthn: passkeys and second
;; factors) asks in the minibuffer for what the key needs, its PIN or which
;; of its accounts to use, and the mode line tells what the request waits
;; for, such as a touch of the key.  `gecko-cancel-key' gives it up.

;;; Code:

(require 'gecko)

(defvar gecko--key nil
  "The page's request to a security key as (TRANSACTION . NOTICE), or nil.
NOTICE tells what the request waits for.")
(defvar gecko--key-asking nil
  "The request whose question the minibuffer asks.")

(defconst gecko--key-notices
  '(("presence" . "touch your security key")
    ("select-device" . "touch the security key to use")
    ("no-devices-found" . "insert your security key")
    ("pin-required" . "PIN of your security key")
    ("pin-invalid" . "wrong PIN")
    ("pin-is-too-short" . "the PIN is too short")
    ("pin-is-too-long" . "the PIN is too long")
    ("pin-not-set" . "the security key needs a PIN first")
    ("pin-auth-blocked"
     . "too many wrong PINs: take the security key out and put it back")
    ("device-blocked"
     . "too many wrong PINs: the security key is locked until it is reset")
    ("uv-invalid" . "the security key did not recognize you")
    ("uv-blocked" . "the security key cannot recognize you: use the PIN")
    ("select-sign-result" . "choose an account")
    ("attestation-consent" . "the page asks which security key this is")
    ("already-registered" . "the security key is registered already"))
  "What each prompt of authenticator-rs tells the user.")

(defun gecko--key-prompt (data callback)
  "Tell what the security key request in DATA needs from the user.
If CALLBACK, Gecko waits for the answer; see EmacsWebAuthn.sys.mjs."
  (let* ((tid (gethash "tid" data))
         (prompt (gethash "prompt" data))
         (type (gethash "type" prompt))
         (notice (cdr (assoc type gecko--key-notices)))
         (retries (gethash "retries" prompt)))
    (cond
     ((equal type "cancel")
      (when (eql tid (car gecko--key))
        (setq gecko--key nil)
        ;; The question goes once the channel's lines are all read.
        (run-at-time 0 nil #'gecko--key-stop tid)))
     (notice
      (when (natnump retries)
        (setq notice (format "%s, %d tries left" notice retries)))
      (setq gecko--key (cons tid notice))
      (message "%s: %s" (gethash "origin" data) notice)
      (when callback
        (run-at-time 0 nil #'gecko--key-ask
                     tid (gethash "origin" data) prompt callback))))
    (force-mode-line-update t)))

(defun gecko--key-stop (tid)
  "Leave the question of the request TID, which the page gave up."
  (when (eql tid gecko--key-asking)
    (throw 'gecko--key nil)))

(defun gecko--key-ask (tid origin prompt callback)
  "Ask what the request TID from ORIGIN needs for PROMPT, and tell Gecko.
CALLBACK is Gecko's for the answer; quitting cancels the request."
  (when (eql tid (car gecko--key))
    (let* ((gecko--key-asking tid)
           ;; A click in the page may have started the request; the
           ;; question is still the minibuffer's.
           (use-dialog-box nil)
           (notice (cdr gecko--key))
           (answer
            (catch 'gecko--key
              (condition-case nil
                  (list
                   (pcase (gethash "type" prompt)
                     ((or "pin-required" "pin-invalid")
                      (read-passwd (format "%s: %s: " origin notice)))
                     ("select-sign-result"
                      (gecko--key-account (gethash "entities" prompt)))
                     ("attestation-consent"
                      (if (y-or-n-p (format "%s asks which security key \
this is, which may tell it from others; let it? " origin))
                          t :false))))
                (quit nil)))))
      (gecko--send `((t . "reply") (cb . ,callback)
                          (ok . ,(if answer t :false))
                          (data . ,(if answer (car answer) :null)))))))

(defun gecko--key-account (entities)
  "Ask which of ENTITIES, the accounts on a security key, to use.
Return its index."
  (let ((accounts
         (seq-map-indexed
          (lambda (entity index)
            (let ((name (gethash "name" entity))
                  (display (gethash "displayName" entity)))
              (cons (format "%d. %s" (1+ index)
                            (cond ((and name display (not (equal name display)))
                                   (format "%s (%s)" display name))
                                  ((or name display))
                                  (t "unknown account")))
                    index)))
          entities)))
    (cdr (assoc (completing-read "Account: " accounts nil t nil nil
                                 (caar accounts))
                accounts))))

(gecko--on "Emacs:WebAuthn"
           (lambda (_event data message)
             (gecko--key-prompt data (gethash "cb" message))))

(add-to-list 'gecko--mode-line '(gecko--key (" " (:eval (cdr gecko--key)))) t)

(defun gecko-cancel-key ()
  "Give up the page's request to a security key."
  (interactive)
  (unless gecko--key
    (user-error "No page waits for a security key"))
  (gecko--send `((t . "event") (d . "") (e . "Emacs:WebAuthn:Cancel")
                      (data . ((tid . ,(car gecko--key)))))))

(provide 'gecko-webauthn)
;;; gecko-webauthn.el ends here
