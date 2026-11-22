;;; commands-test.el --- the commands extensions declare  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test commands'.  It installs the
;; extension of commands-extension, runs its command and clicks its button.
;; The page comes from a server: the extension may not run its script in a
;; file.

;;; Code:

(require 'gecko-test)

(defvar commands-test--listed nil "The commands Gecko listed.")
(defconst commands-test--directory (file-name-directory load-file-name))

(defun commands-test--popup ()
  "Return the name of the page of the extension's popup, if a window shows it."
  (and (buffer-live-p gecko--extension-popup)
       (get-buffer-window gecko--extension-popup)
       (buffer-name gecko--extension-popup)))

(defun commands-test--named (name)
  "Return how many pages are named NAME."
  (seq-count (lambda (page) (equal (buffer-name page) name))
             (hash-table-values gecko--pages)))

(defun commands-test--install ()
  "Install the extension, which nobody signed, and agree to it."
  (let ((file (gecko-test-file "commands.xpi"))
        (default-directory (concat commands-test--directory
                                   "commands-extension/")))
    (delete-file file)
    (call-process "zip" nil nil nil file "manifest.json" "background.js"
                  "popup.html" "popup.js" "options.html")
    (gecko--request
     "GeckoView:Preferences:SetPref"
     '((prefs . [((pref . "xpinstall.signatures.required") (type . 128)
                  (value . :false) (branch . "user"))]))
     (lambda (&rest _) (gecko-install-extension file)))
    ;; Gecko asks whether to, in its own time.
    (letrec ((timer (run-with-timer
                     1 1 (lambda ()
                           (when (get-buffer "*gecko extension asks*")
                             (cancel-timer timer)
                             (setq unread-command-events '(?y)))))))
      timer)))

(defconst commands-test-steps
  '(;; Gecko takes a while over it.
    ((commands-test--install)
     (((seq-some (lambda (extension)
                   (equal (gethash "webExtensionId" extension)
                          "commands-test@emacs"))
                 gecko--extensions)
       . t))
     :within 40)
    ((gecko--request "Emacs:Extensions:Commands" :null
                     (lambda (answer _ok)
                       (setq commands-test--listed
                             (mapcar (lambda (command)
                                       (mapcar (lambda (key) (gethash key command))
                                               '("extension" "name" "description"
                                                 "shortcut")))
                                     (gethash "commands" answer)))))
     ((commands-test--listed
       . (("commands-test@emacs" "mark" "Mark the page" "Alt+Shift+M")
          ("commands-test@emacs" "options" "Show the options" "")
          ("commands-test@emacs" "tab" "Open a tab, or close it" "")
          ("commands-test@emacs" "_execute_browser_action" :null
           "Alt+Shift+B")))))
    ;; From Emacs, on the page that has the keyboard.
    ((with-current-buffer (gecko-test-buffer)
       (gecko-extension-command "commands-test@emacs" "mark"))
     (((gecko-test-page "mark") . 1)))
    ;; On its key, where the page gets keys.
    ((setq unread-command-events (list ?\\ (event-convert-list '(meta ?M))))
     (((gecko-test-page "mark") . 2)))
    ;; Chosen from the commands of all extensions.
    ((with-current-buffer (gecko-test-buffer)
       (setq unread-command-events
             (append "Commands test: M" '(tab return)))
       (call-interactively #'gecko-extension-command))
     (((gecko-test-page "mark") . 3)))
    ;; The extension's button, for the page that has the keyboard.
    ((gecko--request "Emacs:Extensions:Actions" :null
                     (lambda (answer _ok)
                       (setq commands-test--listed
                             (mapcar (lambda (action)
                                       (mapcar (lambda (key) (gethash key action))
                                               '("extension" "kind" "title" "badge")))
                                     (gethash "actions" answer)))))
     ((commands-test--listed
       . (("commands-test@emacs" "BrowserAction" "Commands test button" "")))))
    ;; Its popup is a page of the extension's.
    ((with-current-buffer (gecko-test-buffer)
       (gecko-extension-action "commands-test@emacs" "BrowserAction"))
     (((commands-test--popup) . "*gecko: Popup*")
      ((gecko-test-page "popup") . 1)
      ((gecko-test-page "mark") . 3)))
    ;; The key for the button opens it anew.
    ((progn (setq commands-test--listed gecko--extension-popup)
            (select-window (get-buffer-window (gecko-test-buffer)))
            (setq unread-command-events
                  (list ?\\ (event-convert-list '(meta ?B)))))
     (((buffer-live-p commands-test--listed) . nil)
      ((commands-test--popup) . "*gecko: Popup*")
      ((gecko-test-page "popup") . 2)))
    ;; The page where the extension is set up, asked for from Emacs and by
    ;; the extension itself, which finds it shown already.
    ((gecko-extension-options
      (seq-find (lambda (extension)
                  (equal (gethash "webExtensionId" extension)
                         "commands-test@emacs"))
                gecko--extensions))
     (((buffer-name (window-buffer)) . "*gecko: Options*")))
    ((progn (pop-to-buffer-same-window (gecko-test-buffer))
            (gecko-extension-command "commands-test@emacs" "options"))
     (((buffer-name (window-buffer)) . "*gecko: Options*")
      ((commands-test--named "*gecko: Options*") . 1)))
    ;; A tab an extension opens is a page, and one it closes is gone.
    ((progn (kill-buffer gecko--extension-popup)
            (gecko-extension-command "commands-test@emacs" "tab"))
     (((buffer-name (window-buffer)) . "*gecko: Popup*")))
    ((gecko-extension-command "commands-test@emacs" "tab")
     (((commands-test--named "*gecko: Popup*") . 0)))))

(gecko-test-run commands-test-steps)

;;; commands-test.el ends here
