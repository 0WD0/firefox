;;; gecko-host.el --- Gecko's pages in Emacs windows  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;; Version: 0.1.0
;; Package-Requires: ((emacs "32.0") (evil "1.15.0"))

;;; Commentary:

;; The counterpart of tools/host.py for an Emacs whose Wayland backend
;; can show views: start Gecko, and show each of its sessions, a page, over
;; the windows of a buffer of its own.  `gecko-host-browse' shows a URL in
;; a new page, starting `gecko-host-program' with the browser profile in
;; `gecko-host-profile-directory' the first time; killing a page's buffer
;; closes it, and Gecko stops with the last one.  Tests start a throwaway
;; Gecko:
;;
;;     emacs -Q -L EVIL -l gecko-host.el \
;;       --eval '(gecko-host-demo "OBJDIR/dist/bin/gecko-emacs" "https://example.org")'
;;
;; A page is as large as the window that shows it live, and draws nothing
;; while no window shows it.  The pointer over it is the page's without
;; this file doing anything: Emacs passes it on by itself, and only tells
;; us when a button goes down there, so that we select the window.
;;
;; Pages open others as Firefox's tabs do.  A link the page opens in a new
;; window, or one clicked with a modifier or the middle button, gets a page
;; of its own: `pop-to-buffer' shows it in the opener's window, with the
;; category `gecko-host', when it opens in front, and in another window,
;; with the category `gecko-host-popup', when it is a popup, which the page
;; asked for with window features.  One that opens in the background is
;; only a buffer until something shows it, which the echo area tells of as
;; Firefox for Android does, and one opened as a new window gets a frame.  `gecko-host-open' loads a URL in the page, or switches to
;; the page that shows it.
;;
;; The keyboard follows Evil's states:
;;
;; - Motion state browses, and pages begin in it: the page gets no keys,
;;   and Evil's motions scroll it.  Escape goes to the page, to close what
;;   it shows.  Evil's search finds text in the page, and entering insert
;;   state goes into the field used last, or the first one in view.
;; - Normal state has a caret in the page's text, as Vimium's caret mode
;;   does: the character it is on, selected.  Evil's motions move it, from
;;   where the user clicked or found text, or else from the text in view.
;;   Yanking copies what a motion or a text object covers.  Escape goes
;;   back to browsing.
;; - Visual state is the page's selection: the motions extend it, by
;;   whole lines too, and yanking copies it.  Selecting text with the
;;   mouse enters it, and so does `evil-visual-char' when text is
;;   selected; with none it enters normal state, for a place to select
;;   from.  Leaving it, the selection is gone, and the state is the one
;;   before.
;; - Insert state gives the page every key but those of Evil's insert
;;   state and the prefixes in `gecko-host-exceptions'.  Evil's insert
;;   commands that edit text act on the page's field instead.
;; - `gecko-host-direct' gives the page the whole keyboard, from Emacs's
;;   C core, until a key bound to `gecko-host-leave-direct' in
;;   `gecko-host-direct-map' is pressed.
;;
;; The page moves between them: a field the user focuses enters insert
;; state, leaving it or loading another page returns to motion state, a
;; fullscreen page is in insert state and a page that holds the pointer
;; has the whole keyboard.
;;
;; The text field that has the page's focus, unless it is a password
;; field, has a copy in the buffer *gecko field*, which Gecko keeps in step
;; with the field both ways.  There it is Emacs's text: Evil, input
;; methods and every editing command work on it, and the field follows.
;; A child frame shows the buffer in the field's place, inside the page,
;; where Gecko draws the frame's picture instead of the field's text (for
;; inputs and text areas); typing in the field types there, and the
;; pointer over the field is the frame's.  Return, with any modifiers,
;; and the keys in `gecko-host-field-page-keys' still go to the page in
;; insert state, for it to act on.  `gecko-host-leave-field' takes the focus off the field,
;; and `gecko-host-edit-field' shows the buffer in a window instead.
;;
;; A page's request to a security key (WebAuthn: passkeys and second
;; factors) asks in the minibuffer for what the key needs, its PIN or which
;; of its accounts to use, and the mode line tells what the request waits
;; for, such as a touch of the key.
;;
;; `gecko-host-extensions' lists Gecko's extensions (WebExtensions), and
;; `gecko-host-install-extension' installs one from a file, a URL or its
;; page on addons.mozilla.org, after asking whether to grant what it asks
;; for, as updates and extensions asking for more do too.  On the list's
;; line or one read, `gecko-host-toggle-extension' turns an extension on
;; or off, `gecko-host-toggle-extension-private' lets it into private
;; sessions or not, and `gecko-host-update-extension' and
;; `gecko-host-uninstall-extension' update and remove it.
;;
;; `gecko-host-follow-hint', `gecko-host-follow-hint-in-new-page',
;; `gecko-host-follow-hint-in-background', `gecko-host-back',
;; `gecko-host-forward', `gecko-host-open', `gecko-host-browse',
;; `gecko-host-direct', `gecko-host-send-next-key',
;; `gecko-host-leave-field', `gecko-host-edit-field',
;; `gecko-host-picture-in-picture',
;; `gecko-host-cancel-key' and the extension commands have no keys; the
;; rest of the commands of a page are Appkit actions.

;;; Code:

