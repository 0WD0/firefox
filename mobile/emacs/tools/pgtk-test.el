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

(defvar gecko-pgtk-test--width nil)

(defun gecko-pgtk-test--canvas ()
  (gethash (gecko-test-local 'gecko--view) gecko-egfx--canvases))

(defun gecko-pgtk-test--frame-origin ()
  ;; XWayland toplevels can be centered within the output by niri.
  (with-temp-buffer
    (call-process "niri" nil t nil "msg" "--json" "focused-window")
    (goto-char (point-min))
    (let* ((window (json-parse-buffer :array-type 'list))
           (layout (gethash "layout" window))
           (rect (gethash "window_rect_in_output" layout)))
      (list (round (nth 0 rect)) (round (nth 1 rect))))))

(defun gecko-pgtk-test--page-origin (origin)
  (cl-mapcar #'+ origin (gecko-pgtk-test--frame-origin)))

(advice-add 'gecko-test-origin :filter-return #'gecko-pgtk-test--page-origin)

(defun gecko-pgtk-test--frame-pixel (x y)
  (pcase-let ((`(,left ,top) (gecko-pgtk-test--frame-origin)))
    (gecko-test-pixel (+ left x) (+ top y))))

(defun gecko-pgtk-test--click (x y)
  (gecko-test-move x y)
  ;; Let XWayland deliver the pointer enter before injecting the button.
  (sit-for 0.1)
  (gecko-test-wlrctl 'pointer 'click 'left))

(gecko-test-run
 '((nil (((gecko-test-local 'gecko--title) . "ready")
         ((> (plist-get (egfx-canvas-info (gecko-pgtk-test--canvas)) :frames) 0) . t)
         ((gecko-test-page-pixel 280 26) . (238 173 67))
         ((gecko-pgtk-test--frame-pixel 280 150) . (24 59 97))))
   ((gecko-pgtk-test--click 100 30)
    (((gecko-test-local 'gecko--title) . "clicked")))
   ((gecko-pgtk-test--click 85 86)
    (((gecko-test-local 'evil-state) . insert)))
   ((gecko-test-feed ?h ?i)
    (((gecko-test-local 'gecko--title) . "typed:hi")))
   ((progn (setq gecko-pgtk-test--width (car (egfx-canvas-size (gecko-pgtk-test--canvas))))
           (split-window-right))
    (((< (car (egfx-canvas-size (gecko-pgtk-test--canvas))) gecko-pgtk-test--width) . t)))
   ((progn (switch-to-buffer (get-buffer-create "*gecko-pgtk-test-hide*"))
           (set-window-buffer (next-window) (current-buffer)))
    (((gecko-test-local 'gecko--active) . nil)
     ((equal (gecko-pgtk-test--frame-pixel 280 150) '(24 59 97)) . nil)))
   ((switch-to-buffer (gecko-test-buffer))
    (((gecko-test-local 'gecko--active) . t)
     ((gecko-pgtk-test--frame-pixel 280 150) . (24 59 97))))))

;; XWayland's virtual pointer in this harness needs an output-sized frame
;; for reliable window-local coordinates.  Request it once mapped.
(when (equal (getenv "GDK_BACKEND") "x11")
  (push '((call-process "niri" nil nil nil "msg" "action" "fullscreen-window")
          (((gecko-pgtk-test--frame-origin) 0 0))
          :settle 0.5)
        gecko-test--steps))

;;; pgtk-test.el ends here
