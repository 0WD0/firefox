;;; gecko-zoom.el --- How large pages are  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A page zooms as in Firefox: all of it grows or shrinks, and the text
;; flows anew, unlike with two fingers, which magnify the picture.  The
;; commands `gecko-zoom-in' and `gecko-zoom-out' go by Firefox's steps,
;; `gecko-zoom-set' to a factor and `gecko-zoom-reset' back.  In a page
;; they are on a browser's keys, C-+ or C-=, C-- and C-0, and on the wheel
;; with Control; Emacs's commands to scale text zoom it instead, as in the
;; pages of video.el, `text-scale-adjust' with its keys to go on.
;;
;; The site keeps the zoom, in Gecko's profile with its other
;; preferences, and its other pages follow, those to come too, unless
;; `gecko-zoom-per-site' is nil.  The others have `gecko-zoom-default',
;; and with `gecko-zoom-text-only' only the text grows.  The mode line
;; tells of a zoom other than that.

;;; Code:

(require 'gecko)

(defcustom gecko-zoom-per-site t
  "Whether a site keeps the zoom of its ordinary pages.
Private pages and pages with this option off keep their own zoom."
  :type 'boolean
  :group 'gecko)

(defcustom gecko-zoom-default 1.0
  "The zoom of a page whose site keeps none, a factor."
  :type 'number
  :group 'gecko)

(defcustom gecko-zoom-text-only nil
  "Whether zooming makes only the text larger, not the rest of the page."
  :type 'boolean
  :group 'gecko)

(defconst gecko--zoom-steps
  '(0.3 0.5 0.67 0.8 0.9 1.0 1.1 1.2 1.33 1.5 1.7 2.0 2.4 3.0 4.0 5.0)
  "The zooms of Firefox's steps, toolkit.zoomManager.zoomValues.")

(defvar-local gecko--zoom nil "The page's zoom, or nil for the default.")
(defvar-local gecko--zoom-label nil "What the mode line says of the zoom.")
(add-to-list 'gecko--mode-line 'gecko--zoom-label t)

(defun gecko--zoom-factor (page)
  "Return how many times as large PAGE is as pages are without a zoom."
  (or (buffer-local-value 'gecko--zoom page) gecko-zoom-default))

(defun gecko--zoom-show (zoom)
  "Make the page ZOOM times as large, or by default as large as pages are."
  (setq gecko--zoom zoom)
  ;; The copy of its field, whose box may not change with only its text.
  (when (eq (gecko--field-page) (current-buffer))
    (gecko--show-field-frame))
  (let ((zoom (or zoom gecko-zoom-default)))
    (setq gecko--zoom-label
          (unless (= zoom gecko-zoom-default)
            (format " %d%%" (round (* 100 zoom)))))
    (force-mode-line-update)
    ;; A page that emulates a device has that's zoom, as in Firefox.
    (unless (or gecko--asleep gecko--emulated-size)
      (gecko--send `((t . "zoom") (id . ,gecko--id) (zoom . ,zoom)
                     (text . ,(gecko--bool gecko-zoom-text-only)))))))

