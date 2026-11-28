;;; gecko-menu.el --- The context menu of a page  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A right click in a page, or the context menu key, asks for a menu of
;; what it is on, as in Firefox and Chromium.  Gecko says what that is:
;; a link, an image, a video or a sound, selected text, a field, and the
;; page.  The menu is made as `context-menu-mode' makes Emacs's, by the
;; functions of `gecko-context-menu-functions', each of which adds the
;; items of one kind of thing; it shows where the click was.  A page that
;; has a menu of its own keeps the click from Gecko, and this one does not
;; show.
;;
;; The items are Emacs's commands on what was clicked: a link opens in a
;; new page as the page's own does, in the background, in another window
;; or frame, and is copied, downloaded or bookmarked; an image, a video or
;; a sound opens in a page of its own, is copied, downloaded or has its
;; address copied, and a video shows in a page of its own; selected text
;; is copied or searched for with `gecko-search'; a field has Gecko's
;; editing commands; the page goes back, forward or loads again, is
;; bookmarked or has its address copied.  What was clicked can be
;; inspected with Firefox's DevTools.  The focused field that Emacs shows
;; in the page is Emacs's, and so are the clicks on it.

;;; Code:

(require 'gecko)

(declare-function gecko-devtools-inspect "gecko-devtools" (target))
(declare-function gecko-download "gecko-downloads" (url))
(declare-function gecko-picture-in-picture "gecko-video" ())
(declare-function gecko--tab-url-p "gecko-account" (url &optional reader))
(declare-function gecko-send-tab-to-device "gecko-account" (url &optional title))

(defcustom gecko-context-menu-functions
  '(gecko-context-menu-link gecko-context-menu-media
    gecko-context-menu-selection gecko-context-menu-field
    gecko-context-menu-page gecko-context-menu-inspect)
  "Functions that make the context menu of a page.
Each is called with the menu so far, a keymap, and what the menu is
for, a hash table of Gecko's (see `gecko-context'), in the page's
buffer, and returns the menu, as those of `context-menu-functions'."
  :type '(repeat function))

(defun gecko-context (context key)
  "Return the value of KEY in CONTEXT, what a page's context menu is for.
KEY is \"uri\", the link's address; \"linkText\"; \"elementType\", the
class of the element, such as \"HTMLImageElement\"; \"elementSrc\", the
address of an image, a video or a sound; \"selection\", the text
selected; \"editable\", whether it is a field; \"title\" or \"alt\"; or
\"target\", which finds the element again.  Nil if it has none."
  (let ((value (gethash key context)))
    (unless (memq value '(:null :false))
      value)))

(defun gecko--context-item (menu label function &rest arguments)
  "Add to MENU the item LABEL, which calls FUNCTION with ARGUMENTS."
  (define-key-after menu (vector (intern label))
    `(menu-item ,label ,(lambda () (interactive) (apply function arguments)))))

(defun gecko--context-separator (menu)
  "Add a line to MENU before what comes after, unless it is empty."
  (when (cdr menu)
    (define-key-after menu (vector (gensym "separator")) menu-bar-separator)))

