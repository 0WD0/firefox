;;; visits-test.el --- list the history history-test.html is in  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test visits'.  The page comes from a
;; server, as the history keeps no pages from files apart, and asked for
;; with ?late it names an icon that comes late, with ?bare none.

;;; Code:

(require 'gecko-test)

(defun visits-test--lines ()
  "Return the lines of the list of the history.
The addresses are without the server's port, the times of day HH:MM, the
dates DATE, and what is between the columns one space."
  (with-current-buffer "*gecko history*"
    (mapcar
     (lambda (line)
       (thread-last
         line
         (replace-regexp-in-string ":[0-9]+/" "/")
         (replace-regexp-in-string "[0-9][0-9]:[0-9][0-9] *\\'" "HH:MM")
         (replace-regexp-in-string "[0-9]+-[0-9][0-9]-[0-9][0-9] *\\'" "DATE")
         (replace-regexp-in-string " +" " ")
         string-trim))
     (split-string (buffer-substring-no-properties (point-min) (point-max))
                   "\n" t))))

(defun visits-test--goto (text)
  "Go to the line of the list that has TEXT."
  (goto-char (point-min))
  (search-forward text)
  (beginning-of-line))

(defun visits-test--icon (text)
  "Return the kind of icon the line of the list that has TEXT shows with."
  (with-current-buffer "*gecko history*"
    (save-excursion
      (visits-test--goto text)
      (car-safe (get-text-property (point) 'display)))))

(defconst visits-test--page
  "Quokka almanac http://localhost/history-test.html HH:MM")
(defconst visits-test--more
  "Quokka almanac http://localhost/history-test.html?more HH:MM")

(gecko-test-run
 `(;; The page is under the day it was gone to, with its icon.
   ((gecko-history)
    (((buffer-name) . "*gecko history*")
     ((visits-test--lines) . ("▾ Today 1" ,visits-test--page))
     ((visits-test--icon "history-test.html ") . image)))
   ;; The list follows the history, the latest visit first.
   ((gecko-browse-background (concat (gecko-test-local 'gecko--url) "?more"))
    (((visits-test--lines)
      . ("▾ Today 2" ,visits-test--more ,visits-test--page))))
   ;; The commands that read an address take that of the line.
   ((visits-test--goto "?more")
    (((replace-regexp-in-string ":[0-9]+" "" (gecko--read-url "Address: "))
      . "http://localhost/history-test.html?more")))
   ;; A search lists the pages with what is typed in them, anywhere, and
   ;; one for nothing the days again.
   ((gecko-history-search "st.html?mo")
    (((visits-test--lines)
      . ("Pages with “st.html?mo” 1"
         "Quokka almanac http://localhost/history-test.html?more DATE"))))
   ((gecko-history-search "")
    (((visits-test--lines)
      . ("▾ Today 2" ,visits-test--more ,visits-test--page))))
   ;; A day folds.
   ((progn (goto-char (point-min)) (appkit-directory-toggle))
    (((visits-test--lines) . ("▸ Today 2"))))
   ((appkit-directory-toggle)
    (((visits-test--lines)
      . ("▾ Today 2" ,visits-test--more ,visits-test--page))))
   ;; The days come whole, however few visits are asked for, and the ones
   ;; before them when asked for, until the history begins.
   ((progn (kill-buffer) (setq gecko-history-batch 1) (gecko-history))
    (((visits-test--lines)
      . ("▾ Today 2" ,visits-test--more ,visits-test--page "Earlier…"))))
   ((gecko-history-earlier)
    (((visits-test--lines)
      . ("▾ Today 2" ,visits-test--more ,visits-test--page))))
   ;; A line's page is forgotten, and on its heading a day's visits.
   ((progn (visits-test--goto "?more") (gecko-history-forget))
    (((visits-test--lines) . ("▾ Today 1" ,visits-test--page))))
   ;; The command is run by name and its question answered, as the user
   ;; does.
   ((progn (goto-char (point-min))
           (gecko-test-feed-string (kbd "M-x")))
    (((minibufferp (window-buffer)) . t)))
   ((gecko-test-feed-string (kbd "gecko-history-forget RET yes RET"))
    (((visits-test--lines) . ("The history is empty"))))
   ;; A page listed before it has its icon gets it when it comes.
   ((gecko-browse-background (concat (gecko-test-local 'gecko--url) "?late"))
    (((visits-test--lines)
      . ("▾ Today 1"
         "Quokka almanac http://localhost/history-test.html?late HH:MM"))
     ((visits-test--icon "?late ") . space)))
   ((ignore) (((visits-test--icon "?late ") . image)))
   ;; A page without an icon has that of another at its host.
   ((gecko-browse-background (concat (gecko-test-local 'gecko--url) "?bare"))
    (((visits-test--lines)
      . ("▾ Today 2"
         "Quokka almanac http://localhost/history-test.html?bare HH:MM"
         "Quokka almanac http://localhost/history-test.html?late HH:MM"))
     ((visits-test--icon "?bare ") . image)))))

;;; visits-test.el ends here
