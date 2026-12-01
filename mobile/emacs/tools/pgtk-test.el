;;; pgtk-test.el --- Gecko pages in PGTK  -*- lexical-binding: t; -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;; Run with frames/check.py in emacs mode and a PGTK Emacs launcher.
;; HOST_LOAD_PATH must include tools/, lisp/, egfx, and Evil.

(require 'gecko-test)

(unless (eq window-system 'pgtk)
  (error "The PGTK test needs an Emacs built with --with-pgtk"))

(setq frame-resize-pixelwise t)
(tool-bar-mode -1)
(menu-bar-mode -1)
(scroll-bar-mode -1)
(set-frame-parameter nil 'fullscreen 'fullboth)

(defvar gecko-pgtk-test--width nil)

(defun gecko-pgtk-test--canvas ()
  (gethash (gecko-test-local 'gecko--view) gecko-egfx--canvases))

(gecko-test-run
 '((nil (((gecko-test-local 'gecko--title) . "ready")
         ((> (plist-get (egfx-canvas-info (gecko-pgtk-test--canvas)) :frames) 0) . t)
         ((gecko-test-page-pixel 280 26) . (238 173 67))
         ((gecko-test-pixel 280 150) . (24 59 97))))
   ((gecko-test-click 100 30)
    (((gecko-test-local 'gecko--title) . "clicked")))
   ((gecko-test-click 85 86)
    (((gecko-test-local 'evil-state) . insert)))
   ((gecko-test-feed ?h ?i)
    (((gecko-test-local 'gecko--title) . "typed:hi")))
   ((progn (setq gecko-pgtk-test--width (car (egfx-canvas-size (gecko-pgtk-test--canvas))))
           (split-window-right))
    (((< (car (egfx-canvas-size (gecko-pgtk-test--canvas))) gecko-pgtk-test--width) . t)))
   ((progn (switch-to-buffer (get-buffer-create "*gecko-pgtk-test-hide*"))
           (set-window-buffer (next-window) (current-buffer)))
    (((gecko-test-local 'gecko--active) . nil)
     ((equal (gecko-test-pixel 280 150) '(24 59 97)) . nil)))
   ((switch-to-buffer (gecko-test-buffer))
    (((gecko-test-local 'gecko--active) . t)
     ((gecko-test-pixel 280 150) . (24 59 97))))))
