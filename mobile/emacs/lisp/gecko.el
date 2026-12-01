;;; gecko.el --- Gecko's pages in Emacs windows  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;; Version: 0.1.0
;; Package-Requires: ((emacs "32.0") (evil "1.15.0"))

;;; Commentary:

;; Gecko's pages in an Emacs whose Wayland backend can show views: each
;; of Gecko's sessions, a page, shows over the windows of a buffer of its
;; own.  `gecko-browse' shows a URL in a new page, starting `gecko-program'
;; with the browser profile in `gecko-profile-directory' the first time;
;; killing a page's buffer closes it, and Gecko stops with the last one
;; unless it downloads.  The tests, in wdoom, start a throwaway Gecko:
;;
;;     wdoom --eval '(gecko-demo "OBJDIR/dist/bin/gecko-emacs" "https://example.org")'
;;
;; A page is as large as the window that shows it live, and draws nothing
;; while no window shows it.  The pointer over it is the page's without
;; this file doing anything: Emacs passes it on by itself, and only tells
;; us when a button goes down there, so that we select the window.
;;
;; Pages open others as Firefox's tabs do.  A link the page opens in a new
;; window, or one clicked with a modifier or the middle button, gets a page
;; of its own: `pop-to-buffer' shows it in the opener's window, with the
;; category `gecko', when it opens in front, and in another window,
;; with the category `gecko-popup', when it is a popup, which the page
;; asked for with window features.  One that opens in the background is
;; only a buffer until something shows it, which the echo area tells of as
;; Firefox for Android does, and one opened as a new window gets a frame.  `gecko-open' loads a URL in the page, or switches to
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
;;   state and the prefixes in `gecko-exceptions'.  Evil's insert
;;   commands that edit text act on the page's field instead.
;; - `gecko-direct' gives the page the whole keyboard, from Emacs's
;;   C core, until a key bound to `gecko-leave-direct' in
;;   `gecko-direct-map' is pressed.
;;
;; The page moves between them: a field the user focuses enters insert
;; state, leaving it or loading another page returns to motion state, a
;; fullscreen page is in insert state and a page that holds the pointer
;; has the whole keyboard.
;;
;; This file is the pages, their keyboard and the channel to Gecko.  The
;; rest is in files of their own, which this one loads:
;;
;; - gecko-field.el: the page's focused field as a buffer of Emacs's;
;; - gecko-prompts.el: what pages ask the user;
;; - gecko-permissions.el: what pages ask to be allowed;
;; - gecko-logins.el: saved logins;
;; - gecko-account.el: the Mozilla account and sync;
;; - gecko-webauthn.el: security keys;
;; - gecko-extensions.el: extensions;
;; - gecko-video.el: a page's video in a page of its own;
;; - gecko-sleep.el: pages that sleep;
;; - gecko-downloads.el: downloads;
;; - gecko-zoom.el: the zoom of pages;
;; - gecko-devtools.el: Firefox's DevTools;
;; - gecko-responsive.el: pages as on other devices;
;; - gecko-menu.el: the context menu of a page;
;; - gecko-history.el: the list of the history, with Appkit, for which
;;   gecko-app.el has Gecko as an App of Appkit's.
;;
;; `gecko-follow-hint', `gecko-follow-hint-in-new-page',
;; `gecko-follow-hint-in-background', `gecko-back',
;; `gecko-forward', `gecko-open', `gecko-browse',
;; `gecko-direct', `gecko-send-next-key',
;; `gecko-leave-field', `gecko-edit-field',
;; `gecko-picture-in-picture',
;; `gecko-cancel-key' and the extension commands have no keys; the
;; rest of the commands of a page are Appkit actions.

;;; Code:

