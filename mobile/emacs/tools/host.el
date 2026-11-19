;;; host.el --- stand-in host inside Emacs  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; The counterpart of host.py for an Emacs whose Wayland backend can show
;; views: start Gecko, open one session, and show its picture over the
;; window of the buffer *gecko*.
;;
;;     emacs -Q -l host.el \
;;       --eval '(gecko-host-demo "OBJDIR/dist/bin/BINARY" "https://example.org")'
;;
;; The session follows the size of that window, and gets the mouse and
;; the keyboard from Emacs:
;;
;; - Mouse buttons, motion and the wheel over the window go to the page.
;; - Keys typed in the window go to the page first.  A key the page does
;;   not use comes back and runs its ordinary Emacs binding, and so do the
;;   keys typed after it until that command has run.  C-g always stays
;;   with Emacs.
;;
;; That routing of keys only stands in for a real design.

;;; Code:

(require 'cl-lib)

(defconst gecko-host-settings
  '((sessionContextId . :null) (unsafeSessionContextId . :null)
    (userAgentOverride . :null) (userAgentMode . 0) (allowJavascript . t)
    (displayMode . 0) (viewportMode . 0) (useTrackingProtection . :false)
    (suspendMediaWhenInactive . :false))
  "Session settings; see host.py for why none may be left out.")

(defconst gecko-host-modules
  '((GeckoViewContent . t) (GeckoViewNavigation . t) (GeckoViewProgress . t)
    (GeckoViewScroll . t) (GeckoViewSettings . t) (GeckoViewTab . t)))

(defvar gecko-host--connection nil "The control channel to Gecko.")
(defvar gecko-host--buffer nil "The buffer whose window shows the session.")
(defvar gecko-host--view nil "The session's view number, once it is open.")
(defvar gecko-host--size nil "The session's size as (WIDTH . HEIGHT).")
(defvar gecko-host--focused nil "Whether the session has the keyboard.")
(defvar gecko-host--callbacks (make-hash-table)
  "Functions that wait for Gecko's reply, by callback number.")
(defvar gecko-host--last-callback 0)

(defun gecko-host--send (message)
  (process-send-string gecko-host--connection
                       (concat (json-serialize message) "\n")))

(defun gecko-host--ask (message function)
  "Send MESSAGE and call FUNCTION with the data of Gecko's reply."
  (puthash (cl-incf gecko-host--last-callback) function gecko-host--callbacks)
  (gecko-host--send `(,@message (cb . ,gecko-host--last-callback))))

(defun gecko-host--input (type &rest fields)
  "Send the input message TYPE with FIELDS, a property list, to the session."
  (gecko-host--send `((t . ,type) (id . "s1")
                      ,@(cl-loop for (name value) on fields by #'cddr
                                 collect (cons name value)))))

;;;; The view

(defun gecko-host--window-size ()
  "Return (WINDOW WIDTH . HEIGHT) of the session's window, or nil."
  (when-let* ((window (get-buffer-window gecko-host--buffer t)))
    (cons window (cons (window-body-width window t)
                       (window-body-height window t)))))

