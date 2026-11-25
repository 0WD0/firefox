;;; gecko-field.el --- The page's field as a buffer  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; The text field that has the page's focus, unless it is a password
;; field, has a copy in the buffer *gecko field*, which Gecko keeps in step
;; with the field both ways.  There it is Emacs's text: Evil, input
;; methods and every editing command work on it, and the field follows.
;; A child frame shows the buffer in the field's place, inside the page,
;; where Gecko draws the frame's picture instead of the field's text (for
;; inputs and text areas); typing in the field types there, and the
;; pointer over the field is the frame's.  Return, with any modifiers,
;; and the keys in `gecko-field-page-keys' still go to the page in insert
;; state, for it to act on.  `gecko-leave-field' takes the focus off the
;; field, and `gecko-edit-field' shows the buffer in a window instead.

;;; Code:

(require 'delsel)
(require 'gecko)

(declare-function appkit-bindings-define "appkit-bindings" (keymap-symbol context &rest actions))
(declare-function appkit-bindings-enable-evil "appkit-bindings" (keymap-symbol))

(defcustom gecko-field-page-keys '("TAB" "<backtab>")
  "Keys besides Return that go to the page in insert state in the copy
of its field.  The page acts on them: Tab moves on to the next field.
What they do to the text comes back to the copy.  In a field of one line
the up and down arrows go too.  Set this before loading this file."
  :type '(repeat key)
  :group 'gecko)

(defvar gecko--field-buffer nil "The buffer with the copy of the field.")
(defvar gecko--field-frame nil
  "The child frame that shows the copy of the field in the field's place.")

(defcustom gecko-field-in-page t
  "Whether the copy of the page's field shows in the field's place.
When nil, the page draws the field, and typing there goes to the page
key by key."
  :type 'boolean
  :group 'gecko
  :set (lambda (symbol value)
         (set-default-toplevel-value symbol value)
         (when (bound-and-true-p gecko--box)
           (gecko--show-field-frame))))

(defvar-local gecko--generation nil
  "The generation of the field the buffer is a copy of; nil if it has gone.")
(defvar-local gecko--serial 0
  "The serial number of Emacs's last edit or selection in the field.")
(defvar-local gecko--multiline nil "Whether the field has lines.")
(defvar-local gecko--field-look nil
  "The cookie of the remapping that gives the field's frame the field's look.")
(defvar-local gecko--told nil
  "The field's selection as (ANCHOR . FOCUS), as the page has it lately.")
(defvar gecko--applying nil "Non-nil while the copy takes the page's changes.")

(defun gecko--field-buffer ()
  (unless (buffer-live-p gecko--field-buffer)
    (with-current-buffer (setq gecko--field-buffer
                               (get-buffer-create "*gecko field*"))
      (gecko-field-mode)
      ;; It is the page's field, not a document, whatever the hooks of
      ;; text modes turn on.
      (display-line-numbers-mode -1)))
  gecko--field-buffer)

(defun gecko--field-selection ()
  "Return the buffer's selection as (ANCHOR . FOCUS), counted from 0."
  (cond ((evil-visual-state-p)
         (let ((beginning (1- evil-visual-beginning))
               (end (1- evil-visual-end)))
           (if (< (point) (mark)) (cons end beginning) (cons beginning end))))
        ((region-active-p) (cons (1- (mark)) (1- (point))))
        (t (cons (1- (point)) (1- (point))))))

(defun gecko--field-changed (beginning end old-length)
  "Make the page's field what the buffer became."
  (when (and gecko--generation (not gecko--applying))
    (wayland-view-field-edit gecko--view gecko--generation
                             (cl-incf gecko--serial)
                             (1- beginning) (+ beginning old-length -1)
                             (buffer-substring-no-properties beginning end))
    ;; The page's caret goes after the new text.
    (setq gecko--told (cons (1- end) (1- end)))))

(defun gecko--field-moved ()
  "Give the page's field the buffer's selection after a command."
  (when gecko--generation
    (let ((selection (gecko--field-selection)))
      (unless (equal selection gecko--told)
        (setq gecko--told selection)
        (wayland-view-field-select gecko--view gecko--generation
                                   (cl-incf gecko--serial)
                                   (car selection) (cdr selection))))))

(defun gecko--field-select (anchor focus)
  "Take the page's selection from ANCHOR to FOCUS, counted from 0."
  (setq gecko--told (cons anchor focus))
  (goto-char (1+ focus))
  (dolist (window (get-buffer-window-list nil nil t))
    (set-window-point window (point)))
  ;; Typing replaces what the page selected, such as a completion it
  ;; offers.
  (if (and (/= anchor focus) (evil-insert-state-p))
      (set-mark (1+ anchor))
    (deactivate-mark)))

(defun gecko--field (generation serial start end text anchor focus flags)
  "Follow the page's field into its copy; see `wayland-view-listen'."
  (let ((page (current-buffer))
        (inhibit-read-only t)
        (gecko--applying t))
    (with-current-buffer (gecko--field-buffer)
      (cond
       ((memq 'gone flags)
        (when (eql generation gecko--generation)
          (setq gecko--generation nil
                buffer-read-only t)
          (gecko--hide-field-frame)))
       ((memq 'new flags)
        (setq gecko--page page
              gecko--id (buffer-local-value 'gecko--id page)
              gecko--view (buffer-local-value 'gecko--view page)
              gecko--generation generation
              gecko--serial 0
              gecko--multiline (and (memq 'multiline flags) t)
              buffer-read-only nil
              truncate-lines (not gecko--multiline)
              word-wrap gecko--multiline)
        (erase-buffer)
        (insert text)
        (buffer-disable-undo)
        (buffer-enable-undo)
        (gecko--field-select anchor focus))
       ((not (eql generation gecko--generation)))
       ;; This leaves out edits on their way to the page; ask for what the
       ;; page made of them.
       ((/= serial gecko--serial)
        (wayland-view-field-resync gecko--view generation
                                   gecko--serial))
       (t
        (if (memq 'whole flags)
            (replace-region-contents (point-min) (point-max) text)
          (replace-region-contents (1+ start) (1+ end) text))
        (gecko--field-select anchor focus))))))

(declare-function gecko--zoom-factor "gecko-zoom" (page))

(defvar gecko--box nil
  "Where the field is and its colors, as
(GENERATION X Y WIDTH HEIGHT COLOR BACKGROUND CARET).")

(defun gecko--field-box (&rest box)
  "Follow the field to where BOX says it is; see `wayland-view-listen'."
  (setq gecko--box box)
  (gecko--show-field-frame)
  (gecko--enter-field))

(setf (alist-get 'field gecko--view-handlers) #'gecko--field
      (alist-get 'field-box gecko--view-handlers) #'gecko--field-box)

(defun gecko--field-page ()
  "Return the page whose field has a copy, or nil."
  (and (buffer-live-p gecko--field-buffer)
       (buffer-local-value 'gecko--page gecko--field-buffer)))

(defun gecko--show-field-frame ()
  "Put the frame of the field's copy in the field's place, as large as it."
  (pcase-let* ((`(,generation ,_x ,_y ,width ,height . ,look) gecko--box)
               (page (gecko--field-page))
               (window (and page (with-current-buffer page (gecko--window)))))
    (if (not (and gecko-field-in-page window
                  (eql generation (buffer-local-value 'gecko--generation
                                                      (gecko--field-buffer)))
                  (> width 0) (> height 0)))
        (gecko--hide-field-frame)
      ;; As small as the field, even if that is less than a few lines.
      (let ((frame-resize-pixelwise t)
            (window-min-height 1)
            (parent (window-frame window)))
        (unless (frame-live-p gecko--field-frame)
          (setq gecko--field-frame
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
          (let ((window (frame-root-window gecko--field-frame)))
            (set-window-buffer window gecko--field-buffer)
            (set-window-dedicated-p window t)
            (set-window-parameter window 'gecko-field t)
            (set-window-parameter window 'mode-line-format 'none)
            (set-window-parameter window 'header-line-format 'none))
          ;; Emacs made it for a window with a mode line, two lines high,
          ;; and its growing to that undoes the size asked for below.
          (run-at-time 0 nil #'gecko--show-field-frame))
        ;; The keyboard reaches it through the frame that has the session.
        (unless (eq (frame-parent gecko--field-frame) parent)
          (set-frame-parameter gecko--field-frame 'parent-frame parent))
        ;; It has the field's colors, as the page would draw it, and text
        ;; as much larger than that of the frame of the page as the page
        ;; is.  They are the buffer's in the frame's window, not the
        ;; frame's: code that measures text in the selected frame, such
        ;; as telega's, would measure it at the page's zoom.
        (pcase-let* ((`(,color ,background ,caret) look)
                     (spec `(:foreground ,color :background ,background
                             :height ,(round (* (face-attribute 'default
                                                                :height parent)
                                                (gecko--zoom-factor page))))))
          (with-current-buffer (gecko--field-buffer)
            (unless (equal (car (last gecko--field-look)) spec)
              (when gecko--field-look
                (face-remap-remove-relative gecko--field-look))
              (setq gecko--field-look
                    (face-remap-add-relative
                     'default `(:filtered (:window gecko-field t) ,spec)))))
          (unless (equal (frame-parameter gecko--field-frame 'cursor-color)
                         caret)
            (set-frame-parameter gecko--field-frame 'cursor-color caret)))
        (set-frame-size gecko--field-frame width height t)
        (unless (eql (frame-parameter gecko--field-frame 'gecko-field)
                     generation)
          (set-frame-parameter gecko--field-frame 'gecko-field
                               generation)
          (wayland-view-field-frame gecko--field-frame
                                    (buffer-local-value 'gecko--view page)
                                    generation))
        (make-frame-visible gecko--field-frame)))))

(defun gecko--enter-field ()
  "Give the keyboard to the frame of the field's copy, if the user is
typing in the field and the frame shows."
  (when gecko--field-insert
    (gecko--show-field-frame))
  (when (and gecko--field-insert
             (frame-live-p gecko--field-frame)
             (frame-visible-p gecko--field-frame)
             (not (eq (selected-frame) gecko--field-frame)))
    ;; The buffer may have changed while another window had it.
    (set-window-point (frame-root-window gecko--field-frame)
                      (with-current-buffer gecko--field-buffer (point)))
    (x-focus-frame gecko--field-frame t)
    (select-frame gecko--field-frame)
    (with-current-buffer gecko--field-buffer
      (evil-insert-state))))

(defun gecko--field-selected (frame)
  "Type in the field once its frame has the keyboard, as after a click there."
  (when (and (eq frame gecko--field-frame)
             (eq (selected-frame) frame)
             (not (eq (old-selected-frame) frame)))
    (with-current-buffer (gecko--field-page)
      (setq gecko--field-insert t))
    (with-current-buffer gecko--field-buffer
      (unless (evil-insert-state-p)
        (evil-insert-state)))))

(add-hook 'window-selection-change-functions #'gecko--field-selected)

(defun gecko--leave-field-frame ()
  "Give the keyboard back to the page's window."
  (when (and (frame-live-p gecko--field-frame)
             (eq (selected-frame) gecko--field-frame))
    (let ((parent (frame-parent gecko--field-frame)))
      (x-focus-frame parent t)
      (select-frame parent)
      (when-let* ((page (gecko--field-page))
                  (window (with-current-buffer page (gecko--window))))
        (select-window window)))))

(defun gecko--hide-field-frame ()
  (when (frame-live-p gecko--field-frame)
    (gecko--leave-field-frame)
    (make-frame-invisible gecko--field-frame t)))

(defun gecko--field-forget ()
  "Leave the copy of the field of the page that closes."
  (when (eq (gecko--field-page) (current-buffer))
    (gecko--hide-field-frame)
    (with-current-buffer gecko--field-buffer
      (setq gecko--generation nil gecko--page nil buffer-read-only t))))

(add-hook 'gecko-mode-hook
          (lambda () (add-hook 'kill-buffer-hook #'gecko--field-forget nil t)))

(add-hook 'gecko--quit-hook
          (lambda ()
            (when (frame-live-p gecko--field-frame)
              (delete-frame gecko--field-frame t))
            (setq gecko--field-frame nil gecko--box nil)))

(defun gecko-leave-field ()
  "Take the page's focus off its field, to browse again."
  (interactive)
  (gecko--page "blur"))

(defun gecko-edit-field ()
  "Edit the field that has the page's focus in its copy.
The copy goes on in the Evil state the page's buffer was in."
  (interactive)
  (let ((state (buffer-local-value 'evil-state (gecko--field-page))))
    ;; The copy is text to edit, where browsing has no like.
    (when (eq state 'motion)
      (setq state 'normal))
    (unless (buffer-local-value 'gecko--generation
                                (gecko--field-buffer))
      (user-error "No field in the page has the focus"))
    (pop-to-buffer gecko--field-buffer)
    (evil-change-state state)))

(defvar-keymap gecko-field-mode-map
  :doc "Keymap of the copy of the page's field.")

;; Escape in normal state closes what the page shows, as in its buffer.
(evil-define-key* 'normal gecko-field-mode-map
  [remap evil-force-normal-state]
  (lambda () (interactive) (gecko--keys "<escape>")))

(dolist (key gecko-field-page-keys)
  (evil-define-key* 'insert gecko-field-mode-map
    (key-parse key) #'gecko-key))

;; Return, whatever the modifiers, does what the page says: no standard
;; does, and pages differ.  Text areas break the line, chat pages send on
;; Return and break it on S-RET, others submit on C-RET.  Emacs's own
;; commands that insert a newline put it in the copy as it is.
(dolist (modifiers gecko--function-key-modifiers)
  (evil-define-key* 'insert gecko-field-mode-map
    (vector (event-convert-list `(,@modifiers return))) #'gecko-key))

(let ((one-line `(menu-item "" gecko-key
                            :filter ,(lambda (command)
                                       (unless gecko--multiline command)))))
  (evil-define-key* 'insert gecko-field-mode-map
    [up] one-line [down] one-line))

(define-derived-mode gecko-field-mode text-mode "Gecko field"
  "Major mode of the copy of the text field that has the page's focus."
  (setq buffer-read-only t)
  (add-hook 'after-change-functions #'gecko--field-changed nil t)
  (add-hook 'post-command-hook #'gecko--field-moved nil t)
  ;; Typing replaces the selection, as in the page.
  (setq-local delete-selection-mode t)
  (add-hook 'pre-command-hook #'delete-selection-pre-hook nil t))

(with-eval-after-load 'appkit-bindings
  (appkit-bindings-define 'gecko-field-mode-map 'input
                          'attach-clipboard #'gecko-attach-clipboard)
  (appkit-bindings-enable-evil 'gecko-field-mode-map))

(provide 'gecko-field)
;;; gecko-field.el ends here
