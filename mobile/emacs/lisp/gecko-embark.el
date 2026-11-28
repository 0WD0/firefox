;;; gecko-embark.el --- Embark's actions on Gecko's places  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; What completion offers for an address is, to Embark, one of three
;; things, each with its actions:
;;
;; - a page that is open, which is its buffer: `gecko-embark-page-map' has
;;   Embark's actions on buffers, so switching to it in another window and
;;   killing it are there, and to show in another frame, to sleep, to be
;;   bookmarked and to have its address copied besides;
;; - a bookmark: `gecko-embark-bookmark-map';
;; - any other address, of the history or typed: `gecko-embark-url-map'.
;;
;; The last two have Embark's actions on URLs, and to be opened in this
;; page, a new one, in another window, in a frame or in the background, to
;; be bookmarked or to have the bookmark removed, to be forgotten alone or
;; with its site, to be downloaded, and to have the title or a link of
;; Org's copied.
;;
;; In the buffer of a page, the page is a target too, in the list of the
;; history the address of the line, and in the list of downloads the
;; download of the line, with `gecko-embark-download-map'.
;;
;; But for the action RET does, these maps bind no keys: the actions are
;; under events named for them, so that Embark lists them and its help
;; chooses among them, and the user binds keys in the maps.
;;
;; Loading `gecko' loads this once Embark is there.

;;; Code:

(require 'gecko)
(require 'embark)

(defun gecko-page-copy-url (page)
  "Copy the address of PAGE, a page's buffer or its name."
  (interactive (list (read-buffer "Copy the address of: " (current-buffer) t)))
  (kill-new (buffer-local-value 'gecko--url (get-buffer page)))
  (message "%s" (current-kill 0)))

(defun gecko-page-bookmark (page title)
  "Bookmark PAGE, a page's buffer or its name, as TITLE."
  (interactive
   (let ((page (read-buffer "Bookmark: " (current-buffer) t)))
     (list page
           (read-string "Title: "
                        (buffer-local-value 'gecko--title (get-buffer page))))))
  (gecko-bookmark (buffer-local-value 'gecko--url (get-buffer page)) title))

(defun gecko-page-send-to-device (page)
  "Send PAGE, a Gecko page buffer or its name, to another device."
  (interactive (list (read-buffer "Send page to device: " (current-buffer) t)))
  (with-current-buffer (get-buffer page)
    (gecko-send-tab-to-device gecko--url gecko--title)))

(defun gecko-send-url-to-device (url)
  "Send the address URL from Gecko's places to another device."
  (interactive (list (completing-read "Send address to device: " #'gecko--url-table)))
  ;; A history or bookmark address belongs to the regular profile, even
  ;; when its action was invoked from a private page.
  (let ((gecko--private nil))
    (gecko-send-tab-to-device url (gecko--place-title url))))

(defun gecko-embark--map (parent default &rest actions)
  "Return a keymap after PARENT where RET does DEFAULT, with ACTIONS.
Each of ACTIONS is under the event of its own name."
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map parent)
    (keymap-set map "RET" default)
    (dolist (action actions)
      (define-key map (vector action) action))
    map))

(defvar gecko-embark-url-map
  (gecko-embark--map embark-url-map #'gecko-browse
                     #'gecko-open #'gecko-browse #'gecko-browse-other-window
                     #'gecko-browse-other-frame #'gecko-browse-background
                     #'gecko-download #'gecko-send-url-to-device
                     #'gecko-bookmark #'gecko-forget #'gecko-forget-site
                     #'gecko-copy-title #'gecko-copy-org-link)
  "Embark's actions on an address of Gecko's history, or one typed.")

(defvar gecko-embark-bookmark-map
  (gecko-embark--map gecko-embark-url-map #'gecko-browse
                     #'gecko-remove-bookmark)
  "Embark's actions on a bookmark of Gecko's.
`gecko-bookmark' gives it another title.")

(defvar gecko-embark-page-map
  (gecko-embark--map embark-buffer-map #'switch-to-buffer
                     #'switch-to-buffer-other-frame
                     #'gecko-sleep #'gecko-page-bookmark #'gecko-page-copy-url
                     #'gecko-page-send-to-device)
  "Embark's actions on an open page, which is its buffer.")

(defvar gecko-embark-download-map
  (gecko-embark--map embark-general-map #'gecko-download-open
                     #'gecko-download-open #'gecko-download-open-externally
                     #'gecko-download-dired #'gecko-download-copy-url
                     #'gecko-download-pause #'gecko-download-resume
                     #'gecko-download-cancel #'gecko-download-unblock
                     #'gecko-download-delete-file #'gecko-download-remove)
  "Embark's actions on a download, a line of the list of Gecko's.
They act on the download of the line.")

(defun gecko-embark-target-download ()
  "Return the download of the list's line as a target of Embark's."
  (when-let* (((derived-mode-p 'gecko-downloads-mode))
              (download (gethash (tabulated-list-get-id) gecko--downloads)))
    `(gecko-download ,(gecko--download-name download)
                     ,(pos-bol) . ,(pos-eol))))

(defun gecko-embark-target-place ()
  "Return the address of the line of a list of places as a target of Embark's."
  (when-let* ((url (funcall gecko--url-function)))
    `(gecko-url ,url ,(pos-bol) . ,(pos-eol))))

(defun gecko-embark--refine (_type url)
  "Return what the address URL that completion offers is to Embark."
  (if-let* ((page (gecko--page-showing url)))
      (cons 'gecko-page (buffer-name page))
    (cons (if (eq (car (and gecko--places (gethash url gecko--places)))
                  'bookmark)
              'gecko-bookmark
            'gecko-url)
          url)))

(defun gecko-embark-target-page ()
  "Return the page of the current buffer as a target of Embark's."
  (when (derived-mode-p 'gecko-mode)
    (cons 'gecko-page (buffer-name))))

(setf (alist-get 'gecko-url embark-transformer-alist) #'gecko-embark--refine
      (alist-get 'gecko-url embark-keymap-alist) 'gecko-embark-url-map
      (alist-get 'gecko-bookmark embark-keymap-alist) 'gecko-embark-bookmark-map
      (alist-get 'gecko-page embark-keymap-alist) 'gecko-embark-page-map
      (alist-get 'gecko-download embark-keymap-alist)
      'gecko-embark-download-map)
(add-hook 'embark-target-finders #'gecko-embark-target-page)
(add-hook 'embark-target-finders #'gecko-embark-target-download)
(add-hook 'embark-target-finders #'gecko-embark-target-place)

;; What is offered changes with these, where the minibuffer stays.
(dolist (action '(gecko-sleep gecko-bookmark gecko-page-bookmark
                  gecko-remove-bookmark gecko-forget gecko-forget-site))
  (setf (alist-get action embark-post-action-hooks) '(embark--restart)))

(provide 'gecko-embark)

;;; gecko-embark.el ends here