(defun gecko-context-menu-link (menu context)
  "Add to MENU the items of the link CONTEXT is on, if any."
  (when-let* ((url (gecko-context context "uri")))
    (gecko--context-separator menu)
    (gecko--context-item menu "Open Link in New Page"
                         #'gecko--open-link url 'foreground)
    (gecko--context-item menu "Open Link in Background"
                         #'gecko--open-link url 'background)
    (gecko--context-item menu "Open Link in Other Window"
                         #'gecko--open-link url 'other)
    (gecko--context-item menu "Open Link in New Frame"
                         #'gecko--open-link url 'window)
    (gecko--context-item menu "Bookmark Link"
                         (lambda ()
                           (gecko-bookmark
                            url (read-string "Title: "
                                             (gecko-context context "linkText")))))
    (gecko--context-item menu "Download Link" #'gecko-download url)
    (when (gecko--tab-url-p url t)
      (gecko--context-item menu "Send Link to Device" #'gecko-send-tab-to-device
                           url (gecko-context context "linkText")))
    (gecko--context-item menu "Copy Link" #'gecko--context-copy url))
  menu)

(defun gecko-context-menu-media (menu context)
  "Add to MENU the items of the image, video or sound CONTEXT is on, if any."
  (when-let* ((url (gecko-context context "elementSrc")))
    (let ((kind (pcase (gecko-context context "elementType")
                  ("HTMLImageElement" "Image")
                  ("HTMLVideoElement" "Video")
                  (_ "Audio"))))
      (gecko--context-separator menu)
      (when (equal kind "Video")
        (gecko--context-item menu "Watch in Picture-in-Picture"
                             #'gecko-picture-in-picture))
      (gecko--context-item menu (format "Open %s in New Page" kind)
                           #'gecko--open-link url 'foreground)
      (gecko--context-item menu (format "Save %s" kind) #'gecko-download url)
      (when (equal kind "Image")
        (gecko--context-item menu "Copy Image" #'gecko-command "cmd_copyImage"))
      (gecko--context-item menu (format "Copy %s Address" kind)
                           #'gecko--context-copy url)))
  menu)

(defun gecko-context-menu-selection (menu context)
  "Add to MENU the items of the text selected, if CONTEXT has some.
In a field, its own items have it."
  (when-let* ((text (gecko-context context "selection"))
              ((not (gecko-context context "editable"))))
    (gecko--context-separator menu)
    (gecko--context-item menu "Copy" #'gecko-command "cmd_copy")
    (gecko--context-item menu
                         (format "Search for “%s”"
                                 (truncate-string-to-width
                                  (string-clean-whitespace text) 30 nil nil t))
                         #'gecko-search (string-clean-whitespace text)))
  menu)

(defun gecko-context-menu-field (menu context)
  "Add to MENU the editing items of the field CONTEXT is in, if it is."
  (when (gecko-context context "editable")
    (gecko--context-separator menu)
    (pcase-dolist (`(,label . ,command)
                   '(("Undo" . "cmd_undo") ("Redo" . "cmd_redo")
                     ("Cut" . "cmd_cut") ("Copy" . "cmd_copy")
                     ("Paste" . "cmd_paste") ("Delete" . "cmd_delete")
                     ("Select All" . "cmd_selectAll")))
      (gecko--context-item menu label #'gecko-command command)))
  menu)

(defun gecko-context-menu-page (menu context)
  "Add to MENU the items of the page, if CONTEXT is on nothing else."
  (unless (or (gecko-context context "uri")
              (gecko-context context "elementSrc")
              (gecko-context context "selection")
              (gecko-context context "editable"))
    (gecko--context-separator menu)
    (gecko--context-item menu "Back" #'gecko-back)
    (gecko--context-item menu "Forward" #'gecko-forward)
    (gecko--context-item menu "Reload" #'gecko-reload)
    (gecko--context-item menu "Bookmark Page"
                         (lambda ()
                           (gecko-bookmark gecko--url
                                           (read-string "Title: " gecko--title))))
    (when (gecko--tab-url-p gecko--url t)
      (gecko--context-item menu "Send Page to Device" #'gecko-send-tab-to-device
                           gecko--url gecko--title))
    (gecko--context-item menu "Copy Page Address" #'gecko-copy-link))
  menu)

(defun gecko-context-menu-inspect (menu context)
  "Add to MENU the item that inspects what CONTEXT is on."
  (gecko--context-separator menu)
  (gecko--context-item menu "Inspect" #'gecko-devtools-inspect
                       (gecko-context context "target"))
  menu)

(defun gecko--context-copy (text)
  "Put TEXT in the kill ring."
  (kill-new text)
  (message "%s" text))

(defun gecko--context-menu (page context)
  "Show the context menu of PAGE for CONTEXT."
  (when (buffer-live-p page)
    (with-current-buffer page
      (let ((menu (make-sparse-keymap))
            (window (gecko--window)))
        (dolist (function gecko-context-menu-functions)
          (setq menu (funcall function menu context)))
        (when (and window (cdr menu))
          (pcase-let ((`(,left ,top . ,_) (window-body-pixel-edges window)))
            ;; Gecko's pixels are the window's.
            ;; Leaving the menu quits it.
            (ignore-error quit
              (popup-menu menu
                          (list (list (+ left (round (gecko-context context "x")))
                                      (+ top (round (gecko-context context "y"))))
                                (window-frame window))))))))))

(gecko--on "GeckoView:ContextMenu"
           (lambda (_event data _message)
             ;; Not from the process's filter, where Emacs cannot wait.
             (run-at-time 0 nil #'gecko--context-menu (current-buffer) data)))

(provide 'gecko-menu)

;;; gecko-menu.el ends here
