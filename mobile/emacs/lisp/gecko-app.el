;;; gecko-app.el --- Gecko as an application of Appkit's  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; The App belongs to the running Gecko.  It owns the account snapshot and
;; each request to send a tab.  Lists such as the history are its Surfaces;
;; they follow the App's places and icons topics and ask Gecko for their rows.

;;; Code:

(require 'gecko)
(require 'appkit-app)
(require 'appkit-command)
(require 'appkit-effect)
(require 'gecko-share)

(defvar gecko-app--app nil "The App of the Gecko that runs.")

(defun gecko-app--init (_context _input)
  (appkit-next
   :model '(:places 0)
   :render appkit-render-none))

(defun gecko-app--update (_context model message)
  "Handle a Gecko MESSAGE or a request from the user in MODEL."
  (pcase message
    (`(account . ,_) (gecko-account--update model message))
    (`(share . ,_) (gecko-share--update model message))
    ('presented (appkit-next :model model :render appkit-render-none))
    (`(presentation-failed ,reason) (appkit-next-reject reason))
    ('places-changed
     (let ((count (1+ (plist-get model :places))))
       (appkit-next
        :model (plist-put (copy-sequence model) :places count)
        :render appkit-render-none
        :commands (list (appkit-command-publish 'places count)))))
    (`(icons-changed ,urls)
     (appkit-next
      :model model
      :render appkit-render-none
      :commands (list (appkit-command-publish 'icons urls))))
    (_ (appkit-next-reject (format "Not a message for Gecko's App: %S"
                                   message)))))

(defconst gecko-app--type
  (appkit-app-type-create
   :name 'gecko
   :init #'gecko-app--init
   :update #'gecko-app--update))

(defun gecko-app-current ()
  "Return the App for the open host connection, or nil if it has closed."
  (when (process-live-p gecko--connection)
    (unless (appkit-app-live-p gecko-app--app)
      (setq gecko-app--app (appkit-app-start gecko-app--type :identity 'gecko)))
    gecko-app--app))

(defun gecko-app ()
  "Return the App of the Gecko that runs, starting Gecko first if need be."
  (gecko--connect)
  (gecko-app-current))

(defun gecko-app-effect (key function &rest args)
  "Present a committed change by calling FUNCTION with ARGS under KEY."
  (appkit-effect-create
   :key key :input args
   :start (lambda (_context input _observe resolve reject)
            (condition-case err
                (progn (apply function input) (funcall resolve t))
              (error (funcall reject (error-message-string err))))
            nil)
   :success (lambda (&rest _) 'presented)
   :failure (lambda (_input reason) (list 'presentation-failed reason))))

(defun gecko-app-ask (key event data success failure)
  "Return an Effect under KEY that asks Gecko EVENT with DATA.
SUCCESS gets Gecko's answer and FAILURE what Gecko said went wrong, and
they return the message that tells of it."
  (appkit-effect-create
   :key key
   :input (cons event data)
   :start (lambda (_context input _observe resolve reject)
            (condition-case err
                (let ((id (gecko--request (car input) (cdr input)
                                          (lambda (answer ok)
                                            (funcall (if ok resolve reject) answer)))))
                  (appkit-cancellation-create
                   :kind 'logical :cancel (lambda () (remhash id gecko--callbacks))))
              (error (funcall reject (error-message-string err)) nil)))
   :success (lambda (_input answer) (funcall success answer))
   :failure (lambda (_input reason) (funcall failure reason))))

(gecko--on "Emacs:Places:Changed"
           (lambda (&rest _)
             (when (appkit-app-live-p gecko-app--app)
               (appkit-app-post gecko-app--app 'places-changed))))

(gecko--on "Emacs:Places:IconsChanged"
           (lambda (_event data _message)
             (when (appkit-app-live-p gecko-app--app)
               (appkit-app-post
                gecko-app--app
                `(icons-changed ,(append (gethash "urls" data) nil))))))

(add-hook 'gecko--busy-functions
          (lambda ()
            (and (appkit-app-live-p gecko-app--app)
                 (or (> (appkit-app-surface-count gecko-app--app) 0)
                     (plist-get (appkit-app-model gecko-app--app) :tab-sends)))))

(add-hook 'gecko--quit-hook
          (lambda ()
            (when (appkit-app-live-p gecko-app--app)
              (appkit-app-close gecko-app--app))
            (setq gecko-app--app nil)))

(provide 'gecko-app)

;;; gecko-app.el ends here
