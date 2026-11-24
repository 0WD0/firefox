;;; gecko-devtools.el --- Firefox's DevTools for the pages  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; `gecko-devtools' shows Firefox's DevTools for a page in a page of their
;; own beside it, a toolbox as the desktop's F12 has it, and the pages of
;; Gecko's DevTools, such as about:debugging, open as any others.
;;
;; The pages are also debugged as GeckoView's are, remotely: with
;; `gecko-remote-debugging-mode' on, Gecko's DevTools server listens on
;; localhost at `gecko-remote-debugging-port', and a desktop Firefox's
;; about:debugging connects to it as to a network location, to inspect,
;; debug and profile each page with all of its DevTools.  As whatever
;; connects can do all that Gecko can, Emacs asks whether to allow each
;; connection.

;;; Code:

(require 'gecko)

(defcustom gecko-remote-debugging-port 6000
  "The port on localhost that Gecko's DevTools server listens on.
It is that of Firefox's --start-debugger-server.  Setting it takes
effect when `gecko-remote-debugging-mode' is turned on."
  :type 'natnum)

;;;###autoload
(defun gecko-devtools ()
  "Show Firefox's DevTools for the page, in another window.
They are a page of their own, which comes again if open."
  (interactive)
  (let ((url (format "about:devtools-toolbox?type=tab&id=%d"
                     (gecko--query "browserId"))))
    (if-let* ((toolbox (gecko--page-showing url)))
        (pop-to-buffer toolbox (gecko--display-action 'other))
      (gecko--new-page 'other nil `((uri . ,url) (flags . 0))
                       (current-buffer) url))))

(defun gecko-devtools-inspect (target)
  "Show the element TARGET in the inspector of the page's DevTools.
TARGET is the element a context menu of the page is for, as
`gecko-context' has it."
  ;; Gecko waits for the toolbox, which may take a while to open.
  (gecko--page "inspect" `((target . ,target)))
  (gecko-devtools))

(defun gecko--remote-debugging-set ()
  "Have Gecko's DevTools server listen as `gecko-remote-debugging-mode' says."
  (when (process-live-p gecko--connection)
    (gecko--send
     `((t . "event") (d . "") (e . "GeckoView:SetDefaultPrefs")
       ;; The port first, which the server reads as it starts.
       (data . ((devtools.debugger.remote-port . ,gecko-remote-debugging-port)
                (devtools.debugger.remote-enabled
                 . ,(if gecko-remote-debugging-mode t :false))))))))

;;;###autoload
(define-minor-mode gecko-remote-debugging-mode
  "Let Firefox's DevTools debug the pages, from its about:debugging.
Gecko's DevTools server listens on localhost at
`gecko-remote-debugging-port', and each connection is asked about."
  :global t
  (gecko--remote-debugging-set)
  (when gecko-remote-debugging-mode
    (message "In Firefox's about:debugging, connect to localhost:%d"
             gecko-remote-debugging-port)))

(add-hook 'gecko--connect-hook #'gecko--remote-debugging-set)

(gecko--on "GeckoView:RemoteDebugger:Allow"
           (lambda (_event data message)
             ;; Not while Emacs reads from Gecko.
             (run-at-time
              0 nil
              (lambda ()
                (gecko--reply
                 message
                 (if (condition-case nil
                         (yes-or-no-p
                          (format "Let DevTools at %s debug Gecko, and do all \
it can? "
                                  (gethash "client" data)))
                       (quit nil))
                     t
                   :false))))))

(provide 'gecko-devtools)

;;; gecko-devtools.el ends here
