;;; embark-test.el --- act on the places of history-test.html  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test embark'.  It runs the commands
;; that are Embark's actions on what completion offers for an address,
;; and asks Embark what it takes those for.

;;; Code:

(require 'gecko-test)
(require 'embark)

(defvar embark-test--url nil "The address of the first page.")

(defun embark-test--offered (text)
  "Return what TEXT is offered but itself: (KIND TITLE) each."
  (delq nil (mapcar (lambda (url)
                      (pcase (gethash url gecko--places)
                        (`(typed . ,_) nil)
                        (`(,kind ,title . ,_) (list kind title))))
                    (gecko--complete-url text))))

(defun embark-test--is (url)
  "Return what Embark takes URL for among what was last offered."
  (pcase-let ((`(,type . ,target) (gecko-embark--refine 'gecko-url url)))
    (list type (replace-regexp-in-string ":[0-9]+" "" target))))

(defun embark-test--keys (type action)
  "Return the keys Embark displays for ACTION on a target of TYPE."
  (let ((map (embark--action-keymap type nil)))
    (cl-loop for (_ _ command _ key) in (car (embark--formatted-bindings map))
             when (eq command action) collect key)))

(defun embark-test--tab (url title)
  "Describe the URL, TITLE and privacy an action would send."
  (list (replace-regexp-in-string ":[0-9]+/" "/" url) title gecko--private))

(defun embark-test--sent (action &optional target)
  "Return the tab ACTION would send, acting on TARGET or interactively."
  (advice-add 'gecko-send-tab-to-device :override #'embark-test--tab)
  (unwind-protect
      (if target (funcall action target) (call-interactively action))
    (advice-remove 'gecko-send-tab-to-device #'embark-test--tab)))

(gecko-test-run
 '(;; A page elsewhere than where the user is is a buffer to Embark, and an
   ;; address of the history an address.
   ((progn (setq embark-test--url (gecko-test-local 'gecko--url))
           (gecko-browse (concat embark-test--url "?more")))
    (((eq (window-buffer) (gecko-test-buffer 2)) . t)
     ((embark-test--offered "quok")
      . ((page "Quokka almanac") (history "Quokka almanac")))
     ((embark-test--is embark-test--url)
      . (gecko-page "*gecko: Quokka almanac*"))
     ((plist-get (car (embark--targets)) :type) . gecko-page)
     ((embark-test--keys 'gecko-page 'gecko-sleep) . ("s"))
     ((embark-test--keys 'gecko-url 'gecko-forget) . ("k"))
     ((embark-test--keys 'gecko-bookmark 'gecko-remove-bookmark) . ("u"))
     ((embark-test--keys 'gecko-download 'gecko-download-pause) . ("p"))
     ;; The target page supplies its URL, title and privacy, even if
     ;; Embark's action runs in a different page.
     ((let ((gecko--private t))
        (embark-test--sent
         (keymap-lookup gecko-embark-page-map "t")
         (buffer-name (gecko-test-buffer))))
      . ("http://localhost/history-test.html" "Quokka almanac" nil))))
   ((gecko-test-feed-string (kbd "C-; l"))
    (((equal (current-kill 0) (concat embark-test--url "?more")) . t)))
   ((kill-buffer (gecko-test-buffer))
    (((embark-test--offered "quok")
      . ((history "Quokka almanac") (history "Quokka almanac")))
     ((embark-test--is embark-test--url)
      . (gecko-url "http://localhost/history-test.html"))))
   ;; It is bookmarked under a title, which another bookmarking changes,
   ;; and the bookmark removed.
   ((gecko-bookmark embark-test--url "Marsupials")
    (((embark-test--offered "history-test")
      . ((history "Quokka almanac") (bookmark "Marsupials")))
     ((embark-test--is embark-test--url)
      . (gecko-bookmark "http://localhost/history-test.html"))))
   ((gecko-bookmark embark-test--url "Macropods")
    (((embark-test--offered "history-test")
      . ((history "Quokka almanac") (bookmark "Macropods")))
     ((let ((gecko--private t))
        (embark-test--sent
         (keymap-lookup gecko-embark-bookmark-map "t")
         embark-test--url))
      . ("http://localhost/history-test.html" "Macropods" nil))))
   ((gecko-remove-bookmark embark-test--url)
    (((embark-test--offered "history-test")
      . ((history "Quokka almanac") (history "Quokka almanac")))))
   ;; Its title and a link to it are copied.
   ((progn (gecko--complete-url "history-test")
           (gecko-copy-org-link embark-test--url))
    (((replace-regexp-in-string ":[0-9]+" "" (current-kill 0))
      . "[[http://localhost/history-test.html][Quokka almanac]]")))
   ((gecko-copy-title embark-test--url)
    (((current-kill 0) . "Quokka almanac")))
   ;; M-x on a history row takes that visit without asking for its URL.
   ((gecko-history)
    (((and (derived-mode-p 'gecko-history-mode)
           (progn (goto-char (point-min)) (search-forward "?more" nil t))
           (equal (gecko-history--url) (concat embark-test--url "?more")))
      . t)))
   ((ignore)
    (((embark-test--sent #'gecko-send-tab-to-device)
      . ("http://localhost/history-test.html?more" "Quokka almanac" nil))))
   ((progn (kill-buffer) (switch-to-buffer (gecko-test-buffer 2)))
    (((eq (current-buffer) (gecko-test-buffer 2)) . t)))
   ;; It opens in another window, in the background and in a frame.
   ((gecko-browse-other-window embark-test--url)
    (((length (window-list)) . 2)
     ((equal (gecko-test-local 'gecko--url (window-buffer)) embark-test--url)
      . t)
     ((buffer-live-p (gecko-test-buffer 3)) . t)))
   ((progn (delete-other-windows)
           (gecko-browse-background (concat embark-test--url "?back")))
    (((length (window-list)) . 1)
     ((buffer-live-p (gecko-test-buffer 4)) . t)
     ((get-buffer-window (gecko-test-buffer 4) t) . nil)))
   ((gecko-browse-other-frame (concat embark-test--url "?back"))
    (((length (frame-list)) . 2)
     ((eq (window-buffer (frame-root-window)) (gecko-test-buffer 4)) . t)
     ((buffer-live-p (gecko-test-buffer 5)) . nil)))
   ;; It is forgotten, and then all of its site: the history is left with
   ;; the two other addresses, and then with none.  From the page left,
   ;; which is not offered: what a window shows once its buffer is killed
   ;; is Emacs's choice.
   ((progn (delete-frame)
           (kill-buffer (gecko-test-buffer 3))
           (kill-buffer (gecko-test-buffer 4))
           (pop-to-buffer-same-window (gecko-test-buffer 2))
           (gecko-forget embark-test--url))
    (((embark-test--offered "history-test")
      . ((history "Quokka almanac") (history "Quokka almanac")))))
   ((gecko-forget-site embark-test--url)
    (((embark-test--offered "history-test") . nil))
    :within 15)))

;;; embark-test.el ends here
