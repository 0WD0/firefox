;;; pages-test.el --- drive pages-test.html through gecko-host.el  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-host-demo' on pages-test.html, in
;; a compositor of its own, as check.py does; it clicks with wlrctl.  It
;; opens pages the ways a page and the user can, one step every second and
;; a half, and writes what Emacs made of each step to `pages-test-out'.
;; The steps run from timers, where the current buffer can be another than
;; the selected window's, so they name the buffers they act on.
;;
;;     HOST_LOAD_PATH=EVIL frames/check.py OUT emacs EMACS \
;;       file://.../pages-test.html 60 \
;;       '(progn (setq pages-test-out "OUT/pages") (load ".../pages-test.el"))'

;;; Code:

(defvar pages-test-out nil "The file the results go to.")
(defvar pages-test--results nil)
(defvar pages-test--heard nil "The opener's address, which counts what it heard.")

(defun pages-test--opener ()
  (gethash "s1" gecko-host--pages))

(defun pages-test--click (y &optional button)
  "Click the opener's element at Y with BUTTON, the left one by default."
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges
                (with-current-buffer (pages-test--opener) (gecko-host--window)))))
    (dolist (arguments `((move -10000 -10000) (move ,(+ left 60) ,(+ top y))
                         (click ,(or button 'left))))
      (apply #'call-process "wlrctl" nil nil nil "pointer"
             (mapcar (lambda (argument) (format "%s" argument)) arguments)))))

(defun pages-test--names ()
  "Return the names of the pages, sorted."
  (sort (mapcar #'buffer-name (hash-table-values gecko-host--pages))))

(defun pages-test--message ()
  "Return the echo area's message, with the address of this page cut."
  (replace-regexp-in-string "file:[^?]*" "" (or (current-message) "")))

(defun pages-test--url ()
  (buffer-local-value 'gecko-host--url (pages-test--opener)))

(defun pages-test--shown ()
  "Return the name of the selected window's buffer."
  (buffer-name (window-buffer)))

(defconst pages-test-steps
  ;; (DOES EXPECTS): forms to evaluate, and an alist of forms and the
  ;; values they should have a step later.
  '((nil
     (((pages-test--names) . ("*gecko: opener*"))))
    ;; A link to a new window opens a page in front, in the opener's window.
    ((pages-test--click 35)
     (((pages-test--names) . ("*gecko: blank visible*" "*gecko: opener*"))
      ((pages-test--shown) . "*gecko: blank visible*")
      ((length (window-list)) . 1)))
    ;; Closing it shows the opener again, the window's buffer before.
    ((kill-buffer (window-buffer))
     (((pages-test--names) . ("*gecko: opener*"))
      ((pages-test--shown) . "*gecko: opener*")))
    ;; The middle button opens a link behind, where it draws nothing, and
    ;; says so.
    ((pages-test--click 85 'middle)
     (((pages-test--names) . ("*gecko: opener*" "*gecko: plain hidden*"))
      ((pages-test--shown) . "*gecko: opener*")
      ((pages-test--message) . "Opened ?page=plain in the background")))
    ;; Shown, it draws.
    ((switch-to-buffer "*gecko: plain hidden*")
     (((pages-test--shown) . "*gecko: plain visible*")))
    ((kill-buffer (window-buffer))
     (((pages-test--names) . ("*gecko: opener*"))
      ((pages-test--shown) . "*gecko: opener*")))
    ;; A script's new window opens in front too, and runs.
    ((pages-test--click 185)
     (((pages-test--shown) . "*gecko: tab visible*")
      ((length (window-list)) . 1)
      ((and (string-match-p "#[0-9]+\\'" (pages-test--url)) t) . t)))
    ((kill-buffer (window-buffer))
     (((pages-test--shown) . "*gecko: opener*")))
    ;; Its buffer killed, it is gone, and the opener hears no more of it.
    ((setq pages-test--heard (pages-test--url))
     (((equal (pages-test--url) pages-test--heard) . t)))
    ;; One it gives window features to is a popup, in another window.
    ((pages-test--click 135)
     (((pages-test--shown) . "*gecko: popup visible*")
      ((length (window-list)) . 2)
      ((buffer-name (window-buffer (next-window))) . "*gecko: opener*")))
    ((progn (kill-buffer (window-buffer))
            (delete-other-windows)
            (switch-to-buffer (pages-test--opener)))
     (((pages-test--names) . ("*gecko: opener*"))))
    ;; A page closes itself.
    ((pages-test--click 235)
     (((pages-test--shown) . "*gecko: closer visible*")))
    (nil
     (((pages-test--names) . ("*gecko: opener*"))
      ((pages-test--shown) . "*gecko: opener*")))
    ;; Link hints open a link behind, labelled s as the second one.
    ((progn (setq unread-command-events (list ?s))
            (with-current-buffer (pages-test--opener)
              (gecko-host-follow-hint-in-background)))
     (((pages-test--names) . ("*gecko: opener*" "*gecko: plain hidden*"))
      ((pages-test--shown) . "*gecko: opener*")
      ((pages-test--message) . "Opened ?page=plain in the background")))
    ;; Typing the address of a page switches to it.
    ((with-current-buffer (pages-test--opener)
       (gecko-host-open (buffer-local-value
                         'gecko-host--url (get-buffer "*gecko: plain hidden*"))))
     (((pages-test--shown) . "*gecko: plain visible*")))))

(defun pages-test--step (steps expects)
  "Check EXPECTS of the step before, then do the first of STEPS."
  (pcase-dolist (`(,form . ,expected) expects)
    (let ((actual (condition-case error (eval form t) (error error))))
      (push (format "%s %S => %S%s" (if (equal actual expected) "ok  " "FAIL")
                    form actual
                    (if (equal actual expected) ""
                      (format ", expected %S" expected)))
            pages-test--results)))
  (write-region (concat (string-join (reverse pages-test--results) "\n") "\n")
                nil pages-test-out)
  (if (not steps)
      (with-current-buffer "*Messages*"
        (write-region nil nil (concat pages-test-out "-Messages")))
    (eval (caar steps) t)
    (run-with-timer 1.5 nil #'pages-test--step (cdr steps) (cadar steps))))

(pages-test--step pages-test-steps nil)

;;; pages-test.el ends here
