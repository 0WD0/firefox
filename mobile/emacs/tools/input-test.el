;;; input-test.el --- drive input-test.html through gecko.el  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test input'.  It moves and clicks the
;; compositor's pointer and types on its virtual keyboard, and feeds Emacs
;; the events a keyboard would produce.
;;
;; The virtual keyboard brings a keymap of its own, which stays Emacs's
;; once it typed; the steps that use it come last.

;;; Code:

(require 'gecko-test)

(defvar input-test--ran nil "Emacs commands the test's keys ran, latest first.")
(defvar input-test--ups 0 "The page's count of key releases at some step.")
(defvar input-test--line 1 "How far the page scrolls for a line.")
(defvar input-test--downs 0 "The page's count of button presses at some step.")

(global-set-key (kbd "C-c t") (lambda () (interactive) (push 'c-c-t input-test--ran)))
;; The page draws its field, and gets its keys, until the steps that show
;; the field's copy in its place.
(setopt gecko-field-in-page nil)
;; The user's choice of key, for the test.
(define-key gecko-direct-map (kbd "C-M-q") #'gecko-leave-direct)
;; As in configurations that number the lines of text.
(add-hook 'text-mode-hook #'display-line-numbers-mode)
;; Labels a, b, c, d for the button, the lock, the field and the link.
(setq gecko-hint-chars "abcdefgh")

(defun input-test--caret ()
  "Return whether the page shows its caret."
  (with-current-buffer (gecko-test-buffer) (gecko--query "caret")))

(defun input-test--state ()
  (gecko-test-local 'evil-state))

(defun input-test--field ()
  "Return the copy of the page's field, or nil if it has no field."
  (with-current-buffer (gecko--field-buffer)
    (and gecko--generation (buffer-string))))

(defun input-test--frame ()
  "Return the text size of the frame in the field's place, if it shows."
  (and (frame-live-p gecko--field-frame)
       (frame-visible-p gecko--field-frame)
       (cons (frame-text-width gecko--field-frame)
             (frame-text-height gecko--field-frame))))

(defun input-test--look (attribute)
  "Return ATTRIBUTE of the field's look in the frame in the field's place."
  (plist-get (car (last (buffer-local-value 'gecko--field-look
                                            (gecko--field-buffer))))
             attribute))

(defmacro input-test--in-field (&rest body)
  "Edit the copy of the page's field with BODY, as a command would."
  `(with-current-buffer (gecko--field-buffer)
     ,@body
     (gecko--field-moved)))

(defconst input-test-steps
  '(;; A script of the page's puts the focus in its field.
    (nil
     (((gecko-test-page "focus") . "field")))
    ((progn (split-window-below)
            (select-window (next-window))
            (switch-to-buffer "*scratch*"))
     (((eq (window-buffer) (gecko-test-buffer)) . nil)
      ;; The page's script put the focus in its field; that is no reason
      ;; to type there.
      ((gecko-test-page "focus") . "field")
      ((input-test--state) . motion)))
    ;; A press in the view selects its window, and a click in the field
    ;; the script focused is the user's choice of it.
    ((gecko-test-click 100 95)
     (((eq (window-buffer) (gecko-test-buffer)) . t)
      ((input-test--state) . insert)))
    ((gecko-test-feed 'escape)
     (((input-test--state) . motion)))
    ;; The click is the page's; leaving the field changes nothing.
    ((gecko-test-click 100 40)
     (((gecko-test-page "clicks") . 1)
      ((gecko-test-page "over") . "button")
      ((input-test--state) . motion)))
    ((progn (gecko-test-wlrctl 'pointer 'click)
            (gecko-test-wlrctl 'pointer 'click))
     (((gecko-test-page "clicks") . 3) ((gecko-test-page "doubles") . 1)))
    ;; The user's click in the field enters insert state.
    ((gecko-test-click 100 95)
     (((gecko-test-page "focus") . "field")
      ((input-test--state) . insert)))
    ((gecko-test-feed ?h ?i ?A ?!)
     (((gecko-test-page "text") . "hiA!")))
    ;; The page sees every key, and may keep one to itself.
    ((gecko-test-feed ?j)
     (((gecko-test-page "taken") . "j") ((gecko-test-page "text") . "hiA!")))
    ;; A prefix that stays with Emacs.
    ((gecko-test-feed ?\C-c ?t)
     ((input-test--ran . (c-c-t)) ((gecko-test-page "text") . "hiA!")))
    ((gecko-test-feed 'backspace)
     (((gecko-test-page "text") . "hiA")))
    ;; Evil's C-a means nothing to a field; the page's Control-A selects.
    ((gecko-test-feed ?\C-a ?x)
     (((gecko-test-page "text") . "x")))
    ;; Evil's C-w deletes a word of the field.
    ((gecko-test-feed ?\s ?y ?z ?\C-w)
     (((gecko-test-page "text") . "x ")))
    ((gecko-test-feed ?中)
     (((gecko-test-page "text") . "x 中")))
    ((gecko-test-feed 'escape)
     (((input-test--state) . motion) ((gecko-test-page "escapes") . 0)))
    ;; In motion state Evil's motions scroll the page, which gets no keys.
    ((gecko-test-feed ?j)
     (((> (setq input-test--line (gecko-test-page "scroll")) 0) . t)
      ((gecko-test-page "taken") . "j")))
    ((gecko-test-feed ?j ?j)
     (((/ (gecko-test-page "scroll") input-test--line) . 3)))
    ((gecko-test-feed 'escape)
     (((gecko-test-page "escapes") . 1)))
    ((gecko-test-feed ?G)
     (((> (gecko-test-page "scroll") 1000) . t)))
    ((gecko-test-feed ?g ?g)
     (((gecko-test-page "scroll") . 0)))
    ;; Evil's other scrolling by lines does the same, and its commands for
    ;; text do nothing.
    ((gecko-test-feed ?\C-e)
     (((= (gecko-test-page "scroll") input-test--line) . t)))
    ((gecko-test-feed ?\C-y ?w ?x ?$ ?d ?d ?z ?t ?p)
     (((gecko-test-page "scroll") . 0) ((gecko-test-page "taken") . "j")
      ((input-test--state) . motion)
      ((with-current-buffer (gecko-test-buffer) (buffer-size)) . 1)))
    ((progn (gecko-test-move 300 200)
            (gecko-test-wlrctl 'pointer 'scroll 100 0))
     (((gecko-test-page "scroll") . 100)))
    ((gecko-test-wlrctl 'pointer 'scroll -100 0)
     (((gecko-test-page "scroll") . 0)))
    ;; Off the view, onto the mode line below it.
    ((gecko-test-move 100 (window-body-height
                            (get-buffer-window (gecko-test-buffer)) t))
     (((gecko-test-page "over") . "out")))
    ((gecko-test-move 40 140)
     (((gecko-test-page "over") . "link")))
    ;; Evil's search finds text in the page and selects it.
    ((gecko-test-feed ?/ ?b ?e ?t ?a 'return)
     (((gecko-test-page "selection") . "beta")
      ((gecko-test-local 'gecko--search) . ("beta" . nil))))
    ;; The next search starts after it; N goes back, around the start to
    ;; "tau" far below, and n around the end to the top again.
    ((gecko-test-feed ?/ ?t ?a 'return)
     (((gecko-test-page "selection") . "ta") ((gecko-test-page "scroll") . 0)))
    ((gecko-test-feed ?N ?N)
     (((> (gecko-test-page "scroll") 1000) . t)))
    ((gecko-test-feed ?n)
     (((< (gecko-test-page "scroll") 1000) . t)))
    ((gecko-test-feed ?/ ?b ?e ?t ?a 'return ?g ?g)
     (((gecko-test-page "selection") . "beta") ((gecko-test-page "scroll") . 0)))
    ;; Visual state extends the page's selection, and yanking copies it.
    ((gecko-test-feed ?v ?e)
     (((input-test--state) . visual)
      ((gecko-test-page "selection") . "beta gamma")))
    ((gecko-test-feed ?y)
     (((current-kill 0) . "beta gamma") ((input-test--state) . motion)))
    ;; What the mouse selects, a word with a double click, is visual state
    ;; too, and a click that drops the selection ends it.
    ((progn (gecko-test-click 35 170) (gecko-test-wlrctl 'pointer 'click))
     (((input-test--state) . visual) ((gecko-test-page "selection") . "alpha")))
    ((gecko-test-feed ?y)
     (((current-kill 0) . "alpha") ((input-test--state) . motion)
      ((gecko-test-page "selection") . "")))
    ((progn (gecko-test-click 35 170) (gecko-test-wlrctl 'pointer 'click))
     (((input-test--state) . visual)))
    ((gecko-test-click 400 300)
     (((input-test--state) . motion) ((gecko-test-page "selection") . "")))
    ;; With nothing selected, v enters normal state, which has a caret
    ;; where the user clicked: the character it is on, selected.  Evil's
    ;; motions move it, and yanking takes a motion or a text object.
    ((progn (gecko-test-click 35 170) (gecko-test-feed ?v))
     (((input-test--state) . normal)
      ((length (gecko-test-page "selection")) . 1)))
    ;; The caret stays when the focus in the page moves.
    ((gecko-test-click 100 40)
     (((gecko-test-page "focus") . "button")))
    ((gecko-test-click 35 170)
     (((gecko-test-page "focus") . "")
      ((length (gecko-test-page "selection")) . 1)))
    ((gecko-test-feed ?0 ?w ?y ?w)
     (((current-kill 0) . "beta ") ((input-test--state) . normal)
      ((gecko-test-page "selection") . "b")))
    ((gecko-test-feed ?y ?i ?w)
     (((current-kill 0) . "beta")))
    ;; Y copies the line, and what the page's text has no like of does
    ;; nothing, to the buffer as to the page.
    ((progn (kill-new "") (gecko-test-feed ?Y))
     (((current-kill 0) . "alpha beta gamma delta")
      ((gecko-test-page "selection") . "a")))
    ((gecko-test-feed ?w ?x ?d ?d ?f ?g ?p ?u ?g ?$ ?g ?0 ?w)
     (((gecko-test-page "selection") . "b")
      ((with-current-buffer (gecko-test-buffer) (buffer-size)) . 1)
      ((input-test--state) . normal)))
    ((gecko-test-feed ?$ ?y ?b)
     (((current-kill 0) . "delt")))
    ((gecko-test-feed ?y ?y)
     (((current-kill 0) . "alpha beta gamma delta")))
    ;; Paragraphs are the page's blocks of text.
    ((gecko-test-feed ?} ?y ?i ?w)
     (((current-kill 0) . "epsilon")))
    ((gecko-test-feed ?y ?a ?p)
     (((current-kill 0) . "epsilon zeta")))
    ((gecko-test-feed ?{ ?y ?i ?w)
     (((current-kill 0) . "alpha")))
    ;; From the end of a block it goes on to the next, as it comes back.
    ((gecko-test-feed ?$ ?l)
     (((gecko-test-page "selection") . "e")))
    ((gecko-test-feed ?h)
     (((gecko-test-page "selection") . "a")))
    ((gecko-test-feed ?0)
     (((gecko-test-page "selection") . "a")))
    ;; Visual state from there, the other end, and whole lines.
    ((gecko-test-feed ?0 ?w ?v ?e)
     (((input-test--state) . visual) ((gecko-test-page "selection") . "beta")
      ((input-test--caret) . t)))
    ((gecko-test-feed ?o ?b)
     (((gecko-test-page "selection") . "alpha beta")))
    ((gecko-test-feed ?V)
     (((gecko-test-page "selection") . "alpha beta gamma delta")))
    ((gecko-test-feed ?v)
     (((gecko-test-page "selection") . "alpha beta")))
    ;; Escape leaves the selection for the caret, and the caret to browse.
    ((gecko-test-feed 'escape)
     (((input-test--state) . normal) ((gecko-test-page "selection") . "a")))
    ;; A caret that scrolled out of the view goes on from the text there.
    ((with-current-buffer (gecko-test-buffer)
       (gecko--page "scroll" '((unit . "whole") (forward . t) (count . 1))))
     (((> (gecko-test-page "scroll") 1000) . t)))
    ((gecko-test-feed ?w ?y ?i ?w)
     (((current-kill 0) . "psi") ((> (gecko-test-page "scroll") 1000) . t)))
    ;; The caret is on characters that show: it skips the space a line
    ;; wraps at, going either way.
    ((gecko-test-feed ?G)
     (((gecko-test-page "selection") . "d")))
    ((gecko-test-feed ?h ?h)
     (((gecko-test-page "selection") . "b")))
    ((gecko-test-feed ?l)
     (((gecko-test-page "selection") . "c")))
    ;; An empty line has the caret too, and sets paragraphs apart in text
    ;; that keeps its lines.
    ((gecko-test-feed ?{ ?{)
     (((gecko-test-page "selection") . "e")))
    ((gecko-test-feed ?j)
     (((gecko-test-page "selection") . "\n")))
    ((gecko-test-feed ?j)
     (((gecko-test-page "selection") . "g")))
    ((gecko-test-feed ?})
     (((gecko-test-page "selection") . "k")))
    ((gecko-test-feed ?{ ?y ?i ?p)
     (((current-kill 0) . "gh\nij")))
    ((gecko-test-feed ?k ?h)
     (((gecko-test-page "selection") . "f")))
    ;; A line that is an image has the caret too, as the image, and the
    ;; moves by lines go on from it.
    ((gecko-test-feed ?G ?k ?k)
     (((gecko-test-page "selection") . "")))
    ((gecko-test-feed ?k)
     (((gecko-test-page "selection") . "k")))
    ((gecko-test-feed ?g ?g)
     (((gecko-test-page "scroll") . 0)))
    ((gecko-test-feed 'escape)
     (((input-test--state) . motion) ((gecko-test-page "escapes") . 1)))
    ;; The key after Evil's key for a command of Emacs's is the page's.
    ((gecko-test-feed ?\\ 'S-return)
     (((gecko-test-page "enters") . "S-RET ")
      ((input-test--state) . motion)))
    ;; Following the link labelled d, then going back and forth.
    ((progn (gecko-test-feed ?d) (gecko-follow-hint))
     (((gecko-test-page "hash") . "#there")))
    ((gecko-back)
     (((gecko-test-page "hash") . "")))
    ((gecko-forward)
     (((gecko-test-page "hash") . "#there")))
    ;; Entering insert state goes back into the field used last.
    ((gecko-test-click 100 40)
     (((gecko-test-page "focus") . "button") ((input-test--field) . nil)))
    ((gecko-test-feed ?i)
     (((input-test--state) . insert) ((gecko-test-page "focus") . "field")))
    ((gecko-test-feed 'escape)
     (((input-test--state) . motion) ((input-test--field) . "x 中")))
    ;; The field's copy is Emacs's to edit, characters past the BMP too.
    ((input-test--in-field (goto-char (point-max)) (insert "😀a"))
     (((gecko-test-page "text") . "x 中😀a")))
    ((input-test--in-field (delete-char -1) (insert "bc") (goto-char 3))
     (((gecko-test-page "text") . "x 中😀bc")))
    ;; What the page types comes back, where the copy's point put it.
    ((wayland-view-send-key (gecko-test-local 'gecko--view) ?Z)
     (((gecko-test-page "text") . "x Z中😀bc") ((input-test--field) . "x Z中😀bc")))
    ;; So does what the page makes of an edit.
    ((input-test--in-field (goto-char (point-max)) (insert "!!"))
     (((gecko-test-page "text") . "X Z中😀BC") ((input-test--field) . "X Z中😀BC")))
    ;; Editing the copy in a window of its own, with Evil, keeps the page
    ;; focused.
    ((gecko-edit-field)
     (((buffer-name (window-buffer)) . "*gecko field*") ((gecko-test-page "focus") . "field")))
    ((gecko-test-feed ?A ?y ?o 'escape)
     (((gecko-test-page "text") . "X Z中😀BCyo") (evil-state . normal)))
    ((gecko-test-feed ?x ?0 ?d ?w)
     (((gecko-test-page "text") . "Z中😀BCy")))
    ((gecko-test-feed ?u)
     (((gecko-test-page "text") . "X Z中😀BCy")))
    ((input-test--in-field (erase-buffer) (insert "x 中"))
     (((gecko-test-page "text") . "x 中")))
    ((progn (quit-window)
            (select-window (get-buffer-window (gecko-test-buffer))))
     (((gecko-test-page "focus") . "field") ((input-test--field) . "x 中")))
    ;; The copy takes the field's place in the page, and typing in the
    ;; field types there.
    ((progn (setopt gecko-field-in-page t)
            (gecko-test-click 100 95))
     (((input-test--frame) . (300 . 30))
      ((eq (selected-frame) gecko--field-frame) . t)
      ((buffer-local-value 'evil-state (gecko--field-buffer)) . insert)
      ;; In the field's colors, without line numbers.
      ((input-test--look :foreground) . "#123456")
      ((input-test--look :background) . "#fffbe6")
      ((frame-parameter gecko--field-frame 'cursor-color) . "#c00000")
      ((buffer-local-value 'display-line-numbers (gecko--field-buffer))
       . nil)))
    ((gecko-test-feed ?k ?l)
     (((gecko-test-page "text") . "x 中kl") ((input-test--field) . "x 中kl")))
    ;; Return goes to the page, with its modifiers.
    ((gecko-test-feed 'S-return 'C-return 'return)
     (((gecko-test-page "enters") . "S-RET S-RET C-RET RET ")
      ((input-test--field) . "x 中kl")))
    ((gecko-test-screenshot "in-page")
     ())
    ;; Evil's normal state in the field, and back to the page.
    ((gecko-test-feed 'escape ?x)
     (((gecko-test-page "text") . "x 中k")
      ((buffer-local-value 'evil-state (gecko--field-buffer)) . normal)))
    ;; The pointer over the field is the copy's: a click past the text puts
    ;; point at its end, and the page does not see it.
    ((progn (input-test--in-field (goto-char (point-min)))
            (setq input-test--downs (gecko-test-page "downs"))
            (gecko-test-click 200 95))
     (((with-current-buffer (gecko--field-buffer) (point)) . 4)
      ((buffer-local-value 'evil-state (gecko--field-buffer)) . normal)
      ((- (gecko-test-page "downs") input-test--downs) . 0)))
    ((gecko-test-feed ?i ?Q 'escape)
     (((gecko-test-page "text") . "x 中Qk")))
    ;; A selection made backwards stays so in the page, which gives the copy
    ;; nothing back to undo it with.
    ((gecko-test-feed ?v ?h ?h)
     (((buffer-local-value 'evil-state (gecko--field-buffer)) . visual)
      ((with-current-buffer (gecko--field-buffer)
         (cons (point) (gecko--field-selection)))
       . (2 4 . 1))))
    ((gecko-test-feed 'escape)
     (((buffer-local-value 'evil-state (gecko--field-buffer)) . normal)))
    ;; A click in the field from the page types there.
    ((progn (gecko--leave-field-frame)
            (gecko-test-click 200 95))
     (((eq (selected-frame) gecko--field-frame) . t)
      ((buffer-local-value 'evil-state (gecko--field-buffer)) . insert)
      ((- (gecko-test-page "downs") input-test--downs) . 0)))
    ((gecko-leave-field)
     (((gecko-test-page "focus") . "") ((input-test--frame) . nil)
      ((eq (window-buffer) (gecko-test-buffer)) . t)
      ((input-test--state) . motion)))
    ;; The rest types to the page again.
    ((progn (setopt gecko-field-in-page nil)
            (gecko-test-feed ?i))
     (((gecko-test-page "focus") . "field") ((input-test--state) . insert)))
    ((input-test--in-field (erase-buffer) (insert "x 中"))
     (((gecko-test-page "text") . "x 中")))
    ((gecko-test-feed 'escape)
     (((input-test--state) . motion)))
    ;; Back into the field, typed on the keyboard.
    ((gecko-test-feed ?i)
     (((input-test--state) . insert)))
    ((gecko-test-wlrctl 'keyboard 'type "ok")
     (((gecko-test-page "text") . "x 中ok")))
    ((gecko-test-feed 'escape)
     (((input-test--state) . motion)))
    ;; The whole keyboard: motion state's keys reach the page as they are,
    ;; releases too, and none reach Emacs.
    ((progn (gecko-direct)
            (setq input-test--ups (gecko-test-page "ups")))
     (((gecko-test-local 'gecko--direct) . t)))
    ((gecko-test-wlrctl 'keyboard 'type "zz")
     (((gecko-test-page "text") . "x 中okzz") ((input-test--field) . "x 中okzz")
      ((- (gecko-test-page "ups") input-test--ups) . 2)
      ((input-test--state) . motion)))
    ((gecko-test-wlrctl 'keyboard 'type "q" 'modifiers "CTRL,ALT")
     (((gecko-test-local 'gecko--direct) . nil)
      ((gecko-test-page "text") . "x 中okzz")))
    ;; A page that takes the pointer gets the keyboard too.
    ((gecko-test-click 260 40)
     (((gecko-test-page "locked") . t)
      ((gecko-test-local 'gecko--direct) . auto)))
    ((gecko-test-wlrctl 'keyboard 'type "q" 'modifiers "CTRL,ALT")
     (((gecko-test-local 'gecko--direct) . nil)))
    ;; In two windows, the page is live in the one used last, and the
    ;; other goes on showing it as it was there.
    ((progn (split-window-right) (other-window 1))
     (((eq (with-current-buffer (gecko-test-buffer) (gecko--window))
           (selected-window)) . t)
      ((= (caar (gecko-test-local 'gecko--size)) (window-body-width nil t))
       . t)))
    ((gecko-test-screenshot "two-windows")
     ())
    ((select-window (window-in-direction 'left))
     (((eq (with-current-buffer (gecko-test-buffer) (gecko--window))
           (selected-window)) . t)
      ((= (caar (gecko-test-local 'gecko--size)) (window-body-width nil t))
       . t)))
    ((gecko-test-screenshot "back")
     ())
    ;; In a frame of its own too, and the copy of the field takes the keys
    ;; of that frame.
    ((progn (delete-other-windows)
            (setopt gecko-field-in-page t)
            (select-frame-set-input-focus (make-frame)))
     (((eq (window-frame (with-current-buffer (gecko-test-buffer)
                            (gecko--window)))
           (selected-frame))
       . t)))
    ((with-current-buffer (gecko-test-buffer) (gecko-insert))
     (((eq (frame-parent gecko--field-frame)
           (window-frame (with-current-buffer (gecko-test-buffer)
                           (gecko--window))))
       . t)
      ((eq (selected-frame) gecko--field-frame) . t)))
    ((gecko-test-wlrctl 'keyboard 'type "w")
     (((length (gecko-test-page "text")) . 8)
      ((equal (input-test--field) (gecko-test-page "text")) . t)))
    ((gecko-test-screenshot "other-frame")
     ())))

(gecko-test-run input-test-steps)

;;; input-test.el ends here
