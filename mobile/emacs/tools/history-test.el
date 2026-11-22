;;; history-test.el --- complete addresses to history-test.html  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test history'.  The page comes from a
;; server, as the history keeps no pages from files apart.

;;; Code:

(require 'gecko-test)

(defun history-test--places (text)
  "Return what reading a URL offers for TEXT: (ADDRESS KIND TITLE) each.
The addresses are without the server's port."
  (let ((all (completion-all-completions
              text #'gecko--url-table nil (length text)
              (completion-metadata text #'gecko--url-table nil))))
    (when (consp all)
      (setcdr (last all) nil))
    (mapcar (lambda (url)
              (pcase-let ((`(,kind ,title . ,_) (gethash url gecko--places)))
                (list (replace-regexp-in-string ":[0-9]+" "" url) kind title)))
            all)))

(defun history-test--shown (text)
  "Return how the first of what TEXT is offered shows, without its day."
  (pcase-let ((`((,url ,before ,after) . ,_)
               (gecko--affix-urls (gecko--complete-url text))))
    (list (string-trim-right before) (replace-regexp-in-string ":[0-9]+" "" url)
          (replace-regexp-in-string "[0-9-]+\\'" "DAY" after))))

(gecko-test-run
 '(;; The page is found by words of its title and of its address, at the
   ;; start of words, whatever their order, after what was typed itself.
   (nil
    (((history-test--places "alma quok")
      . (("alma quok" typed nil)
         ("http://localhost/history-test.html" history "Quokka almanac")))
     ((history-test--places "history-test")
      . (("history-test" typed nil)
         ("http://localhost/history-test.html" history "Quokka almanac")))
     ((history-test--places "manac") . (("manac" typed nil)))
     ;; Nothing typed offers where the user goes.
     ((history-test--places "")
      . (("http://localhost/history-test.html" history "Quokka almanac")))
     ((history-test--shown "")
      . ("history  Quokka almanac" "http://localhost/history-test.html"
         "  DAY"))))
   ;; A page that is open comes before the history, as itself, but not the
   ;; one the user is at.
   ((gecko-browse (concat (gecko-test-local 'gecko--url) "?more"))
    (((eq (window-buffer) (gecko-test-buffer 2)) . t)
     ((history-test--places "quok")
      . (("quok" typed nil)
         ("http://localhost/history-test.html" page "Quokka almanac")
         ("http://localhost/history-test.html?more" history
          "Quokka almanac")))
     ;; An address typed whole is what it is the address of.
     ((history-test--places (gecko-test-local 'gecko--url))
      . (("http://localhost/history-test.html" page "Quokka almanac")
         ("http://localhost/history-test.html?more" history
          "Quokka almanac")))
     ((history-test--shown "quok") . ("" "quok" ""))))))

;;; history-test.el ends here
