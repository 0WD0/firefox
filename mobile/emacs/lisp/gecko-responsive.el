;;; gecko-responsive.el --- Pages as on other devices  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; `gecko-responsive-mode' shows a page as on a device of another size,
;; as Firefox's responsive design mode does: the page is as large as the
;; device, whatever its window, and shows shrunk to fit the window if it
;; is larger.  Gecko takes it for a page in the pane of that mode, which
;; heeds its <meta name=viewport>, as on a phone.
;;
;; `gecko-responsive-device' emulates a device of Firefox's catalog, with
;; its size, pixel ratio, user agent and touchscreen;
;; `gecko-responsive-size' sets the size alone, `gecko-responsive-rotate'
;; turns the device, `gecko-responsive-pixel-ratio',
;; `gecko-responsive-touch' and `gecko-responsive-user-agent' set the rest
;; one by one.  Each turns the mode on.  As in Firefox, the page's
;; scripts see another user agent or touchscreen only once it loads
;; again, with `gecko-reload'.
;;
;; The DevTools' button for the mode toggles it, and their links on the
;; sizes of media queries set the size.

;;; Code:

(require 'gecko)
(require 'gecko-zoom)

(defvar-local gecko-responsive--pixel-ratio nil
  "Device pixels to the CSS pixel of the emulated device, or nil for the
screen's.")
(defvar-local gecko-responsive--touch nil
  "Whether the emulated device has a touchscreen.")
(defvar-local gecko-responsive--user-agent nil
  "The user agent of the emulated device, or nil for Gecko's own.")
(defvar-local gecko-responsive--device nil
  "The name of the emulated device of Firefox's catalog, or nil.")
(defvar-local gecko-responsive--portrait nil
  "Whether the emulated device is upright when not turned.")

(defvar gecko-responsive--devices nil
  "Firefox's catalog of devices, once Gecko gave it: an alist of each
device's name and its record, a hash table.")

(defun gecko-responsive--apply ()
  "Have Gecko emulate the page's device, or none once the mode is off."
  (if (not gecko-responsive-mode)
      (gecko--page "responsive" '((on . :false)))
    (pcase-let* ((`(,width . ,height) gecko--emulated-size)
                 (upright (>= height width)))
      (gecko--page "responsive"
                   `((on . t) (dppx . ,(or gecko-responsive--pixel-ratio 0))
                     (touch . ,(gecko--bool gecko-responsive--touch))
                     (orientation . ,(if upright "portrait-primary"
                                       "landscape-primary"))
                     (angle . ,(if (eq upright gecko-responsive--portrait)
                                   0 90))))))
  (gecko--event "GeckoView:UpdateSettings"
                `((userAgentOverride
                   . ,(or (and gecko-responsive-mode
                               gecko-responsive--user-agent)
                          :null))))
  (gecko--place))

;;;###autoload
(define-minor-mode gecko-responsive-mode
  "Show the page as on a device of another size.
The page starts out as large as it is, until another size is set."
  :lighter (:eval (gecko-responsive--lighter))
  (unless gecko--id
    (setq gecko-responsive-mode nil)
    (user-error "Not a page"))
  (if gecko-responsive-mode
      (unless gecko--emulated-size
        (setq gecko--emulated-size (or (car gecko--size)
                                       (gecko--window-size)
                                       '(800 . 600))
              gecko-responsive--portrait (>= (cdr gecko--emulated-size)
                                             (car gecko--emulated-size))))
    (setq gecko--emulated-size nil))
  (gecko-responsive--apply)
  (unless gecko-responsive-mode
    ;; Gecko gave the page back the zoom it had; it may have another now.
    (gecko--zoom-show gecko--zoom)))

(defun gecko-responsive--lighter ()
  "The mode line's word on the emulated device."
  (when gecko--emulated-size
    (format " %s%d×%d" (if gecko-responsive--device
                           (concat gecko-responsive--device " ")
                         "")
            (car gecko--emulated-size) (cdr gecko--emulated-size))))

(defun gecko-responsive--set (&rest settings)
  "Emulate a device with SETTINGS, a plist of :size, :pixel-ratio, :touch,
:user-agent, :device and :portrait, the others as they are."
  (let ((size (plist-get settings :size)))
    (when size
      (setq gecko--emulated-size size
            gecko-responsive--portrait
            (if (plist-member settings :portrait)
                (plist-get settings :portrait)
              (>= (cdr size) (car size)))))
    (dolist (setting '((:pixel-ratio . gecko-responsive--pixel-ratio)
                       (:touch . gecko-responsive--touch)
                       (:user-agent . gecko-responsive--user-agent)
                       (:device . gecko-responsive--device)))
      (when (plist-member settings (car setting))
        (set (cdr setting) (plist-get settings (car setting))))))
  (if gecko-responsive-mode
      (gecko-responsive--apply)
    (gecko-responsive-mode 1)))

