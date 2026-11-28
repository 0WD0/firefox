;;; menu-test.el --- The context menu of a page  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test menu'.  The page has a link, an
;; image, selected text and a field at places of their own; a right click
;; on each brings a menu of Emacs's, whose items are read from its buffer
;; and chosen with keys, as a user of the keyboard would.

;;; Code:

(require 'gecko-test)

(defun menu-test--right (x y)
  "Right-click at X, Y of the page."
  (gecko-test-click x y 'right))

(defun menu-test--items ()
  "Return the labels of the menu that shows, without its lines."
  (when-let* ((buffer (get-buffer " *Wayland popup*")))
    (with-current-buffer buffer
      (seq-remove #'string-empty-p
                  (mapcar #'string-trim
                          (split-string (buffer-substring-no-properties
                                         (point-min) (point-max))
                                        "\n" t))))))

(defun menu-test--choose (label)
  "Choose the item LABEL of the menu that shows, from the keyboard."
  (apply #'gecko-test-feed
         `(home ,@(make-list (seq-position (menu-test--items) label) 'down)
                return)))

(defun menu-test--at-p (x y)
  "Return whether the menu shows at X, Y of the page, give or take its border."
  (pcase-let ((`(,left ,top) (menu-test--where)))
    (and left (<= (abs (- left x)) 10) (<= (abs (- top y)) 10))))

(defun menu-test--where ()
  "Return where the menu shows, in pixels of the page."
  (when-let* ((menu (seq-find (lambda (frame)
                                (frame-parameter frame 'wayland--popup))
                              (frame-list))))
    (pcase-let ((`(,left ,top) (gecko-test-origin))
                (`(,x . ,y) (frame-position menu)))
      (list (- x left) (- y top)))))

(defun menu-test--page (suffix)
  "Return the page whose address ends in SUFFIX, if one does."
  (seq-find (lambda (page)
              (string-suffix-p suffix (buffer-local-value 'gecko--url page)))
            (hash-table-values gecko--pages)))

(defun menu-test--title (suffix)
  "Return the title of the page whose address ends in SUFFIX, if one does."
  (when-let* ((page (menu-test--page suffix)))
    (buffer-local-value 'gecko--title page)))

(defun menu-test--copied-url-p ()
  "Return whether the page's address is what was copied last."
  (equal (current-kill 0) (gecko-test-local 'gecko--url)))

(gecko-test-run
 '(;; The page has the frame to itself.  Until Gecko draws it that large,
   ;; Emacs stretches what it drew last, and a click goes where that shows:
   ;; the picture's top edge is in place once it is no longer stretched.
   ((delete-other-windows)
    (((gecko-test-page-pixel 60 82) . (32 144 96))))
   ;; Selected text is copied, or searched for.
   ((progn (setq gecko-search-url (concat (gecko-test-local 'gecko--url)
                                          "?q=%s"))
           (menu-test--right 60 183))
    (((menu-test--items)
      . ("Copy" "Search for “Wombats are marsupials.”" "Inspect"))
     ((menu-test--at-p 60 183) . t)))
   ((menu-test--choose "Copy")
    (((menu-test--items) . nil)
     ((current-kill 0) . "Wombats are marsupials.")))
   ((menu-test--right 60 183)
    (((length (menu-test--items)) . 3)))
   ((menu-test--choose "Search for “Wombats are marsupials.”")
    (((string-suffix-p "?q=Wombats%20are%20marsupials."
                       (buffer-local-value 'gecko--url (window-buffer)))
      . t)))
   ;; A link, with the selection still there.
   ((switch-to-buffer (gecko-test-buffer))
    (((eq (window-buffer) (gecko-test-buffer)) . t)))
   ((menu-test--right 50 32)
    (((menu-test--items)
      . ("Open Link in New Page" "Open Link in Background"
         "Open Link in Other Window" "Open Link in New Frame"
         "Bookmark Link" "Download Link" "Send Link to Device" "Copy Link"
         "Copy" "Search for “Wombats are marsupials.”" "Inspect"))))
   ((menu-test--choose "Copy Link")
    (((string-suffix-p "menu-test.html?burrow" (current-kill 0)) . t)))
   ((menu-test--right 50 32)
    (((length (menu-test--items)) . 11)))
   ;; It opens as the page would open it, which it comes from.
   ((menu-test--choose "Open Link in Background")
    (((equal (menu-test--title "?burrow")
             (concat "Burrow from " (gecko-test-local 'gecko--url)))
      . t)
     ((get-buffer-window (menu-test--page "?burrow")) . nil)))
   ;; An image: its address, and the picture, which goes to the clipboard.
   ((menu-test--right 60 110)
    (((seq-take (menu-test--items) 4)
      . ("Open Image in New Page" "Save Image" "Copy Image"
         "Copy Image Address"))))
   ((menu-test--choose "Copy Image Address")
    (((string-suffix-p "history-test.png" (current-kill 0)) . t)))
   ((menu-test--right 60 110)
    (((length (menu-test--items)) . 7)))
   ((menu-test--choose "Copy Image")
    (((and (memq 'image/png (append (gui-get-selection 'CLIPBOARD 'TARGETS)
                                    nil))
           t)
      . t)))
   ;; A field has Gecko's editing commands, and no others.
   ((menu-test--right 100 245)
    (((menu-test--items)
      . ("Undo" "Redo" "Cut" "Copy" "Paste" "Delete" "Select All"
         "Inspect"))))
   ((menu-test--choose "Select All")
    (((with-current-buffer "*gecko field*"
        (and (region-active-p)
             (buffer-substring (region-beginning) (region-end))))
      . "Bare-nosed")))
   ;; Nothing else, the page.
   ((progn (with-current-buffer (gecko-test-buffer) (gecko-leave-field))
           (menu-test--right 400 400))
    (((menu-test--items)
      . ("Back" "Forward" "Reload" "Bookmark Page" "Send Page to Device"
         "Copy Page Address" "Inspect"))))
   ((menu-test--choose "Copy Page Address")
    (((menu-test--copied-url-p) . t)))
   ;; Escape leaves the menu and does nothing.
   ((menu-test--right 400 400)
    (((length (menu-test--items)) . 7)))
   ((gecko-test-feed 'escape)
    (((menu-test--items) . nil)
     ((menu-test--copied-url-p) . t)))
   ;; Inspecting shows the page's DevTools.
   ((menu-test--right 400 400)
    (((length (menu-test--items)) . 7)))
   ((menu-test--choose "Inspect")
    (((seq-some (lambda (page)
                  (string-prefix-p "Toolbox - Tab / Wombat field notes"
                                   (or (buffer-local-value 'gecko--title page)
                                       "")))
                (hash-table-values gecko--pages))
      . t))
    :within 20)))

;;; menu-test.el ends here