(require 'cl-lib)
(require 'dnd)
(require 'subr-x)
(require 'url-util)
(require 'evil)

(declare-function appkit-bindings-define "appkit-bindings" (keymap-symbol context &rest actions))
(declare-function appkit-bindings-enable-evil "appkit-bindings" (keymap-symbol))
(declare-function gecko--enter-field "gecko-field" ())
(declare-function gecko--leave-field-frame "gecko-field" ())
(declare-function gecko--slept "gecko-sleep" (page))
(declare-function gecko--wake "gecko-sleep" ())

(defgroup gecko nil
  "Gecko's pages in Emacs windows."
  :group 'applications)

(defcustom gecko-program "gecko-emacs"
  "The Gecko `gecko-browse' starts, a file or a program on `exec-path'."
  :type 'file)

(defcustom gecko-completion-limit 100
  "How many bookmarks and pages of the history completion offers."
  :type 'natnum)

(defcustom gecko-place-marks
  '((page . "▪") (asleep . "z") (bookmark . "★") (history . "↺"))
  "The marks of what completion offers for an address, by what each is.
That is `page' for an open page, `asleep' for one that sleeps, `bookmark'
or `history'; a mark is a string of a character or two, such as an icon
of the font."
  :type '(alist :key-type symbol :value-type string))

(defcustom gecko-profile-directory (locate-user-emacs-file "gecko/")
  "Where Gecko keeps the browser profile: history, cookies, logins."
  :type 'directory)

(defconst gecko-settings
  '((sessionContextId . :null) (unsafeSessionContextId . :null)
    (userAgentOverride . :null) (userAgentMode . 0) (allowJavascript . t)
    (displayMode . 0) (viewportMode . 0) (useTrackingProtection . :false)
    (suspendMediaWhenInactive . :false))
  "Session settings; see tools/host.py for why none may be left out.")

(defconst gecko-modules
  '((GeckoViewContent . t) (GeckoViewNavigation . t) (GeckoViewProgress . t)
    (GeckoViewScroll . t) (GeckoViewSettings . t) (GeckoViewTab . t)
    (GeckoViewPictureInPicture . t)))

(defvar gecko--connection nil "The control channel to Gecko.")
(defvar gecko--pages (make-hash-table :test #'equal)
  "The buffers of Gecko's sessions, the pages, by session id.")
(defvar gecko--last-page 0 "The number of the page whose id Emacs made last.")
(defvar-local gecko--id nil
  "The id of the page's session; in the copy of a field, of the field's page.")
(defvar-local gecko--view nil
  "The view number of the page's session, once it is open; in the copy of
a field, of the field's page.")
(defvar-local gecko--load nil
  "What the page loads once its session is open, as GeckoView:LoadUri's data.")
(defvar-local gecko--page nil
  "In the copy of a field, the page whose field it is.")
(defvar-local gecko--session-settings nil
  "The settings of the page's session besides `gecko-settings', an alist.")
(defvar-local gecko--private nil
  "Whether this page and its Gecko session use private browsing.")
(defvar-local gecko--size nil
  "The session's size and the size it shows at, two (WIDTH . HEIGHT), and
how far in from the left of the window it shows.")
(defvar-local gecko--emulated-size nil
  "The size of the device the page emulates as (WIDTH . HEIGHT), or nil.")
(defvar-local gecko--active nil
  "Whether the session draws, as a window shows it; `unknown' at first.")
(defvar-local gecko--caret '(nil)
  "What the page was last told of its caret, as (MODE . LINES).
A page begins without one.")

(defvar-local gecko--focused nil
  "Whether the session has the keyboard; `unknown' at first.")
(defvar-local gecko--inhibit-sleep nil
  "When non-nil, prevent `gecko-sleep' from putting this page to sleep.")
(defvar gecko--tab nil "The page extensions take for the active tab.")
(defvar gecko--asking-page nil "The page whose question the user answers.")
(defvar gecko--callbacks (make-hash-table)
  "Functions that wait for Gecko's reply, by callback number.
Each takes the reply's data and whether it is a success.")
(defvar gecko--last-callback 0)
(defvar gecko--processes nil "Gecko and the server it connects to.")
(defvar gecko--sockets nil "The directory of the session's sockets.")
(defvar gecko--view-backend nil "The presentation backend of the running Gecko.")

(declare-function gecko-egfx--listen "gecko-egfx" (path))
(declare-function gecko-egfx--stop "gecko-egfx" ())
(declare-function gecko-egfx--show "gecko-egfx" (view size shown left))
(declare-function gecko-egfx--forget "gecko-egfx" (view))
(declare-function gecko-egfx--key "gecko-egfx" (view event))
(declare-function gecko-egfx--text "gecko-egfx" (view text))
(declare-function gecko-egfx--install "gecko-egfx" ())

(defun gecko--view-listen (path)
  "Start the frame channel at PATH for the selected frame's backend."
  (setq gecko--view-backend
        (pcase (window-system)
          ('wayland (wayland-view-listen path) 'wayland)
          ('pgtk
           (require 'gecko-egfx)
           (gecko-egfx--listen path)
           'egfx)
          (_ (user-error "Gecko views are unavailable on %s" (window-system))))))

(defun gecko--view-show (size shown left)
  "Show the current view with viewport SIZE, display size SHOWN and offset LEFT."
  (if (eq gecko--view-backend 'egfx)
      (gecko-egfx--show gecko--view size shown left)
    ;; Redisplay places and clips the view at the buffer's one character.
    (with-silent-modifications
      (put-text-property (point-min) (point-max) 'display
                         `(xwidget :view ,gecko--view
                                   :width ,(car shown) :height ,(cdr shown)))
      (put-text-property (point-min) (point-max) 'line-prefix
                         (and (> left 0) `(space :width (,left)))))))

(defun gecko--view-forget ()
  "Release client-side resources for the current Gecko view."
  (when (and gecko--view (eq gecko--view-backend 'egfx))
    (gecko-egfx--forget gecko--view)))

(defun gecko--view-send-key (view event)
  (if (eq gecko--view-backend 'egfx)
      (gecko-egfx--key view event)
    (wayland-view-send-key view event)))

(defun gecko--view-send-text (view text)
  (if (eq gecko--view-backend 'egfx)
      (gecko-egfx--text view text)
    (wayland-view-send-text view text)))

(defun gecko--send (message)
  (process-send-string gecko--connection
                       (concat (json-serialize message) "\n")))

(defun gecko--event (event data)
  "Send the page's session the GeckoView EVENT with DATA."
  (gecko--send `((t . "event") (d . ,(concat "view:" gecko--id))
                 (e . ,event) (data . ,data))))

(defun gecko--reply (message data)
  "Answer Gecko's MESSAGE, which waits for it, with DATA."
  (gecko--send `((t . "reply") (cb . ,(gethash "cb" message)) (ok . t)
                 (data . ,data))))

;;;; The view

(defun gecko--window ()
  "Return the window that shows the page live, or nil.
Of the windows that show its buffer, that is the one used last, as
Emacs decides when it shows the view.  The others show the picture the
view last had there."
  (car (sort (get-buffer-window-list nil nil t)
             :key #'window-use-time :reverse t)))

(defun gecko--window-size ()
  "Return (WIDTH . HEIGHT) of the page's window, or nil."
  (when-let* ((window (gecko--window)))
    (cons (window-body-width window t) (window-body-height window t))))

(defun gecko--place (&rest _)
  "Keep each page as large as its window, and drawing while it has one."
  (let ((selected (window-buffer)))
    ;; Editing the copy of its field is working in the page too, and so is
    ;; answering what it asks: Gecko takes back the choices of a field of a
    ;; page that loses the keyboard.
    (setq selected (or (buffer-local-value 'gecko--page selected) selected))
    (when (and (minibufferp selected)
               (eq (window-buffer (minibuffer-selected-window))
                   gecko--asking-page))
      (setq selected gecko--asking-page))
    (dolist (page (hash-table-values gecko--pages))
      (with-current-buffer page
        (cond (gecko--view (gecko--place-page (eq page selected)))
              ;; A page that sleeps wakes when a window shows it.
              ((and gecko--asleep (gecko--window)) (gecko--wake)))))))

(defun gecko--place-page (focused)
  "Fit the page to its window, and give it the keyboard if FOCUSED.
A page that emulates a device is as large as that, and shows shrunk to
fit the window if it is larger, at the window's top in the middle."
  (let* ((window (gecko--window-size))
         (size (and window (or gecko--emulated-size window)))
         (scale (and size (min 1.0 (/ (float (car window)) (car size))
                               (/ (float (cdr window)) (cdr size)))))
         (shown (and size (cons (max 1 (floor (* scale (car size))))
                                (max 1 (floor (* scale (cdr size)))))))
         (left (and size (/ (- (car window) (car shown)) 2)))
         (placed (list size shown left)))
    (when (and size (not (equal placed gecko--size)))
      (unless (equal size (car gecko--size))
        (gecko--send `((t . "resize") (id . ,gecko--id)
                       (width . ,(car size)) (height . ,(cdr size)))))
      (setq gecko--size placed)
      (gecko--view-show size shown left))
    (unless (eq (and window t) gecko--active)
      (setq gecko--active (and window t))
      (gecko--event "GeckoView:SetActive"
                    `((active . ,(gecko--bool gecko--active))))))
  (unless (eq focused gecko--focused)
    (setq gecko--focused focused)
    ;; The keyboard is no longer the page's when its window is not.
    (unless focused
      (gecko-leave-direct))
    (gecko--event "GeckoView:SetFocused"
                  `((focused . ,(gecko--bool focused))))
    (when focused
      (gecko--send `((t . "focus") (id . ,gecko--id))))
    ;; The tab extensions act on when not told which is the page that had
    ;; the keyboard last; a page with a session of another kind, such as an
    ;; extension's popup, is no tab of theirs.
    (when (and focused (not gecko--session-settings)
               (not (eq gecko--tab (current-buffer))))
      (when (buffer-live-p gecko--tab)
        (with-current-buffer gecko--tab
          (gecko--event "GeckoView:WebExtension:SetTabActive"
                        '((active . :false)))))
      (setq gecko--tab (current-buffer))
      (gecko--event "GeckoView:WebExtension:SetTabActive" '((active . t))))))

;;;; The keyboard

(defcustom gecko-exceptions
  '("C-c" "C-x" "C-u" "C-h" "M-x" "M-:" "C-\\" "C-g")
  "Keys that stay with Emacs in insert state, as for Ghostel's terminals."
  :type '(repeat string))

(defvar-local gecko--forwarding nil
  "Non-nil in the session's buffer while its keys go to the page.")

(defvar-local gecko--field nil
  "What has the page's keyboard focus: nil, `text' or `password'.")
(defvar-local gecko--field-insert nil
  "Non-nil when insert state began because the user focused a field.")
(defvar-local gecko--screen-state nil
  "The Evil state to return to when the page leaves fullscreen.")
(defvar-local gecko--direct nil
  "Non-nil while the page has the whole keyboard; `auto' if it took it.")

(defun gecko-key ()
  "Give the page the key that ran this command, as it was typed.
That is before Emacs dropped a shift it had no binding for, say."
  (interactive)
  (let ((keys (this-single-command-raw-keys)))
    (gecko--view-send-key gecko--view (aref keys (1- (length keys))))))

(defun gecko--keys (keys)
  "Give the page the keys KEYS, a key description."
  (seq-do (lambda (event) (gecko--view-send-key gecko--view event))
          (key-parse keys)))

(defun gecko-send-next-key ()
  "Give the page the next key as it is."
  (interactive)
  (gecko--view-send-key gecko--view (read-event)))

(defun gecko-insert-digraph ()
  "Give the page the character of a digraph."
  (interactive)
  (gecko--view-send-key gecko--view (evil-read-digraph-char)))

(defun gecko-paste-from-register (register)
  "Give the page the text in REGISTER."
  (interactive (list (read-char)))
  (gecko--view-send-text gecko--view (evil-get-register register)))

(defun gecko--bool (value)
  (if value t :false))

(defun gecko--page (op &optional fields)
  "Carry out the operation OP in the page, with FIELDS, an alist.
See EmacsCommand.sys.mjs for the operations."
  (gecko--send `((t . "page") (id . ,gecko--id) (op . ,op) ,@fields)))

(defun gecko--page-request (op &optional fields callback)
  "Carry out the operation OP in the current page asynchronously.
FIELDS is an alist of additional message fields.  When CALLBACK is
non-nil, request a reply and call CALLBACK with (DATA OK); return the
callback id.  When CALLBACK is nil, send without waiting for a reply."
  (unless (process-live-p gecko--connection)
    (user-error "Gecko is not running"))
  (if callback
      (let ((id (cl-incf gecko--last-callback)))
        (puthash id callback gecko--callbacks)
        (condition-case err
            (gecko--page op `((cb . ,id) ,@fields))
          (error
           (remhash id gecko--callbacks)
           (signal (car err) (cdr err))))
        id)
    (gecko--page op fields)
    nil))

(defun gecko--query (op &optional fields timeout)
  "Carry out the operation OP in the page and return its answer.
It waits TIMEOUT seconds for that, by default 2."
  (let (answered answer id)
    (setq id (gecko--page-request
              op fields (lambda (data _ok) (setq answered t answer data))))
    (unwind-protect
        (with-timeout ((or timeout 2) (error "The page did not answer %s" op))
          (while (not answered)
            (accept-process-output gecko--connection 0.05)))
      (remhash id gecko--callbacks))
    (if (eq answer :false) nil answer)))

(defun gecko-command (command &optional count)
  "Carry out the Gecko COMMAND, such as \"cmd_selectAll\", COUNT times.
It acts where the page's own keys would."
  (gecko--page "command" `((command . ,command) (count . ,(or count 1)))))

;; Gecko's clipboard is its own memory.  What pages copy comes from there
;; to the kill ring, or to the clipboard if it is an image, and what Emacs
;; has goes there when a page is to read it.

(defun gecko--selection-image (_selection _type value)
  "Convert VALUE, an image a page copied, to what other programs take."
  (and (eq (car-safe value) 'image/png) value))

(add-to-list 'selection-converter-alist
             '(image/png . gecko--selection-image))

(defun gecko--clipboard ()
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

(defun gecko--send-clipboard ()
  "Make Gecko's clipboard what Emacs's is, for the page to read."
  (gecko--send `((t . "clipboard") ,@(gecko--clipboard))))

(defun gecko-attach-clipboard ()
  "Have the page paste the clipboard as it would on its own key for that.
The page takes what it can use: the files or the image in the clipboard
as attachments where it has a place for them, text into its field.  The
commands that yank only ever insert text."
  (interactive)
  (gecko--send-clipboard)
  (gecko-command "cmd_paste"))

(defun gecko-scroll (unit count)
  "Scroll the page COUNT UNITs, backward when COUNT is negative.
UNIT is `line', `character' (sideways), `half' a page, `page' or `whole'
to an end.  What scrolls is what can scroll that way nearest the focus."
  (gecko--page "scroll" `((unit . ,(symbol-name unit))
                          (forward . ,(gecko--bool (> count 0)))
                          (count . ,(abs count)))))

(defun gecko--scrolling (unit sign)
  "Return a command that scrolls the page count UNITs, in the direction of SIGN."
  (lambda (count)
    (interactive "p")
    (gecko-scroll unit (* sign count))))

(defvar-keymap gecko-mode-map
  :doc "Keymap of the session's buffer, in every state."
  ;; A character the page did not get is not for the buffer either.
  "<remap> <self-insert-command>" #'ignore
  "<remap> <evil-force-normal-state>"
  (lambda () (interactive) (gecko--keys "<escape>"))
  ;; Emacs has no commands for a page, which the next key is for instead.
  "<remap> <evil-execute-in-emacs-state>" #'gecko-send-next-key
  "<remap> <evil-next-line>" (gecko--scrolling 'line 1)
  "<remap> <evil-previous-line>" (gecko--scrolling 'line -1)
  "<remap> <evil-forward-char>" (gecko--scrolling 'character 1)
  "<remap> <evil-backward-char>" (gecko--scrolling 'character -1)
  "<remap> <evil-scroll-down>" (gecko--scrolling 'half 1)
  "<remap> <evil-scroll-up>" (gecko--scrolling 'half -1)
  "<remap> <evil-scroll-page-down>" (gecko--scrolling 'page 1)
  "<remap> <evil-scroll-page-up>" (gecko--scrolling 'page -1)
  "<remap> <evil-goto-first-line>" (gecko--scrolling 'whole -1)
  "<remap> <evil-goto-line>" (gecko--scrolling 'whole 1)
  "<remap> <evil-search-forward>" #'gecko-find
  "<remap> <evil-ex-search-forward>" #'gecko-find
  "<remap> <evil-search-backward>" #'gecko-find-backward
  "<remap> <evil-ex-search-backward>" #'gecko-find-backward
  "<remap> <evil-search-next>" #'gecko-find-next
  "<remap> <evil-ex-search-next>" #'gecko-find-next
  "<remap> <evil-search-previous>" #'gecko-find-previous
  "<remap> <evil-ex-search-previous>" #'gecko-find-previous
  "<remap> <evil-insert>" #'gecko-insert
  "<remap> <evil-append>" #'gecko-insert
  "<remap> <evil-insert-line>" #'gecko-insert
  "<remap> <evil-append-line>" #'gecko-insert
  ;; Evil's insert commands, on the page's field.
  "<remap> <evil-quoted-insert>" #'gecko-send-next-key
  "<remap> <evil-insert-digraph>" #'gecko-insert-digraph
  "<remap> <evil-paste-from-register>" #'gecko-paste-from-register
  "<remap> <evil-delete-backward-word>"
  (lambda () (interactive) (gecko--keys "C-<backspace>"))
  "<remap> <evil-delete-back-to-indentation>"
  (lambda () (interactive) (gecko--keys "S-<home> <backspace>"))
  "<remap> <evil-delete-backward-char-and-join>"
  (lambda () (interactive) (gecko--keys "<backspace>"))
  ;; The page knows its own meaning for these.
  "<remap> <evil-enter-replace-state>" #'gecko-key
  "<remap> <evil-copy-from-above>" #'gecko-key
  "<remap> <evil-copy-from-below>" #'gecko-key
  "<remap> <evil-complete-next>" #'gecko-key
  "<remap> <evil-complete-previous>" #'gecko-key
  "<remap> <evil-shift-right-line>" #'gecko-key
  "<remap> <evil-shift-left-line>" #'gecko-key
  "<remap> <evil-paste-last-insertion>" #'gecko-key
  "<remap> <evil-backward-word-begin>" #'gecko-key
  "<remap> <evil-forward-word-begin>" #'gecko-key)

(defconst gecko-function-keys
  '(return tab backspace delete escape insert left right up down home end
    prior next menu
    f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12)
  "Function keys the page gets in insert state.")

(defconst gecko--function-key-modifiers
  '(() (shift) (control) (meta) (control shift) (meta shift) (control meta))
  "The modifiers that the page gets function keys with.")

(defvar gecko-forward-map
  (let ((map (make-sparse-keymap))
        (exceptions (mapcar (lambda (key) (aref (key-parse key) 0))
                            gecko-exceptions)))
    (dolist (modifiers '(() (control) (meta) (control meta)))
      (cl-loop for char from 32 to 126
               for event = (event-convert-list `(,@modifiers ,char))
               ;; C-[ is how a keymap spells meta.
               unless (or (memq event exceptions) (eq event ?\C-\[))
               do (define-key map (vector event) #'gecko-key)))
    (dolist (modifiers gecko--function-key-modifiers)
      (dolist (key gecko-function-keys)
        (define-key map (vector (event-convert-list `(,@modifiers ,key)))
                    #'gecko-key)))
    (define-key map [remap self-insert-command] #'gecko-key)
    map)
  "Keys that go to the page in insert state.")

(add-to-list 'minor-mode-map-alist
             (cons 'gecko--forwarding gecko-forward-map))

(defvar-keymap gecko-direct-map
  :doc "Keys that take the keyboard back from the page.
Bind `gecko-leave-direct' here; only single keys count.")

(defvar gecko--direct-maps
  `((gecko--direct . ,gecko-direct-map))
  "Above Evil's maps, so that an exit key is never Evil's.")

(defun gecko--forward ()
  "Send keys to the page from now on."
  (setq gecko--forwarding t))

(defun gecko--stop-forwarding ()
  "Stop sending keys to the page."
  (setq gecko--forwarding nil))

(defun gecko-direct (&optional auto)
  "Give the page the whole keyboard.
It keeps it until a key bound to `gecko-leave-direct' in
`gecko-direct-map' is pressed.  AUTO says the page asked for it."
  (interactive)
  (let ((exits (cl-loop for keys in (where-is-internal
                                     #'gecko-leave-direct
                                     (list gecko-direct-map))
                        when (= (length keys) 1) collect (aref keys 0))))
    (unless exits
      (user-error "No key in `gecko-direct-map' leaves direct input"))
    (unless (eq gecko--view-backend 'egfx)
      (wayland-view-grab-keyboard gecko--view exits))
    (setq gecko--direct (if auto 'auto t))
    (force-mode-line-update t)))

(defun gecko-leave-direct ()
  "Take the keyboard back from the page."
  (interactive)
  (when gecko--direct
    (unless (eq gecko--view-backend 'egfx)
      (wayland-view-grab-keyboard nil nil))
    (setq gecko--direct nil)
    (force-mode-line-update t)))

;;;; Browsing

(defvar-local gecko--asleep nil
  "Non-nil while the page sleeps: it has no session; see gecko-sleep.el.")
(defvar-local gecko--url nil "The address of the page the session shows.")
(defvar-local gecko--title nil "The title of the page the session shows.")
(defvar-local gecko--search nil
  "The last search in the page, as (TEXT . BACKWARD).")

(defun gecko--select (&rest _)
  "Give the page a caret in normal state and a selection in visual state.
The page also hears whether the selection is of whole lines."
  (let ((caret (cons (pcase evil-state
                       ((or 'normal 'operator) "caret")
                       ('visual "visual"))
                     (and (evil-visual-state-p) (eq (evil-visual-type) 'line)))))
    (unless (equal caret gecko--caret)
      (setq gecko--caret caret)
      (gecko--page "select"
                   `(,@(and (car caret) `((mode . ,(car caret))))
                     (lines . ,(gecko--bool (cdr caret))))))))

(defun gecko--unselect ()
  "Leave the page no selection, on the way out of visual state."
  (gecko--page "collapse" '((start . :false))))

(defvar gecko--extend nil
  "Non-nil while motions extend the selection outside visual state.")

(defvar gecko--motions nil "The commands that move the page's caret.")

(defun gecko--moving (unit sign)
  "Return a command that moves the page's caret count UNITs in the
direction of SIGN, extending the selection in visual state."
  (let ((command
         (lambda (count)
           (interactive "p")
           (gecko--page
            "move" `((unit . ,unit) (forward . ,(gecko--bool (> sign 0)))
                     (extend . ,(gecko--bool (or gecko--extend
                                                 (evil-visual-state-p))))
                     (count . ,count))))))
    (push command gecko--motions)
    command))

(defun gecko--object (unit &optional around)
  "Select the UNIT at the page's caret; see EmacsCommand.sys.mjs."
  (gecko--page "object" `((unit . ,unit) (around . ,(gecko--bool around)))))

(defun gecko-inner-word ()
  "Select the word at the page's caret."
  (interactive)
  (gecko--object "word"))

(defun gecko-a-word ()
  "Select the word at the page's caret and the space after it."
  (interactive)
  (gecko--object "word" t))

(defun gecko-line ()
  "Select the line the page's caret is in, as it is laid out."
  (interactive)
  (gecko--object "line"))

(defun gecko-paragraph ()
  "Select the block of text the page's caret is in."
  (interactive)
  (gecko--object "paragraph"))

(defun gecko-exchange ()
  "Go to the other end of the page's selection."
  (interactive)
  (gecko--page "exchange"))

(defun gecko-caret ()
  "Put a caret in the page's text, for Evil's motions to move."
  (interactive)
  (evil-normal-state))

(defun gecko-visual ()
  "Extend the text selected in the page, or put a caret in its text first.
As in Vimium, there has to be a place to select from."
  (interactive)
  (if (gecko--query "selected")
      (call-interactively #'evil-visual-char)
    (evil-normal-state)))

(defun gecko--copy ()
  "Put the text selected in the page in the kill ring; leave the caret
at its start."
  (kill-new (or (gecko--query "selection") ""))
  (gecko--page "collapse" '((start . t))))

(defun gecko-yank-motion (count)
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
    (let ((gecko--extend t))
      (cond ((memq motion gecko--motions) (funcall motion (or count 1)))
            ((memq motion '(gecko-inner-word gecko-a-word
                            gecko-line gecko-paragraph))
             (funcall motion))
            (t (user-error "Not a motion in a page"))))
    (gecko--copy)))

(defun gecko-yank-line ()
  "Copy the line of the page's text that the caret is on."
  (interactive)
  (gecko--object "line")
  (gecko--copy))

(defun gecko-yank ()
  "Put the text selected in the page in the kill ring."
  (interactive)
  (gecko--copy)
  (evil-exit-visual-state))

(defun gecko-find (&optional backward)
  "Find text in the page as it is typed, BACKWARD with a prefix argument.
The match is selected, for visual state to start from; in normal state
the caret goes to it."
  (interactive "P")
  (let* ((page (current-buffer))
         (find (lambda (&rest _)
                 (let ((text (minibuffer-contents-no-properties)))
                   (with-current-buffer page
                     (gecko--page "find" `((text . ,text)
                                           (backward . ,(gecko--bool backward))
                                           (again . :false)))))))
         text)
    (gecko--page "findBegin")
    (unwind-protect
        (setq text (minibuffer-with-setup-hook
                       (lambda () (add-hook 'after-change-functions find nil t))
                     (read-from-minibuffer (if backward "?" "/"))))
      (gecko--page "findEnd" `((cancel . ,(gecko--bool (not text))))))
    (gecko--found)
    (setq gecko--search (cons text backward))))

(defun gecko--found ()
  "In normal state the caret goes to the match; elsewhere it stays selected."
  (when (evil-normal-state-p)
    (gecko--page "collapse" '((start . t)))))

(defun gecko-find-backward ()
  "Find text in the page backward as it is typed."
  (interactive)
  (gecko-find t))

(defun gecko-find-next (count &optional reverse)
  "Select the COUNTth next match of the last search, the other way with REVERSE."
  (interactive "p")
  (pcase-let ((`(,text . ,backward) gecko--search))
    (unless text
      (user-error "No search in this page yet"))
    (dotimes (_ count)
      (gecko--page "find" `((text . ,text)
                            (backward . ,(gecko--bool (xor backward reverse)))
                            (again . t))))
    (gecko--found)))

(defun gecko-find-previous (count)
  "Select the COUNTth match of the last search, the other way."
  (interactive "p")
  (gecko-find-next count t))

(defun gecko-insert ()
  "Type into the page: into the field used last, or else the first in view."
  (interactive)
  (when (gecko--query "focusField")
    (setq gecko--field-insert t))
  (evil-insert-state)
  (gecko--enter-field))

(defcustom gecko-hint-chars "asdfghjkl"
  "The characters that link hints are made of."
  :type 'string)

(defun gecko-follow-hint (&optional where)
  "Label what can be clicked in the page, and click the one whose label is typed.
WHERE, `foreground' or `background', opens a link in a new page instead."
  (interactive)
  (let* ((count (gecko--query "hints" `((chars . ,gecko-hint-chars))))
         (length (if (zerop count) 0 (max 1 (ceiling (log count (length gecko-hint-chars))))))
         (typed "")
         picked)
    (when (zerop count)
      (user-error "Nothing to click in view"))
    ;; Labels are all as long, so the last character picks.
    (while (< (length typed) length)
      (let ((char (read-char-exclusive (format "Hint: %s" typed))))
        (unless (seq-contains-p gecko-hint-chars char)
          (gecko--page "hintsClear")
          (user-error "No such hint"))
        (setq typed (concat typed (string char)))
        (gecko--page "hintsFilter" `((typed . ,typed)))))
    (setq picked (gecko--query "hintsPick"
                               `((label . ,typed)
                                 ,@(and where `((where . ,(symbol-name where)))))))
    (when picked
      (setq gecko--field-insert t)
      (evil-insert-state)
      (gecko--enter-field))))

(defun gecko-follow-hint-in-new-page ()
  "Open the link whose label is typed in a new page, in front."
  (interactive)
  (gecko-follow-hint 'foreground))

(defun gecko-follow-hint-in-background ()
  "Open the link whose label is typed in a new page, behind this one."
  (interactive)
  (gecko-follow-hint 'background))

(defun gecko-activate ()
  "Do what Return does to what has the page's focus."
  (interactive)
  (gecko--keys "<return>"))

(defun gecko-next-button (count)
  "Move the page's focus COUNT places on, as Tab does."
  (interactive "p")
  (dotimes (_ count) (gecko--keys "<tab>")))

(defun gecko-previous-button (count)
  "Move the page's focus COUNT places back, as Shift-Tab does."
  (interactive "p")
  (dotimes (_ count) (gecko--keys "S-<tab>")))

(defun gecko-copy-link ()
  "Put the address of the page in the kill ring."
  (interactive)
  (kill-new gecko--url)
  (message "%s" gecko--url))

(defun gecko-back ()
  "Go back in the session's history."
  (interactive)
  (gecko--event "GeckoView:GoBack" '((userInteraction . t))))

(defun gecko-forward ()
  "Go forward in the session's history."
  (interactive)
  (gecko--event "GeckoView:GoForward" '((userInteraction . t))))

(defun gecko-reload ()
  "Load the page again."
  (interactive)
  (gecko--event "GeckoView:Reload" '((flags . 0))))

(defun gecko--page-showing (url)
  "Return a page in this browsing mode that shows URL, or nil."
  (seq-find (lambda (page) (and (eq gecko--private
                                    (buffer-local-value 'gecko--private page))
                                (equal (buffer-local-value 'gecko--url page) url)))
            (hash-table-values gecko--pages)))

;; What is typed for an address completes to the places it may mean, as
;; in Firefox's address bar and Vimium's: what was typed itself, the open
;; pages, the bookmarks and the history.  Gecko finds those of the last
;; two, in the address bar's order, as they are its and may be many, and
;; the open pages match by the same rule, so Emacs's completion styles
;; have no part in it.

(defvar gecko--places nil
  "What was last offered: a hash table from address to (KIND TITLE VISITED).
KIND is `typed', `page', `asleep' for a page that sleeps, `bookmark' or
`history'.")

(defun gecko--connect ()
  "Start Gecko if need be, and wait until it takes messages."
  (unless gecko--processes
    (gecko--start gecko-program gecko-profile-directory))
  (with-timeout (10 (error "Gecko did not come"))
    (while (not (process-live-p gecko--connection))
      (accept-process-output nil 0.05))))

(defun gecko--fetch (event data)
  "Return Gecko's answer to EVENT with DATA.  Gecko starts for it if need be."
  (gecko--connect)
  (let (answer)
    (with-timeout (10 (error "Gecko did not answer %s" event))
      (gecko--request event data
                      (lambda (data ok) (setq answer (list ok data))))
      (while (not answer)
        (accept-process-output gecko--connection 0.05)))
    (unless (car answer)
      (error "%s" (cadr answer)))
    (cadr answer)))

(defun gecko--search-places (text)
  "Return the bookmarks and pages of the history that match TEXT.
Each is (URL KIND TITLE VISITED)."
  (mapcar (lambda (place)
            (list (gethash "url" place)
                  (if (eq (gethash "bookmarked" place) t) 'bookmark 'history)
                  (gethash "title" place)
                  (gethash "visited" place)))
          (gecko--fetch "Emacs:Places:Search"
                        `((text . ,text) (limit . ,gecko-completion-limit)))))

(defvar gecko--icons (make-hash-table :test #'equal)
  "The icons of the pages offered: a hash table from address to image.
`none' is for a page without one.  They are asked for anew each time an
address is read, as pages get their icons after they load.")

(defun gecko--icon-image (icon size)
  "Return the image of ICON, of what Emacs:Places:Icons answers, SIZE high.
For a page without an icon, return `none'."
  (if (eq icon :null)
      'none
    (create-image (base64-decode-string (gethash "data" icon))
                  (if (string-search "svg" (gethash "type" icon)) 'svg 'png)
                  t :width size :height size :ascent 'center)))

(defun gecko--load-icons (urls)
  "Have `gecko--icons' say of the pages at URLS what icons Gecko has for them."
  (when-let* ((urls (seq-remove (lambda (url) (gethash url gecko--icons)) urls))
              (size (frame-char-height)))
    (cl-mapc
     (lambda (url icon)
       (puthash url (gecko--icon-image icon size) gecko--icons))
     urls
     (gecko--fetch "Emacs:Places:Icons"
                   `((urls . ,(vconcat urls)) (size . ,size))))))

(defun gecko--matches-p (words &rest texts)
  "Return non-nil if each of WORDS begins a word of one of TEXTS.
That is how Places matches; a word that is not ASCII may be anywhere."
  (let ((case-fold-search t))
    (seq-every-p
     (lambda (word)
       (let ((regexp (concat (and (string-match-p "\\`[[:ascii:]]+\\'" word)
                                  "\\(?:\\`\\|[^[:alnum:]]\\)")
                             (regexp-quote word))))
         (seq-some (lambda (text) (string-match-p regexp text)) texts)))
     words)))

(defun gecko--search-pages (text)
  "Return the open pages that match TEXT, the ones used last first.
Each is (URL KIND TITLE VISITED).  The page the minibuffer was entered
from is not among them."
  (let ((words (split-string text))
        (from (window-buffer (minibuffer-selected-window))))
    (cl-loop for buffer in (buffer-list)
             for url = (buffer-local-value 'gecko--url buffer)
             for title = (buffer-local-value 'gecko--title buffer)
             when (and url (not (eq buffer from))
                       (eq (buffer-local-value 'gecko--private from)
                           (buffer-local-value 'gecko--private buffer))
                       (gecko--matches-p words url (or title "")))
             collect (list url
                           (if (buffer-local-value 'gecko--asleep buffer)
                               'asleep
                             'page)
                           title nil))))

(defun gecko--complete-url (text)
  "Return the addresses TEXT may mean, and note in `gecko--places' what they are."
  (setq gecko--places (make-hash-table :test #'equal))
  (let (urls)
    (dolist (place `(,@(unless (string-blank-p text) `((,text typed nil nil)))
                     ,@(gecko--search-pages text)
                     ,@(gecko--search-places text)))
      (pcase (gethash (car place) gecko--places)
        ('nil (push (car place) urls)
              (puthash (car place) (cdr place) gecko--places))
        ;; What was typed is the address of one of the others.
        (`(typed . ,_) (puthash (car place) (cdr place) gecko--places))))
    (nreverse urls)))

(defun gecko--ago (time)
  "Return how long ago TIME was, in seconds since the epoch: a number and a unit.
The units are s, m, h, d, w, M for months and Y for years, and the whole
is at most three characters."
  (let ((seconds (max 0 (- (time-convert nil 'integer) time))))
    (pcase-let ((`(,unit ,length)
                 (seq-find (lambda (unit) (>= seconds (cadr unit)))
                           '(("Y" 31536000) ("M" 2592000) ("w" 604800)
                             ("d" 86400) ("h" 3600) ("m" 60) ("s" 1))
                           '("s" 1))))
      (format "%d%s" (/ seconds length) unit))))

(defconst gecko--mark-width 2
  "How many columns the marks of `gecko-place-marks' get.")

(defun gecko--affix-urls (urls)
  "Return URLS each with its icon, its mark and its title before it.
How long ago the last visit was comes after it, at the right edge, and an
address too long to leave it room shows cut short, as the headings of
Majutsu's log do: what is offered stays whole."
  (gecko--load-icons
   (seq-remove (lambda (url) (eq (car (gethash url gecko--places)) 'typed))
               urls))
  (let* ((columns (window-body-width (or (active-minibuffer-window)
                                         (minibuffer-window))))
         (title-width (/ columns 3))
         (icon-width (ceiling (frame-char-height) (frame-char-width)))
         (room (- columns icon-width 1 gecko--mark-width 1 title-width 2))
         (ellipsis (truncate-string-ellipsis)))
    (mapcar
     (lambda (url)
       (pcase-let* ((`(,kind ,title ,visited) (gethash url gecko--places))
                    (icon (gethash url gecko--icons))
                    (ago (and visited (> visited 0)
                              (format "%3s" (gecko--ago visited))))
                    ;; A space keeps the address off the time.
                    (room (- room (if ago (1+ (length ago)) 0)))
                    (kept (and (> (string-width url) room)
                               (length (truncate-string-to-width
                                        url (- room (string-width ellipsis)))))))
         (list (if kept
                   (concat (substring url 0 kept)
                           (propertize (substring url kept) 'display ellipsis))
                 url)
               (concat
                (propertize " " 'display
                            (if (imagep icon)
                                icon
                              `(space :width (,(frame-char-height)))))
                " "
                (propertize (truncate-string-to-width
                             (or (alist-get kind gecko-place-marks) "")
                             gecko--mark-width nil ?\s)
                            'face 'completions-annotations)
                " "
                (truncate-string-to-width (if (stringp title) title "")
                                          title-width nil ?\s t)
                "  ")
               (if ago
                   (concat (propertize " " 'display
                                       `(space :align-to (- right ,(length ago))))
                           (propertize ago 'face 'completions-annotations))
                 ""))))
     urls)))

(defun gecko--url-table (string _predicate action)
  "Complete STRING to the addresses it may mean; see `completing-read'."
  (pcase action
    ('metadata `(metadata (category . gecko-url)
                          (affixation-function . gecko--affix-urls)
                          (display-sort-function . identity)
                          (cycle-sort-function . identity)))
    ('t (gecko--complete-url string))
    ('lambda t)))

(defun gecko--try-url (string _table _predicate point)
  "Leave STRING as it is: the addresses it is in do not begin with it."
  (cons string point))

(defun gecko--all-urls (string table predicate _point)
  "Return what TABLE has for all of STRING."
  (funcall table string predicate t))

(add-to-list 'completion-styles-alist
             '(gecko-url gecko--try-url gecko--all-urls
               "The places Gecko and its pages have for what is typed."))
(add-to-list 'completion-category-defaults '(gecko-url (styles gecko-url)))

(defvar-local gecko--url-function #'ignore
  "A function that returns the address the buffer's line is of, or nil.
The commands that read an address take it.")

(defun gecko--read-url (prompt &optional default)
  "Read a URL with PROMPT, completing to the places it may mean.
In a list of places, return that of the line instead."
  (or (funcall gecko--url-function)
      (progn
        (clrhash gecko--icons)
        (completing-read prompt #'gecko--url-table nil nil nil nil default))))

(defun gecko-open (url)
  "Show URL in this page, or switch to another page that shows it."
  (interactive (list (gecko--read-url "Open: " gecko--url)))
  (if-let* ((page (gecko--page-showing url))
            ((not (eq page (current-buffer)))))
      (pop-to-buffer-same-window page)
    (gecko--event "GeckoView:LoadUri" `((uri . ,url) (flags . 0)))))

;; What is done with a place besides going to it.  With Embark these act
;; on what completion offers; see gecko-embark.el.

(defun gecko--show (url where)
  "Show the page at URL WHERE: one that shows it, or else a new one.
WHERE is what `gecko--display-action' takes."
  (if-let* ((page (gecko--page-showing url)))
      (pop-to-buffer page (gecko--display-action where))
    (gecko--new-page where nil `((uri . ,url) (flags . 0)))))

(defun gecko-browse-other-window (url)
  "Show URL in another window, in a new page unless one shows it."
  (interactive (list (gecko--read-url "Browse in another window: ")))
  (gecko--show url 'other))

(defun gecko-browse-other-frame (url)
  "Show URL in a frame of its own, in a new page unless one shows it."
  (interactive (list (gecko--read-url "Browse in another frame: ")))
  (gecko--show url 'window))

(defun gecko-browse-background (url)
  "Open URL in a new page that no window shows yet."
  (interactive (list (gecko--read-url "Browse in the background: ")))
  (gecko--new-page 'background nil `((uri . ,url) (flags . 0))))

(defcustom gecko-search-url "https://duckduckgo.com/?q=%s"
  "The address of a search of the web, with %s where the text goes.
Gecko has no search engines of its own here; this is Emacs's choice, as
`eww-search-prefix' is."
  :type 'string)

(defun gecko-search (text)
  "Search the web for TEXT, with `gecko-search-url', in a new page."
  (interactive (list (read-string "Search for: ")))
  (gecko--show (format gecko-search-url (url-hexify-string text)) 'foreground))

(defun gecko--place-title (url)
  "Return the title of the place at URL, as last offered or as a page has it."
  (or (seq-find #'stringp
                (list (cadr (and gecko--places (gethash url gecko--places)))
                      (and-let* ((page (gecko--page-showing url)))
                        (buffer-local-value 'gecko--title page))))
      url))

(defun gecko-copy-title (url)
  "Copy the title of the place at URL."
  (interactive (list (gecko--read-url "Copy the title of: " gecko--url)))
  (kill-new (gecko--place-title url))
  (message "%s" (current-kill 0)))

(defun gecko-copy-org-link (url)
  "Copy a link of Org's to URL, described by the title of the place."
  (interactive (list (gecko--read-url "Copy a link to: " gecko--url)))
  (kill-new (format "[[%s][%s]]" url (gecko--place-title url)))
  (message "%s" (current-kill 0)))

(defun gecko-bookmark (url title)
  "Bookmark URL as TITLE in Gecko; a bookmark of URL gets that title."
  (interactive
   (let ((url (gecko--read-url "Bookmark: " gecko--url)))
     (list url (read-string "Title: " (gecko--place-title url)))))
  (gecko--fetch "Emacs:Places:Bookmark" `((url . ,url) (title . ,title)))
  (message "Bookmarked %s" url))

(defun gecko-remove-bookmark (url)
  "Remove Gecko's bookmarks of URL."
  (interactive (list (gecko--read-url "Remove the bookmark of: " gecko--url)))
  (gecko--fetch "Emacs:Places:Unbookmark" `((url . ,url)))
  (message "Removed the bookmark of %s" url))

(defun gecko-forget (url)
  "Remove URL from Gecko's history."
  (interactive (list (gecko--read-url "Forget: ")))
  (gecko--fetch "Emacs:Places:Forget" `((urls . [,url])))
  (message "Forgot %s" url))

(defun gecko-forget-site (url)
  "Have Gecko forget the site of URL, as Firefox's Forget About This Site.
That is not only its pages in the history but its cookies, so that its
sign-ins end, its cache, its permissions and whatever else Gecko keeps
of it."
  (interactive
   (let ((url (gecko--read-url "Forget the site of: ")))
     (unless (yes-or-no-p (format "Forget all of the site of %s, its \
history, cookies and permissions? " url))
       (user-error "Nothing forgotten"))
     (list url)))
  (message "Forgot %s"
           (gecko--fetch "Emacs:Places:ForgetSite" `((url . ,url)))))

(defconst gecko--ignored-commands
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
(dolist (command gecko--ignored-commands)
  (evil-define-key* 'motion gecko-mode-map
    (vector 'remap command) #'ignore))

;; Browsing has no state of Evil's to return to but motion state, whose
;; map lacks these keys of normal state.
(evil-define-key* 'motion gecko-mode-map
  [escape] (lambda () (interactive) (gecko--keys "<escape>"))
  "i" #'gecko-insert
  "a" #'gecko-insert
  "I" #'gecko-insert
  "A" #'gecko-insert
  [remap evil-visual-char] #'gecko-visual
  ;; Evil's scrolling that a page has the like of.
  [remap evil-scroll-line-down] (gecko--scrolling 'line 1)
  [remap evil-scroll-line-up] (gecko--scrolling 'line -1)
  [remap evil-next-visual-line] (gecko--scrolling 'line 1)
  [remap evil-previous-visual-line] (gecko--scrolling 'line -1)
  [remap evil-scroll-column-right] (gecko--scrolling 'character 1)
  [remap evil-scroll-column-left] (gecko--scrolling 'character -1))

(evil-define-key* 'insert gecko-mode-map
  [remap evil-normal-state] #'evil-motion-state)

;; Evil's motions move the page's caret in normal state, and its selection
;; in visual state; operator state reads them for normal state, and looks
;; in motion state's map before normal state's.
(let ((motions
       `(([remap evil-forward-char] ,(gecko--moving "character" 1))
         ([remap evil-backward-char] ,(gecko--moving "character" -1))
         ([remap evil-forward-word-begin] ,(gecko--moving "wordStart" 1))
         ([remap evil-forward-WORD-begin] ,(gecko--moving "wordStart" 1))
         ([remap evil-forward-word-end] ,(gecko--moving "word" 1))
         ([remap evil-forward-WORD-end] ,(gecko--moving "word" 1))
         ([remap evil-backward-word-begin] ,(gecko--moving "word" -1))
         ([remap evil-backward-WORD-begin] ,(gecko--moving "word" -1))
         ([remap evil-next-line] ,(gecko--moving "line" 1))
         ([remap evil-previous-line] ,(gecko--moving "line" -1))
         ([remap evil-next-visual-line] ,(gecko--moving "line" 1))
         ([remap evil-previous-visual-line] ,(gecko--moving "line" -1))
         ([remap evil-end-of-line] ,(gecko--moving "lineEdge" 1))
         ([remap evil-beginning-of-line] ,(gecko--moving "lineEdge" -1))
         ([remap evil-first-non-blank] ,(gecko--moving "lineEdge" -1))
         ;; The page's lines are the ones it shows.
         ([remap evil-end-of-visual-line] ,(gecko--moving "lineEdge" 1))
         ([remap evil-last-non-blank] ,(gecko--moving "lineEdge" 1))
         ([remap evil-beginning-of-visual-line]
          ,(gecko--moving "lineEdge" -1))
         ([remap evil-first-non-blank-of-visual-line]
          ,(gecko--moving "lineEdge" -1))
         ([remap evil-forward-paragraph] ,(gecko--moving "paragraph" 1))
         ([remap evil-backward-paragraph] ,(gecko--moving "paragraph" -1))
         ([remap evil-scroll-page-down] ,(gecko--moving "page" 1))
         ([remap evil-scroll-page-up] ,(gecko--moving "page" -1))
         ([remap evil-goto-line] ,(gecko--moving "whole" 1))
         ([remap evil-goto-first-line] ,(gecko--moving "whole" -1)))))
  (dolist (state '(normal visual operator))
    (pcase-dolist (`(,key ,command) motions)
      (evil-define-key* state gecko-mode-map key command))))

(evil-define-key* 'normal gecko-mode-map
  [remap evil-force-normal-state] #'evil-motion-state
  [remap evil-yank] #'gecko-yank-motion
  [remap evil-yank-line] #'gecko-yank-line)

(evil-define-key* 'visual gecko-mode-map
  [remap evil-yank] #'gecko-yank
  [remap evil-yank-line] #'gecko-yank
  [remap exchange-point-and-mark] #'gecko-exchange
  [remap evil-visual-exchange-corners] #'gecko-exchange)

;; Evil's text objects, where the page has the like.
(evil-define-key* '(operator visual) gecko-mode-map
  [remap evil-inner-word] #'gecko-inner-word
  [remap evil-inner-WORD] #'gecko-inner-word
  [remap evil-a-word] #'gecko-a-word
  [remap evil-a-WORD] #'gecko-a-word
  [remap evil-inner-symbol] #'gecko-inner-word
  [remap evil-a-symbol] #'gecko-a-word
  [remap evil-inner-paragraph] #'gecko-paragraph
  [remap evil-a-paragraph] #'gecko-paragraph
  [remap evil-line] #'gecko-line
  [remap evil-line-or-visual-line] #'gecko-line)

;; The actions Appkit's theme gives keys to.  Its keys for Evil come with
;; appkit-evil, which the applications of Appkit load: here it is loaded
;; where there is one, for a page to have them before any of those ran.
(require 'appkit-evil nil t)
(with-eval-after-load 'appkit-bindings
  (appkit-bindings-define 'gecko-mode-map 'read-only
    'activate #'gecko-activate
    'refresh #'gecko-reload
    'next-button #'gecko-next-button
    'previous-button #'gecko-previous-button
    'copy-link #'gecko-copy-link
    'attach-clipboard #'gecko-attach-clipboard
    'history-older #'gecko-back
    'history-newer #'gecko-forward)
  (appkit-bindings-enable-evil 'gecko-mode-map))

;;;; What the page does

(defun gecko--focus (editable change user)
  "Follow the page's keyboard focus into and out of fields."
  (setq gecko--field editable)
  ;; A click in the field a script focused counts as the user's choice.
  (cond ((and editable user (not (eq change 'lost)) (not gecko--direct))
         (setq gecko--field-insert t)
         (evil-insert-state)
         (gecko--enter-field))
        ;; Focus passes through nothing on its way from one element to
        ;; another; only where it stays counts.
        ((and gecko--field-insert (not editable))
         (run-with-timer 0.1 nil #'gecko--left-field (current-buffer)))))

(defun gecko--left-field (page)
  "Return PAGE to motion state if the field insert state was for has no focus."
  (when (buffer-live-p page)
    (with-current-buffer page
      (when (and gecko--field-insert (not gecko--field))
        (setq gecko--field-insert nil)
        (gecko--leave-field-frame)
        (when (evil-insert-state-p)
          (evil-motion-state))))))

(defun gecko--screen (fullscreen locked)
  "Follow the page into and out of fullscreen and holding the pointer."
  (cond ((and fullscreen (not gecko--screen-state))
         (setq gecko--screen-state evil-state)
         (evil-insert-state))
        ((and (not fullscreen) gecko--screen-state)
         (evil-change-state gecko--screen-state)
         (setq gecko--screen-state nil)))
  (cond ((and locked (not gecko--direct))
         (condition-case nil
             (gecko-direct 'auto)
           (user-error
            (message "The page holds the pointer; bind a key to leave \
direct input to give it the keyboard"))))
        ((and (not locked) (eq gecko--direct 'auto))
         (gecko-leave-direct))))

(defun gecko--view-page (view)
  "Return the page whose session's view is VIEW, or nil."
  (seq-find (lambda (page) (eql (buffer-local-value 'gecko--view page) view))
            (hash-table-values gecko--pages)))

(defvar gecko--view-handlers
  '((focus . gecko--focus) (screen . gecko--screen))
  "What follows each kind of event of a page's view but a button press.
Functions of the event's arguments, called in the page's buffer; see
`wayland-view-listen'.")

(defun gecko-view-event (event)
  "Follow what happens in the view of a page."
  (interactive "e")
  (pcase-let ((`(xwidget-event ,kind ,view . ,arguments) event))
    (when-let* ((page (gecko--view-page view)))
      (with-current-buffer page
        (pcase kind
          ('press
           ;; A click in the field gives it back, as its focus event says.
           (gecko--leave-field-frame)
           (when-let* ((window (gecko--window)))
             (select-window window)))
          (_ (apply (alist-get kind gecko--view-handlers) arguments)))))))

(define-key special-event-map [xwidget-event] #'gecko-view-event)

(defvar gecko--mode-line '((gecko--private " Private") (gecko--direct " Direct"))
  "What the mode line of a page says after the mode's name.")

(define-derived-mode gecko-mode fundamental-mode "Gecko"
  "Major mode of the buffer whose window shows a Gecko session."
  ;; The buffer's one character becomes the view once the session is open.
  ;; Not whitespace, which Evil cleans up after insert state.
  (insert "\N{OBJECT REPLACEMENT CHARACTER}")
  (set-buffer-modified-p nil)
  (setq buffer-read-only t
        cursor-type nil
        mode-line-process '("" gecko--mode-line))
  (setq emulation-mode-map-alists
        (cons 'gecko--direct-maps
              (delq 'gecko--direct-maps emulation-mode-map-alists)))
  (when (eq gecko--view-backend 'egfx)
    (gecko-egfx--install))
  (add-hook 'kill-buffer-hook #'gecko--close nil t)
  (add-hook 'evil-insert-state-entry-hook #'gecko--forward nil t)
  (add-hook 'evil-insert-state-exit-hook #'gecko--stop-forwarding nil t)
  (dolist (hook '(evil-motion-state-entry-hook evil-normal-state-entry-hook
                  evil-visual-state-entry-hook evil-insert-state-entry-hook
                  ;; Visual state changes between characters and lines
                  ;; within itself.
                  post-command-hook))
    (add-hook hook #'gecko--select nil t))
  (add-hook 'evil-visual-state-exit-hook #'gecko--unselect nil t))

(evil-set-initial-state 'gecko-mode 'motion)

;;;; The channel

(defun gecko--request (event data function)
  "Send Gecko's runtime the GeckoView EVENT with DATA and return its callback ID.
FUNCTION gets the answer and whether it is a success."
  (unless (process-live-p gecko--connection)
    (user-error "Gecko is not running"))
  (let ((id (cl-incf gecko--last-callback)))
    (puthash id function gecko--callbacks)
    (condition-case err
        (gecko--send `((t . "event") (d . "") (e . ,event) (data . ,data) (cb . ,id)))
      (error (remhash id gecko--callbacks) (signal (car err) (cdr err))))
    id))

(defun gecko--answer (callback data)
  "Give Gecko's CALLBACK the answer DATA."
  (gecko--send `((t . "reply") (cb . ,callback) (ok . t) (data . ,data))))

(defun gecko--message-page (message)
  "Return the page MESSAGE is about, or nil."
  (gethash (or (gethash "id" message)
               (string-remove-prefix "view:" (gethash "d" message "")))
           gecko--pages))

(defconst gecko--where
  '((2 . popup) (5 . background))
  "Where a new page goes, by the nsIBrowserDOMWindow OPEN_* Gecko asks
for; elsewhere it goes in front.")

(defun gecko--receive (message)
  (let ((page (gecko--message-page message))
        (data (gethash "data" message)))
    (pcase (gethash "t" message)
      ;; What a page said on its way out is moot.
      ((guard (and (not page) (or (gethash "id" message)
                                  (string-prefix-p "view:" (gethash "d" message ""))))))
      ("opened"
       (with-current-buffer page
         (setq gecko--view (gethash "view" message)
               gecko--size nil
               gecko--active 'unknown
               gecko--focused 'unknown))
       (gecko--place))
      ("slept" (gecko--slept page))
      ("clipboard"
       ;; An image is no text to yank; it only goes to the clipboard.
       (if-let* ((png (gethash "png" message)))
           (gui-backend-set-selection
            'CLIPBOARD (cons 'image/png (base64-decode-string png)))
         (kill-new (gethash "text" message))))
      ("reply"
       (let* ((number (gethash "cb" message))
              (function (gethash number gecko--callbacks)))
         (when function
           (remhash number gecko--callbacks)
           (funcall function data (eq (gethash "ok" message) t)))))
      ("event"
       (gecko--receive-event (gethash "e" message) page data message)))))

(defvar gecko--handlers (make-hash-table :test #'equal)
  "The functions that follow each of Gecko's events, by the event's name.")

(defun gecko--on (events function)
  "Have FUNCTION follow Gecko's EVENTS, the name of one or a list of them.
It gets the event's name, its data and the whole message, in the buffer
of the event's page unless the event is of Gecko's runtime."
  (dolist (event (ensure-list events))
    (let ((functions (gethash event gecko--handlers)))
      (unless (member function functions)
        (puthash event `(,@functions ,function) gecko--handlers)))))

(defun gecko--receive-event (event page data message)
  "Follow Gecko's EVENT with DATA, of PAGE or of Gecko's runtime when nil.
MESSAGE is the whole message."
  (dolist (function (gethash event gecko--handlers))
    (if page
        (with-current-buffer page (funcall function event data message))
      (funcall function event data message))))

(gecko--on "GeckoView:PageTitleChanged"
           (lambda (_event data _message)
             (setq gecko--title (gethash "title" data))
             (gecko--rename)))
(gecko--on "GeckoView:LocationChange"
           (lambda (_event data _message)
             ;; A frame in the page goes to addresses of its own.
             (when (eq (gethash "isTopLevel" data) t)
               (setq gecko--url (gethash "uri" data))
               (gecko--rename))))
;; Gecko loads it.
(gecko--on "GeckoView:OnLoadRequest"
           (lambda (_event _data message) (gecko--reply message :false)))
(gecko--on "GeckoView:OnNewSession"
           (lambda (_event data message)
             (gecko--new-page (alist-get (gethash "where" data) gecko--where
                                         'foreground)
                              (gethash "newSessionId" data) nil (current-buffer)
                              (gethash "uri" data))
             (gecko--reply message t)))

(defun gecko--open-link (url where)
  "Open URL, a link of the page, in a new page WHERE, as the page would.
WHERE is `background' or what `gecko--display-action' takes."
  (gecko--new-page where nil `((uri . ,url) (flags . 0)
                               (referrerSessionId . ,gecko--id))
                   (current-buffer) url))

(gecko--on "Emacs:OpenLink"
           (lambda (_event data message)
             (let ((page (gecko--open-link (gethash "uri" data)
                                           (intern (gethash "where" data)))))
               ;; Gecko's front end may wait for the page's browser.
               (when (gethash "cb" message)
                 (gecko--reply message (buffer-local-value 'gecko--id page))))))
(gecko--on "GeckoView:Test:NewTab"
           (lambda (_event _data message)
             (let ((page (gecko--new-page 'foreground nil nil nil nil nil nil)))
               (gecko--reply message (buffer-local-value 'gecko--id page)))))
;; Text the mouse selected is a selection as any other, and a click that
;; drops it ends visual state.
(gecko--on "Emacs:Selection"
           (lambda (_event data _message)
             (if (eq (gethash "on" data) t)
                 (when (memq evil-state '(motion normal)) (evil-visual-state))
               (when (evil-visual-state-p) (evil-exit-visual-state)))))
;; The link the pointer is over, or that has the keyboard focus, which
;; Firefox shows at the foot of the window, shows in the echo area as
;; help does without Tooltip mode; the tooltip of what the pointer is over
;; shows as help does.
(defvar gecko--link-message nil
  "The link the echo area shows, and the message it covers.")

(defun gecko--show-link (url)
  "Show URL in the echo area as help, or take it away if nil.
The message it covers comes back, unless another has come since."
  (let ((message-log-max nil)
        (ours (and gecko--link-message
                   (equal (current-message) (car gecko--link-message)))))
    (if (and url (not (window-minibuffer-p)) (not cursor-in-echo-area))
        (progn (setq gecko--link-message
                     (cons url (if ours
                                   (cdr gecko--link-message)
                                 (current-message))))
               (message "%s" url))
      (when ours
        (message (and (cdr gecko--link-message) "%s")
                 (cdr gecko--link-message)))
      (setq gecko--link-message nil))))

(gecko--on "Emacs:OverLink"
           (lambda (_event data _message)
             (let ((url (gethash "url" data)))
               (gecko--show-link (unless (string-empty-p url) url)))))
(gecko--on "Emacs:Tooltip"
           (lambda (_event data _message)
             (when show-help-function
               (funcall show-help-function (gethash "text" data)))))
(gecko--on "GeckoView:DOMWindowClose"
           (lambda (&rest _) (kill-buffer)))
;; A page comes to the front when its notification is clicked; what else
;; may is Gecko's to decide (dom.disable_window_flip).
(gecko--on "GeckoView:FocusRequest"
           (lambda (&rest _)
             (run-at-time 0 nil #'gecko--front (current-buffer))))
;; A new page has no field the user chose.
(gecko--on "GeckoView:PageStart"
           (lambda (&rest _)
             (setq gecko--field-insert nil)
             (when (and (evil-insert-state-p) (not gecko--screen-state))
               (evil-motion-state))))

(defun gecko--front (page)
  "Show PAGE and select its window."
  (when (buffer-live-p page)
    (if-let* ((window (get-buffer-window page t)))
        (progn (select-frame-set-input-focus (window-frame window))
               (select-window window))
      (pop-to-buffer-same-window page))))

(defvar-local gecko--name-function
  (lambda ()
    (format "*gecko: %s*" (if (member gecko--title '(nil "")) gecko--url
                            gecko--title)))
  "Returns the name of the page's buffer: after its title, or its address
until it has one.")

(defun gecko--rename ()
  (rename-buffer (funcall gecko--name-function) t))

(defun gecko--filter (process chunk)
  (let ((lines (split-string (concat (process-get process 'pending) chunk)
                             "\n")))
    (process-put process 'pending (car (last lines)))
    (dolist (line (butlast lines))
      (gecko--receive (json-parse-string line)))))

(defun gecko--display-action (where)
  "Return the action for `display-buffer' that shows a page WHERE.
WHERE is `foreground', `other' for another window, `popup' or `window',
which to a page is a window of its own and so a frame here."
  (pcase where
    ('foreground '((display-buffer-same-window) (category . gecko)))
    ('other '(nil (inhibit-same-window . t) (category . gecko)))
    ('popup '(nil (category . gecko-popup)))
    ('window '((display-buffer-pop-up-frame) (category . gecko)))))

(defvar gecko--announce-background-pages t
  "Whether to announce each new background page in the echo area.")

(cl-defun gecko--new-page (where &optional id load opener url settings
                                 (private gecko--private))
  "Make a page for the session ID, a new one by default, and show it WHERE.
WHERE is `background' or what `gecko--display-action' takes; OPENER is the
page it comes from, whose window it shows in when in front.  A page in
the background is only told of, by URL, the address it opens.  Once its
session is open, the page loads LOAD, GeckoView:LoadUri's data.
SETTINGS are those of its session besides `gecko-settings'.  PRIVATE
defaults to the current page's browsing mode.  Return the page."
  (let ((page (generate-new-buffer "*gecko*")))
    (with-current-buffer page
      (gecko-mode)
      (setq gecko--id (or id (format "s%d" (cl-incf gecko--last-page)))
            gecko--load load
            gecko--private private
            gecko--session-settings settings))
    (puthash (buffer-local-value 'gecko--id page) page gecko--pages)
    (if (eq where 'background)
        (when gecko--announce-background-pages
          (if private
              (message "Opened a private page in the background")
            (message "Opened %s in the background" (or url (alist-get 'uri load)))))
      (when-let* ((window (and (buffer-live-p opener)
                               (with-current-buffer opener (gecko--window)))))
        (gecko--leave-field-frame)
        (select-window window))
      (pop-to-buffer page (gecko--display-action where)))
    (when (process-live-p gecko--connection)
      (gecko--open-session page))
    page))

(defun gecko--open-session (page)
  "Open the session of PAGE, as large as its window or the selected one."
  (with-current-buffer page
    (pcase-let ((`(,width . ,height)
                 (or (gecko--window-size)
                     (cons (window-body-width nil t) (window-body-height nil t)))))
      (gecko--send `((t . "open") (id . ,gecko--id)
                     (private . ,(gecko--bool gecko--private))
                     (width . ,width) (height . ,height)
                     (initData
                      . ((settings
                          . (,@gecko-settings
                             ,@gecko--session-settings))
                         (modules . ,gecko-modules))))))
    (when gecko--load
      (gecko--event "GeckoView:LoadUri" gecko--load)
      (setq gecko--load nil))))

(defun gecko--close ()
  "Close the page's session; Gecko stops with the last page."
  (gecko--view-forget)
  (remhash gecko--id gecko--pages)
  (when (and (process-live-p gecko--connection) (not gecko--asleep))
    (gecko--send `((t . "close") (id . ,gecko--id))))
  (gecko--rest))

(defvar gecko--busy-functions nil
  "Functions of which one returns non-nil if Gecko is to stay without pages.")

(defun gecko--rest ()
  "Stop Gecko if it has no pages and nothing else to do."
  (when (and gecko--processes (hash-table-empty-p gecko--pages)
             (not (run-hook-with-args-until-success 'gecko--busy-functions)))
    (gecko--quit)))

(defun gecko--start (binary profile)
  "Start the Gecko BINARY with the browser profile in PROFILE, or a throwaway one."
  (let* ((program (or (executable-find binary)
                      (user-error "No Gecko at %s" binary)))
         (directory (make-temp-file "gecko-" t))
         (control (expand-file-name "host.sock" directory))
         (frames (expand-file-name "frames.sock" directory))
         (profile (or profile (expand-file-name "profile" directory))))
    (make-directory profile t)
    (setq gecko--sockets directory)
    (condition-case err
        (gecko--view-listen frames)
      (error
       (gecko--quit)
       (signal (car err) (cdr err))))
    (push (make-network-process
           :name "gecko-channel" :family 'local :service control :server t
           :coding 'utf-8 :noquery t :filter #'gecko--filter
           :log (lambda (_server connection _message)
                  (setq gecko--connection connection)
                  (run-hooks 'gecko--connect-hook)
                  ;; The pages made before Gecko came.
                  (mapc #'gecko--open-session
                        (hash-table-values gecko--pages))))
          gecko--processes)
    (let ((process-environment
           `(,(concat "EMACS_GECKO_SOCKET=" control)
             ,(concat "EMACS_GECKO_FRAMES=" frames)
             "MOZ_HEADLESS=1" ,@process-environment)))
      (push (make-process :name "gecko" :buffer "*gecko-output*" :noquery t
                          :command (list program
                                         "--profile" (expand-file-name profile)
                                         "--no-remote")
                          :sentinel #'gecko--exited)
            gecko--processes))
    (add-hook 'window-state-change-functions #'gecko--place)
    ;; Lest the sockets and a throwaway profile stay.
    (add-hook 'kill-emacs-hook #'gecko--quit)))

(defun gecko-demo (binary url &optional profile)
  "Start the Gecko BINARY and show URL in the selected window.
Gecko keeps its browser profile in PROFILE, by default a throwaway one."
  (gecko--start binary profile)
  (gecko--new-page 'foreground nil `((uri . ,url) (flags . 0))))

(defun gecko--exited (process _event)
  "Close the pages of the Gecko PROCESS, which ended."
  (unless (process-live-p process)
    (message "Gecko exited: %s" (process-status process))
    (mapc #'kill-buffer (hash-table-values gecko--pages))
    (gecko--quit)))

(defvar gecko--quit-hook nil "Run as Gecko stops.")
(defvar gecko--connect-hook nil "Run once Gecko takes messages.")

(defun gecko--quit ()
  "Stop Gecko and forget its pages."
  (remove-hook 'window-state-change-functions #'gecko--place)
  (remove-hook 'kill-emacs-hook #'gecko--quit)
  (dolist (process (cons gecko--connection gecko--processes))
    (when (process-live-p process)
      (set-process-sentinel process #'ignore)
      (delete-process process)))
  (when (eq gecko--view-backend 'egfx)
    (gecko-egfx--stop))
  (setq gecko--view-backend nil)
  (run-hooks 'gecko--quit-hook)
  (clrhash gecko--callbacks)
  (when gecko--sockets
    (delete-directory gecko--sockets t))
  (setq gecko--connection nil gecko--processes nil
        gecko--sockets nil))

;;;###autoload
(defun gecko-browse (url &rest _)
  "Show URL in a new page in front, starting Gecko for it first if need be.
Typed, a URL that a page shows already switches to it.  It takes the
arguments of `browse-url-browser-function'."
  (interactive (list (gecko--read-url "Browse: " (thing-at-point 'url))))
  (if-let* (((called-interactively-p 'any))
            (page (gecko--page-showing url)))
      (pop-to-buffer-same-window page)
    (unless gecko--processes
      (gecko--start gecko-program gecko-profile-directory))
    (gecko--new-page 'foreground nil `((uri . ,url) (flags . 0)))))

(provide 'gecko)

(require 'gecko-field)
(require 'gecko-prompts)
(require 'gecko-permissions)
(require 'gecko-logins)
(require 'gecko-account)
(require 'gecko-share)
(require 'gecko-webauthn)
(require 'gecko-extensions)
(require 'gecko-video)
(require 'gecko-sleep)
(require 'gecko-downloads)
(require 'gecko-zoom)
(require 'gecko-devtools)
(require 'gecko-responsive)
(require 'gecko-menu)
(with-eval-after-load 'embark
  (require 'gecko-embark))
;; One App owns the account even when no history Surface is open.
(when (require 'appkit-app nil t)
  (require 'gecko-app))
(when (require 'appkit-directory nil t)
  (require 'gecko-history))

;;; gecko.el ends here
