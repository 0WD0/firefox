;;; host.el --- stand-in host inside Emacs  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; The counterpart of host.py for an Emacs whose Wayland backend can show
;; views: start Gecko, open one session, and show its picture over the
;; window of the buffer *gecko*.
;;
;;     emacs -Q -L EVIL -l host.el \
;;       --eval '(gecko-host-demo "OBJDIR/dist/bin/BINARY" "https://example.org")'
;;
;; The session follows the size of that window.  The pointer over it is
;; the page's without this file doing anything: Emacs passes it on by
;; itself, and only tells us when a button goes down there, so that we
;; select the window.
;;
;; The keyboard follows Evil's states:
;;
;; - Normal state browses: the page gets no keys, and Evil's motions
;;   scroll it.  Escape goes to the page, to close what it shows.
;; - Insert state gives the page every key but those of Evil's insert
;;   state and the prefixes in `gecko-host-exceptions'.  Evil's insert
;;   commands that edit text act on the page's field instead.
;; - `gecko-host-direct' gives the page the whole keyboard, from Emacs's
;;   C core, until a key bound to `gecko-host-leave-direct' in
;;   `gecko-host-direct-map' is pressed.
;;
;; The page moves between them: a field the user focuses enters insert
;; state, leaving it or loading another page returns to normal state, a
;; fullscreen page is in insert state and a page that holds the pointer
;; has the whole keyboard.

;;; Code:

(require 'cl-lib)
(require 'evil)

(defgroup gecko-host nil
  "Stand-in host for Gecko sessions."
  :group 'applications)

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

(defun gecko-host--event (event data)
  "Send the session the GeckoView EVENT with DATA."
  (gecko-host--send `((t . "event") (d . "view:s1") (e . ,event)
                      (data . ,data))))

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
           ;; The keyboard is no longer the page's when its window is not.
           (unless focused
             (gecko-host-leave-direct))
           (gecko-host--event "GeckoView:SetFocused"
                              `((focused . ,(or focused :false))))))))))

;;;; The keyboard