(defun gecko-responsive--read-size ()
  "Read a size as WIDTHxHEIGHT, and return it as (WIDTH . HEIGHT)."
  (let* ((now (or gecko--emulated-size (car gecko--size)))
         (text (read-string "Size (WIDTHxHEIGHT): "
                            (and now (format "%dx%d" (car now) (cdr now))))))
    (unless (string-match "\\`\\([0-9]+\\) *[x×*] *\\([0-9]+\\)\\'" text)
      (user-error "Not a size: %s" text))
    (cons (string-to-number (match-string 1 text))
          (string-to-number (match-string 2 text)))))

(defun gecko-responsive-size (width height)
  "Show the page as on a device WIDTH by HEIGHT CSS pixels large."
  (interactive (let ((size (gecko-responsive--read-size)))
                 (list (car size) (cdr size))))
  (gecko-responsive--set :size (cons width height) :device nil))

(defun gecko-responsive-rotate ()
  "Turn the emulated device a quarter round."
  (interactive)
  (unless gecko-responsive-mode
    (gecko-responsive-mode 1))
  (pcase-let ((`(,width . ,height) gecko--emulated-size))
    (gecko-responsive--set :size (cons height width)
                           :portrait gecko-responsive--portrait)))

(defun gecko-responsive-pixel-ratio (ratio)
  "Give the emulated device RATIO device pixels to the CSS pixel.
0, or interactively nothing, is the screen's."
  (interactive (list (read-number "Pixel ratio (0 for the screen's): "
                                  (or gecko-responsive--pixel-ratio 0))))
  (gecko-responsive--set :pixel-ratio (and (> ratio 0) ratio)))

(defun gecko-responsive-touch (&optional arg)
  "Toggle whether the emulated device has a touchscreen.
With a positive ARG it has one, with zero or a negative one not."
  (interactive "P")
  (gecko-responsive--set
   :touch (if arg (> (prefix-numeric-value arg) 0)
            (not gecko-responsive--touch))))

(defun gecko-responsive-user-agent (user-agent)
  "Give the emulated device the user agent USER-AGENT.
The empty string, or interactively nothing, is Gecko's own."
  (interactive (list (read-string "User agent (empty for Gecko's): "
                                  gecko-responsive--user-agent)))
  (gecko-responsive--set :user-agent (and (not (string-empty-p user-agent))
                                          user-agent)))

(defun gecko-responsive--catalog ()
  "Return Firefox's catalog of devices, as `gecko-responsive--devices'."
  (or gecko-responsive--devices
      (setq gecko-responsive--devices
            (cl-loop for type being the hash-keys
                     of (gecko--query "devices" nil 10)
                     using (hash-values devices)
                     append (mapcar (lambda (device)
                                      (cons (gethash "name" device) device))
                                    devices)))))

(defun gecko-responsive-device (name)
  "Show the page as on the device NAME of Firefox's catalog."
  (interactive
   (let* ((devices (gecko-responsive--catalog))
          (field (lambda (name key)
                   (gethash key (cdr (assoc name devices))))))
     (list (completing-read
            "Device: "
            (lambda (string predicate action)
              (if (eq action 'metadata)
                  `(metadata
                    (category . gecko-device)
                    (group-function
                     . ,(lambda (name transform)
                          (if transform name (funcall field name "type"))))
                    (annotation-function
                     . ,(lambda (name)
                          (format "  %d×%d ×%s"
                                  (funcall field name "width")
                                  (funcall field name "height")
                                  (funcall field name "pixelRatio")))))
                (complete-with-action action devices string predicate)))
            nil t nil nil gecko-responsive--device))))
  (let* ((device (or (cdr (assoc name (gecko-responsive--catalog)))
                     (user-error "No device %s" name)))
         (ratio (gethash "pixelRatio" device))
         (width (gethash "width" device))
         (height (gethash "height" device)))
    (gecko-responsive--set
     :size (cons width height) :portrait (>= height width)
     :pixel-ratio (if (stringp ratio) (string-to-number ratio) ratio)
     :touch (eq (gethash "touch" device) t)
     :user-agent (let ((agent (gethash "userAgent" device)))
                   (and (stringp agent) (not (string-empty-p agent)) agent))
     :device name)))

;; A page that goes to another place may be in another process, one that
;; wakes in a session of its own: it is told again, as Firefox's mode
;; tells a new target.
(gecko--on "GeckoView:LocationChange"
           (lambda (_event data _message)
             (when (and gecko-responsive-mode
                        (eq (gethash "isTopLevel" data) t))
               (gecko-responsive--apply))))

;; The DevTools' button for the mode, and their links on the sizes of
;; media queries.
(gecko--on "Emacs:Responsive"
           (lambda (_event data _message)
             (let ((width (gethash "width" data))
                   (height (gethash "height" data)))
               (cond ((eq (gethash "toggle" data) t)
                      (gecko-responsive-mode 'toggle))
                     ((or (numberp width) (numberp height))
                      (let ((now (or gecko--emulated-size (car gecko--size))))
                        (gecko-responsive-size
                         (if (numberp width) width (car now))
                         (if (numberp height) height (cdr now)))))
                     (t (gecko-responsive-mode 1))))))

(provide 'gecko-responsive)

;;; gecko-responsive.el ends here
