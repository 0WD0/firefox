;;; download-test.el --- what Gecko downloads  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test download'.  The server of the
;; tests has a file be one to save when asked for with ?attach, and its
;; slow.bin, of four megabytes, takes seconds to come.

;;; Code:

(require 'gecko-test)

(setq gecko-download-directory (gecko-test-file "downloads/")
      ;; The steps come from no key.
      use-dialog-box nil)

(defvar download-test--site nil "The address of the server.")

(defun download-test--get (name)
  "Return the latest download of a file called NAME, or nil."
  (car (sort (seq-filter (lambda (download)
                           (equal (gecko--download-name download) name))
                         (hash-table-values gecko--downloads))
             :key (lambda (download) (gethash "id" download)) :reverse t)))

(defun download-test--is (name)
  "Return the state of the download called NAME and whether its file is there."
  (when-let* ((download (download-test--get name)))
    (list (gethash "state" download)
          (file-exists-p (gethash "path" download)))))

(defun download-test--size (name)
  (file-attribute-size (file-attributes (gecko-test-file (concat "downloads/" name)))))

(defun download-test--take (&rest events)
  "Take the name the minibuffer offers, once it asks, and then give EVENTS.
Whatever completion shows: RET in some takes a file like it instead."
  (letrec ((take (lambda ()
                   (remove-hook 'minibuffer-setup-hook take)
                   (run-at-time 0 nil (lambda ()
                                        (apply #'gecko-test-feed events)
                                        (exit-minibuffer))))))
    (add-hook 'minibuffer-setup-hook take)))

(gecko-test-run
 '(;; A file the server would have saved is, under its name, and the page
   ;; stays; another of the name gets one of its own.
   ((progn (setq download-test--site
                 (file-name-directory (gecko-test-local 'gecko--url)))
           (gecko-open (concat download-test--site "history-test.png?attach")))
    (((download-test--is "history-test.png") . ("done" t))
     ((file-name-nondirectory (gecko-test-local 'gecko--url))
      . "download-test.html"))
    :within 20)
   ((gecko-open (concat download-test--site "history-test.png?attach"))
    (((download-test--is "history-test(1).png") . ("done" t)))
    :within 20)
   ;; One asked for, which the mode lines tell of, pauses with what there
   ;; is of it and goes on to the end.
   ((gecko-download (concat download-test--site "slow.bin"))
    (((car (download-test--is "slow.bin")) . "running")
     ((string-prefix-p " ↓1" (gecko--downloads-progress)) . t))
    :settle 1)
   ((gecko-download-pause (download-test--get "slow.bin"))
    (((car (download-test--is "slow.bin")) . "paused")
     ((> (gethash "current" (download-test--get "slow.bin")) 0) . t)
     ((gecko--downloads-progress) . nil)))
   ((gecko-download-resume (download-test--get "slow.bin"))
    (((download-test--is "slow.bin") . ("done" t))
     ((download-test--size "slow.bin") . 4194304))
    :within 30)
   ;; One cancelled leaves nothing.
   ((gecko-download (concat download-test--site "slow.bin"))
    (((car (download-test--is "slow(1).bin")) . "running")))
   ((gecko-download-cancel (download-test--get "slow(1).bin"))
    (((download-test--is "slow(1).bin") . ("cancelled" nil))
     ((directory-files gecko-download-directory nil "part") . nil)))
   ;; The list has them, the latest first.
   ((gecko-downloads)
    (((buffer-name (window-buffer)) . "*gecko downloads*")
     ((mapcar (lambda (entry) (list (aref (cadr entry) 0) (aref (cadr entry) 4)))
              tabulated-list-entries)
      . (("slow(1).bin" "cancelled") ("slow.bin" "done")
         ("history-test(1).png" "done") ("history-test.png" "done")))))
   ;; The file of the line goes, and then the download.
   ((progn (goto-char (point-min))
           (search-forward "history-test.png")
           (setq unread-command-events (list ?y))
           (call-interactively #'gecko-download-delete-file))
    (((download-test--is "history-test.png") . ("deleted" nil))))
   ((gecko-download-remove (download-test--get "history-test.png"))
    (((download-test--get "history-test.png") . nil)))
   ((progn (gecko-downloads-clear) (quit-window t))
    (((mapcar #'gecko--download-name (hash-table-values gecko--downloads))
      . nil)
     ((file-exists-p (gecko-test-file "downloads/slow.bin")) . t)))
   ;; Asked where each goes, the user takes the name offered, and may
   ;; write over the file of that name.
   ((progn (setq gecko-download-ask t)
           (download-test--take)
           (gecko-open (concat download-test--site "history-test.png?attach")))
    (((download-test--is "history-test.png") . ("done" t)))
    :within 20)
   ((progn (gecko-download-remove (download-test--get "history-test.png"))
           (download-test--take ?y)
           (gecko-open (concat download-test--site "history-test.png?attach")))
    (((download-test--is "history-test.png") . ("done" t))
     ((directory-files gecko-download-directory nil "history")
      . ("history-test(1).png" "history-test.png")))
    :within 20)
   ;; Gecko stays for a download when its last page closes, and goes once
   ;; that is over.
   ((progn (setq gecko-download-ask nil)
           (gecko-download (concat download-test--site "slow.bin"))
           (kill-buffer (gecko-test-buffer)))
    (((car (download-test--is "slow(1).bin")) . "running")
     ((and gecko--processes t) . t)))
   (nil
    (((download-test--size "slow(1).bin") . 4194304)
     (gecko--processes . nil))
    :within 30)))

;;; download-test.el ends here