(require 'cl-lib)
(require 'delsel)
(require 'dnd)
(require 'subr-x)
(require 'url-parse)
(require 'evil)

(declare-function ffap-read-file-or-url "ffap" (prompt guess))
(defvar url-http-end-of-headers)
(declare-function appkit-bindings-define "appkit-bindings" (keymap-symbol context &rest actions))
(declare-function appkit-bindings-enable-evil "appkit-bindings" (keymap-symbol))

(defgroup gecko-host nil
  "Stand-in host for Gecko sessions."
  :group 'applications)

(defcustom gecko-host-program "gecko-emacs"
  "The Gecko `gecko-host-browse' starts, a file or a program on `exec-path'."
  :type 'file)

(defcustom gecko-host-profile-directory (locate-user-emacs-file "gecko/")
  "Where Gecko keeps the browser profile: history, cookies, logins."
  :type 'directory)

(defconst gecko-host-settings
  '((sessionContextId . :null) (unsafeSessionContextId . :null)
    (userAgentOverride . :null) (userAgentMode . 0) (allowJavascript . t)
    (displayMode . 0) (viewportMode . 0) (useTrackingProtection . :false)
    (suspendMediaWhenInactive . :false))
  "Session settings; see tools/host.py for why none may be left out.")

(defconst gecko-host-modules
  '((GeckoViewContent . t) (GeckoViewNavigation . t) (GeckoViewProgress . t)
    (GeckoViewScroll . t) (GeckoViewSettings . t) (GeckoViewTab . t)
    (GeckoViewPictureInPicture . t)))

(defvar gecko-host--connection nil "The control channel to Gecko.")
(defvar gecko-host--pages (make-hash-table :test #'equal)
  "The buffers of Gecko's sessions, the pages, by session id.")
(defvar gecko-host--last-page 0 "The number of the page whose id Emacs made last.")
(defvar-local gecko-host--id nil
  "The id of the page's session; in the copy of a field, of the field's page.")
(defvar-local gecko-host--view nil
  "The view number of the page's session, once it is open; in the copy of
a field, of the field's page.")
(defvar-local gecko-host--load nil
  "What the page loads once its session is open, as GeckoView:LoadUri's data.")
(defvar gecko-host--field-buffer nil "The buffer with the copy of the field.")
(defvar gecko-host--field-frame nil
  "The child frame that shows the copy of the field in the field's place.")
(defvar-local gecko-host--size nil "The session's size as (WIDTH . HEIGHT).")
(defvar-local gecko-host--active nil
  "Whether the session draws, as a window shows it; `unknown' at first.")
(defvar-local gecko-host--caret '(nil)
  "What the page was last told of its caret, as (MODE . LINES).
A page begins without one.")

(defvar-local gecko-host--focused nil
  "Whether the session has the keyboard; `unknown' at first.")
(defvar gecko-host--callbacks (make-hash-table)
  "Functions that wait for Gecko's reply, by callback number.
Each takes the reply's data and whether it is a success.")
(defvar gecko-host--last-callback 0)
(defvar gecko-host--processes nil "Gecko and the server it connects to.")
(defvar gecko-host--sockets nil "The directory of the session's sockets.")

(defun gecko-host--send (message)
  (process-send-string gecko-host--connection
                       (concat (json-serialize message) "\n")))

(defun gecko-host--event (event data)
  "Send the page's session the GeckoView EVENT with DATA."
  (gecko-host--send `((t . "event") (d . ,(concat "view:" gecko-host--id))
                      (e . ,event) (data . ,data))))

(defun gecko-host--reply (message data)
  "Answer Gecko's MESSAGE, which waits for it, with DATA."
  (gecko-host--send `((t . "reply") (cb . ,(gethash "cb" message)) (ok . t)
                      (data . ,data))))

;;;; The view

(defun gecko-host--window ()
  "Return the window that shows the page live, or nil.
Of the windows that show its buffer, that is the one used last, as
Emacs decides when it shows the view.  The others show the picture the
view last had there."
  (car (sort (get-buffer-window-list nil nil t)
             :key #'window-use-time :reverse t)))

(defun gecko-host--window-size ()
  "Return (WIDTH . HEIGHT) of the page's window, or nil."
  (when-let* ((window (gecko-host--window)))
    (cons (window-body-width window t) (window-body-height window t))))

(defun gecko-host--place (&rest _)
  "Keep each page as large as its window, and drawing while it has one."
  (let ((selected (window-buffer)))
    ;; Editing the copy of its field is working in the page too.
    (when (eq selected gecko-host--field-buffer)
      (setq selected (buffer-local-value 'gecko-host--page selected)))
    (dolist (page (hash-table-values gecko-host--pages))
      (with-current-buffer page
        (when gecko-host--view
          (gecko-host--place-page (eq page selected)))))))

(defun gecko-host--place-page (focused)
  "Fit the page to its window, and give it the keyboard if FOCUSED."
  (let ((size (gecko-host--window-size)))
    (pcase size
      ((and `(,width . ,height) (guard (not (equal size gecko-host--size))))
       (setq gecko-host--size size)
       ;; The view is the buffer's one character; redisplay puts it where
       ;; that is.
       (with-silent-modifications
         (put-text-property (point-min) (point-max) 'display
                            `(xwidget :view ,gecko-host--view
                                      :width ,width :height ,height)))
       (gecko-host--send `((t . "resize") (id . ,gecko-host--id)
                           (width . ,width) (height . ,height)))))
    (unless (eq (and size t) gecko-host--active)
      (setq gecko-host--active (and size t))
      (gecko-host--event "GeckoView:SetActive"
                         `((active . ,(gecko-host--bool gecko-host--active))))))
  (unless (eq focused gecko-host--focused)
    (setq gecko-host--focused focused)
    ;; The keyboard is no longer the page's when its window is not.
    (unless focused
      (gecko-host-leave-direct))
    (gecko-host--event "GeckoView:SetFocused"
                       `((focused . ,(gecko-host--bool focused))))))

;;;; The keyboard

(defcustom gecko-host-exceptions
  '("C-c" "C-x" "C-u" "C-h" "M-x" "M-:" "C-\\" "C-g")
  "Keys that stay with Emacs in insert state, as for Ghostel's terminals."
  :type '(repeat string))

(defvar-local gecko-host--forwarding nil
  "Non-nil in the session's buffer while its keys go to the page.")

(defvar-local gecko-host--field nil
  "What has the page's keyboard focus: nil, `text' or `password'.")
(defvar-local gecko-host--field-insert nil
  "Non-nil when insert state began because the user focused a field.")
(defvar-local gecko-host--screen-state nil
  "The Evil state to return to when the page leaves fullscreen.")
(defvar-local gecko-host--direct nil
  "Non-nil while the page has the whole keyboard; `auto' if it took it.")

(defun gecko-host-key ()
  "Give the page the key that ran this command, as it was typed.
That is before Emacs dropped a shift it had no binding for, say."
  (interactive)
  (let ((keys (this-single-command-raw-keys)))
    (wayland-view-send-key gecko-host--view (aref keys (1- (length keys))))))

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

(defun gecko-host--bool (value)
  (if value t :false))

(defun gecko-host--page (op &optional fields)
  "Carry out the operation OP in the page, with FIELDS, an alist.
See EmacsCommand.sys.mjs for the operations."
  (gecko-host--send `((t . "page") (id . ,gecko-host--id) (op . ,op) ,@fields)))

(defun gecko-host--query (op &optional fields)
  "Carry out the operation OP in the page and return its answer."
  (let (answered answer)
    (puthash (cl-incf gecko-host--last-callback)
             (lambda (data _ok) (setq answered t answer data))
             gecko-host--callbacks)
    (gecko-host--page op `((cb . ,gecko-host--last-callback) ,@fields))
    (with-timeout (2 (error "The page did not answer %s" op))
      (while (not answered)
        (accept-process-output gecko-host--connection 0.05)))
    (if (eq answer :false) nil answer)))

(defun gecko-host-command (command &optional count)
  "Carry out the Gecko COMMAND, such as \"cmd_selectAll\", COUNT times.
It acts where the page's own keys would."
  (gecko-host--page "command" `((command . ,command) (count . ,(or count 1)))))

;; Gecko's clipboard is its own memory.  What pages copy comes from there
;; to the kill ring, or to the clipboard if it is an image, and what Emacs
;; has goes there when a page is to read it.

(defun gecko-host--selection-image (_selection _type value)
  "Convert VALUE, an image a page copied, to what other programs take."
  (and (eq (car-safe value) 'image/png) value))

(add-to-list 'selection-converter-alist
             '(image/png . gecko-host--selection-image))

(defun gecko-host--clipboard ()
  "Return what the clipboard has for a page, as fields of a message.
That is its files, or else its image, or else the text `yank' inserts:
the files and the image are what a page takes as attachments."
  (let* ((targets (append (gui-get-selection 'CLIPBOARD 'TARGETS) nil))
         (get (lambda (type)
                (and (memq type targets)
                     (let ((value (gui-get-selection 'CLIPBOARD type)))
                       (and (stringp value) (not (string-empty-p value))
                            value)))))
         (files (seq-filter
                 #'file-regular-p
                 (delq nil (mapcar
                            (lambda (uri)
                              (and (string-prefix-p "file:" uri)
                                   (dnd-get-local-file-name uri)))
                            (split-string (or (funcall get 'text/uri-list) "")
                                          "[\r\n\0]+" t))))))
    (cond
     (files `((files . ,(vconcat (mapcar #'expand-file-name files)))))
     ((seq-some (lambda (type)
                  (when-let* ((bytes (funcall get type)))
                    `((image . ,(base64-encode-string bytes t))
                      (type . ,(symbol-name type)))))
                '(image/png image/jpeg image/webp image/gif image/bmp)))
     (t `((text . ,(or (ignore-errors (current-kill 0 t)) "")))))))

(defun gecko-host--send-clipboard ()
  "Make Gecko's clipboard what Emacs's is, for the page to read."
  (gecko-host--send `((t . "clipboard") ,@(gecko-host--clipboard))))

(defun gecko-host-attach-clipboard ()
  "Have the page paste the clipboard as it would on its own key for that.
The page takes what it can use: the files or the image in the clipboard
as attachments where it has a place for them, text into its field.  The
commands that yank only ever insert text."
  (interactive)
  (gecko-host--send-clipboard)
  (gecko-host-command "cmd_paste"))

(defun gecko-host-scroll (unit count)
  "Scroll the page COUNT UNITs, backward when COUNT is negative.
UNIT is `line', `character' (sideways), `half' a page, `page' or `whole'
to an end.  What scrolls is what can scroll that way nearest the focus."
  (gecko-host--page "scroll" `((unit . ,(symbol-name unit))
                               (forward . ,(gecko-host--bool (> count 0)))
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
  "<remap> <evil-search-forward>" #'gecko-host-find
  "<remap> <evil-ex-search-forward>" #'gecko-host-find
  "<remap> <evil-search-backward>" #'gecko-host-find-backward
  "<remap> <evil-ex-search-backward>" #'gecko-host-find-backward
  "<remap> <evil-search-next>" #'gecko-host-find-next
  "<remap> <evil-ex-search-next>" #'gecko-host-find-next
  "<remap> <evil-search-previous>" #'gecko-host-find-previous
  "<remap> <evil-ex-search-previous>" #'gecko-host-find-previous
  "<remap> <evil-insert>" #'gecko-host-insert
  "<remap> <evil-append>" #'gecko-host-insert
  "<remap> <evil-insert-line>" #'gecko-host-insert
  "<remap> <evil-append-line>" #'gecko-host-insert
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

(defconst gecko-host--function-key-modifiers
  '(() (shift) (control) (meta) (control shift) (meta shift) (control meta))
  "The modifiers that the page gets function keys with.")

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
    (dolist (modifiers gecko-host--function-key-modifiers)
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

;;;; The focused field

(defcustom gecko-host-field-page-keys '("TAB" "<backtab>")
  "Keys besides Return that go to the page in insert state in the copy
of its field.  The page acts on them: Tab moves on to the next field.
What they do to the text comes back to the copy.  In a field of one line
the up and down arrows go too.  Set this before loading this file."
  :type '(repeat key))

(defcustom gecko-host-field-in-page t
  "Whether the copy of the page's field shows in the field's place.
When nil, the page draws the field, and typing there goes to the page
key by key."
  :type 'boolean
  :set (lambda (symbol value)
         (set-default-toplevel-value symbol value)
         (when (bound-and-true-p gecko-host--box)
           (gecko-host--show-field-frame))))

(defvar-local gecko-host--generation nil
  "The generation of the field the buffer is a copy of; nil if it has gone.")
(defvar-local gecko-host--serial 0
  "The serial number of Emacs's last edit or selection in the field.")
(defvar-local gecko-host--multiline nil "Whether the field has lines.")
(defvar-local gecko-host--told nil
  "The field's selection as (ANCHOR . FOCUS), as the page has it lately.")
(defvar-local gecko-host--page nil "The page whose field the buffer is a copy of.")
(defvar gecko-host--applying nil "Non-nil while the copy takes the page's changes.")

(defun gecko-host--field-buffer ()
  (unless (buffer-live-p gecko-host--field-buffer)
    (with-current-buffer (setq gecko-host--field-buffer
                               (get-buffer-create "*gecko field*"))
      (gecko-host-field-mode)
      ;; It is the page's field, not a document, whatever the hooks of
      ;; text modes turn on.
      (display-line-numbers-mode -1)))
  gecko-host--field-buffer)

(defun gecko-host--field-selection ()
  "Return the buffer's selection as (ANCHOR . FOCUS), counted from 0."
  (cond ((evil-visual-state-p)
         (let ((beginning (1- evil-visual-beginning))
               (end (1- evil-visual-end)))
           (if (< (point) (mark)) (cons end beginning) (cons beginning end))))
        ((region-active-p) (cons (1- (mark)) (1- (point))))
        (t (cons (1- (point)) (1- (point))))))

(defun gecko-host--field-changed (beginning end old-length)
  "Make the page's field what the buffer became."
  (when (and gecko-host--generation (not gecko-host--applying))
    (wayland-view-field-edit gecko-host--view gecko-host--generation
                             (cl-incf gecko-host--serial)
                             (1- beginning) (+ beginning old-length -1)
                             (buffer-substring-no-properties beginning end))
    ;; The page's caret goes after the new text.
    (setq gecko-host--told (cons (1- end) (1- end)))))

(defun gecko-host--field-moved ()
  "Give the page's field the buffer's selection after a command."
  (when gecko-host--generation
    (let ((selection (gecko-host--field-selection)))
      (unless (equal selection gecko-host--told)
        (setq gecko-host--told selection)
        (wayland-view-field-select gecko-host--view gecko-host--generation
                                   (cl-incf gecko-host--serial)
                                   (car selection) (cdr selection))))))

(defun gecko-host--field-select (anchor focus)
  "Take the page's selection from ANCHOR to FOCUS, counted from 0."
  (setq gecko-host--told (cons anchor focus))
  (goto-char (1+ focus))
  (dolist (window (get-buffer-window-list nil nil t))
    (set-window-point window (point)))
  ;; Typing replaces what the page selected, such as a completion it
  ;; offers.
  (if (and (/= anchor focus) (evil-insert-state-p))
      (set-mark (1+ anchor))
    (deactivate-mark)))

(defun gecko-host--field (generation serial start end text anchor focus flags)
  "Follow the page's field into its copy; see `wayland-view-listen'."
  (let ((page (current-buffer))
        (inhibit-read-only t)
        (gecko-host--applying t))
    (with-current-buffer (gecko-host--field-buffer)
      (cond
       ((memq 'gone flags)
        (when (eql generation gecko-host--generation)
          (setq gecko-host--generation nil
                buffer-read-only t)
          (gecko-host--hide-field-frame)))
       ((memq 'new flags)
        (setq gecko-host--page page
              gecko-host--id (buffer-local-value 'gecko-host--id page)
              gecko-host--view (buffer-local-value 'gecko-host--view page)
              gecko-host--generation generation
              gecko-host--serial 0
              gecko-host--multiline (and (memq 'multiline flags) t)
              buffer-read-only nil
              truncate-lines (not gecko-host--multiline)
              word-wrap gecko-host--multiline)
        (erase-buffer)
        (insert text)
        (buffer-disable-undo)
        (buffer-enable-undo)
        (gecko-host--field-select anchor focus))
       ((not (eql generation gecko-host--generation)))
       ;; This leaves out edits on their way to the page; ask for what the
       ;; page made of them.
       ((/= serial gecko-host--serial)
        (wayland-view-field-resync gecko-host--view generation
                                   gecko-host--serial))
       (t
        (if (memq 'whole flags)
            (replace-region-contents (point-min) (point-max) text)
          (replace-region-contents (1+ start) (1+ end) text))
        (gecko-host--field-select anchor focus))))))

(defvar gecko-host--box nil
  "Where the field is and its colors, as
(GENERATION X Y WIDTH HEIGHT COLOR BACKGROUND CARET).")

(defun gecko-host--field-box (&rest box)
  "Follow the field to where BOX says it is; see `wayland-view-listen'."
  (setq gecko-host--box box)
  (gecko-host--show-field-frame)
  (gecko-host--enter-field))

(defun gecko-host--field-page ()
  "Return the page whose field has a copy, or nil."
  (and (buffer-live-p gecko-host--field-buffer)
       (buffer-local-value 'gecko-host--page gecko-host--field-buffer)))

(defun gecko-host--show-field-frame ()
  "Put the frame of the field's copy in the field's place, as large as it."
  (pcase-let* ((`(,generation ,_x ,_y ,width ,height . ,look) gecko-host--box)
               (page (gecko-host--field-page))
               (window (and page (with-current-buffer page (gecko-host--window)))))
    (if (not (and gecko-host-field-in-page window
                  (eql generation (buffer-local-value 'gecko-host--generation
                                                      (gecko-host--field-buffer)))
                  (> width 0) (> height 0)))
        (gecko-host--hide-field-frame)
      ;; As small as the field, even if that is less than a few lines.
      (let ((frame-resize-pixelwise t)
            (window-min-height 1)
            (parent (window-frame window)))
        (unless (frame-live-p gecko-host--field-frame)
          (setq gecko-host--field-frame
                (make-frame
                 `((parent-frame . ,parent) (minibuffer . nil)
                   (visibility . nil) (undecorated . t) (no-other-frame . t)
                   (unsplittable . t) (skip-taskbar . t) (desktop-dont-save . t)
                   (internal-border-width . 0) (child-frame-border-width . 0)
                   (left-fringe . 0) (right-fringe . 0)
                   (vertical-scroll-bars . nil) (horizontal-scroll-bars . nil)
                   (menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
                   (width . (text-pixels . ,width))
                   (height . (text-pixels . ,height)))))
          (let ((window (frame-root-window gecko-host--field-frame)))
            (set-window-buffer window gecko-host--field-buffer)
            (set-window-dedicated-p window t)
            (set-window-parameter window 'mode-line-format 'none)
            (set-window-parameter window 'header-line-format 'none)))
        ;; The keyboard reaches it through the frame that has the session.
        (unless (eq (frame-parent gecko-host--field-frame) parent)
          (set-frame-parameter gecko-host--field-frame 'parent-frame parent))
        ;; It has the field's colors, as the page would draw it.
        (unless (equal (frame-parameter gecko-host--field-frame
                                        'gecko-host-look)
                       look)
          (pcase-let ((`(,color ,background ,caret) look))
            (set-frame-parameter gecko-host--field-frame 'gecko-host-look look)
            (set-face-attribute 'default gecko-host--field-frame
                                :foreground color :background background)
            (set-frame-parameter gecko-host--field-frame 'cursor-color caret)))
        (set-frame-size gecko-host--field-frame width height t)
        (unless (eql (frame-parameter gecko-host--field-frame 'gecko-host-field)
                     generation)
          (set-frame-parameter gecko-host--field-frame 'gecko-host-field
                               generation)
          (wayland-view-field-frame gecko-host--field-frame
                                    (buffer-local-value 'gecko-host--view page)
                                    generation))
        (make-frame-visible gecko-host--field-frame)))))

(defun gecko-host--enter-field ()
  "Give the keyboard to the frame of the field's copy, if the user is
typing in the field and the frame shows."
  (when gecko-host--field-insert
    (gecko-host--show-field-frame))
  (when (and gecko-host--field-insert
             (frame-live-p gecko-host--field-frame)
             (frame-visible-p gecko-host--field-frame)
             (not (eq (selected-frame) gecko-host--field-frame)))
    ;; The buffer may have changed while another window had it.
    (set-window-point (frame-root-window gecko-host--field-frame)
                      (with-current-buffer gecko-host--field-buffer (point)))
    (x-focus-frame gecko-host--field-frame t)
    (select-frame gecko-host--field-frame)
    (with-current-buffer gecko-host--field-buffer
      (evil-insert-state))))

(defun gecko-host--field-selected (frame)
  "Type in the field once its frame has the keyboard, as after a click there."
  (when (and (eq frame gecko-host--field-frame)
             (eq (selected-frame) frame)
             (not (eq (old-selected-frame) frame)))
    (with-current-buffer (gecko-host--field-page)
      (setq gecko-host--field-insert t))
    (with-current-buffer gecko-host--field-buffer
      (unless (evil-insert-state-p)
        (evil-insert-state)))))

(add-hook 'window-selection-change-functions #'gecko-host--field-selected)

(defun gecko-host--leave-field-frame ()
  "Give the keyboard back to the page's window."
  (when (and (frame-live-p gecko-host--field-frame)
             (eq (selected-frame) gecko-host--field-frame))
    (let ((parent (frame-parent gecko-host--field-frame)))
      (x-focus-frame parent t)
      (select-frame parent)
      (when-let* ((page (gecko-host--field-page))
                  (window (with-current-buffer page (gecko-host--window))))
        (select-window window)))))

(defun gecko-host--hide-field-frame ()
  (when (frame-live-p gecko-host--field-frame)
    (gecko-host--leave-field-frame)
    (make-frame-invisible gecko-host--field-frame t)))

(defun gecko-host-leave-field ()
  "Take the page's focus off its field, to browse again."
  (interactive)
  (gecko-host--page "blur"))

(defun gecko-host-edit-field ()
  "Edit the field that has the page's focus in its copy.
The copy goes on in the Evil state the page's buffer was in."
  (interactive)
  (let ((state (buffer-local-value 'evil-state (gecko-host--field-page))))
    ;; The copy is text to edit, where browsing has no like.
    (when (eq state 'motion)
      (setq state 'normal))
    (unless (buffer-local-value 'gecko-host--generation
                                (gecko-host--field-buffer))
      (user-error "No field in the page has the focus"))
    (pop-to-buffer gecko-host--field-buffer)
    (evil-change-state state)))

(defvar-keymap gecko-host-field-mode-map
  :doc "Keymap of the copy of the page's field.")

;; Escape in normal state closes what the page shows, as in its buffer.
(evil-define-key* 'normal gecko-host-field-mode-map
  [remap evil-force-normal-state]
  (lambda () (interactive) (gecko-host--keys "<escape>")))

(dolist (key gecko-host-field-page-keys)
  (evil-define-key* 'insert gecko-host-field-mode-map
    (key-parse key) #'gecko-host-key))

;; Return, whatever the modifiers, does what the page says: no standard
;; does, and pages differ.  Text areas break the line, chat pages send on
;; Return and break it on S-RET, others submit on C-RET.  Emacs's own
;; commands that insert a newline put it in the copy as it is.
(dolist (modifiers gecko-host--function-key-modifiers)
  (evil-define-key* 'insert gecko-host-field-mode-map
    (vector (event-convert-list `(,@modifiers return))) #'gecko-host-key))

(let ((one-line `(menu-item "" gecko-host-key
                            :filter ,(lambda (command)
                                       (unless gecko-host--multiline command)))))
  (evil-define-key* 'insert gecko-host-field-mode-map
    [up] one-line [down] one-line))

(define-derived-mode gecko-host-field-mode text-mode "Gecko field"
  "Major mode of the copy of the text field that has the page's focus."
  (setq buffer-read-only t)
  (add-hook 'after-change-functions #'gecko-host--field-changed nil t)
  (add-hook 'post-command-hook #'gecko-host--field-moved nil t)
  ;; Typing replaces the selection, as in the page.
  (setq-local delete-selection-mode t)
  (add-hook 'pre-command-hook #'delete-selection-pre-hook nil t))

;;;; Browsing

(defvar-local gecko-host--url nil "The address of the page the session shows.")
(defvar-local gecko-host--title nil "The title of the page the session shows.")
(defvar-local gecko-host--search nil
  "The last search in the page, as (TEXT . BACKWARD).")

(defun gecko-host--select (&rest _)
  "Give the page a caret in normal state and a selection in visual state.
The page also hears whether the selection is of whole lines."
  (let ((caret (cons (pcase evil-state
                       ((or 'normal 'operator) "caret")
                       ('visual "visual"))
                     (and (evil-visual-state-p) (eq (evil-visual-type) 'line)))))
    (unless (equal caret gecko-host--caret)
      (setq gecko-host--caret caret)
      (gecko-host--page "select"
                        `(,@(and (car caret) `((mode . ,(car caret))))
                          (lines . ,(gecko-host--bool (cdr caret))))))))

(defun gecko-host--unselect ()
  "Leave the page no selection, on the way out of visual state."
  (gecko-host--page "collapse" '((start . :false))))

(defvar gecko-host--extend nil
  "Non-nil while motions extend the selection outside visual state.")

(defvar gecko-host--motions nil "The commands that move the page's caret.")

(defun gecko-host--moving (unit sign)
  "Return a command that moves the page's caret count UNITs in the
direction of SIGN, extending the selection in visual state."
  (let ((command
         (lambda (count)
           (interactive "p")
           (gecko-host--page
            "move" `((unit . ,unit) (forward . ,(gecko-host--bool (> sign 0)))
                     (extend . ,(gecko-host--bool (or gecko-host--extend
                                                      (evil-visual-state-p))))
                     (count . ,count))))))
    (push command gecko-host--motions)
    command))

(defun gecko-host--object (unit &optional around)
  "Select the UNIT at the page's caret; see EmacsCommand.sys.mjs."
  (gecko-host--page "object" `((unit . ,unit) (around . ,(gecko-host--bool around)))))

(defun gecko-host-inner-word ()
  "Select the word at the page's caret."
  (interactive)
  (gecko-host--object "word"))

(defun gecko-host-a-word ()
  "Select the word at the page's caret and the space after it."
  (interactive)
  (gecko-host--object "word" t))

(defun gecko-host-line ()
  "Select the line the page's caret is in, as it is laid out."
  (interactive)
  (gecko-host--object "line"))

(defun gecko-host-paragraph ()
  "Select the block of text the page's caret is in."
  (interactive)
  (gecko-host--object "paragraph"))

(defun gecko-host-exchange ()
  "Go to the other end of the page's selection."
  (interactive)
  (gecko-host--page "exchange"))

(defun gecko-host-caret ()
  "Put a caret in the page's text, for Evil's motions to move."
  (interactive)
  (evil-normal-state))

(defun gecko-host-visual ()
  "Extend the text selected in the page, or put a caret in its text first.
As in Vimium, there has to be a place to select from."
  (interactive)
  (if (gecko-host--query "selected")
      (call-interactively #'evil-visual-char)
    (evil-normal-state)))

(defun gecko-host--copy ()
  "Put the text selected in the page in the kill ring; leave the caret
at its start."
  (kill-new (or (gecko-host--query "selection") ""))
  (gecko-host--page "collapse" '((start . t))))

(defun gecko-host-yank-motion (count)
  "Copy the page's text from the caret over the motion typed next, COUNT
times, or the text object typed next."
  (interactive "P")
  (pcase-let ((`(,motion ,count)
               (let ((keys (nth 2 (evil-extract-count (this-command-keys)))))
                 (evil-with-state operator
                   ;; The command's own keys again mean the line, as with
                   ;; Evil's operators.
                   (cl-loop for keys on (listify-key-sequence keys) do
                            (define-key evil-operator-shortcut-map
                                        (vconcat keys) #'evil-line-or-visual-line))
                   (evil-read-motion nil (and count (prefix-numeric-value count)))))))
    (let ((gecko-host--extend t))
      (cond ((memq motion gecko-host--motions) (funcall motion (or count 1)))
            ((memq motion '(gecko-host-inner-word gecko-host-a-word
                            gecko-host-line gecko-host-paragraph))
             (funcall motion))
            (t (user-error "Not a motion in a page"))))
    (gecko-host--copy)))

(defun gecko-host-yank-line ()
  "Copy the line of the page's text that the caret is on."
  (interactive)
  (gecko-host--object "line")
  (gecko-host--copy))

(defun gecko-host-yank ()
  "Put the text selected in the page in the kill ring."
  (interactive)
  (gecko-host--copy)
  (evil-exit-visual-state))

(defun gecko-host-find (&optional backward)
  "Find text in the page as it is typed, BACKWARD with a prefix argument.
The match is selected, for visual state to start from; in normal state
the caret goes to it."
  (interactive "P")
  (let* ((page (current-buffer))
         (find (lambda (&rest _)
                 (let ((text (minibuffer-contents-no-properties)))
                   (with-current-buffer page
                     (gecko-host--page "find" `((text . ,text)
                                                (backward . ,(gecko-host--bool backward))
                                                (again . :false)))))))
         text)
    (gecko-host--page "findBegin")
    (unwind-protect
        (setq text (minibuffer-with-setup-hook
                       (lambda () (add-hook 'after-change-functions find nil t))
                     (read-from-minibuffer (if backward "?" "/"))))
      (gecko-host--page "findEnd" `((cancel . ,(gecko-host--bool (not text))))))
    (gecko-host--found)
    (setq gecko-host--search (cons text backward))))

(defun gecko-host--found ()
  "In normal state the caret goes to the match; elsewhere it stays selected."
  (when (evil-normal-state-p)
    (gecko-host--page "collapse" '((start . t)))))

(defun gecko-host-find-backward ()
  "Find text in the page backward as it is typed."
  (interactive)
  (gecko-host-find t))

(defun gecko-host-find-next (count &optional reverse)
  "Select the COUNTth next match of the last search, the other way with REVERSE."
  (interactive "p")
  (pcase-let ((`(,text . ,backward) gecko-host--search))
    (unless text
      (user-error "No search in this page yet"))
    (dotimes (_ count)
      (gecko-host--page "find" `((text . ,text)
                                 (backward . ,(gecko-host--bool (xor backward reverse)))
                                 (again . t))))
    (gecko-host--found)))

(defun gecko-host-find-previous (count)
  "Select the COUNTth match of the last search, the other way."
  (interactive "p")
  (gecko-host-find-next count t))

(defun gecko-host-insert ()
  "Type into the page: into the field used last, or else the first in view."
  (interactive)
  (when (gecko-host--query "focusField")
    (setq gecko-host--field-insert t))
  (evil-insert-state)
  (gecko-host--enter-field))

(defcustom gecko-host-hint-chars "asdfghjkl"
  "The characters that link hints are made of."
  :type 'string)

(defun gecko-host-follow-hint (&optional where)
  "Label what can be clicked in the page, and click the one whose label is typed.
WHERE, `foreground' or `background', opens a link in a new page instead."
  (interactive)
  (let* ((count (gecko-host--query "hints" `((chars . ,gecko-host-hint-chars))))
         (length (if (zerop count) 0 (max 1 (ceiling (log count (length gecko-host-hint-chars))))))
         (typed "")
         picked)
    (when (zerop count)
      (user-error "Nothing to click in view"))
    ;; Labels are all as long, so the last character picks.
    (while (< (length typed) length)
      (let ((char (read-char-exclusive (format "Hint: %s" typed))))
        (unless (seq-contains-p gecko-host-hint-chars char)
          (gecko-host--page "hintsClear")
          (user-error "No such hint"))
        (setq typed (concat typed (string char)))
        (gecko-host--page "hintsFilter" `((typed . ,typed)))))
    (setq picked (gecko-host--query "hintsPick"
                                    `((label . ,typed)
                                      ,@(and where `((where . ,(symbol-name where)))))))
    (when picked
      (setq gecko-host--field-insert t)
      (evil-insert-state)
      (gecko-host--enter-field))))

(defun gecko-host-follow-hint-in-new-page ()
  "Open the link whose label is typed in a new page, in front."
  (interactive)
  (gecko-host-follow-hint 'foreground))

(defun gecko-host-follow-hint-in-background ()
  "Open the link whose label is typed in a new page, behind this one."
  (interactive)
  (gecko-host-follow-hint 'background))

(defun gecko-host-activate ()
  "Do what Return does to what has the page's focus."
  (interactive)
  (gecko-host--keys "<return>"))

(defun gecko-host-next-button (count)
  "Move the page's focus COUNT places on, as Tab does."
  (interactive "p")
  (dotimes (_ count) (gecko-host--keys "<tab>")))

(defun gecko-host-previous-button (count)
  "Move the page's focus COUNT places back, as Shift-Tab does."
  (interactive "p")
  (dotimes (_ count) (gecko-host--keys "S-<tab>")))

(defun gecko-host-copy-link ()
  "Put the address of the page in the kill ring."
  (interactive)
  (kill-new gecko-host--url)
  (message "%s" gecko-host--url))

(defun gecko-host-back ()
  "Go back in the session's history."
  (interactive)
  (gecko-host--event "GeckoView:GoBack" '((userInteraction . t))))

(defun gecko-host-forward ()
  "Go forward in the session's history."
  (interactive)
  (gecko-host--event "GeckoView:GoForward" '((userInteraction . t))))

(defun gecko-host-reload ()
  "Load the page again."
  (interactive)
  (gecko-host--event "GeckoView:Reload" '((flags . 0))))

(defun gecko-host--page-showing (url)
  "Return a page that shows URL, or nil."
  (seq-find (lambda (page) (equal (buffer-local-value 'gecko-host--url page) url))
            (hash-table-values gecko-host--pages)))

(defun gecko-host--read-url (prompt &optional default)
  "Read a URL with PROMPT, completing those of the pages."
  (completing-read prompt
                   (delete-dups (mapcar (lambda (page)
                                          (buffer-local-value 'gecko-host--url page))
                                        (hash-table-values gecko-host--pages)))
                   nil nil nil nil default))

(defun gecko-host-open (url)
  "Show URL in this page, or switch to another page that shows it."
  (interactive (list (gecko-host--read-url "Open: " gecko-host--url)))
  (if-let* ((page (gecko-host--page-showing url))
            ((not (eq page (current-buffer)))))
      (pop-to-buffer-same-window page)
    (gecko-host--event "GeckoView:LoadUri" `((uri . ,url) (flags . 0)))))

(defconst gecko-host--ignored-commands
  '(;; Changes to text: the buffer's one character is not the page's.
    evil-change evil-change-line evil-substitute evil-change-whole-line
    evil-delete evil-delete-line evil-delete-char evil-delete-backward-char
    evil-replace evil-replace-state evil-enter-replace-state
    evil-insert-resume evil-insert-0-line
    evil-open-below evil-open-above
    evil-paste-after evil-paste-before
    evil-paste-after-cursor-after evil-paste-before-cursor-after
    evil-paste-pop evil-paste-pop-next
    evil-join evil-join-whitespace evil-indent evil-undo evil-redo
    evil-shift-left evil-shift-right evil-invert-char evil-invert-case
    evil-downcase evil-upcase evil-rot13 evil-fill evil-fill-and-move
    evil-ex-repeat-substitute evil-ex-repeat-global-substitute
    evil-repeat evil-repeat-pop evil-repeat-pop-next evil-shell-command
    ispell-word
    evil-toggle-fold evil-open-fold evil-open-fold-rec evil-close-fold
    evil-open-folds evil-close-folds
    ;; The page's selection is one run of text, and browsing has none; the
    ;; states that have one map these again.
    evil-yank evil-yank-line evil-visual-block evil-visual-restore
    evil-visual-exchange-corners
    ;; Motions the page's caret has no like of, or browsing has no caret
    ;; for; the states that have one map those it can do again.
    evil-forward-word-begin evil-forward-WORD-begin
    evil-forward-word-end evil-forward-WORD-end
    evil-backward-word-begin evil-backward-WORD-begin
    evil-backward-word-end evil-backward-WORD-end
    evil-find-char evil-find-char-backward
    evil-find-char-to evil-find-char-to-backward
    evil-repeat-find-char evil-repeat-find-char-reverse
    evil-end-of-line evil-beginning-of-line evil-first-non-blank
    evil-beginning-of-visual-line evil-end-of-visual-line
    evil-first-non-blank-of-visual-line evil-last-non-blank
    evil-middle-of-visual-line evil-percentage-of-line
    evil-goto-char evil-goto-column
    evil-forward-paragraph evil-backward-paragraph
    evil-forward-sentence-begin evil-backward-sentence-begin
    evil-forward-section-begin evil-forward-section-end
    evil-backward-section-begin evil-backward-section-end
    evil-next-close-paren evil-previous-open-paren
    evil-next-close-brace evil-previous-open-brace evil-jump-item
    evil-next-line-first-non-blank evil-next-line-1-first-non-blank
    evil-previous-line-first-non-blank
    evil-window-top evil-window-middle evil-window-bottom
    evil-goto-mark evil-goto-mark-line evil-set-marker
    evil-next-mark evil-next-mark-line
    evil-previous-mark evil-previous-mark-line
    evil-goto-last-change evil-goto-last-change-reverse
    evil-next-flyspell-error evil-prev-flyspell-error
    evil-lookup evil-goto-definition evil-jump-to-tag
    evil-next-match evil-previous-match
    evil-search-word-forward evil-ex-search-word-forward
    evil-search-word-backward evil-ex-search-word-backward
    evil-search-unbounded-word-forward evil-ex-search-unbounded-word-forward
    evil-search-unbounded-word-backward evil-ex-search-unbounded-word-backward
    ;; Scrolling that puts a line of text somewhere.
    evil-scroll-left evil-scroll-right
    evil-scroll-start-column evil-scroll-end-column
    evil-scroll-top-line-to-bottom evil-scroll-bottom-line-to-top
    evil-scroll-line-to-top evil-scroll-line-to-top-first-non-blank
    evil-scroll-line-to-center evil-scroll-line-to-center-first-non-blank
    evil-scroll-line-to-bottom evil-scroll-line-to-bottom-first-non-blank
    ;; Text objects of source text.
    evil-inner-word evil-inner-WORD evil-a-word evil-a-WORD
    evil-inner-symbol evil-a-symbol
    evil-inner-sentence evil-a-sentence
    evil-inner-paragraph evil-a-paragraph
    evil-inner-double-quote evil-a-double-quote
    evil-inner-single-quote evil-a-single-quote
    evil-inner-back-quote evil-a-back-quote
    evil-inner-paren evil-a-paren evil-inner-bracket evil-a-bracket
    evil-inner-curly evil-a-curly evil-inner-angle evil-an-angle
    evil-inner-tag evil-a-tag)
  "Evil commands that mean nothing in a page as it is browsed.
They would act on the buffer's one character; as in video.el, they are
remapped as one policy.  Normal and visual state map again what the
page's caret and selection can do.")

;; Motion state's map is what normal and visual state fall back to, so
;; what is ignored here is ignored in them too, unless they say otherwise.
(dolist (command gecko-host--ignored-commands)
  (evil-define-key* 'motion gecko-host-mode-map
    (vector 'remap command) #'ignore))

;; Browsing has no state of Evil's to return to but motion state, whose
;; map lacks these keys of normal state.
(evil-define-key* 'motion gecko-host-mode-map
  [escape] (lambda () (interactive) (gecko-host--keys "<escape>"))
  "i" #'gecko-host-insert
  "a" #'gecko-host-insert
  "I" #'gecko-host-insert
  "A" #'gecko-host-insert
  [remap evil-visual-char] #'gecko-host-visual
  ;; Evil's scrolling that a page has the like of.
  [remap evil-scroll-line-down] (gecko-host--scrolling 'line 1)
  [remap evil-scroll-line-up] (gecko-host--scrolling 'line -1)
  [remap evil-next-visual-line] (gecko-host--scrolling 'line 1)
  [remap evil-previous-visual-line] (gecko-host--scrolling 'line -1)
  [remap evil-scroll-column-right] (gecko-host--scrolling 'character 1)
  [remap evil-scroll-column-left] (gecko-host--scrolling 'character -1))

(evil-define-key* 'insert gecko-host-mode-map
  [remap evil-normal-state] #'evil-motion-state)

;; Evil's motions move the page's caret in normal state, and its selection
;; in visual state; operator state reads them for normal state, and looks
;; in motion state's map before normal state's.
(let ((motions
       `(([remap evil-forward-char] ,(gecko-host--moving "character" 1))
         ([remap evil-backward-char] ,(gecko-host--moving "character" -1))
         ([remap evil-forward-word-begin] ,(gecko-host--moving "wordStart" 1))
         ([remap evil-forward-WORD-begin] ,(gecko-host--moving "wordStart" 1))
         ([remap evil-forward-word-end] ,(gecko-host--moving "word" 1))
         ([remap evil-forward-WORD-end] ,(gecko-host--moving "word" 1))
         ([remap evil-backward-word-begin] ,(gecko-host--moving "word" -1))
         ([remap evil-backward-WORD-begin] ,(gecko-host--moving "word" -1))
         ([remap evil-next-line] ,(gecko-host--moving "line" 1))
         ([remap evil-previous-line] ,(gecko-host--moving "line" -1))
         ([remap evil-next-visual-line] ,(gecko-host--moving "line" 1))
         ([remap evil-previous-visual-line] ,(gecko-host--moving "line" -1))
         ([remap evil-end-of-line] ,(gecko-host--moving "lineEdge" 1))
         ([remap evil-beginning-of-line] ,(gecko-host--moving "lineEdge" -1))
         ([remap evil-first-non-blank] ,(gecko-host--moving "lineEdge" -1))
         ;; The page's lines are the ones it shows.
         ([remap evil-end-of-visual-line] ,(gecko-host--moving "lineEdge" 1))
         ([remap evil-last-non-blank] ,(gecko-host--moving "lineEdge" 1))
         ([remap evil-beginning-of-visual-line]
          ,(gecko-host--moving "lineEdge" -1))
         ([remap evil-first-non-blank-of-visual-line]
          ,(gecko-host--moving "lineEdge" -1))
         ([remap evil-forward-paragraph] ,(gecko-host--moving "paragraph" 1))
         ([remap evil-backward-paragraph] ,(gecko-host--moving "paragraph" -1))
         ([remap evil-scroll-page-down] ,(gecko-host--moving "page" 1))
         ([remap evil-scroll-page-up] ,(gecko-host--moving "page" -1))
         ([remap evil-goto-line] ,(gecko-host--moving "whole" 1))
         ([remap evil-goto-first-line] ,(gecko-host--moving "whole" -1)))))
  (dolist (state '(normal visual operator))
    (pcase-dolist (`(,key ,command) motions)
      (evil-define-key* state gecko-host-mode-map key command))))

(evil-define-key* 'normal gecko-host-mode-map
  [remap evil-force-normal-state] #'evil-motion-state
  [remap evil-yank] #'gecko-host-yank-motion
  [remap evil-yank-line] #'gecko-host-yank-line)

(evil-define-key* 'visual gecko-host-mode-map
  [remap evil-yank] #'gecko-host-yank
  [remap evil-yank-line] #'gecko-host-yank
  [remap exchange-point-and-mark] #'gecko-host-exchange
  [remap evil-visual-exchange-corners] #'gecko-host-exchange)

;; Evil's text objects, where the page has the like.
(evil-define-key* '(operator visual) gecko-host-mode-map
  [remap evil-inner-word] #'gecko-host-inner-word
  [remap evil-inner-WORD] #'gecko-host-inner-word
  [remap evil-a-word] #'gecko-host-a-word
  [remap evil-a-WORD] #'gecko-host-a-word
  [remap evil-inner-symbol] #'gecko-host-inner-word
  [remap evil-a-symbol] #'gecko-host-a-word
  [remap evil-inner-paragraph] #'gecko-host-paragraph
  [remap evil-a-paragraph] #'gecko-host-paragraph
  [remap evil-line] #'gecko-host-line
  [remap evil-line-or-visual-line] #'gecko-host-line)

;; The actions Appkit's theme gives keys to.
(with-eval-after-load 'appkit-bindings
  (appkit-bindings-define 'gecko-host-mode-map 'read-only
                          'activate #'gecko-host-activate
                          'refresh #'gecko-host-reload
                          'next-button #'gecko-host-next-button
                          'previous-button #'gecko-host-previous-button
                          'copy-link #'gecko-host-copy-link
                          'attach-clipboard #'gecko-host-attach-clipboard
                          'history-older #'gecko-host-back
                          'history-newer #'gecko-host-forward)
  (appkit-bindings-enable-evil 'gecko-host-mode-map)
  (appkit-bindings-define 'gecko-host-field-mode-map 'input
                          'attach-clipboard #'gecko-host-attach-clipboard)
  (appkit-bindings-enable-evil 'gecko-host-field-mode-map))

;;;; What the page does

(defun gecko-host--focus (editable change user)
  "Follow the page's keyboard focus into and out of fields."
  (setq gecko-host--field editable)
  ;; A click in the field a script focused counts as the user's choice.
  (cond ((and editable user (not (eq change 'lost)) (not gecko-host--direct))
         (setq gecko-host--field-insert t)
         (evil-insert-state)
         (gecko-host--enter-field))
        ;; Focus passes through nothing on its way from one element to
        ;; another; only where it stays counts.
        ((and gecko-host--field-insert (not editable))
         (run-with-timer 0.1 nil #'gecko-host--left-field (current-buffer)))))

(defun gecko-host--left-field (page)
  "Return PAGE to motion state if the field insert state was for has no focus."
  (when (buffer-live-p page)
    (with-current-buffer page
      (when (and gecko-host--field-insert (not gecko-host--field))
        (setq gecko-host--field-insert nil)
        (gecko-host--leave-field-frame)
        (when (evil-insert-state-p)
          (evil-motion-state))))))

(defun gecko-host--screen (fullscreen locked)
  "Follow the page into and out of fullscreen and holding the pointer."
  (cond ((and fullscreen (not gecko-host--screen-state))
         (setq gecko-host--screen-state evil-state)
         (evil-insert-state))
        ((and (not fullscreen) gecko-host--screen-state)
         (evil-change-state gecko-host--screen-state)
         (setq gecko-host--screen-state nil)))
  (cond ((and locked (not gecko-host--direct))
         (condition-case nil
             (gecko-host-direct 'auto)
           (user-error
            (message "The page holds the pointer; bind a key to leave \
direct input to give it the keyboard"))))
        ((and (not locked) (eq gecko-host--direct 'auto))
         (gecko-host-leave-direct))))

(defun gecko-host--view-page (view)
  "Return the page whose session's view is VIEW, or nil."
  (seq-find (lambda (page) (eql (buffer-local-value 'gecko-host--view page) view))
            (hash-table-values gecko-host--pages)))

(defun gecko-host-view-event (event)
  "Follow what happens in the view of a page."
  (interactive "e")
  (pcase-let ((`(xwidget-event ,kind ,view . ,arguments) event))
    (when-let* ((page (gecko-host--view-page view)))
      (with-current-buffer page
        (pcase kind
          ('press
           ;; A click in the field gives it back, as its focus event says.
           (gecko-host--leave-field-frame)
           (when-let* ((window (gecko-host--window)))
             (select-window window)))
          ('focus (apply #'gecko-host--focus arguments))
          ('screen (apply #'gecko-host--screen arguments))
          ('field (apply #'gecko-host--field arguments))
          ('field-box (apply #'gecko-host--field-box arguments)))))))

(define-key special-event-map [xwidget-event] #'gecko-host-view-event)

(define-derived-mode gecko-host-mode fundamental-mode "Gecko"
  "Major mode of the buffer whose window shows a Gecko session."
  ;; The buffer's one character becomes the view once the session is open.
  ;; Not whitespace, which Evil cleans up after insert state.
  (insert "\N{OBJECT REPLACEMENT CHARACTER}")
  (set-buffer-modified-p nil)
  (setq buffer-read-only t
        cursor-type nil
        mode-line-process '((gecko-host--direct " Direct")
                            (gecko-host--key (" " (:eval (cdr gecko-host--key))))))
  (setq emulation-mode-map-alists
        (cons 'gecko-host--direct-maps
              (delq 'gecko-host--direct-maps emulation-mode-map-alists)))
  (add-hook 'kill-buffer-hook #'gecko-host--close nil t)
  (add-hook 'evil-insert-state-entry-hook #'gecko-host--forward nil t)
  (add-hook 'evil-insert-state-exit-hook #'gecko-host--stop-forwarding nil t)
  (dolist (hook '(evil-motion-state-entry-hook evil-normal-state-entry-hook
                  evil-visual-state-entry-hook evil-insert-state-entry-hook
                  ;; Visual state changes between characters and lines
                  ;; within itself.
                  post-command-hook))
    (add-hook hook #'gecko-host--select nil t))
  (add-hook 'evil-visual-state-exit-hook #'gecko-host--unselect nil t))

(evil-set-initial-state 'gecko-host-mode 'motion)

;;;; Security keys

(defvar gecko-host--key nil
  "The page's request to a security key as (TRANSACTION . NOTICE), or nil.
NOTICE tells what the request waits for.")
(defvar gecko-host--key-asking nil
  "The request whose question the minibuffer asks.")

(defconst gecko-host--key-notices
  '(("presence" . "touch your security key")
    ("select-device" . "touch the security key to use")
    ("no-devices-found" . "insert your security key")
    ("pin-required" . "PIN of your security key")
    ("pin-invalid" . "wrong PIN")
    ("pin-is-too-short" . "the PIN is too short")
    ("pin-is-too-long" . "the PIN is too long")
    ("pin-not-set" . "the security key needs a PIN first")
    ("pin-auth-blocked"
     . "too many wrong PINs: take the security key out and put it back")
    ("device-blocked"
     . "too many wrong PINs: the security key is locked until it is reset")
    ("uv-invalid" . "the security key did not recognize you")
    ("uv-blocked" . "the security key cannot recognize you: use the PIN")
    ("select-sign-result" . "choose an account")
    ("attestation-consent" . "the page asks which security key this is")
    ("already-registered" . "the security key is registered already"))
  "What each prompt of authenticator-rs tells the user.")

(defun gecko-host--key-prompt (data callback)
  "Tell what the security key request in DATA needs from the user.
If CALLBACK, Gecko waits for the answer; see EmacsWebAuthn.sys.mjs."
  (let* ((tid (gethash "tid" data))
         (prompt (gethash "prompt" data))
         (type (gethash "type" prompt))
         (notice (cdr (assoc type gecko-host--key-notices)))
         (retries (gethash "retries" prompt)))
    (cond
     ((equal type "cancel")
      (when (eql tid (car gecko-host--key))
        (setq gecko-host--key nil)
        ;; The question goes once the channel's lines are all read.
        (run-at-time 0 nil #'gecko-host--key-stop tid)))
     (notice
      (when (natnump retries)
        (setq notice (format "%s, %d tries left" notice retries)))
      (setq gecko-host--key (cons tid notice))
      (message "%s: %s" (gethash "origin" data) notice)
      (when callback
        (run-at-time 0 nil #'gecko-host--key-ask
                     tid (gethash "origin" data) prompt callback))))
    (force-mode-line-update t)))

(defun gecko-host--key-stop (tid)
  "Leave the question of the request TID, which the page gave up."
  (when (eql tid gecko-host--key-asking)
    (throw 'gecko-host--key nil)))

(defun gecko-host--key-ask (tid origin prompt callback)
  "Ask what the request TID from ORIGIN needs for PROMPT, and tell Gecko.
CALLBACK is Gecko's for the answer; quitting cancels the request."
  (when (eql tid (car gecko-host--key))
    (let* ((gecko-host--key-asking tid)
           ;; A click in the page may have started the request; the
           ;; question is still the minibuffer's.
           (use-dialog-box nil)
           (notice (cdr gecko-host--key))
           (answer
            (catch 'gecko-host--key
              (condition-case nil
                  (list
                   (pcase (gethash "type" prompt)
                     ((or "pin-required" "pin-invalid")
                      (read-passwd (format "%s: %s: " origin notice)))
                     ("select-sign-result"
                      (gecko-host--key-account (gethash "entities" prompt)))
                     ("attestation-consent"
                      (if (y-or-n-p (format "%s asks which security key \
this is, which may tell it from others; let it? " origin))
                          t :false))))
                (quit nil)))))
      (gecko-host--send `((t . "reply") (cb . ,callback)
                          (ok . ,(if answer t :false))
                          (data . ,(if answer (car answer) :null)))))))

(defun gecko-host--key-account (entities)
  "Ask which of ENTITIES, the accounts on a security key, to use.
Return its index."
  (let ((accounts
         (seq-map-indexed
          (lambda (entity index)
            (let ((name (gethash "name" entity))
                  (display (gethash "displayName" entity)))
              (cons (format "%d. %s" (1+ index)
                            (cond ((and name display (not (equal name display)))
                                   (format "%s (%s)" display name))
                                  ((or name display))
                                  (t "unknown account")))
                    index)))
          entities)))
    (cdr (assoc (completing-read "Account: " accounts nil t nil nil
                                 (caar accounts))
                accounts))))

(defun gecko-host-cancel-key ()
  "Give up the page's request to a security key."
  (interactive)
  (unless gecko-host--key
    (user-error "No page waits for a security key"))
  (gecko-host--send `((t . "event") (d . "") (e . "Emacs:WebAuthn:Cancel")
                      (data . ((tid . ,(car gecko-host--key)))))))

;;;; Extensions

(defvar gecko-host--extensions nil
  "Gecko's extensions as it listed them last.
Each is a hash table; see exportExtension in GeckoViewWebExtension.sys.mjs.")

(defconst gecko-host--install-errors
  '((-1 . "network failure") (-2 . "the file is not the one expected")
    (-3 . "corrupt file") (-4 . "cannot write the file")
    (-5 . "not signed") (-8 . "not allowed from that site")
    (-10 . "blocked") (-11 . "incompatible") (-12 . "not an extension")
    (-13 . "only an administrator can install it") (-14 . "blocked"))
  "Why AddonManager could not install an extension, by its error code.")

(defun gecko-host--request (event data function)
  "Send Gecko's runtime the GeckoView EVENT with DATA.
FUNCTION gets the answer and whether it is a success."
  (unless (process-live-p gecko-host--connection)
    (user-error "Gecko is not running"))
  (puthash (cl-incf gecko-host--last-callback) function gecko-host--callbacks)
  (gecko-host--send `((t . "event") (d . "") (e . ,event) (data . ,data)
                      (cb . ,gecko-host--last-callback))))

;;;; The account

;; The user's Mozilla account and what it syncs are Gecko's, as on the
;; desktop; see EmacsAccount.sys.mjs.  Signing in is a page of the account
;; server.

(defvar gecko-host--account nil
  "The state of the account as Gecko last told it, a hash table, or nil.")

(defun gecko-host--account-text (state)
  "Return a line that says STATE, the account's."
  (let ((email (gethash "email" state))
        (last (gethash "lastSync" state)))
    (pcase (gethash "status" state)
      ("not_configured" "No account")
      ("not_verified" (format "%s: not confirmed yet" email))
      ("login_failed" (format "%s: has to sign in again" email))
      (_ (concat email ", " (gethash "device" state) ": "
                 (cond ((eq (gethash "syncing" state) t) "syncing")
                       (last (format-time-string "synced %F %R" (/ last 1000)))
                       (t "not synced yet"))
                 (format " (%s)"
                         (mapconcat #'identity (gethash "engines" state)
                                    " "))
                 (and-let* ((problem (gethash "problem" state)))
                   (format "; failed: %s" problem)))))))

(defun gecko-host--account-changed (state)
  "Take the account's STATE from Gecko, and say what is new about it."
  (let ((before (and gecko-host--account
                     (list (gethash "status" gecko-host--account)
                           (gethash "syncing" gecko-host--account)))))
    (setq gecko-host--account state)
    (unless (equal before (list (gethash "status" state)
                                (gethash "syncing" state)))
      (message "%s" (gecko-host--account-text state)))))

(defun gecko-host--account-request (event what &optional done)
  "Ask Gecko for the account's EVENT, doing WHAT.
DONE gets the answer if it succeeds; otherwise say why WHAT failed."
  (gecko-host--request
   event nil
   (lambda (answer ok)
     (cond ((not ok) (message "%s failed: %s" what answer))
           (done (funcall done answer))))))

(defun gecko-host-account ()
  "Say which account Gecko is signed in to and when it last synced."
  (interactive)
  (gecko-host--account-request
   "Emacs:Account:State" "Asking for the account"
   (lambda (state)
     (setq gecko-host--account state)
     (message "%s" (gecko-host--account-text state)))))

(defun gecko-host-sign-in ()
  "Open the page that signs Gecko in to a Mozilla account.
Gecko keeps the account in its profile; signed in, only say so."
  (interactive)
  (gecko-host--account-request
   "Emacs:Account:State" "Asking for the account"
   (lambda (state)
     (setq gecko-host--account state)
     (if (equal (gethash "status" state) "signed_in")
         (message "%s" (gecko-host--account-text state))
       (gecko-host--account-request
        "Emacs:Account:SignIn" "Signing in"
        (lambda (answer) (gecko-host-browse (gethash "uri" answer))))))))

(defun gecko-host-manage-account ()
  "Open the account's settings at its server."
  (interactive)
  (gecko-host--account-request
   "Emacs:Account:Manage" "Opening the account"
   (lambda (answer) (gecko-host-browse (gethash "uri" answer)))))

(defun gecko-host-sync ()
  "Sync with the account now."
  (interactive)
  (gecko-host--account-request "Emacs:Account:Sync" "Syncing"))

(defun gecko-host-sign-out ()
  "Disconnect Gecko from its account; what was synced stays."
  (interactive)
  (when (yes-or-no-p "Sign out of the account? ")
    (gecko-host--account-request "Emacs:Account:SignOut" "Signing out")))

;;;; Logins

(defun gecko-host--answer (callback data)
  "Give Gecko's CALLBACK the answer DATA."
  (gecko-host--send `((t . "reply") (cb . ,callback) (ok . t) (data . ,data))))

(defvar gecko-host--asking nil
  "The name of the prompt of Gecko's that is being asked about, if any.")

(defvar gecko-host--questions nil
  "Gecko's prompts that wait to be asked about.
A list of (PAGE ID FUNCTION CALLBACK LEFT), the earliest first; see
`gecko-host--later'.")

(defvar-local gecko-host--recording nil
  "The devices the page records from: \"camera\", \"microphone\".")

(defvar-local gecko-host--blocked nil
  "The window or redirection Gecko kept the page from last.
A list (ID CALLBACK ADDRESS) of the prompt, Gecko's callback for whether
to let it happen after all, and where it goes.")

(defun gecko-host--prompt (data callback)
  "Take Gecko's prompt DATA of the page, answered through CALLBACK."
  (pcase (gethash "type" data)
    ("Autocomplete:Select:Login"
     ;; Not the passwords Gecko makes up, nor Relay's addresses.
     (let ((options (seq-filter (lambda (option)
                                  (zerop (logand (gethash "hint" option) 17)))
                                (gethash "options" data))))
       ;; Gecko takes its offer back as soon as the field loses the
       ;; keyboard, to the minibuffer say; the command asks for the logins
       ;; itself.
       (gecko-host--answer callback :null)
       (when options
         (message (substitute-command-keys
                   "%d saved login%s for this field; \\[gecko-host-fill-login] fills one in")
                  (length options) (if (cdr options) "s" "")))))
    ;; As Firefox's bar about these: said, and done only when asked for.
    ((and (or "popup" "redirect") type)
     (when gecko-host--blocked
       (gecko-host--answer (cadr gecko-host--blocked) '((response . :false))))
     (setq gecko-host--blocked
           (list (gethash "id" data) callback (gethash "targetUri" data)))
     (message (substitute-command-keys
               "The page was kept from %s %s; \\[gecko-host-open-blocked] lets it")
              (if (equal type "popup") "opening" "going to")
              (gethash "targetUri" data)))
    (_ (gecko-host--later (gethash "id" data)
                          (lambda () (gecko-host--question data))
                          callback))))

(defun gecko-host--later (id function callback &optional left)
  "Ask the page's user with FUNCTION, in turn, and give CALLBACK its answer.
ID names the question for Gecko to take back.  LEFT is the answer of a
question the user leaves or Gecko takes back, by default none."
  (setq gecko-host--questions
        (nconc gecko-host--questions
               (list (list (current-buffer) id function callback
                           (or left :null)))))
  (run-at-time 0 nil #'gecko-host--ask))

(defun gecko-host--dismiss (id)
  "Forget Gecko's prompt called ID, which Gecko took back."
  (when (equal id (car gecko-host--blocked))
    (setq gecko-host--blocked nil))
  (setq gecko-host--questions
        (seq-remove (lambda (question) (equal (cadr question) id))
                    gecko-host--questions))
  (when (equal id gecko-host--asking)
    (throw 'gecko-host--dismissed nil)))

(defun gecko-host-open-blocked ()
  "Let the page open the window, or go where, Gecko kept it from last."
  (interactive)
  (gecko-host--answer
   (cadr (or gecko-host--blocked (user-error "The page was kept from nothing")))
   '((response . t)))
  (setq gecko-host--blocked nil))

(defun gecko-host--ask ()
  "Ask what Gecko's prompts in line ask, one after the other."
  (unless gecko-host--asking
    (while gecko-host--questions
      (pcase-let ((`(,page ,id ,function ,callback ,left)
                   (pop gecko-host--questions)))
        (setq gecko-host--asking id)
        (gecko-host--answer
         callback
         (unwind-protect
             (or (and (buffer-live-p page)
                      (catch 'gecko-host--dismissed
                        (condition-case nil
                            (with-current-buffer page
                              (let ((use-dialog-box nil))
                                (funcall function)))
                          (quit nil))))
                 left)
           (setq gecko-host--asking nil)))))))

(defun gecko-host--choice (prompt choices)
  "Ask PROMPT with CHOICES, a list of (LABEL . VALUE), and return a VALUE.
Each choice gets a key from its label."
  (let (keys)
    (dolist (choice choices)
      (push (seq-find (lambda (key) (not (memq key keys)))
                      (append (downcase (car choice)) "1234567890" nil))
            keys))
    (setq keys (nreverse keys))
    (cdr (nth (seq-position
               keys
               (car (read-multiple-choice
                     prompt
                     (seq-mapn (lambda (key choice) (list key (car choice)))
                               keys choices))))
              choices))))

(defun gecko-host--select-items (items &optional group)
  "Return an alist of name and item for the choices ITEMS of a prompt.
GROUP is the label of the group they are in."
  (seq-mapcat
   (lambda (item)
     (let ((label (concat group (gethash "label" item ""))))
       (cond ((eq (gethash "disabled" item) t) nil)
             ((gethash "items" item)
              (gecko-host--select-items (gethash "items" item)
                                        (concat label " / ")))
             ((eq (gethash "separator" item) t) nil)
             (t (list (cons label item))))))
   items))

(defun gecko-host--site (&optional address)
  "Return the host of ADDRESS, by default the page's, to start a question with."
  (let ((host (url-host (url-generic-parse-url (or address gecko-host--url)))))
    (if (member host '(nil "")) "" (format "[%s] " host))))

(defun gecko-host--question (data)
  "Ask what Gecko's prompt DATA of the page asks and return the answer.
Nil, as leaving the question, is to dismiss the prompt."
  (let* ((text (concat (gecko-host--site)
                       (let ((text (gethash "msg" data)))
                         (and (stringp text) text))))
         (string (lambda (key table)
                   (let ((value (gethash key table)))
                     (and (stringp value) value)))))
    (pcase (gethash "type" data)
      ("alert"
       (gecko-host--choice
        text `(("ok" (checkValue . :false))
               ,@(and (eq (gethash "hasCheck" data) t)
                      `((,(gethash "checkMsg" data) (checkValue . t)))))))
      ("button"
       (gecko-host--choice
        text (seq-remove
              #'null
              (seq-map-indexed
               (lambda (title index)
                 (and (stringp title)
                      `(,(if (equal title "custom")
                             (string-replace
                              "&" "" (aref (gethash "btnCustomTitle" data) index))
                           title)
                        (button . ,index))))
               (gethash "btnTitle" data)))))
      ("text"
       `((text . ,(read-string (concat text " ") (funcall string "value" data)))))
      ("auth"
       (let ((options (gethash "options" data)))
         `(,@(and (equal (gethash "mode" data) "auth")
                  `((username . ,(read-string
                                  (concat text "\nUser name: ")
                                  (funcall string "username" options)))))
           (password . ,(read-passwd (if (equal (gethash "mode" data) "auth")
                                         "Password: "
                                       (concat text "\nPassword: ")))))))
      ("choice"
       (let* ((items (gecko-host--select-items (gethash "choices" data)))
              (names (gecko-host--distinct (mapcar #'car items)))
              (chosen (seq-filter (lambda (index)
                                    (eq (gethash "selected" (cdr (nth index items)))
                                        t))
                                  (number-sequence 0 (1- (length items)))))
              (prompt (if (equal text "") "Choose: " (concat text " ")))
              (answer (if (equal (gethash "mode" data) "multiple")
                          (completing-read-multiple
                           prompt names nil t
                           (mapconcat (lambda (index) (nth index names))
                                      chosen ","))
                        (list (completing-read
                               prompt names nil t nil nil
                               (and chosen (nth (car chosen) names)))))))
         `((choices . ,(vconcat
                        (mapcar (lambda (name)
                                  (gethash "id" (cdr (nth (seq-position names name)
                                                          items))))
                                answer))))))
      ("datetime"
       (let ((mode (gethash "mode" data)))
         `((datetime
            . ,(read-string
                (format "%s (%s): " (capitalize mode)
                        (pcase mode
                          ("date" "YYYY-MM-DD") ("time" "HH:MM")
                          ("month" "YYYY-MM") ("week" "YYYY-Www")
                          (_ "YYYY-MM-DDTHH:MM")))
                (funcall string "value" data))))))
      ("color"
       (require 'color)
       `((color . ,(apply #'color-rgb-to-hex
                          `(,@(color-name-to-rgb
                               (read-color (format "Color (now %s): "
                                                   (gethash "value" data))))
                            2)))))
      ("file"
       (pcase (gethash "mode" data)
         ("folder"
          `((files . [,(expand-file-name
                        (read-directory-name "Upload the directory: " nil nil t))])))
         ("multiple"
          (let (files file)
            (while (not (equal (setq file (read-file-name
                                           "Upload the file (none to end): "
                                           nil "" t))
                               ""))
              (push (expand-file-name file) files))
            `((files . ,(vconcat (nreverse files))))))
         (_ `((files . [,(expand-file-name
                          (read-file-name "Upload the file: " nil nil t))])))))
      ("repost"
       `((allow . ,(or (y-or-n-p "Send what the form held again to show this page? ")
                       :false))))
      ("beforeUnload"
       `((allow . ,(or (y-or-n-p (concat text "Leave the page, which may hold changes? "))
                       :false))))
      ("folderUpload"
       `((allow . ,(or (y-or-n-p (format "%sUpload all the files of %s? " text
                                         (gethash "directoryName" data)))
                       :false))))
      ("share"
       (kill-new (or (funcall string "uri" data) (funcall string "text" data)
                     (funcall string "title" data) ""))
       (message "Copied what the page shares")
       '((response . 0)))
      ((or "Emacs:Login:Save" "Emacs:Login:Choose")
       (gecko-host--login-question data)))))

;;;; What pages may do

(defconst gecko-host--permissions
  '(("geolocation" . "know where you are")
    ("desktop-notification" . "show notifications")
    ("persistent-storage" . "keep its data when space runs short")
    ("xr" . "use virtual reality devices")
    ("midi" . "use MIDI devices")
    ("midi-sysex" . "use MIDI devices, and reprogram them")
    ("media-key-system-access" . "play protected media")
    ("screen-wake-lock" . "keep the screen on"))
  "What a page asks for with each of Gecko's permissions, to finish
\"Let the page ...\".")

(defun gecko-host--permission (data callback)
  "Answer the request DATA of the page for a permission through CALLBACK.
The answer is 1 to allow and 2 to block, which Gecko remembers for the
site, or 0 for neither."
  (pcase (gethash "perm" data)
    ;; As Firefox starts out: no sound that was not asked for.
    ("autoplay-media-audible" (gecko-host--answer callback 2))
    ("autoplay-media-inaudible" (gecko-host--answer callback 1))
    (permission
     ;; Gecko asks every time, and leaves it to who answers to know the
     ;; answer it was told to remember.
     (let ((page (current-buffer)))
       (gecko-host--request
        "GeckoView:GetPermissionsByURI"
        `((uri . ,(gethash "uri" data))
          (privateBrowsingId . ,(if (eq (gethash "privateMode" data) t) 1 0)))
        (lambda (answer _ok)
          (if-let* ((known (seq-find
                            (lambda (known)
                              (and (equal (gethash "perm" known) permission)
                                   (memq (gethash "value" known) '(1 2))))
                            (gethash "permissions" answer))))
              (gecko-host--answer callback (gethash "value" known))
            (when (buffer-live-p page)
              (with-current-buffer page
                (gecko-host--later
                 (gethash "requestId" data)
                 (lambda ()
                   (gecko-host--choice
                    (if (equal permission "storage-access")
                        (format "%sLet %s use its cookies on this site?"
                                (gecko-host--site (gethash "uri" data))
                                (gethash "thirdPartyOrigin" data))
                      (format "%sLet the page %s?"
                              (gecko-host--site (gethash "uri" data))
                              (alist-get permission gecko-host--permissions
                                         (format "have \"%s\"" permission)
                                         nil #'equal)))
                    '(("allow" . 1) ("block" . 2) ("not now" . 0))))
                 callback 0))))))))))

(defun gecko-host--media (data callback)
  "Answer the request DATA of the page for a camera or microphone.
CALLBACK takes the devices it may use, or nothing."
  (gecko-host--later
   'media
   (lambda ()
     (let* ((pick
             (lambda (key what)
               (let ((sources (gethash key data)))
                 (and (vectorp sources)
                      (let* ((names (gecko-host--distinct
                                     (seq-map (lambda (source)
                                                (gethash "name" source))
                                              sources)))
                             (name (if (cdr names)
                                       (completing-read
                                        (format "%sWhich %s: "
                                                (gecko-host--site) what)
                                        names nil t)
                                     (car names))))
                        (list key what name
                              (gethash "id" (aref sources
                                                  (seq-position names name)))))))))
            (devices (delq nil (list (funcall pick "video" "camera")
                                     (funcall pick "audio" "microphone")))))
       (and (gecko-host--choice
             (format "%sLet the page use %s?" (gecko-host--site)
                     (mapconcat (pcase-lambda (`(,_ ,what ,name ,_))
                                  (format "the %s %s" what name))
                                devices " and "))
             '(("allow" . t) ("block")))
            (mapcar (pcase-lambda (`(,key ,_ ,_ ,id)) (cons (intern key) id))
                    devices))))
   callback))

(defun gecko-host-forget-permissions ()
  "Forget what the page's site was allowed and blocked, to be asked again."
  (interactive)
  (let ((site (gecko-host--site)))
    (gecko-host--request
     "GeckoView:GetPermissionsByURI"
     `((uri . ,gecko-host--url) (privateBrowsingId . 0))
     (lambda (answer _ok)
       (let ((permissions (gethash "permissions" answer)))
         (seq-doseq (permission permissions)
           (gecko-host--send
            `((t . "event") (d . "") (e . "GeckoView:SetPermission")
              (data . ((principal . ,(gethash "principal" permission))
                       (perm . ,(gethash "perm" permission))
                       (newValue . 0) (privateMode . :false))))))
         (message "%sForgot %d answer%s" site (length permissions)
                  (if (= (length permissions) 1) "" "s")))))))

(defun gecko-host--distinct (names)
  "Return NAMES with those that occur more than once numbered."
  (let ((count 0))
    (mapcar (lambda (name)
              (cl-incf count)
              (if (= (seq-count (lambda (other) (equal other name)) names) 1)
                  name
                (format "%s <%d>" name count)))
            names)))

(defun gecko-host--login-names (logins)
  "Name each of LOGINS, a sequence of Gecko's login entries, apart."
  (let ((names (seq-map (lambda (login)
                          (let ((name (gethash "username" login)))
                            (if (member name '(nil "")) "(no username)" name)))
                        logins)))
    (seq-mapn (lambda (name login)
                (if (= (seq-count (lambda (other) (equal other name)) names) 1)
                    name
                  (format "%s (%s)" name (gethash "origin" login))))
              names logins)))

(defun gecko-host-fill-login ()
  "Fill in one of the saved logins for the form of the field used last."
  (interactive)
  (with-current-buffer (or gecko-host--page (current-buffer))
    (let* ((logins (or (append (gecko-host--query "logins") nil)
                       (user-error "No saved login goes with this page")))
           (names (gecko-host--login-names logins))
           (name (if (cdr names)
                     (completing-read "Login: " names nil t)
                   (car names))))
      (gecko-host--page
       "fillLogin"
       `((guid . ,(gethash "guid" (nth (seq-position names name) logins))))))))

(defun gecko-host--login-question (data)
  "Ask what Gecko's login manager asks in the prompt DATA; return the answer."
  (let ((origin (gethash "origin" data)))
    (if (equal (gethash "type" data) "Emacs:Login:Choose")
        (let ((names (gecko-host--login-names
                      (seq-map (lambda (name)
                                 (let ((login (make-hash-table :test 'equal)))
                                   (puthash "username" name login)
                                   login))
                               (gethash "usernames" data)))))
          `((index . ,(seq-position
                       names
                       (completing-read
                        (format "Change whose password for %s: " origin)
                        names nil t)))))
      (let ((name (gethash "username" data)))
        (pcase (car (read-multiple-choice
                     (format (if (eq (gethash "change" data) t)
                                 "Update the password of %s for %s?"
                               "Save the password of %s for %s?")
                             (if (equal name "") "no username" name)
                             origin)
                     '((?y "yes") (?n "not now")
                       (?v "never" "Never ask for this site"))))
          (?y '((save . t)))
          (?v '((never . t))))))))

(defun gecko-host--extension-request (event data what &optional done)
  "Ask Gecko's extension manager for EVENT with DATA, doing WHAT.
DONE gets the answer if it succeeds; otherwise say why WHAT failed."
  (gecko-host--request
   event data
   (lambda (answer ok)
     (cond
      (ok (when done (funcall done answer)))
      ((not (hash-table-p answer)) (message "%s failed: %s" what answer))
      ((eq (gethash "cancelledByUser" answer) t) (message "%s cancelled" what))
      (t (message "%s failed: %s" what
                  (alist-get (gethash "installError" answer)
                             gecko-host--install-errors
                             (format "error %s" (gethash "installError" answer)))))))))

(defun gecko-host--extension (field extension)
  "Return FIELD of the metadata of EXTENSION."
  (gethash field (gethash "metaData" extension)))

(defun gecko-host--extension-name (extension)
  (concat (gecko-host--extension "name" extension) " "
          (gecko-host--extension "version" extension)))

(defun gecko-host--list-extensions (&optional function)
  "Ask Gecko for its extensions, then update their list and call FUNCTION."
  (gecko-host--extension-request
   "GeckoView:WebExtension:List" :null "Listing extensions"
   (lambda (answer)
     (setq gecko-host--extensions (append (gethash "extensions" answer) nil))
     (when-let* ((buffer (get-buffer "*gecko extensions*")))
       (with-current-buffer buffer
         (setq tabulated-list-entries
               (mapcar #'gecko-host--extension-entry gecko-host--extensions))
         (tabulated-list-print t)))
     (when function
       (funcall function)))))

(defun gecko-host--extension-entry (extension)
  (let ((flags (append (gecko-host--extension "disabledFlags" extension) nil)))
    (list (gethash "webExtensionId" extension)
          (vector (gecko-host--extension "name" extension)
                  (gecko-host--extension "version" extension)
                  (cond ((eq (gecko-host--extension "enabled" extension) t) "on")
                        ((equal flags '("userDisabled")) "off")
                        (t (string-join (delete "userDisabled" flags) " ")))
                  (if (eq (gecko-host--extension "privateBrowsingAllowed"
                                                  extension)
                          t)
                      "yes" "")
                  (gethash "webExtensionId" extension)))))

(define-derived-mode gecko-host-extensions-mode tabulated-list-mode "Extensions"
  "Major mode of the list of Gecko's extensions.
Reverting the buffer asks Gecko again."
  (setq tabulated-list-format [("Name" 30 t) ("Version" 12 nil) ("State" 12 t)
                               ("Private" 8 t) ("Id" 0 t)]
        tabulated-list-sort-key '("Name"))
  (add-hook 'tabulated-list-revert-hook #'gecko-host--list-extensions nil t)
  (tabulated-list-init-header))

(defun gecko-host-extensions ()
  "Show the list of Gecko's extensions."
  (interactive)
  (gecko-host--list-extensions)
  (with-current-buffer (get-buffer-create "*gecko extensions*")
    (unless (derived-mode-p 'gecko-host-extensions-mode)
      (gecko-host-extensions-mode))
    (pop-to-buffer (current-buffer))))

(defun gecko-host--read-extension (prompt)
  "Return the extension of the list's line, or one read with PROMPT."
  (if-let* ((id (and (derived-mode-p 'gecko-host-extensions-mode)
                     (tabulated-list-get-id))))
      (seq-find (lambda (extension)
                  (equal (gethash "webExtensionId" extension) id))
                gecko-host--extensions)
    (let (listed)
      (gecko-host--list-extensions (lambda () (setq listed t)))
      (with-timeout (5 (error "Gecko did not list its extensions"))
        (while (not listed)
          (accept-process-output gecko-host--connection 0.05)))
      (let ((extensions
             (mapcar (lambda (extension)
                       (cons (format "%s (%s)"
                                     (gecko-host--extension-name extension)
                                     (gethash "webExtensionId" extension))
                             extension))
                     gecko-host--extensions)))
        (unless extensions
          (user-error "Gecko has no extensions"))
        (cdr (assoc (completing-read prompt extensions nil t) extensions))))))

(defun gecko-host--amo-page (url)
  "Return the name addons.mozilla.org gives the extension of the page URL."
  (and url
       (string-match "\\`https://addons\\.mozilla\\.org/\\(?:[^/]+/\\)*addon/\\([^/?#]+\\)"
                     url)
       (match-string 1 url)))

(defun gecko-host-install-extension (location)
  "Install the extension in the file or at the URL LOCATION.
LOCATION may be the extension's page on addons.mozilla.org too.  Gecko
asks first whether to grant what the extension asks for."
  (interactive
   (list (progn
           (require 'ffap)
           (ffap-read-file-or-url
          "Install extension from (file, URL or addons.mozilla.org page): "
          (or (and (gecko-host--amo-page gecko-host--url) gecko-host--url)
              (thing-at-point 'url))))))
  (if-let* ((name (gecko-host--amo-page location)))
      (url-retrieve
       (format "https://addons.mozilla.org/api/v5/addons/addon/%s/"
               (url-hexify-string name))
       (lambda (status)
         (let ((failure (plist-get status :error))
               (file (progn (goto-char url-http-end-of-headers)
                            (ignore-errors
                              (gethash "url" (gethash "file" (gethash "current_version"
                                                                      (json-parse-buffer))))))))
           (kill-buffer)
           (if file
               (gecko-host-install-extension file)
             (message "addons.mozilla.org has no file for %s%s" name
                      (if failure (format ": %S" failure) "")))))
       nil t t)
    (gecko-host--extension-request
     "GeckoView:WebExtension:Install"
     `((locationUri . ,(if (string-match-p "\\`[a-z]+://" location)
                           location
                         (url-encode-url
                          (concat "file://" (expand-file-name location)))))
       (installId . ,(format "%x" (random)))
       (installMethod . "manager"))
     (format "Installing %s" location))))

(defun gecko-host-uninstall-extension (extension)
  "Remove EXTENSION and what it keeps."
  (interactive (list (gecko-host--read-extension "Uninstall extension: ")))
  (let ((name (gecko-host--extension-name extension)))
    (when (y-or-n-p (format "Remove %s and what it keeps? " name))
      (gecko-host--extension-request
       "GeckoView:WebExtension:Uninstall"
       `((webExtensionId . ,(gethash "webExtensionId" extension)))
       (format "Removing %s" name)
       (lambda (_) (message "Removed %s" name))))))

(defun gecko-host-toggle-extension (extension)
  "Turn EXTENSION off if it is on, or on."
  (interactive (list (gecko-host--read-extension "Turn on or off: ")))
  (let ((on (eq (gecko-host--extension "enabled" extension) t))
        (name (gecko-host--extension-name extension)))
    (gecko-host--extension-request
     (if on "GeckoView:WebExtension:Disable" "GeckoView:WebExtension:Enable")
     `((webExtensionId . ,(gethash "webExtensionId" extension))
       (source . "user"))
     (format "Turning %s %s" (if on "off" "on") name)
     (lambda (_) (message "%s is %s" name (if on "off" "on"))))))

(defun gecko-host-toggle-extension-private (extension)
  "Let EXTENSION run in private sessions, or stop it from."
  (interactive (list (gecko-host--read-extension "In private sessions: ")))
  (let ((allowed (not (eq (gecko-host--extension "privateBrowsingAllowed"
                                                 extension)
                          t)))
        (name (gecko-host--extension-name extension)))
    (gecko-host--extension-request
     "GeckoView:WebExtension:SetPBAllowed"
     `((extensionId . ,(gethash "webExtensionId" extension))
       (allowed . ,(if allowed t :false)))
     (format "Changing %s" name)
     (lambda (_)
       (message "%s %s in private sessions" name (if allowed "runs" "stays out"))
       (gecko-host--list-extensions)))))

(defun gecko-host-update-extension (extension)
  "Update EXTENSION, if there is a newer version where it came from."
  (interactive (list (gecko-host--read-extension "Update extension: ")))
  (let ((name (gecko-host--extension-name extension)))
    (gecko-host--extension-request
     "GeckoView:WebExtension:Update"
     `((webExtensionId . ,(gethash "webExtensionId" extension)))
     (format "Updating %s" name)
     (lambda (answer)
       (if (hash-table-p answer)
           (message "Updated %s to %s" name
                    (gecko-host--extension "version" (gethash "extension" answer)))
         (message "%s is up to date" name))))))

(defun gecko-host--extension-ask (event data callback)
  "Ask whether to grant what an extension asks for in Gecko's EVENT.
DATA is the event's, and CALLBACK Gecko's for the answer."
  (let* ((install (equal event "GeckoView:WebExtension:InstallPrompt"))
         (update (equal event "GeckoView:WebExtension:UpdatePrompt"))
         (extension (gethash "extension" data))
         (permissions (gethash "permissions" data))
         (name (if extension
                   (gecko-host--extension-name extension)
                 (let ((id (gethash "extensionId" data)))
                   (or (seq-some (lambda (known)
                                   (and (equal (gethash "webExtensionId" known) id)
                                        (gecko-host--extension-name known)))
                                 gecko-host--extensions)
                       id))))
         (asked
          (cond
           (install `(("What it may do" . ,permissions)
                      ("Sites" . ,(gethash "origins" data))
                      ("Data it collects" . ,(gethash "dataCollectionPermissions" data))))
           (update `(("What it may do now too" . ,(gethash "newPermissions" data))
                     ("Sites now too" . ,(gethash "newOrigins" data))
                     ("Data it collects now too"
                      . ,(gethash "newDataCollectionPermissions" data))))
           (t `(("What it may do" . ,(gethash "permissions" permissions))
                ("Sites" . ,(gethash "origins" permissions))
                ("Data it collects" . ,(gethash "data_collection" permissions))))))
         (buffer (get-buffer-create "*gecko extension asks*"))
         window allow)
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert name "\n")
        (pcase-dolist (`(,heading . ,items) asked)
          (when (and (sequencep items) (length> items 0))
            (insert "\n" heading ":\n")
            (seq-doseq (item items)
              (insert "  " item "\n"))))
        (when (= (count-lines (point-min) (point-max)) 1)
          (insert "\nIt asks for nothing.\n")))
      (special-mode))
    (setq window (display-buffer buffer '(display-buffer-below-selected
                                          (window-height . fit-window-to-buffer))))
    (unwind-protect
        (setq allow (condition-case nil
                        (let ((use-dialog-box nil))
                          (y-or-n-p (format (cond (install "Install %s? ")
                                                (update "Update %s? ")
                                                (t "Let %s do this? "))
                                          name)))
                      (quit nil)))
      (when (window-live-p window)
        (quit-window t window)))
    (gecko-host--send
     `((t . "reply") (cb . ,callback) (ok . t)
       (data . ((allow . ,(if allow t :false))
                ;; As Firefox's checkboxes start: neither.
                ,@(and install '((privateBrowsingAllowed . :false)
                                 (isTechnicalAndInteractionDataGranted
                                  . :false)))))))))

;;;; The channel

(defun gecko-host--message-page (message)
  "Return the page MESSAGE is about, or nil."
  (gethash (or (gethash "id" message)
               (string-remove-prefix "view:" (gethash "d" message "")))
           gecko-host--pages))

(defconst gecko-host--where
  '((2 . popup) (5 . background))
  "Where a new page goes, by the nsIBrowserDOMWindow OPEN_* Gecko asks
for; elsewhere it goes in front.")

(defun gecko-host--receive (message)
  (let ((page (gecko-host--message-page message))
        (data (gethash "data" message)))
    (pcase (gethash "t" message)
      ;; What a page said on its way out is moot.
      ((guard (and (not page) (or (gethash "id" message)
                                  (string-prefix-p "view:" (gethash "d" message ""))))))
      ("opened"
       (with-current-buffer page
         (setq gecko-host--view (gethash "view" message)
               gecko-host--size nil
               gecko-host--active 'unknown
               gecko-host--focused 'unknown))
       (gecko-host--place))
      ("clipboard"
       ;; An image is no text to yank; it only goes to the clipboard.
       (if-let* ((png (gethash "png" message)))
           (gui-backend-set-selection
            'CLIPBOARD (cons 'image/png (base64-decode-string png)))
         (kill-new (gethash "text" message))))
      ("reply"
       (let* ((number (gethash "cb" message))
              (function (gethash number gecko-host--callbacks)))
         (remhash number gecko-host--callbacks)
         (funcall function data (eq (gethash "ok" message) t))))
      ("event"
       (gecko-host--receive-event (gethash "e" message) page data message)))))

(defun gecko-host--receive-event (event page data message)
  "Follow Gecko's EVENT with DATA, of PAGE or of Gecko's runtime when nil.
MESSAGE is the whole message."
  (pcase event
    ("GeckoView:PageTitleChanged"
     (with-current-buffer page
       (setq gecko-host--title (gethash "title" data))
       (gecko-host--rename)
       (when (buffer-live-p gecko-host--video)
         (with-current-buffer gecko-host--video (gecko-host--rename)))))
    ("GeckoView:PictureInPicture:Launch"
     (with-current-buffer page
       (gecko-host--show-video (gethash "placementToken" data))))
    ("GeckoView:PictureInPicture:State"
     (with-current-buffer page
       (gecko-host--video-changed (gethash "name" data) (gethash "data" data))))
    ;; The video ended or left the page.
    ("GeckoView:PictureInPicture:Close"
     (with-current-buffer page
       (when (buffer-live-p gecko-host--video)
         (kill-buffer gecko-host--video))))
    ("GeckoView:LocationChange"
     (with-current-buffer page
       (setq gecko-host--url (gethash "uri" data))
       (gecko-host--rename)))
    ;; Gecko loads it.
    ("GeckoView:OnLoadRequest" (gecko-host--reply message :false))
    ("GeckoView:OnNewSession"
     (gecko-host--new-page (alist-get (gethash "where" data) gecko-host--where
                                      'foreground)
                           (gethash "newSessionId" data) nil page
                           (gethash "uri" data))
     (gecko-host--reply message t))
    ("Emacs:OpenLink"
     (gecko-host--new-page (intern (gethash "where" data)) nil
                           `((uri . ,(gethash "uri" data)) (flags . 0)
                             (referrerSessionId
                              . ,(buffer-local-value 'gecko-host--id page)))
                           page (gethash "uri" data)))
    ;; Text the mouse selected is a selection as any other, and a click
    ;; that drops it ends visual state.
    ("Emacs:Selection"
     (with-current-buffer page
       (if (eq (gethash "on" data) t)
           (when (memq evil-state '(motion normal)) (evil-visual-state))
         (when (evil-visual-state-p) (evil-exit-visual-state)))))
    ("GeckoView:DOMWindowClose" (kill-buffer page))
    ;; A page comes to the front when its notification is clicked; what
    ;; else may is Gecko's to decide (dom.disable_window_flip).
    ("GeckoView:FocusRequest" (run-at-time 0 nil #'gecko-host--front page))
    ("Emacs:WebAuthn"
     (gecko-host--key-prompt data (gethash "cb" message)))
    ((or "GeckoView:WebExtension:InstallPrompt"
         "GeckoView:WebExtension:UpdatePrompt"
         "GeckoView:WebExtension:OptionalPrompt")
     (run-at-time 0 nil #'gecko-host--extension-ask event data
                  (gethash "cb" message)))
    ("Emacs:Account" (gecko-host--account-changed data))
    ("GeckoView:Prompt"
     (with-current-buffer page
       (gecko-host--prompt (gethash "prompt" data) (gethash "cb" message))))
    ("GeckoView:ContentPermission"
     (with-current-buffer page
       (gecko-host--permission data (gethash "cb" message))))
    ("GeckoView:MediaPermission"
     (with-current-buffer page
       (gecko-host--media data (gethash "cb" message))))
    ;; Android's own permission for what the page was just allowed.
    ("GeckoView:AndroidPermission" (gecko-host--reply message t))
    ("GeckoView:MediaRecordingStatusChanged"
     (let ((devices (mapcar (lambda (device) (gethash "type" device))
                            (seq-filter
                             (lambda (device)
                               (equal (gethash "status" device) "recording"))
                             (gethash "devices" data)))))
       (with-current-buffer page
         (unless (equal devices gecko-host--recording)
           (setq gecko-host--recording devices)
           (message "%sThe page %s" (gecko-host--site)
                    (if devices
                        (concat "is recording from the "
                                (string-join devices " and "))
                      "stopped recording"))))))
    ("GeckoView:ClipboardPermissionRequest"
     (with-current-buffer page
       (gecko-host--later
        'clipboard
        (lambda ()
          (and (y-or-n-p (format "%sLet the page read the clipboard? "
                                 (gecko-host--site)))
               ;; Gecko's clipboard is its own; it reads what Emacs would
               ;; yank.
               (progn (gecko-host--send-clipboard) t)))
        (gethash "cb" message) :false)))
    ("GeckoView:DismissClipboardPermissionRequest"
     (with-current-buffer page (gecko-host--dismiss 'clipboard)))
    ("GeckoView:Prompt:Dismiss"
     (with-current-buffer page
       (gecko-host--dismiss (gethash "id" data))))
    ("GeckoView:WebExtension:OnInstalled"
     ;; Whether a command of the host's or a page asked for it.
     (message "Installed %s"
              (gecko-host--extension-name (gethash "extension" data)))
     (gecko-host--list-extensions))
    ("GeckoView:WebExtension:OnInstallationFailed"
     ;; Of an extension a page installs.
     (message "Installing %s failed: %s" (gethash "addonName" data)
              (alist-get (gethash "error" data) gecko-host--install-errors
                         (format "error %s" (gethash "error" data)))))
    ((or "GeckoView:WebExtension:OnUninstalled"
         "GeckoView:WebExtension:OnEnabled"
         "GeckoView:WebExtension:OnDisabled"
         "GeckoView:WebExtension:OnOptionalPermissionsChanged")
     (gecko-host--list-extensions))
    ("GeckoView:PageStart"
     ;; A new page has no field the user chose.
     (with-current-buffer page
       (setq gecko-host--field-insert nil)
       (when (and (evil-insert-state-p) (not gecko-host--screen-state))
         (evil-motion-state))))))

(defun gecko-host--front (page)
  "Show PAGE and select its window."
  (when (buffer-live-p page)
    (if-let* ((window (get-buffer-window page t)))
        (progn (select-frame-set-input-focus (window-frame window))
               (select-window window))
      (pop-to-buffer-same-window page))))

(defvar-local gecko-host--video nil "The page that shows this page's video.")
(defvar-local gecko-host--video-of nil "The page whose video this page shows.")
(defvar-local gecko-host--video-token nil
  "Gecko's name for where the session of this page of a video goes.")

(defun gecko-host--rename ()
  "Name the page after its title, or its address until it has one.
The page of a video is named after the page the video is in."
  (rename-buffer
   (if (buffer-live-p gecko-host--video-of)
       (format "*gecko video: %s*"
               (string-remove-suffix
                "*" (string-remove-prefix
                     "*gecko: " (buffer-name gecko-host--video-of))))
     (format "*gecko: %s*" (if (member gecko-host--title '(nil ""))
                               gecko-host--url
                             gecko-host--title)))
   t))

;;;; Picture in picture

;; The video a page plays can show in a page of its own besides, as
;; Firefox's picture-in-picture window has it: Gecko draws the same video
;; there, as large as the window.  That page is a buffer like the others,
;; shown by `display-buffer' with the category `gecko-host-video', and
;; killing it ends it.

(defun gecko-host-picture-in-picture ()
  "Show the video the page plays in a page of its own, or end that.
From the page of the video, go back to the page it is in."
  (interactive)
  (cond
   ((buffer-live-p gecko-host--video-of)
    (let ((video (current-buffer)))
      (pop-to-buffer-same-window gecko-host--video-of)
      (kill-buffer video)))
   ((buffer-live-p gecko-host--video) (kill-buffer gecko-host--video))
   (t
    (puthash (cl-incf gecko-host--last-callback)
             (lambda (answer ok)
               (unless ok (message "No picture in picture: %s" answer)))
             gecko-host--callbacks)
    (gecko-host--send `((t . "event") (d . ,(concat "view:" gecko-host--id))
                        (e . "GeckoView:PictureInPicture:Request")
                        (data . ,(make-hash-table))
                        (cb . ,gecko-host--last-callback))))))

(defun gecko-host--show-video (token)
  "Make the page that shows the video of the current page; TOKEN places it."
  (when (buffer-live-p gecko-host--video)
    (kill-buffer gecko-host--video))
  (let ((source (current-buffer))
        (video (generate-new-buffer "*gecko video*")))
    (setq gecko-host--video video)
    (with-current-buffer video
      (gecko-host-mode)
      (setq gecko-host--id (format "s%d" (cl-incf gecko-host--last-page))
            gecko-host--video-of source
            gecko-host--video-token token)
      (gecko-host--rename)
      (puthash gecko-host--id video gecko-host--pages))
    (display-buffer video '(nil (category . gecko-host-video)))
    (gecko-host--open-session video)
    (with-current-buffer video (gecko-host--video-controls))))

;; The video is still the page's, which plays it.  With video.el, the page
;; of the video has that package's transport commands on their keys and
;; the position in the mode line: a player of video.el's stands for Gecko's
;; there, which passes the requests on as the controls of Firefox's window
;; for the video would, and takes what Gecko tells of the video.

(declare-function video-external-player-create "video-runtime" (function))
(declare-function video-external-player-update "video-runtime"
                  (player &rest properties))
(declare-function video-player-close "video-runtime" (player))
(declare-function video-player-duration "video-runtime" (player) t)
(declare-function video-player-state "video-runtime" (player) t)
(declare-function video-transport-attach "video-view" (player &rest keys))

(defvar-local gecko-host--video-player nil
  "The player of video.el's that stands for the video this page shows.")

(defun gecko-host--video-control (name &rest data)
  "Send the player of the video this page shows Gecko's message NAME with DATA."
  (gecko-host--event "GeckoView:PictureInPicture:Control"
                     `((name . ,name) (data . ,(or data (make-hash-table))))))

(defun gecko-host--video-request (page operation argument)
  "Pass video.el's OPERATION with ARGUMENT on to the video PAGE shows."
  (when (buffer-live-p page)
    (with-current-buffer page
      (pcase operation
        ('play (gecko-host--video-control "Play"))
        ((or 'pause 'stop) (gecko-host--video-control "Pause"))
        ('seek (gecko-host--video-control
                "SetVideoTime"
                `(scrubberPosition
                  . ,(/ argument
                        (video-player-duration gecko-host--video-player)))
                `(wasPlaying
                  . ,(gecko-host--bool
                      (eq (video-player-state gecko-host--video-player)
                          'playing)))))
        ('volume (gecko-host--video-control "SetVolume" `(volume . ,argument)))
        ('muted (gecko-host--video-control (if argument "Mute" "Unmute")))
        ;; Gecko only has the one message for these.
        ('subtitles (gecko-host--video-control "ToggleTextTracks"))))))

(defun gecko-host--video-changed (name data)
  "Take in Gecko's message NAME with DATA about the video this page shows."
  (when gecko-host--video-player
    (pcase name
      ("Playing" (video-external-player-update gecko-host--video-player
                                               :state 'playing))
      ("Paused" (video-external-player-update gecko-host--video-player
                                              :state 'paused))
      ("Muting" (video-external-player-update gecko-host--video-player
                                              :muted t))
      ("Unmuting" (video-external-player-update gecko-host--video-player
                                                :muted nil))
      ("VolumeChange" (video-external-player-update
                       gecko-host--video-player
                       :volume (gethash "volume" data)))
      ("SetTimestampAndScrubberPosition"
       ;; "0:05 / 1:02:03"
       (let ((duration (seq-reduce
                        (lambda (seconds part)
                          (+ (* 60 seconds) (string-to-number part)))
                        (split-string
                         (car (last (split-string (gethash "timestamp" data)
                                                  " / ")))
                         ":")
                        0)))
         (video-external-player-update
          gecko-host--video-player
          :duration duration
          :position (* duration (gethash "scrubberPosition" data))))))))

(defun gecko-host--video-controls ()
  "Give the page of a video the transport commands of video.el, if there."
  (when (require 'video nil t)
    (let ((page (current-buffer)))
      (setq gecko-host--video-player
            (video-external-player-create
             (lambda (operation argument)
               (gecko-host--video-request page operation argument))))
      (add-hook 'kill-buffer-hook
                (lambda () (video-player-close gecko-host--video-player))
                nil t)
      (video-transport-attach gecko-host--video-player
                              :quit-function #'gecko-host-picture-in-picture))))

(defun gecko-host--filter (process chunk)
  (let ((lines (split-string (concat (process-get process 'pending) chunk)
                             "\n")))
    (process-put process 'pending (car (last lines)))
    (dolist (line (butlast lines))
      (gecko-host--receive (json-parse-string line)))))

(defun gecko-host--new-page (where &optional id load opener url)
  "Make a page for the session ID, a new one by default, and show it WHERE.
WHERE is `foreground', `background', `popup' or `window'; OPENER is the
page it comes from, whose window it shows in when in front.  A page in
the background is only told of, by URL, the address it opens.  Once its
session is open, the page loads LOAD, GeckoView:LoadUri's data.  Return
the page."
  (let ((page (generate-new-buffer "*gecko*")))
    (with-current-buffer page
      (gecko-host-mode)
      (setq gecko-host--id (or id (format "s%d" (cl-incf gecko-host--last-page)))
            gecko-host--load load))
    (puthash (buffer-local-value 'gecko-host--id page) page gecko-host--pages)
    (if (eq where 'background)
        (message "Opened %s in the background" url)
      (when-let* ((window (and (buffer-live-p opener)
                               (with-current-buffer opener (gecko-host--window)))))
        (gecko-host--leave-field-frame)
        (select-window window))
      (pop-to-buffer page (pcase where
                            ('foreground '((display-buffer-same-window)
                                           (category . gecko-host)))
                            ('popup '(nil (category . gecko-host-popup)))
                            ('window '((display-buffer-pop-up-frame)
                                       (category . gecko-host))))))
    (when (process-live-p gecko-host--connection)
      (gecko-host--open-session page))
    page))

(defun gecko-host--open-session (page)
  "Open the session of PAGE, as large as its window or the selected one."
  (with-current-buffer page
    (pcase-let ((`(,width . ,height)
                 (or (gecko-host--window-size)
                     (cons (window-body-width nil t) (window-body-height nil t)))))
      (gecko-host--send `((t . "open") (id . ,gecko-host--id)
                          (width . ,width) (height . ,height)
                          (initData
                           . ((settings
                               . (,@gecko-host-settings
                                  ,@(and gecko-host--video-token
                                         `((pictureInPictureToken
                                            . ,gecko-host--video-token)))))
                              (modules . ,gecko-host-modules))))))
    (when gecko-host--load
      (gecko-host--event "GeckoView:LoadUri" gecko-host--load)
      (setq gecko-host--load nil))))

(defun gecko-host--close ()
  "Close the page's session; Gecko stops with the last page."
  (remhash gecko-host--id gecko-host--pages)
  (when (process-live-p gecko-host--connection)
    (gecko-host--send `((t . "close") (id . ,gecko-host--id))))
  (when (eq (gecko-host--field-page) (current-buffer))
    (gecko-host--hide-field-frame)
    (with-current-buffer gecko-host--field-buffer
      (setq gecko-host--generation nil gecko-host--page nil buffer-read-only t)))
  (when (hash-table-empty-p gecko-host--pages)
    (gecko-host--quit)))

(defun gecko-host--start (binary profile)
  "Start the Gecko BINARY with the browser profile in PROFILE, or a throwaway one."
  (let* ((program (or (executable-find binary)
                      (user-error "No Gecko at %s" binary)))
         (directory (make-temp-file "gecko-host-" t))
         (control (expand-file-name "host.sock" directory))
         (frames (expand-file-name "frames.sock" directory))
         (profile (or profile (expand-file-name "profile" directory))))
    (make-directory profile t)
    (setq gecko-host--sockets directory)
    (wayland-view-listen frames)
    (push (make-network-process
           :name "gecko-host" :family 'local :service control :server t
           :coding 'utf-8 :noquery t :filter #'gecko-host--filter
           :log (lambda (_server connection _message)
                  (setq gecko-host--connection connection)
                  ;; The pages made before Gecko came.
                  (mapc #'gecko-host--open-session
                        (hash-table-values gecko-host--pages))))
          gecko-host--processes)
    (let ((process-environment
           `(,(concat "EMACS_GECKO_SOCKET=" control)
             ,(concat "EMACS_GECKO_FRAMES=" frames)
             "MOZ_HEADLESS=1" ,@process-environment)))
      (push (make-process :name "gecko" :buffer "*gecko-output*" :noquery t
                          :command (list program
                                         "--profile" (expand-file-name profile)
                                         "--no-remote")
                          :sentinel #'gecko-host--exited)
            gecko-host--processes))
    (add-hook 'window-state-change-functions #'gecko-host--place)))

(defun gecko-host-demo (binary url &optional profile)
  "Start the Gecko BINARY and show URL in the selected window.
Gecko keeps its browser profile in PROFILE, by default a throwaway one."
  (gecko-host--start binary profile)
  (gecko-host--new-page 'foreground nil `((uri . ,url) (flags . 0))))

(defun gecko-host--exited (process _event)
  "Close the pages of the Gecko PROCESS, which ended."
  (unless (process-live-p process)
    (message "Gecko exited: %s" (string-trim (process-status process)))
    (mapc #'kill-buffer (hash-table-values gecko-host--pages))
    (gecko-host--quit)))

(defun gecko-host--quit ()
  "Stop Gecko and forget its pages."
  (remove-hook 'window-state-change-functions #'gecko-host--place)
  (dolist (process (cons gecko-host--connection gecko-host--processes))
    (when (process-live-p process)
      (set-process-sentinel process #'ignore)
      (delete-process process)))
  (when (frame-live-p gecko-host--field-frame)
    (delete-frame gecko-host--field-frame t))
  (when gecko-host--sockets
    (delete-directory gecko-host--sockets t))
  (setq gecko-host--connection nil gecko-host--processes nil
        gecko-host--sockets nil gecko-host--field-frame nil gecko-host--box nil))

;;;###autoload
(defun gecko-host-browse (url &rest _)
  "Show URL in a new page in front, starting Gecko for it first if need be.
Typed, a URL that a page shows already switches to it.  It takes the
arguments of `browse-url-browser-function'."
  (interactive (list (gecko-host--read-url "Browse: " (thing-at-point 'url))))
  (if-let* (((called-interactively-p 'any))
            (page (gecko-host--page-showing url)))
      (pop-to-buffer-same-window page)
    (unless gecko-host--processes
      (gecko-host--start gecko-host-program gecko-host-profile-directory))
    (gecko-host--new-page 'foreground nil `((uri . ,url) (flags . 0)))))

(provide 'gecko-host)
;;; gecko-host.el ends here
