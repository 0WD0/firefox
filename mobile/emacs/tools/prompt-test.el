;;; prompt-test.el --- answer the prompts of prompt-test.html  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-host-demo' on prompt-test.html.
;; Like input-test.el it clicks with wlrctl in a compositor of its own;
;; each click makes the page ask for something, the test types the answer
;; when Emacs asks, and what the page got goes to the file
;; `prompt-test-out'.
;;
;;     HOST_LOAD_PATH=EVIL frames/check.py OUT emacs EMACS \
;;       file://.../prompt-test.html 60 \
;;       '(progn (setq prompt-test-out "OUT/prompt") (load ".../prompt-test.el"))'

;;; Code:

(defvar prompt-test-out nil "The file the results go to.")
(defvar prompt-test--keys nil "What to type when Emacs asks next.")
(defvar prompt-test--asked nil "The prompts Gecko sent since the last step.")
(defvar prompt-test--results nil)
(defvar prompt-test--directory (file-name-directory load-file-name))

(advice-add 'gecko-host--prompt :before
            (lambda (data _callback)
              (push (gethash "type" data) prompt-test--asked)))
(advice-add 'gecko-host--question :before
            (lambda (&rest _)
              (setq unread-command-events
                    (listify-key-sequence prompt-test--keys))))

(defun prompt-test--buffer () (gethash "s1" gecko-host--pages))

(defun prompt-test--click (y keys)
  "Click the page at Y, and answer with KEYS."
  (setq prompt-test--keys keys)
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges
                (get-buffer-window (prompt-test--buffer)))))
    (dolist (arguments `((move -10000 -10000) (move ,(+ left 100) ,(+ top y))
                         (click)))
      (apply #'call-process "wlrctl" nil nil nil "pointer"
             (mapcar (lambda (argument) (format "%s" argument)) arguments)))))

(defvar prompt-test--steps
  `(("alert" . ,(lambda () (prompt-test--click 25 "o")))
    ("confirm" . ,(lambda () (prompt-test--click 65 "o")))
    ("prompt" . ,(lambda () (prompt-test--click 105 "yz\r")))
    ("select" . ,(lambda () (prompt-test--click 145 "mo\t\r")))
    ("color" . ,(lambda () (prompt-test--click 225 "red\r")))
    ("file" . ,(lambda ()
                 (prompt-test--click
                  185 (concat (expand-file-name "prompt-test.html"
                                                prompt-test--directory)
                              "\r"))))
    ;; The page opens its window when the click is no longer the user
    ;; asking for one.
    ("popup, clicked" . ,(lambda () (prompt-test--click 265 nil)))
    ("wait" . ignore) ("wait" . ignore) ("wait" . ignore) ("wait" . ignore)
    ("popup kept back" . ignore)
    ("popup let through" . ,(lambda ()
                              (with-current-buffer (prompt-test--buffer)
                                (gecko-host-open-blocked))))))

(defun prompt-test--step ()
  (pcase-let ((`(,name . ,function) (pop prompt-test--steps)))
    (condition-case error
        (funcall function)
      (error (push (list 'error error) prompt-test--asked)))
    (run-with-timer
     1.5 nil
     (lambda ()
       (push (list name (reverse prompt-test--asked)
                   (hash-table-count gecko-host--pages)
                   (buffer-name (prompt-test--buffer)))
             prompt-test--results)
       (setq prompt-test--asked nil)
       (with-temp-file prompt-test-out
         (dolist (result (reverse prompt-test--results))
           (prin1 result (current-buffer))
           (insert "\n")))
       (when prompt-test--steps (prompt-test--step))))))

(run-with-timer 1 nil #'prompt-test--step)

;;; prompt-test.el ends here
