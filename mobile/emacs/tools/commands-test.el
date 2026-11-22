;;; commands-test.el --- the commands extensions declare  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-demo' on commands-test.html, in a
;; compositor of its own, as check.py does, with the page from a server:
;; the extension of commands-extension may not run its script in a file.
;; It installs that extension, runs its command, and writes what the page
;; and Emacs made of each step to the file `commands-test-out'.
;;
;;     python3 -m http.server -d . 8765 &
;;     HOST_LOAD_PATH=EVIL frames/check.py OUT emacs EMACS \
;;       http://localhost:8765/commands-test.html 80 \
;;       '(progn (setq commands-test-out "OUT/commands") (load ".../commands-test.el"))'

;;; Code:

(defvar commands-test-out nil "The file the results go to.")
(defvar commands-test--results nil)
(defvar commands-test--listed nil "The commands Gecko listed.")
(defconst commands-test--directory (file-name-directory load-file-name))

(defun commands-test--buffer ()
  (gethash "s1" gecko--pages))

(defun commands-test--page (name)
  "Return the page's state NAME, which it shows in its title."
  (gethash name (json-parse-string
                 (substring (buffer-name (commands-test--buffer))
                            (length "*gecko: ") -1))))

(defun commands-test--install ()
  "Install the extension, which nobody signed, and agree to it."
  (let ((file (concat commands-test-out ".xpi"))
        (default-directory (concat commands-test--directory
                                   "commands-extension/")))
    (delete-file file)
    (call-process "zip" nil nil nil file "manifest.json" "background.js")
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
  ;; (DOES EXPECTS), as in input-test.el.
  '(((commands-test--install) ())
    ;; Gecko takes a while over it.
    (nil ()) (nil ()) (nil ()) (nil ())
    (nil
     (((seq-some (lambda (extension)
                   (equal (gethash "webExtensionId" extension)
                          "commands-test@emacs"))
                 gecko--extensions)
       . t)))
    ((gecko--request "Emacs:Extensions:Commands" :null
                     (lambda (answer _ok)
                       (setq commands-test--listed
                             (mapcar (lambda (command)
                                       (mapcar (lambda (key) (gethash key command))
                                               '("extension" "name" "description"
                                                 "shortcut")))
                                     (gethash "commands" answer)))))
     ((commands-test--listed
       . (("commands-test@emacs" "mark" "Mark the page" "Alt+Shift+M")))))
    ;; From Emacs, on the page that has the keyboard.
    ((with-current-buffer (commands-test--buffer)
       (gecko-extension-command "commands-test@emacs" "mark"))
     (((commands-test--page "mark") . 1)))
    ;; On its key, where the page gets keys.
    ((setq unread-command-events (list ?\\ (event-convert-list '(meta ?M))))
     (((commands-test--page "mark") . 2)))
    ;; Chosen from the commands of all extensions.
    ((with-current-buffer (commands-test--buffer)
       (setq unread-command-events '(?C ?o ?m tab return))
       (call-interactively #'gecko-extension-command))
     (((commands-test--page "mark") . 3)))))

(defun commands-test--step (steps expects)
  "Check EXPECTS of the step before, then do the first of STEPS."
  (pcase-dolist (`(,form . ,expected) expects)
    (let ((actual (condition-case error (eval form t) (error error))))
      (push (format "%s %S => %S%s" (if (equal actual expected) "ok  " "FAIL")
                    form actual
                    (if (equal actual expected) ""
                      (format ", expected %S" expected)))
            commands-test--results)))
  (write-region (concat (string-join (reverse commands-test--results) "\n") "\n")
                nil commands-test-out)
  (when steps
    (eval (caar steps) t)
    (run-with-timer 3 nil #'commands-test--step (cdr steps) (cadar steps))))

(commands-test--step commands-test-steps nil)

;;; commands-test.el ends here
