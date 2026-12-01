;;; gecko-sleep.el --- Pages that sleep, without a session  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A page that sleeps has its buffer, its title and its address but no
;; session in Gecko, so none of its memory, as a tab that Firefox unloaded.
;; It wakes when a window shows it: a session opens and takes up the state
;; the old one had, which is the history to go back and forward in, where
;; the page was scrolled to and what its fields held.  A page that loads
;; anew does not have what it kept only in memory, nor its connections.
;;
;; `gecko-sleep' puts a page to sleep and `gecko-sleep-others' all that no
;; window shows.  Those sleep by themselves once none has shown them for
;; `gecko-sleep-after' minutes, but not, as in Firefox, a page that is
;; heard, one that uses the camera or the microphone, or one whose video
;; shows in a page of its own.  Heard is what plays sound of three seconds
;; or more: Gecko does not count shorter ones, as a chime.

;;; Code:

(require 'gecko)

(defvar gecko--recording)
(defvar gecko--video)
(defvar gecko--video-of)
(defvar gecko--extension-popup)

(defcustom gecko-sleep-after 30
  "Minutes after which a page no window shows sleeps, or nil for never."
  :type '(choice natnum (const :tag "Never" nil))
  :group 'gecko)

(defvar-local gecko--state nil
  "The state of the page's session as Gecko last told it, a hash table.
It is what GeckoView:RestoreState takes: history, scrolldata, formdata.")

(defvar-local gecko--shown nil
  "When a window last showed the page, in seconds since the epoch.")

(add-to-list 'gecko--mode-line '(gecko--asleep " Asleep") t)

;; The session tells what changed: of the history, the entries after
;; fromIdx, all of them when that is -1.  GeckoSession.java keeps it so.
(gecko--on "GeckoView:StateUpdated"
           (lambda (_event data _message)
             (let ((data (gethash "data" data)))
               (unless gecko--state
                 (setq gecko--state (make-hash-table :test #'equal)))
               (pcase (gethash "historychange" data)
                 ((and (pred hash-table-p) change)
                  (let ((kept (and-let* ((history (gethash "history" gecko--state)))
                                (gethash "entries" history)))
                        (from (gethash "fromIdx" change)))
                    (puthash "entries"
                             (vconcat (seq-take kept (min (1+ from) (length kept)))
                                      (gethash "entries" change))
                             change)
                    (remhash "fromIdx" change)
                    (puthash "history" change gecko--state))))
               (pcase (gethash "scroll" data)
                 ((and (pred hash-table-p) scroll)
                  (puthash "scrolldata" scroll gecko--state)))
               (pcase (gethash "formdata" data)
                 ((and (pred hash-table-p) formdata)
                  (puthash "formdata" formdata gecko--state))))))

(defun gecko--sleeper-p (page)
  "Return non-nil if PAGE may sleep: an open page that no window shows."
  (with-current-buffer page
    (and gecko--view
         (not gecko--video-of)
         (not (eq page gecko--extension-popup))
         (not gecko--inhibit-sleep)
         (not (get-buffer-window page t)))))

(defun gecko--slept (page)
  "Note that PAGE sleeps, and wake it if a window shows it by now."
  (with-current-buffer page
    (gecko--view-forget)
    (setq gecko--asleep t
          gecko--view nil
          gecko--size nil
          gecko--field nil
          gecko--field-insert nil)
    (with-silent-modifications
      (remove-text-properties (point-min) (point-max) '(display nil)))
    (force-mode-line-update))
  (gecko--place))

(defun gecko--wake ()
  "Open a session for the current page, which sleeps, as its last one was."
  (setq gecko--asleep nil)
  (gecko--open-session (current-buffer))
  (if (and gecko--state (gethash "history" gecko--state))
      (gecko--event "GeckoView:RestoreState" gecko--state)
    (gecko--event "GeckoView:LoadUri" `((uri . ,gecko--url) (flags . 0))))
  (force-mode-line-update))

(defun gecko-sleep (page)
  "Put PAGE, which no window shows, to sleep; see the Commentary of this file."
  (interactive
   (list (get-buffer
          (completing-read
           "Put to sleep: "
           (or (mapcar #'buffer-name
                       (seq-filter #'gecko--sleeper-p
                                   (hash-table-values gecko--pages)))
               (user-error "No page to put to sleep"))
           nil t))))
  (gecko--send `((t . "sleep") (id . ,(buffer-local-value 'gecko--id page)))))

(defun gecko-sleep-others ()
  "Put the pages that no window shows to sleep."
  (interactive)
  (mapc #'gecko-sleep
        (seq-filter #'gecko--sleeper-p (hash-table-values gecko--pages))))

(defun gecko--sleep-idle ()
  "Put to sleep the pages no window has shown for `gecko-sleep-after' minutes.
Gecko leaves one that is heard awake."
  (let ((now (float-time)))
    (dolist (page (hash-table-values gecko--pages))
      (with-current-buffer page
        (cond ((or (not gecko--shown) (not (gecko--sleeper-p page)))
               (setq gecko--shown now))
              ((and gecko-sleep-after
                    (> (- now gecko--shown) (* 60 gecko-sleep-after))
                    (not gecko--recording)
                    (not (buffer-live-p gecko--video)))
               (gecko--send `((t . "sleep") (id . ,gecko--id)
                              (quiet . t)))))))))

(defvar gecko--sleep-timer (run-with-timer 60 60 #'gecko--sleep-idle)
  "The timer that puts idle pages to sleep.")

(provide 'gecko-sleep)

;;; gecko-sleep.el ends here