(defun gecko-host--place (&rest _)
  "Keep the view as large as the session's window, and the session too."
  (when gecko-host--view
    (pcase (gecko-host--window-size)
      (`(,window . ,(and size `(,width . ,height)))
       (unless (equal gecko-host--size size)
         (setq gecko-host--size size)
         ;; The view is the buffer's one character; redisplay puts it
         ;; where that is.
         (with-current-buffer gecko-host--buffer
           (with-silent-modifications
             (put-text-property
              (point-min) (point-max) 'display
              `(xwidget :view ,gecko-host--view
                        :width ,width :height ,height))))
         (gecko-host--send `((t . "resize") (id . "s1")
                             (width . ,width) (height . ,height))))
       (let ((focused (eq window (selected-window))))
         (unless (eq focused gecko-host--focused)
           (setq gecko-host--focused focused)
           (gecko-host--send
            `((t . "event") (d . "view:s1") (e . "GeckoView:SetFocused")
              (data . ((focused . ,(or focused :false))))))))))))

(defconst gecko-host-pointers
  '(("default" . arrow) ("pointer" . hand) ("text" . text)
    ("vertical-text" . text) ("wait" . hourglass) ("progress" . hourglass)
    ("col-resize" . hdrag) ("ew-resize" . hdrag) ("e-resize" . hdrag)
    ("w-resize" . hdrag) ("row-resize" . vdrag) ("ns-resize" . vdrag)
    ("n-resize" . vdrag) ("s-resize" . vdrag))
  "Emacs pointer shapes for CSS cursor names; the others show an arrow.")

(defun gecko-host--set-pointer (cursor)
  "Show the pointer shape for the CSS name CURSOR over the session."
  (with-current-buffer gecko-host--buffer
    (with-silent-modifications
      (put-text-property
       (point-min) (point-max) 'pointer
       (alist-get cursor gecko-host-pointers 'arrow nil #'equal)))))

;;;; The mouse

(defun gecko-host--modifiers (event)
  "Return the modifiers of the Emacs EVENT as Gecko's host counts them."
  (let ((modifiers (event-modifiers event)))
    (+ (if (memq 'shift modifiers) 1 0) (if (memq 'control modifiers) 2 0)
       (if (memq 'meta modifiers) 4 0) (if (memq 'super modifiers) 8 0))))

(defun gecko-host--point (position)
  "Return (X . Y) of the mouse POSITION in the session, or nil outside it."
  (and (windowp (posn-window position))
       (eq (window-buffer (posn-window position)) gecko-host--buffer)
       (not (posn-area position))
       (posn-point position)
       ;; The view is one glyph; these are relative to its corner.
       (posn-object-x-y position)))

(defvar gecko-host--buttons 0 "The DOM mask of the mouse buttons held down.")

(defun gecko-host-mouse (event)
  "Give the mouse button or motion EVENT to the page."
  (interactive "e")
  (let* ((modifiers (event-modifiers event))
         (down (memq 'down modifiers))
         (position (if down (event-start event) (event-end event)))
         (point (gecko-host--point position))
         (mods (gecko-host--modifiers event)))
    (pcase (event-basic-type event)
      ('mouse-movement
       (when point
         (gecko-host--input "mouse" 'type "move" 'x (car point) 'y (cdr point)
                            'buttons gecko-host--buttons 'mods mods)))
      ((and (or 'mouse-1 'mouse-2 'mouse-3) button)
       ;; Emacs counts the middle button second, the DOM the right one.
       (pcase-let ((`(,number ,mask)
                    (alist-get button '((mouse-1 0 1) (mouse-2 1 4)
                                        (mouse-3 2 2)))))
         (when down
           (select-window (posn-window position)))
         (setq gecko-host--buttons
               (if down
                   (logior gecko-host--buttons mask)
                 (logand gecko-host--buttons (lognot mask))))
         ;; A button let go outside the session still has to come up.
         (gecko-host--input "mouse" 'type (if down "down" "up")
                            'x (or (car point) -1) 'y (or (cdr point) -1)
                            'button number 'buttons gecko-host--buttons
                            'count (cond ((memq 'triple modifiers) 3)
                                         ((memq 'double modifiers) 2)
                                         (t 1))
                            'mods mods))))))

(defun gecko-host-wheel (event)
  "Give the wheel EVENT to the page."
  (interactive "e")
  (when-let* ((point (gecko-host--point (event-start event))))
    ;; The deltas say how far the text moves, the opposite of what the DOM
    ;; counts.  A wheel that turns in notches says how many lines instead.
    (pcase-let* ((`(,_type ,_position ,_clicks ,lines (,x . ,y)) event)
                 (amount (lambda (pixels)
                           (cond ((not lines) (- pixels))
                                 ((zerop pixels) 0)
                                 (t (* 3 lines (if (< pixels 0) 1 -1)))))))
      (gecko-host--input "wheel" 'x (car point) 'y (cdr point)
                         'dx (funcall amount x) 'dy (funcall amount y)
                         'unit (if lines "line" "pixel")
                         'mods (gecko-host--modifiers event)))))

;;;; The keyboard

(defconst gecko-host-key-names
  `((return . "Enter") (tab . "Tab") (backspace . "Backspace")
    (delete . "Delete") (escape . "Escape") (insert . "Insert")
    (left . "ArrowLeft") (right . "ArrowRight") (up . "ArrowUp")
    (down . "ArrowDown") (home . "Home") (end . "End")
    (prior . "PageUp") (next . "PageDown")
    ,@(cl-loop for n from 1 to 12
               collect (cons (intern (format "f%d" n)) (format "F%d" n))))
  "DOM key values of Emacs function keys.")

(defvar-local gecko-host-forward nil
  "Non-nil in the session's buffer while its keys go to the page first.")

(defvar gecko-host--keys nil
  "Key events typed while the page decides on an earlier one, oldest first.")
(defvar gecko-host--asking nil
  "The key event the page is deciding on, if any.")

(defun gecko-host--key (event)
  "Return (KEY . MODS) that names the Emacs key EVENT to Gecko."
  (let ((basic (event-basic-type event))
        (mods (gecko-host--modifiers event)))
    (cons (cond ((symbolp basic) (alist-get basic gecko-host-key-names))
                ;; A capital letter is the letter with shift to Emacs.
                ((/= 0 (logand mods 1)) (string (upcase basic)))
                (t (string basic)))
          mods)))

(defun gecko-host--next-key ()
  "Send the page the oldest waiting key, unless it is deciding on one."
  (while (and gecko-host--keys (not gecko-host--asking))
    (let ((event (pop gecko-host--keys)))
      (if (and (integerp event) (> (event-basic-type event) 127))
          ;; Not a key of any keyboard: text from an input method.
          (gecko-host--input "text" 'text (string event))
        (pcase-let ((`(,key . ,mods) (gecko-host--key event)))
          (setq gecko-host--asking event)
          (gecko-host--ask
           `((t . "key") (id . "s1") (key . ,key) (mods . ,mods))
           (lambda (data)
             (gecko-host--verdict (eq (gethash "handled" data) t)))))))))

(defun gecko-host--verdict (handled)
  "Act on the page's answer about the key it was deciding on."
  (let ((event gecko-host--asking))
    (setq gecko-host--asking nil)
    (if handled
        (gecko-host--next-key)
      ;; Emacs takes this key and those typed after it, which may complete
      ;; its key sequence, with its own bindings for one command.
      (setq unread-command-events
            (append (list event) gecko-host--keys unread-command-events)
            gecko-host--keys nil)
      (with-current-buffer gecko-host--buffer
        (setq gecko-host-forward nil))
      (add-hook 'pre-command-hook #'gecko-host--resume))))

(defun gecko-host--resume ()
  "Send keys to the page first again."
  (remove-hook 'pre-command-hook #'gecko-host--resume)
  (with-current-buffer gecko-host--buffer
    (setq gecko-host-forward t)))

(defun gecko-host-key ()
  "Give the key that ran this command to the page."
  (interactive)
  (setq gecko-host--keys (nconc gecko-host--keys (list last-command-event)))
  (gecko-host--next-key))

(defvar gecko-host-forward-map
  (let ((map (make-sparse-keymap)))
    (dolist (modifiers '(() (control) (meta) (control meta)))
      (cl-loop for char from 32 to 126
               ;; C-g stays with Emacs, and C-[ is how a keymap spells meta.
               unless (and (memq 'control modifiers) (memq char '(?g ?\[)))
               do (define-key map
                              (vector (event-convert-list `(,@modifiers ,char)))
                              #'gecko-host-key)))
    (dolist (modifiers '(() (shift) (control) (meta) (control shift)
                         (meta shift) (control meta)))
      (dolist (key gecko-host-key-names)
        (define-key map (vector (event-convert-list `(,@modifiers ,(car key))))
                    #'gecko-host-key)))
    (define-key map [remap self-insert-command] #'gecko-host-key)
    map)
  "Keys that go to the page while `gecko-host-forward' is non-nil.")

(add-to-list 'minor-mode-map-alist
             (cons 'gecko-host-forward gecko-host-forward-map))

(defvar gecko-host-mode-map
  (let ((map (make-sparse-keymap)))
    ;; A character the page did not want is not for the buffer either.
    (define-key map [remap self-insert-command] #'ignore)
    (define-key map [mouse-movement] #'gecko-host-mouse)
    (dolist (modifiers '(() (control) (shift) (meta) (control shift)))
      (dolist (button '(mouse-1 mouse-2 mouse-3))
        (dolist (count '(() (double) (triple)))
          (dolist (kind '(() (down) (drag)))
            (define-key map
                        (vector (event-convert-list
                                 `(,@modifiers ,@count ,@kind ,button)))
                        #'gecko-host-mouse))))
      (dolist (wheel '(wheel-up wheel-down wheel-left wheel-right))
        (define-key map (vector (event-convert-list `(,@modifiers ,wheel)))
                    #'gecko-host-wheel)))
    map))

(define-derived-mode gecko-host-mode fundamental-mode "Gecko"
  "Major mode of the buffer whose window shows a Gecko session."
  ;; The buffer's one character becomes the view once the session is
  ;; open.  It also carries the pointer shape the page asks for.
  (insert (propertize " " 'pointer 'arrow))
  (set-buffer-modified-p nil)
  (setq buffer-read-only t
        cursor-type nil
        gecko-host-forward t))

;;;; The channel

(defun gecko-host--receive (message)
  (pcase (gethash "t" message)
    ("opened"
     (setq gecko-host--view (gethash "view" message)
           gecko-host--size nil)
     (gecko-host--place))
    ("reply"
     (let* ((number (gethash "cb" message))
            (function (gethash number gecko-host--callbacks)))
       (remhash number gecko-host--callbacks)
       (funcall function (gethash "data" message))))
    ("cursor" (gecko-host--set-pointer (gethash "cursor" message)))
    ("event"
     (when (equal (gethash "e" message) "GeckoView:PageTitleChanged")
       (with-current-buffer gecko-host--buffer
         (rename-buffer
          (format "*gecko: %s*" (gethash "title" (gethash "data" message)))
          t))))))

(defun gecko-host--filter (process chunk)
  (let ((lines (split-string (concat (process-get process 'pending) chunk)
                             "\n")))
    (process-put process 'pending (car (last lines)))
    (dolist (line (butlast lines))
      (gecko-host--receive (json-parse-string line)))))

(defun gecko-host--connected (url)
  (pcase-let ((`(,_window ,width . ,height) (gecko-host--window-size)))
    (gecko-host--send `((t . "open") (id . "s1")
                        (width . ,width) (height . ,height)
                        (initData . ((settings . ,gecko-host-settings)
                                     (modules . ,gecko-host-modules)))))
    (gecko-host--send `((t . "event") (d . "view:s1") (e . "GeckoView:LoadUri")
                        (data . ((uri . ,url) (flags . 0)))))))

(defun gecko-host-demo (binary url)
  "Start the Gecko BINARY and show URL in the selected window."
  (let* ((directory (make-temp-file "gecko-host-" t))
         (control (expand-file-name "host.sock" directory))
         (frames (expand-file-name "frames.sock" directory))
         (profile (expand-file-name "profile" directory)))
    (make-directory profile)
    (setq gecko-host--buffer (get-buffer-create "*gecko*"))
    (pop-to-buffer-same-window gecko-host--buffer)
    (gecko-host-mode)
    ;; Motion matters to a page even while no button is down.
    (setq track-mouse t)
    (wayland-view-listen frames)
    (make-network-process
     :name "gecko-host" :family 'local :service control :server t
     :coding 'utf-8 :noquery t :filter #'gecko-host--filter
     :log (lambda (_server connection _message)
            (setq gecko-host--connection connection)
            (gecko-host--connected url)))
    (let ((process-environment
           `(,(concat "EMACS_GECKO_SOCKET=" control)
             ,(concat "EMACS_GECKO_FRAMES=" frames)
             "MOZ_HEADLESS=1" ,@process-environment)))
      (make-process :name "gecko" :buffer "*gecko-output*" :noquery t
                    :command (list (expand-file-name binary)
                                   "--profile" profile "--no-remote")))
    (add-hook 'window-state-change-functions #'gecko-host--place)))

;;; host.el ends here
