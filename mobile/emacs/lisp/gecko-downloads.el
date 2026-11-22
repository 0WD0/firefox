;;; gecko-downloads.el --- What Gecko downloads  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Gecko downloads what a page offers as a file and what it cannot show,
;; as Firefox does, and `gecko-download' has it download an address.  The
;; files go to `gecko-download-directory' under names of no file there,
;; unless `gecko-download-ask' has each one asked for.
;;
;; `gecko-downloads' lists them, those of earlier runs among them, which
;; Gecko keeps with its history, and the commands gecko-download-... act
;; on the one of the list's line, or one read: to cancel, pause and resume
;; it, to let through one Gecko kept back, to open its file, show it in
;; Dired, delete it, and to take the download off the list.  The echo area
;; tells of a download that begins or ends, and the mode lines show how
;; far those under way are.
;;
;; Gecko stays for its downloads when its last page closes, and those
;; unfinished when it stops go on when it next runs.

;;; Code:

(require 'gecko)
(require 'xdg)

(defcustom gecko-download-directory nil
  "The directory downloads go to, or nil for the user's own for them."
  :type '(choice (const :tag "The user's directory for downloads" nil)
                 directory)
  :group 'gecko)

(defcustom gecko-download-ask nil
  "Whether to ask for the file of each download.
Otherwise it goes to `gecko-download-directory' under the name it
suggests, changed so as to be of no file there."
  :type 'boolean
  :group 'gecko)

(defvar gecko--downloads (make-hash-table)
  "The downloads Gecko told of, hash tables as EmacsDownloads.sys.mjs has
them, by their ids.")

(defvar gecko--download-timer nil "The timer that shows the list anew.")

(defun gecko--download-name (download)
  (file-name-nondirectory (gethash "path" download)))

(defun gecko--downloading-p ()
  "Return whether a download is under way."
  (seq-some (lambda (download) (equal (gethash "state" download) "running"))
            (hash-table-values gecko--downloads)))

;;;; Where they go

(defun gecko--download-directory ()
  (file-name-as-directory
   (expand-file-name (or gecko-download-directory (xdg-user-dir "DOWNLOAD")
                         "~/Downloads"))))

(defun gecko--download-target (name)
  "Return where the download that suggests NAME goes, or nil for nowhere.
It is what Emacs:Downloads:Where is answered: the path, and whether the
name is to change to that of no file."
  (let ((directory (gecko--download-directory)))
    (make-directory directory t)
    (if (not gecko-download-ask)
        `((path . ,(concat directory name)) (unique . t))
      (let ((file (expand-file-name
                   (read-file-name (format "Save %s as: " name)
                                   directory nil nil name))))
        (when (file-directory-p file)
          (setq file (expand-file-name name file)))
        (and (or (not (file-exists-p file))
                 (y-or-n-p (format "Write over %s? " file)))
             `((path . ,file) (unique . :false)))))))

(gecko--on "Emacs:Downloads:Where"
           (lambda (_event data message)
             ;; Not while Emacs reads from Gecko.
             (run-at-time
              0 nil
              (lambda ()
                (gecko--reply
                 message
                 (or (condition-case nil
                         (gecko--download-target (gethash "name" data))
                       (quit nil))
                     :null))))))

;;;###autoload
(defun gecko-download (url)
  "Download URL, by default the address of the page."
  (interactive (list (gecko--read-url "Download: " gecko--url)))
  (let* ((name (file-name-nondirectory
                (url-unhex-string (car (url-path-and-query
                                        (url-generic-parse-url url))))))
         (target (gecko--download-target
                  (if (equal name "") "index.html" name))))
    (when target
      (gecko--fetch "Emacs:Downloads:Start" `((url . ,url) ,@target)))))

;;;; What Gecko tells of them

(defun gecko--download-changed (download)
  "Take up DOWNLOAD, which is new or not as it was, and tell of it."
  (let* ((id (gethash "id" download))
         (old (gethash id gecko--downloads))
         (state (gethash "state" download))
         (name (gecko--download-name download)))
    (puthash id download gecko--downloads)
    (unless (equal state (and old (gethash "state" old)))
      (pcase state
        ("running" (message "Downloading %s" name))
        ("done" (message "Downloaded %s" name))
        ("failed" (message "The download of %s failed: %s" name
                           (gethash "error" download)))
        ("blocked" (message "Gecko kept back the download of %s" name)))
      ;; Once Gecko has written down how it ended.
      (unless (equal state "running")
        (run-at-time 5 nil #'gecko--rest)))
    (gecko--downloads-show)))

(gecko--on "Emacs:Downloads:Changed"
           (lambda (_event data _message) (gecko--download-changed data)))
(gecko--on "Emacs:Downloads:Removed"
           (lambda (_event data _message)
             (remhash (gethash "id" data) gecko--downloads)
             (gecko--downloads-show)))

(defun gecko--downloads-list ()
  "Ask Gecko for its downloads, of which it tells from then on."
  (gecko--request
   "Emacs:Downloads:List" :null
   (lambda (answer ok)
     (when ok
       (clrhash gecko--downloads)
       (seq-doseq (download answer)
         (puthash (gethash "id" download) download gecko--downloads))
       (gecko--downloads-show)))))

(add-hook 'gecko--connect-hook #'gecko--downloads-list)
(add-hook 'gecko--quit-hook (lambda ()
                              (clrhash gecko--downloads)
                              (gecko--downloads-show)))

;; Gecko stays for its downloads, and for their list, which is its.
(add-hook 'gecko--busy-functions #'gecko--downloading-p)
(add-hook 'gecko--busy-functions
          (lambda () (get-buffer "*gecko downloads*")))

(defun gecko--downloads-query ()
  "Ask whether to leave Emacs while Gecko downloads."
  (or (not (gecko--downloading-p))
      (yes-or-no-p "Gecko is downloading; stop it and leave? ")))

(add-hook 'kill-emacs-query-functions #'gecko--downloads-query)

;;;; The mode lines

(add-to-list 'global-mode-string '(:eval (gecko--downloads-progress)) t)

(defun gecko--downloads-progress ()
  "Return how many downloads are under way and how far, or nil for none."
  (let ((count 0) (current 0) (total 0))
    (dolist (download (hash-table-values gecko--downloads))
      (when (equal (gethash "state" download) "running")
        (cl-incf count)
        (when (numberp (gethash "total" download))
          (cl-incf current (gethash "current" download))
          (cl-incf total (gethash "total" download)))))
    (and (> count 0)
         (format " ↓%d%s" count
                 (if (> total 0) (format " %d%%" (/ (* 100 current) total))
                   "")))))

;;;; The list

(defun gecko--download-entry (download)
  (let ((current (gethash "current" download))
        (total (gethash "total" download))
        (state (gethash "state" download)))
    (list (gethash "id" download)
          (vector (gecko--download-name download)
                  (if (and (numberp total) (> total 0)
                           (member state '("running" "paused")))
                      (format "%d%%" (/ (* 100 current) total))
                    "")
                  (cond ((numberp total) (file-size-human-readable total))
                        ((numberp current) (file-size-human-readable current))
                        (t ""))
                  (if (equal state "running")
                      (concat (file-size-human-readable
                               (gethash "speed" download))
                              "/s")
                    "")
                  state
                  (or (url-host (url-generic-parse-url
                                 (gethash "url" download)))
                      "")))))

(defun gecko--downloads-print ()
  "Show the list of downloads as it is now, the latest first."
  (setq gecko--download-timer nil)
  (when-let* ((buffer (get-buffer "*gecko downloads*")))
    (with-current-buffer buffer
      (setq tabulated-list-entries
            (mapcar #'gecko--download-entry
                    (sort (hash-table-values gecko--downloads)
                          :key (lambda (download) (gethash "start" download))
                          :reverse t)))
      (tabulated-list-print t))))

(defun gecko--downloads-show ()
  "Show the list and the mode lines anew soon."
  (force-mode-line-update t)
  (unless gecko--download-timer
    (setq gecko--download-timer
          (run-at-time 0.3 nil #'gecko--downloads-print))))

(define-derived-mode gecko-downloads-mode tabulated-list-mode "Downloads"
  "Major mode of the list of Gecko's downloads."
  (setq tabulated-list-format [("Name" 36 nil) ("" 5 nil :right-align t)
                               ("Size" 9 nil :right-align t)
                               ("Speed" 11 nil :right-align t)
                               ("State" 10 nil) ("From" 0 nil)])
  (add-hook 'tabulated-list-revert-hook #'gecko--downloads-list nil t)
  ;; Once the buffer is gone.
  (add-hook 'kill-buffer-hook (lambda () (run-at-time 0 nil #'gecko--rest))
            nil t)
  (tabulated-list-init-header))

;;;###autoload
(defun gecko-downloads ()
  "Show the list of Gecko's downloads, starting Gecko for it if need be."
  (interactive)
  (with-current-buffer (get-buffer-create "*gecko downloads*")
    (unless (derived-mode-p 'gecko-downloads-mode)
      (gecko-downloads-mode))
    (pop-to-buffer (current-buffer)))
  (if gecko--processes
      (gecko--downloads-print)
    (gecko--start gecko-program gecko-profile-directory)))

(defun gecko--read-download (prompt)
  "Return the download of the list's line, or one read with PROMPT."
  (if-let* ((id (and (derived-mode-p 'gecko-downloads-mode)
                     (tabulated-list-get-id))))
      (gethash id gecko--downloads)
    (let ((downloads
           (mapcar (lambda (download)
                     (cons (format "%s (%s)" (gecko--download-name download)
                                   (gethash "state" download))
                           download))
                   (hash-table-values gecko--downloads))))
      (unless downloads
        (user-error "Gecko has no downloads"))
      (cdr (assoc (completing-read prompt downloads nil t) downloads)))))

(defun gecko--download-do (download action)
  "Have Gecko do ACTION, of Emacs:Downloads:Do, to DOWNLOAD."
  (gecko--request "Emacs:Downloads:Do"
                  `((id . ,(gethash "id" download)) (action . ,action))
                  (lambda (answer ok)
                    (unless ok
                      (message "%s" answer)))))

(defun gecko-download-cancel (download)
  "Stop DOWNLOAD and drop what there is of it."
  (interactive (list (gecko--read-download "Cancel the download: ")))
  (gecko--download-do download "cancel"))

(defun gecko-download-pause (download)
  "Stop DOWNLOAD and keep what there is of it."
  (interactive (list (gecko--read-download "Pause the download: ")))
  (gecko--download-do download "pause"))

(defun gecko-download-resume (download)
  "Go on with DOWNLOAD, or try anew one that failed or was cancelled."
  (interactive (list (gecko--read-download "Resume the download: ")))
  (gecko--download-do download "resume"))

(defun gecko-download-unblock (download)
  "Let through DOWNLOAD, which Gecko kept back."
  (interactive (list (gecko--read-download "Let through the download: ")))
  (when (or (not (called-interactively-p 'any))
            (yes-or-no-p (format "Gecko kept back %s: %s.  Keep the file? "
                                 (gecko--download-name download)
                                 (gethash "error" download))))
    (gecko--download-do download "unblock")))

(defun gecko-download-remove (download)
  "Take DOWNLOAD off the list and out of the history; its file stays."
  (interactive (list (gecko--read-download "Forget the download: ")))
  (gecko--download-do download "remove"))

(defun gecko-download-delete-file (download)
  "Delete the file of DOWNLOAD, which stays on the list."
  (interactive (list (gecko--read-download "Delete the file of: ")))
  (when (or (not (called-interactively-p 'any))
            (y-or-n-p (format "Delete %s? " (gethash "path" download))))
    (gecko--download-do download "delete")))

(defun gecko-downloads-clear ()
  "Take off the list the downloads that are neither under way nor paused."
  (interactive)
  (dolist (download (hash-table-values gecko--downloads))
    (unless (member (gethash "state" download) '("running" "paused"))
      (gecko--download-do download "remove"))))

(defun gecko-download-open (download)
  "Visit the file of DOWNLOAD."
  (interactive (list (gecko--read-download "Open the file of: ")))
  (find-file (gethash "path" download)))

(defun gecko-download-open-externally (download)
  "Open the file of DOWNLOAD with the program the system has for it."
  (interactive (list (gecko--read-download "Open the file of: ")))
  (call-process "xdg-open" nil 0 nil (gethash "path" download)))

(defun gecko-download-dired (download)
  "Show the file of DOWNLOAD in Dired."
  (interactive (list (gecko--read-download "Show in Dired the file of: ")))
  (dired-jump nil (gethash "path" download)))

(defun gecko-download-copy-url (download)
  "Copy the address DOWNLOAD came from."
  (interactive (list (gecko--read-download "Copy the address of: ")))
  (kill-new (gethash "url" download))
  (message "%s" (current-kill 0)))

(provide 'gecko-downloads)

;;; gecko-downloads.el ends here
