;;; gecko-app.el --- Gecko as an application of Appkit's  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; The lists of what Gecko keeps, such as its history, are Surfaces of one
;; App of Appkit's, which is there while Gecko runs and such a list is.
;; What they show is Gecko's, so the App keeps none of it: it tells them
;; when Gecko says it changed, on the topic `places' for the history and
;; on `icons', with their addresses, for the icons of pages, and they ask
;; Gecko themselves, with the Effects of `gecko-app-ask'.  Gecko stays
;; while one of them is there.

;;; Code:

(require 'gecko)
(require 'appkit-app)
(require 'appkit-command)
(require 'appkit-effect)

(defvar gecko-app--app nil "The App of the Gecko that runs.")

(defun gecko-app--init (_context _input)
  (appkit-next :model '(:places 0) :render appkit-render-none))

(defun gecko-app--update (_context model message)
  "Tell the Surfaces what MESSAGE says changed; MODEL counts the changes."
  (pcase message
    ('places-changed
     (let ((count (1+ (plist-get model :places))))
       (appkit-next :model (list :places count) :render appkit-render-none
                    :commands (list (appkit-command-publish 'places count)))))
    (`(icons-changed ,urls)
     (appkit-next :model model :render appkit-render-none
                  :commands (list (appkit-command-publish 'icons urls))))
    (_ (appkit-next-reject (format "Not a message for Gecko's App: %S"
                                   message)))))

(defconst gecko-app--type
  (appkit-app-type-create :name 'gecko
                          :init #'gecko-app--init
                          :update #'gecko-app--update))

(defun gecko-app ()
  "Return the App of the Gecko that runs, starting Gecko first if need be."
  (gecko--connect)
  (unless (appkit-app-live-p gecko-app--app)
    (setq gecko-app--app (appkit-app-start gecko-app--type :identity 'gecko)))
  gecko-app--app)

(defun gecko-app-ask (key event data success failure)
  "Return an Effect under KEY that asks Gecko EVENT with DATA.
SUCCESS gets Gecko's answer and FAILURE what Gecko said went wrong, and
they return the message that tells of it."
  (appkit-effect-create
   :key key
   :input (cons event data)
   :start (lambda (_context input _observe resolve reject)
            (gecko--request (car input) (cdr input)
                            (lambda (answer ok)
                              (funcall (if ok resolve reject) answer)))
            (appkit-cancellation-create :kind 'logical :cancel #'ignore))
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
                 (> (appkit-app-surface-count gecko-app--app) 0))))

(add-hook 'gecko--quit-hook
          (lambda ()
            (when (appkit-app-live-p gecko-app--app)
              (appkit-app-close gecko-app--app))
            (setq gecko-app--app nil)))

(provide 'gecko-app)

;;; gecko-app.el ends here