(defcustom gecko-host-exceptions
  '("C-c" "C-x" "C-u" "C-h" "M-x" "M-:" "C-\\" "C-g")
  "Keys that stay with Emacs in insert state, as for Ghostel's terminals."
  :type '(repeat string))

(defvar-local gecko-host--forwarding nil
  "Non-nil in the session's buffer while its keys go to the page.")

(defvar gecko-host--field nil
  "What has the page's keyboard focus: nil, `text' or `password'.")
(defvar gecko-host--field-insert nil
  "Non-nil when insert state began because the user focused a field.")
(defvar gecko-host--screen-state nil
  "The Evil state to return to when the page leaves fullscreen.")
(defvar gecko-host--direct nil
  "Non-nil while the page has the whole keyboard; `auto' if it took it.")

(defun gecko-host-key ()
  "Give the page the key that ran this command."
  (interactive)
  (wayland-view-send-key gecko-host--view last-command-event))

(defun gecko-host--keys (keys)
  "Give the page the keys KEYS, a key description."
  (seq-do (lambda (event) (wayland-view-send-key gecko-host--view event))
          (key-parse keys)))

(defun gecko-host-send-next-key ()
  "Give the page the next key as it is."
  (interactive)
  (wayland-view-send-key gecko-host--view (read-event)))

(defun gecko-host-insert-digraph ()
  "Give the page the character of a digraph."
  (interactive)
  (wayland-view-send-key gecko-host--view (evil-read-digraph-char)))

(defun gecko-host-paste-from-register (register)
  "Give the page the text in REGISTER."
  (interactive (list (read-char)))
  (wayland-view-send-text gecko-host--view (evil-get-register register)))

(defun gecko-host-command (command &optional count)
  "Carry out the Gecko COMMAND, such as \"cmd_selectAll\", COUNT times.
It acts where the page's own keys would."
  (gecko-host--send `((t . "command") (id . "s1") (command . ,command)
                      (count . ,(or count 1)))))

(defun gecko-host-scroll (unit count)
  "Scroll the page COUNT UNITs, backward when COUNT is negative.
UNIT is `line', `character' (sideways), `half' a page, `page' or `whole'
to an end.  What scrolls is what can scroll that way nearest the focus."
  (gecko-host--send `((t . "scroll") (id . "s1") (unit . ,(symbol-name unit))
                      (forward . ,(if (< count 0) :false t))
                      (count . ,(abs count)))))

(defun gecko-host--scrolling (unit sign)
  "Return a command that scrolls the page count UNITs, in the direction of SIGN."
  (lambda (count)
    (interactive "p")
    (gecko-host-scroll unit (* sign count))))

(defvar-keymap gecko-host-mode-map
  :doc "Keymap of the session's buffer, in every state."
  ;; A character the page did not get is not for the buffer either.
  "<remap> <self-insert-command>" #'ignore
  "<remap> <evil-force-normal-state>"
  (lambda () (interactive) (gecko-host--keys "<escape>"))
  "<remap> <evil-next-line>" (gecko-host--scrolling 'line 1)
  "<remap> <evil-previous-line>" (gecko-host--scrolling 'line -1)
  "<remap> <evil-forward-char>" (gecko-host--scrolling 'character 1)
  "<remap> <evil-backward-char>" (gecko-host--scrolling 'character -1)
  "<remap> <evil-scroll-down>" (gecko-host--scrolling 'half 1)
  "<remap> <evil-scroll-up>" (gecko-host--scrolling 'half -1)
  "<remap> <evil-scroll-page-down>" (gecko-host--scrolling 'page 1)
  "<remap> <evil-scroll-page-up>" (gecko-host--scrolling 'page -1)
  "<remap> <evil-goto-first-line>" (gecko-host--scrolling 'whole -1)
  "<remap> <evil-goto-line>" (gecko-host--scrolling 'whole 1)
  ;; Evil's insert commands, on the page's field.
  "<remap> <evil-quoted-insert>" #'gecko-host-send-next-key
  "<remap> <evil-insert-digraph>" #'gecko-host-insert-digraph
  "<remap> <evil-paste-from-register>" #'gecko-host-paste-from-register
  "<remap> <evil-delete-backward-word>"
  (lambda () (interactive) (gecko-host--keys "C-<backspace>"))
  "<remap> <evil-delete-back-to-indentation>"
  (lambda () (interactive) (gecko-host--keys "S-<home> <backspace>"))
  "<remap> <evil-delete-backward-char-and-join>"
  (lambda () (interactive) (gecko-host--keys "<backspace>"))
  ;; The page knows its own meaning for these.
  "<remap> <evil-enter-replace-state>" #'gecko-host-key
  "<remap> <evil-copy-from-above>" #'gecko-host-key
  "<remap> <evil-copy-from-below>" #'gecko-host-key
  "<remap> <evil-complete-next>" #'gecko-host-key
  "<remap> <evil-complete-previous>" #'gecko-host-key
  "<remap> <evil-shift-right-line>" #'gecko-host-key
  "<remap> <evil-shift-left-line>" #'gecko-host-key
  "<remap> <evil-paste-last-insertion>" #'gecko-host-key
  "<remap> <evil-backward-word-begin>" #'gecko-host-key
  "<remap> <evil-forward-word-begin>" #'gecko-host-key)

(defconst gecko-host-function-keys
  '(return tab backspace delete escape insert left right up down home end
    prior next menu
    f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12)
  "Function keys the page gets in insert state.")

(defvar gecko-host-forward-map
  (let ((map (make-sparse-keymap))
        (exceptions (mapcar (lambda (key) (aref (key-parse key) 0))
                            gecko-host-exceptions)))
    (dolist (modifiers '(() (control) (meta) (control meta)))
      (cl-loop for char from 32 to 126
               for event = (event-convert-list `(,@modifiers ,char))
               ;; C-[ is how a keymap spells meta.
               unless (or (memq event exceptions) (eq event ?\C-\[))
               do (define-key map (vector event) #'gecko-host-key)))
    (dolist (modifiers '(() (shift) (control) (meta) (control shift)
                         (meta shift) (control meta)))
      (dolist (key gecko-host-function-keys)
        (define-key map (vector (event-convert-list `(,@modifiers ,key)))
                    #'gecko-host-key)))
    (define-key map [remap self-insert-command] #'gecko-host-key)
    map)
  "Keys that go to the page in insert state.")

(add-to-list 'minor-mode-map-alist
             (cons 'gecko-host--forwarding gecko-host-forward-map))

(defvar-keymap gecko-host-direct-map
  :doc "Keys that take the keyboard back from the page.
Bind `gecko-host-leave-direct' here; only single keys count.")

(defvar gecko-host--direct-maps
  `((gecko-host--direct . ,gecko-host-direct-map))
  "Above Evil's maps, so that an exit key is never Evil's.")

(defun gecko-host--forward ()
  "Send keys to the page from now on."
  (setq gecko-host--forwarding t))

(defun gecko-host--stop-forwarding ()
  "Stop sending keys to the page."
  (setq gecko-host--forwarding nil))

(defun gecko-host-direct (&optional auto)
  "Give the page the whole keyboard.
It keeps it until a key bound to `gecko-host-leave-direct' in
`gecko-host-direct-map' is pressed.  AUTO says the page asked for it."
  (interactive)
  (let ((exits (cl-loop for keys in (where-is-internal
                                     #'gecko-host-leave-direct
                                     (list gecko-host-direct-map))
                        when (= (length keys) 1) collect (aref keys 0))))
    (unless exits
      (user-error "No key in `gecko-host-direct-map' leaves direct input"))
    (wayland-view-grab-keyboard gecko-host--view exits)
    (setq gecko-host--direct (if auto 'auto t))
    (force-mode-line-update t)))

(defun gecko-host-leave-direct ()
  "Take the keyboard back from the page."
  (interactive)
  (when gecko-host--direct
    (wayland-view-grab-keyboard nil nil)
    (setq gecko-host--direct nil)
    (force-mode-line-update t)))

;;;; What the page does

(defun gecko-host--in-buffer (function)
  (with-current-buffer gecko-host--buffer
    (funcall function)))

(defun gecko-host--focus (editable change user)
  "Follow the page's keyboard focus into and out of fields."
  (setq gecko-host--field editable)
  (gecko-host--in-buffer
   (lambda ()
     ;; A click in the field a script focused counts as the user's choice.
     (cond ((and editable user (not (eq change 'lost)) (not gecko-host--direct))
            (setq gecko-host--field-insert t)
            (evil-insert-state))
           ((and gecko-host--field-insert (or (eq change 'lost) (not editable)))
            (setq gecko-host--field-insert nil)
            (when (evil-insert-state-p)
              (evil-normal-state)))))))

(defun gecko-host--screen (fullscreen locked)
  "Follow the page into and out of fullscreen and holding the pointer."
  (gecko-host--in-buffer
   (lambda ()
     (cond ((and fullscreen (not gecko-host--screen-state))
            (setq gecko-host--screen-state evil-state)
            (evil-insert-state))
           ((and (not fullscreen) gecko-host--screen-state)
            (evil-change-state gecko-host--screen-state)
            (setq gecko-host--screen-state nil)))))
  (cond ((and locked (not gecko-host--direct))
         (condition-case nil
             (gecko-host-direct 'auto)
           (user-error
            (message "The page holds the pointer; bind a key to leave \
direct input to give it the keyboard"))))
        ((and (not locked) (eq gecko-host--direct 'auto))
         (gecko-host-leave-direct))))

(defun gecko-host-view-event (event)
  "Follow what happens in the session's view."
  (interactive "e")
  (pcase event
    (`(xwidget-event press ,(pred (eql gecko-host--view)))
     (when-let* ((window (get-buffer-window gecko-host--buffer t)))
       (select-window window)))
    (`(xwidget-event focus ,(pred (eql gecko-host--view)) ,editable ,change
                     ,user)
     (gecko-host--focus editable change user))
    (`(xwidget-event screen ,(pred (eql gecko-host--view)) ,fullscreen
                     ,locked)
     (gecko-host--screen fullscreen locked))))

(define-key special-event-map [xwidget-event] #'gecko-host-view-event)

(define-derived-mode gecko-host-mode fundamental-mode "Gecko"
  "Major mode of the buffer whose window shows a Gecko session."
  ;; The buffer's one character becomes the view once the session is open.
  ;; Not whitespace, which Evil cleans up after insert state.
  (insert "\N{OBJECT REPLACEMENT CHARACTER}")
  (set-buffer-modified-p nil)
  (setq buffer-read-only t
        cursor-type nil
        mode-line-process '(gecko-host--direct " Direct"))
  (setq emulation-mode-map-alists
        (cons 'gecko-host--direct-maps
              (delq 'gecko-host--direct-maps emulation-mode-map-alists)))
  (add-hook 'evil-insert-state-entry-hook #'gecko-host--forward nil t)
  (add-hook 'evil-insert-state-exit-hook #'gecko-host--stop-forwarding nil t))

(evil-set-initial-state 'gecko-host-mode 'normal)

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
    ("event"
     (pcase (gethash "e" message)
       ("GeckoView:PageTitleChanged"
        (with-current-buffer gecko-host--buffer
          (rename-buffer
           (format "*gecko: %s*" (gethash "title" (gethash "data" message)))
           t)))
       ("GeckoView:PageStart"
        ;; A new page has no field the user chose.
        (gecko-host--in-buffer
         (lambda ()
           (setq gecko-host--field-insert nil)
           (when (and (evil-insert-state-p) (not gecko-host--screen-state))
             (evil-normal-state)))))))))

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
    (gecko-host--event "GeckoView:LoadUri" `((uri . ,url) (flags . 0)))))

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
