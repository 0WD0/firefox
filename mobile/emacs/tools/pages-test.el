;;; pages-test.el --- drive pages-test.html through gecko.el  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test pages'.  It opens pages the ways
;; a page and the user can.  The steps name the buffers they act on, as
;; the selected window's is not always the one meant.

;;; Code:

(require 'gecko-test)

(defvar pages-test--heard nil "The opener's address, which counts what it heard.")

(defun pages-test--names ()
  "Return the names of the pages, sorted."
  (sort (mapcar #'buffer-name (hash-table-values gecko--pages))))

(defun pages-test--message ()
  "Return the echo area's message, with the address of this page cut."
  (replace-regexp-in-string "file:[^?]*" "" (or (current-message) "")))

(defun pages-test--url ()
  (buffer-local-value 'gecko--url (gecko-test-buffer)))

(defun pages-test--shown ()
  "Return the name of the selected window's buffer."
  (buffer-name (window-buffer)))

(defun pages-test--other-buffer ()
  "Select a new window with a buffer that is no page, in a colour of its own."
  (select-window (split-window-below))
  (switch-to-buffer (get-buffer-create "pages-test"))
  (face-remap-set-base 'default :background "#204060"))

(defun pages-test--pixel ()
  "Return the colour of a pixel of the frame that the pages leave white."
  (gecko-test-pixel 400 300))

(defconst pages-test-steps
  '((nil
     (((pages-test--names) . ("*gecko: opener*"))
      ((pages-test--pixel) . (255 255 255))))
    ;; The picture of a page goes with the window that shows it.
    ((progn (pages-test--other-buffer)
            (delete-other-windows))
     (((pages-test--shown) . "pages-test")
      ((pages-test--pixel) . (32 64 96))))
    ((switch-to-buffer (gecko-test-buffer))
     (((pages-test--pixel) . (255 255 255))))
    ;; A link to a new window opens a page in front, in the opener's window.
    ((gecko-test-click 60 35)
     (((pages-test--names) . ("*gecko: blank visible*" "*gecko: opener*"))
      ((pages-test--shown) . "*gecko: blank visible*")
      ((length (window-list)) . 1)))
    ;; Closing it shows the opener again, the window's buffer before.
    ((kill-buffer (window-buffer))
     (((pages-test--names) . ("*gecko: opener*"))
      ((pages-test--shown) . "*gecko: opener*")))
    ;; The middle button opens a link behind, where it draws nothing, and
    ;; says so.
    ((gecko-test-click 60 85 'middle)
     (((pages-test--names) . ("*gecko: opener*" "*gecko: plain hidden*"))
      ((pages-test--shown) . "*gecko: opener*")
      ((pages-test--message) . "Opened ?page=plain in the background")))
    ;; Shown, it draws.
    ((switch-to-buffer "*gecko: plain hidden*")
     (((pages-test--shown) . "*gecko: plain visible*")))
    ;; Its picture goes too when the page is closed and its window goes
    ;; before showing anything else.
    ((progn (pages-test--other-buffer)
            (kill-buffer "*gecko: plain visible*")
            (delete-other-windows))
     (((pages-test--names) . ("*gecko: opener*"))
      ((pages-test--pixel) . (32 64 96))))
    ((switch-to-buffer (gecko-test-buffer))
     (((pages-test--shown) . "*gecko: opener*")
      ((pages-test--pixel) . (255 255 255))))
    ;; A script's new window opens in front too, and runs.
    ((gecko-test-click 60 185)
     (((pages-test--shown) . "*gecko: tab visible*")
      ((length (window-list)) . 1)
      ((and (string-match-p "#[0-9]+\\'" (pages-test--url)) t) . t)))
    ((kill-buffer (window-buffer))
     (((pages-test--shown) . "*gecko: opener*")))
    ;; Its buffer killed, it is gone, and the opener hears no more of it.
    ((setq pages-test--heard (pages-test--url))
     (((equal (pages-test--url) pages-test--heard) . t)))
    ;; One it gives window features to is a popup, in another window.
    ((gecko-test-click 60 135)
     (((pages-test--shown) . "*gecko: popup visible*")
      ((length (window-list)) . 2)
      ((buffer-name (window-buffer (next-window))) . "*gecko: opener*")))
    ((progn (kill-buffer (window-buffer))
            (delete-other-windows)
            (switch-to-buffer (gecko-test-buffer)))
     (((pages-test--names) . ("*gecko: opener*"))))
    ;; A page closes itself.
    ((gecko-test-click 60 235)
     (((pages-test--shown) . "*gecko: closer visible*")))
    (nil
     (((pages-test--names) . ("*gecko: opener*"))
      ((pages-test--shown) . "*gecko: opener*")))
    ;; Link hints open a link behind, labelled s as the second one.
    ((progn (setq unread-command-events (list ?s))
            (with-current-buffer (gecko-test-buffer)
              (gecko-follow-hint-in-background)))
     (((pages-test--names) . ("*gecko: opener*" "*gecko: plain hidden*"))
      ((pages-test--shown) . "*gecko: opener*")
      ((pages-test--message) . "Opened ?page=plain in the background")))
    ;; Typing the address of a page switches to it.
    ((with-current-buffer (gecko-test-buffer)
       (gecko-open (buffer-local-value
                         'gecko--url (get-buffer "*gecko: plain hidden*"))))
     (((pages-test--shown) . "*gecko: plain visible*")))))

(gecko-test-run pages-test-steps)

;;; pages-test.el ends here
