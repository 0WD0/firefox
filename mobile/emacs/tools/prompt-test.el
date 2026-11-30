;;; prompt-test.el --- answer the prompts of prompt-test.html  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test prompt'.  Each click makes the
;; page ask for something, and the test types the answer when Emacs asks.

;;; Code:

(require 'gecko-test)

(defvar prompt-test--keys nil "What to type when Emacs asks next.")
(defvar prompt-test--asked nil "The prompts Gecko sent since the last click.")
(defconst prompt-test--page
  (expand-file-name "prompt-test.html" (file-name-directory load-file-name)))

(advice-add 'gecko--prompt :before
            (lambda (data _callback)
              (push (gethash "type" data) prompt-test--asked)))
(advice-add 'gecko--question :before
            (lambda (&rest _)
              (gecko-test-feed-string prompt-test--keys)))

(defun prompt-test--click (y keys)
  "Click the page at Y, and answer with KEYS."
  (setq prompt-test--keys keys
        prompt-test--asked nil)
  (gecko-test-click 100 y))

(gecko-test-run
 `(((prompt-test--click 25 "o")
    (((gecko-test-page "alert") . t) (prompt-test--asked . ("alert"))))
   ((prompt-test--click 65 "o")
    (((gecko-test-page "confirm") . t) (prompt-test--asked . ("button"))))
   ((prompt-test--click 105 "yz\r")
    (((gecko-test-page "prompt") . "xyz") (prompt-test--asked . ("text"))))
   ;; The choices stay until the user has chosen: answering is no leaving
   ;; of the page, at which Gecko takes them back.
   ((prompt-test--click 145 "")
    (((minibuffer-depth) . 1) (prompt-test--asked . ("choice")))
    :settle 1)
   ((gecko-test-feed-string "mo\t\r")
    (((gecko-test-page "select") . "three")))
   ((prompt-test--click 225 "red\r")
    (((gecko-test-page "color") . "#ff0000")
     (prompt-test--asked . ("color"))))
   ((prompt-test--click 185 ,(concat prompt-test--page "\r"))
    (((gecko-test-page "file") . "prompt-test.html")
     (prompt-test--asked . ("file"))))
   ;; The page opens its window when the click is no longer the user
   ;; asking for one, and the window is kept back until the user asks.
   ((prompt-test--click 265 nil)
    (((hash-table-count gecko--pages) . 1))
    :settle 7)
   ((with-current-buffer (gecko-test-buffer) (gecko-open-blocked))
    (((hash-table-count gecko--pages) . 2)))))

;;; prompt-test.el ends here