(defun gecko--zoom-load (page)
  "Give PAGE the zoom its site keeps."
  (with-current-buffer page
    (when (and gecko-zoom-per-site gecko--url (not gecko--private))
      (gecko--request "Emacs:Places:Zoom" `((url . ,gecko--url))
                      (lambda (zoom ok)
                        (when (and ok (buffer-live-p page))
                          (with-current-buffer page
                            (gecko--zoom-show (and (numberp zoom) zoom)))))))))

;; As a page goes to another place, which a page waking does too.
(gecko--on "GeckoView:LocationChange"
           (lambda (_event data _message)
             (when (eq (gethash "isTopLevel" data) t)
               (gecko--zoom-load (current-buffer)))))

(defun gecko-zoom-set (zoom)
  "Make the page ZOOM times as large, and its site keep that.
Nil, or interactively nothing, is the default, of which the site keeps
nothing."
  (interactive
   (let ((percent (read-string "Zoom (percent, none for the default): ")))
     (list (and (not (string-empty-p percent))
                (/ (string-to-number percent) 100.0)))))
  (gecko--zoom-show zoom)
  (when (and gecko-zoom-per-site (not gecko--private))
    (gecko--request "Emacs:Places:SetZoom" `((url . ,gecko--url)
                                             (zoom . ,(or zoom :null)))
                    ;; The other pages of the site.
                    (lambda (_answer ok)
                      (when ok
                        (mapc #'gecko--zoom-load
                              (hash-table-values gecko--pages)))))))

(defun gecko--zoom-step (count)
  "Return the zoom COUNT of Firefox's steps from the page's, at most the last."
  (let* ((zoom (or gecko--zoom gecko-zoom-default))
         (steps (if (> count 0) gecko--zoom-steps (reverse gecko--zoom-steps)))
         (further (seq-filter (lambda (step)
                                (if (> count 0) (> step zoom) (< step zoom)))
                              steps)))
    (or (nth (1- (min (abs count) (length further))) further) zoom)))

(defun gecko-zoom-in (&optional count)
  "Make the page larger by COUNT of Firefox's steps."
  (interactive "p")
  (gecko-zoom-set (gecko--zoom-step (or count 1))))

(defun gecko-zoom-out (&optional count)
  "Make the page smaller by COUNT of Firefox's steps."
  (interactive "p")
  (gecko-zoom-set (gecko--zoom-step (- (or count 1)))))

(defun gecko-zoom-reset ()
  "Give the page the default zoom, and have its site keep none."
  (interactive)
  (gecko-zoom-set nil))

(defun gecko-zoom-adjust (count)
  "Zoom the page by COUNT steps for one of Emacs's commands to scale text.
`text-scale-increase' zooms in, `text-scale-decrease' out, and
`text-scale-adjust' as its last key says, + or = in, - out and 0 back,
which then go on doing so."
  (interactive "p")
  (pcase (if (eq this-original-command 'text-scale-adjust)
             (event-basic-type last-command-event)
           this-original-command)
    ((or 'text-scale-decrease ?-) (gecko-zoom-out count))
    (?0 (gecko-zoom-reset))
    (_ (gecko-zoom-in count)))
  (when (eq this-original-command 'text-scale-adjust)
    (set-transient-map
     (let ((map (make-sparse-keymap)))
       ;; As text-scale-adjust has them, with Control as without.
       (dolist (modifiers '(() (control)))
         (dolist (key '(?+ ?= ?- ?0))
           (define-key map (vector (append modifiers (list key)))
                       (lambda ()
                         (interactive)
                         (let ((this-original-command 'text-scale-adjust))
                           (gecko-zoom-adjust (abs count)))))))
       map)
     nil nil "Use %k for further adjustment")))

;; The wheel with Control.
(gecko--on "Emacs:Zoom"
           (lambda (_event data _message)
             (if (eq (gethash "larger" data) t) (gecko-zoom-in) (gecko-zoom-out))))

;; As in the pages of video.el, and as a browser's keys are.
(defconst gecko--zoom-bindings
  '((gecko-zoom-adjust "<remap> <text-scale-increase>"
     "<remap> <text-scale-decrease>"
     "<remap> <text-scale-adjust>")
    (gecko-zoom-in "C-+" "C-=")
    (gecko-zoom-out "C--")
    (gecko-zoom-reset "C-0"))
  "Keys of the commands to zoom a page.")

(pcase-dolist (`(,command . ,keys) gecko--zoom-bindings)
  (dolist (key keys)
    (keymap-set gecko-mode-map key command)
    (evil-define-key* '(normal motion) gecko-mode-map (key-parse key) command)))

(provide 'gecko-zoom)

;;; gecko-zoom.el ends here
