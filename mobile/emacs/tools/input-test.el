;;; input-test.el --- drive input-test.html through gecko.el  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-demo' on input-test.html.
;; It moves and clicks the compositor's pointer and types on its virtual
;; keyboard with wlrctl, feeds Emacs the events a keyboard would produce,
;; one step every half second, and writes what the page and Emacs made of
;; each step to the file `input-test-out'.  Run it in a compositor of its
;; own, as check.py does: the pointer and the keyboard it uses are that
;; compositor's.
;;
;;     HOST_LOAD_PATH=EVIL frames/check.py OUT emacs EMACS \
;;       file://.../input-test.html 150 \
;;       '(progn (setq input-test-out "OUT/input") (load ".../input-test.el"))'
;;
;; The virtual keyboard brings a keymap of its own, which stays Emacs's
;; once it typed; the steps that use it come last.

;;; Code:

(defvar input-test-out nil "The file the results go to.")
(defvar input-test--ran nil "Emacs commands the test's keys ran, latest first.")
(defvar input-test--results nil)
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

(defun input-test--feed (&rest events)
  (setq unread-command-events (append unread-command-events events)))

(defun input-test--wlrctl (&rest arguments)
  (apply #'call-process "wlrctl" nil nil nil
         (mapcar (lambda (argument) (format "%s" argument)) arguments)))

(defun input-test--move (x y)
  "Put the pointer at X, Y of the page.
The Emacs frame is taken to be in the corner of the output."
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges
                (get-buffer-window (input-test--buffer)))))
    (input-test--wlrctl 'pointer 'move -10000 -10000)
    (input-test--wlrctl 'pointer 'move (+ left x) (+ top y))))

(defun input-test--click (x y)
  (input-test--move x y)
  (input-test--wlrctl 'pointer 'click))

(defun input-test--caret ()
  "Return whether the page shows its caret."
  (with-current-buffer (input-test--buffer) (gecko--query "caret")))

(defun input-test--buffer ()
  "Return the page the test drives, the first one."
  (gethash "s1" gecko--pages))

(defun input-test--local (variable)
  "Return the page's value of VARIABLE."
  (buffer-local-value variable (input-test--buffer)))

(defun input-test--page (name)
  "Return the page's state NAME, which it shows in its title."
  (let ((title (buffer-name (input-test--buffer))))
    (gethash name (json-parse-string
                   (substring title (length "*gecko: ") -1)))))

(defun input-test--state ()
  (input-test--local 'evil-state))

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

(defun input-test--screenshot (name)
  "Take a picture of the compositor's focused window into NAME.png."
  (call-process "niri" nil nil nil "msg" "action" "screenshot-window"
                "--path" (concat input-test-out "-" name ".png")))

(defmacro input-test--in-field (&rest body)
  "Edit the copy of the page's field with BODY, as a command would."
  `(with-current-buffer (gecko--field-buffer)
     ,@body
     (gecko--field-moved)))

(defconst input-test-steps
  ;; (DOES EXPECTS): forms to evaluate, and an alist of forms and the
  ;; values they should have half a second later.
  '(((progn (split-window-below)
            (select-window (next-window))
            (switch-to-buffer "*scratch*"))
     (((eq (window-buffer) (input-test--buffer)) . nil)
      ;; The page's script put the focus in its field; that is no reason
      ;; to type there.
      ((input-test--page "focus") . "field")
      ((input-test--state) . motion)))
    ;; A press in the view selects its window, and a click in the field
    ;; the script focused is the user's choice of it.
    ((input-test--click 100 95)
     (((eq (window-buffer) (input-test--buffer)) . t)
      ((input-test--state) . insert)))
    ((input-test--feed 'escape)
     (((input-test--state) . motion)))
    ;; The click is the page's; leaving the field changes nothing.
    ((input-test--click 100 40)
     (((input-test--page "clicks") . 1)
      ((input-test--page "over") . "button")
      ((input-test--state) . motion)))
    ((progn (input-test--wlrctl 'pointer 'click)
            (input-test--wlrctl 'pointer 'click))
     (((input-test--page "clicks") . 3) ((input-test--page "doubles") . 1)))
    ;; The user's click in the field enters insert state.
    ((input-test--click 100 95)
     (((input-test--page "focus") . "field")
      ((input-test--state) . insert)))
    ((input-test--feed ?h ?i ?A ?!)
     (((input-test--page "text") . "hiA!")))
    ;; The page sees every key, and may keep one to itself.
    ((input-test--feed ?j)
     (((input-test--page "taken") . "j") ((input-test--page "text") . "hiA!")))
    ;; A prefix that stays with Emacs.
    ((input-test--feed ?\C-c ?t)
     ((input-test--ran . (c-c-t)) ((input-test--page "text") . "hiA!")))
    ((input-test--feed 'backspace)
     (((input-test--page "text") . "hiA")))
    ;; Evil's C-a means nothing to a field; the page's Control-A selects.
    ((input-test--feed ?\C-a ?x)
     (((input-test--page "text") . "x")))
    ;; Evil's C-w deletes a word of the field.
    ((input-test--feed ?\s ?y ?z ?\C-w)
     (((input-test--page "text") . "x ")))
    ((input-test--feed ?中)
     (((input-test--page "text") . "x 中")))
    ((input-test--feed 'escape)
     (((input-test--state) . motion) ((input-test--page "escapes") . 0)))
    ;; In motion state Evil's motions scroll the page, which gets no keys.
    ((input-test--feed ?j)
     (((> (setq input-test--line (input-test--page "scroll")) 0) . t)
      ((input-test--page "taken") . "j")))
    ((input-test--feed ?j ?j)
     (((/ (input-test--page "scroll") input-test--line) . 3)))
    ((input-test--feed 'escape)
     (((input-test--page "escapes") . 1)))
    ((input-test--feed ?G)
     (((> (input-test--page "scroll") 1000) . t)))
    ((input-test--feed ?g ?g)
     (((input-test--page "scroll") . 0)))
    ;; Evil's other scrolling by lines does the same, and its commands for
    ;; text do nothing.
    ((input-test--feed ?\C-e)
     (((= (input-test--page "scroll") input-test--line) . t)))
    ((input-test--feed ?\C-y ?w ?x ?$ ?d ?d ?z ?t ?p)
     (((input-test--page "scroll") . 0) ((input-test--page "taken") . "j")
      ((input-test--state) . motion)
      ((with-current-buffer (input-test--buffer) (buffer-size)) . 1)))
    ((progn (input-test--move 300 200)
            (input-test--wlrctl 'pointer 'scroll 100 0))
     (((input-test--page "scroll") . 100)))
    ((input-test--wlrctl 'pointer 'scroll -100 0)
     (((input-test--page "scroll") . 0)))
    ;; Off the view, onto the mode line below it.
    ((input-test--move 100 (window-body-height
                            (get-buffer-window (input-test--buffer)) t))
     (((input-test--page "over") . "out")))
    ((input-test--move 40 140)
     (((input-test--page "over") . "link")))
    ;; Evil's search finds text in the page and selects it.
    ((input-test--feed ?/ ?b ?e ?t ?a 'return)
     (((input-test--page "selection") . "beta")
      ((input-test--local 'gecko--search) . ("beta" . nil))))
    ;; Visual state extends the page's selection, and yanking copies it.
    ((input-test--feed ?v ?e)
     (((input-test--state) . visual)
      ((input-test--page "selection") . "beta gamma")))
    ((input-test--feed ?y)
     (((current-kill 0) . "beta gamma") ((input-test--state) . motion)))
    ;; What the mouse selects, a word with a double click, is visual state
    ;; too, and a click that drops the selection ends it.
    ((progn (input-test--click 35 170) (input-test--wlrctl 'pointer 'click))
     (((input-test--state) . visual) ((input-test--page "selection") . "alpha")))
    ((input-test--feed ?y)
     (((current-kill 0) . "alpha") ((input-test--state) . motion)
      ((input-test--page "selection") . "")))
    ((progn (input-test--click 35 170) (input-test--wlrctl 'pointer 'click))
     (((input-test--state) . visual)))
    ((input-test--click 400 300)
     (((input-test--state) . motion) ((input-test--page "selection") . "")))
    ;; With nothing selected, v enters normal state, which has a caret
    ;; where the user clicked: the character it is on, selected.  Evil's
    ;; motions move it, and yanking takes a motion or a text object.
    ((progn (input-test--click 35 170) (input-test--feed ?v))
     (((input-test--state) . normal)
      ((length (input-test--page "selection")) . 1)))
    ;; The caret stays when the focus in the page moves.
    ((input-test--click 100 40)
     (((input-test--page "focus") . "button")))
    ((input-test--click 35 170)
     (((input-test--page "focus") . "")
      ((length (input-test--page "selection")) . 1)))
    ((input-test--feed ?0 ?w ?y ?w)
     (((current-kill 0) . "beta ") ((input-test--state) . normal)
      ((input-test--page "selection") . "b")))
    ((input-test--feed ?y ?i ?w)
     (((current-kill 0) . "beta")))
    ;; Y copies the line, and what the page's text has no like of does
    ;; nothing, to the buffer as to the page.
    ((progn (kill-new "") (input-test--feed ?Y))
     (((current-kill 0) . "alpha beta gamma delta")
      ((input-test--page "selection") . "a")))
    ((input-test--feed ?w ?x ?d ?d ?f ?g ?p ?u ?g ?$ ?g ?0 ?w)
     (((input-test--page "selection") . "b")
      ((with-current-buffer (input-test--buffer) (buffer-size)) . 1)
      ((input-test--state) . normal)))
    ((input-test--feed ?$ ?y ?b)
     (((current-kill 0) . "delt")))
    ((input-test--feed ?y ?y)
     (((current-kill 0) . "alpha beta gamma delta")))
    ;; Paragraphs are the page's blocks of text.
    ((input-test--feed ?} ?y ?i ?w)
     (((current-kill 0) . "epsilon")))
    ((input-test--feed ?y ?a ?p)
     (((current-kill 0) . "epsilon zeta")))
    ((input-test--feed ?{ ?y ?i ?w)
     (((current-kill 0) . "alpha")))
    ;; From the end of a block it goes on to the next, as it comes back.
    ((input-test--feed ?$ ?l)
     (((input-test--page "selection") . "e")))
    ((input-test--feed ?h)
     (((input-test--page "selection") . "a")))
    ((input-test--feed ?0)
     (((input-test--page "selection") . "a")))
    ;; Visual state from there, the other end, and whole lines.
    ((input-test--feed ?0 ?w ?v ?e)
     (((input-test--state) . visual) ((input-test--page "selection") . "beta")
      ((input-test--caret) . t)))
    ((input-test--feed ?o ?b)
     (((input-test--page "selection") . "alpha beta")))
    ((input-test--feed ?V)
     (((input-test--page "selection") . "alpha beta gamma delta")))
    ((input-test--feed ?v)
     (((input-test--page "selection") . "alpha beta")))
    ;; Escape leaves the selection for the caret, and the caret to browse.
    ((input-test--feed 'escape)
     (((input-test--state) . normal) ((input-test--page "selection") . "a")))
    ;; A caret that scrolled out of the view goes on from the text there.
    ((with-current-buffer (input-test--buffer)
       (gecko--page "scroll" '((unit . "whole") (forward . t) (count . 1))))
     (((> (input-test--page "scroll") 1000) . t)))
    ((input-test--feed ?w ?y ?i ?w)
     (((current-kill 0) . "psi") ((> (input-test--page "scroll") 1000) . t)))
    ;; The caret is on characters that show: it skips the space a line
    ;; wraps at, going either way.
    ((input-test--feed ?G)
     (((input-test--page "selection") . "d")))
    ((input-test--feed ?h ?h)
     (((input-test--page "selection") . "b")))
    ((input-test--feed ?l)
     (((input-test--page "selection") . "c")))
    ;; An empty line has the caret too, and sets paragraphs apart in text
    ;; that keeps its lines.
    ((input-test--feed ?{ ?{)
     (((input-test--page "selection") . "e")))
    ((input-test--feed ?j)
     (((input-test--page "selection") . "\n")))
    ((input-test--feed ?j)
     (((input-test--page "selection") . "g")))
    ((input-test--feed ?})
     (((input-test--page "selection") . "k")))
    ((input-test--feed ?{ ?y ?i ?p)
     (((current-kill 0) . "gh\nij")))
    ((input-test--feed ?k ?h)
     (((input-test--page "selection") . "f")))
    ;; A line that is an image has the caret too, as the image, and the
    ;; moves by lines go on from it.
    ((input-test--feed ?G ?k ?k)
     (((input-test--page "selection") . "")))
    ((input-test--feed ?k)
     (((input-test--page "selection") . "k")))
    ((input-test--feed ?g ?g)
     (((input-test--page "scroll") . 0)))
    ((input-test--feed 'escape)
     (((input-test--state) . motion) ((input-test--page "escapes") . 1)))
    ;; The key after Evil's key for a command of Emacs's is the page's.
    ((input-test--feed ?\\ 'S-return)
     (((input-test--page "enters") . "S-RET ")
      ((input-test--state) . motion)))
    ;; Following the link labelled d, then going back and forth.
    ((progn (input-test--feed ?d) (gecko-follow-hint))
     (((input-test--page "hash") . "#there")))
    ((gecko-back)
     (((input-test--page "hash") . "")))
    ((gecko-forward)
     (((input-test--page "hash") . "#there")))
    ;; Entering insert state goes back into the field used last.
    ((input-test--click 100 40)
     (((input-test--page "focus") . "button") ((input-test--field) . nil)))
    ((input-test--feed ?i)
     (((input-test--state) . insert) ((input-test--page "focus") . "field")))
    ((input-test--feed 'escape)
     (((input-test--state) . motion) ((input-test--field) . "x 中")))
    ;; The field's copy is Emacs's to edit, characters past the BMP too.
    ((input-test--in-field (goto-char (point-max)) (insert "😀a"))
     (((input-test--page "text") . "x 中😀a")))
    ((input-test--in-field (delete-char -1) (insert "bc") (goto-char 3))
     (((input-test--page "text") . "x 中😀bc")))
    ;; What the page types comes back, where the copy's point put it.
    ((wayland-view-send-key (input-test--local 'gecko--view) ?Z)
     (((input-test--page "text") . "x Z中😀bc") ((input-test--field) . "x Z中😀bc")))
    ;; So does what the page makes of an edit.
    ((input-test--in-field (goto-char (point-max)) (insert "!!"))
     (((input-test--page "text") . "X Z中😀BC") ((input-test--field) . "X Z中😀BC")))
    ;; Editing the copy in a window of its own, with Evil, keeps the page
    ;; focused.
    ((gecko-edit-field)
     (((buffer-name (window-buffer)) . "*gecko field*") ((input-test--page "focus") . "field")))
    ((input-test--feed ?A ?y ?o 'escape)
     (((input-test--page "text") . "X Z中😀BCyo") (evil-state . normal)))
    ((input-test--feed ?x ?0 ?d ?w)
     (((input-test--page "text") . "Z中😀BCy")))
    ((input-test--feed ?u)
     (((input-test--page "text") . "X Z中😀BCy")))
    ((input-test--in-field (erase-buffer) (insert "x 中"))
     (((input-test--page "text") . "x 中")))
    ((progn (quit-window)
            (select-window (get-buffer-window (input-test--buffer))))
     (((input-test--page "focus") . "field") ((input-test--field) . "x 中")))
    ;; The copy takes the field's place in the page, and typing in the
    ;; field types there.
    ((progn (setopt gecko-field-in-page t)
            (input-test--click 100 95))
     (((input-test--frame) . (300 . 30))
      ((eq (selected-frame) gecko--field-frame) . t)
      ((buffer-local-value 'evil-state (gecko--field-buffer)) . insert)
      ;; In the field's colors, without line numbers.
      ((face-attribute 'default :foreground gecko--field-frame)
       . "#123456")
      ((face-attribute 'default :background gecko--field-frame)
       . "#fffbe6")
      ((frame-parameter gecko--field-frame 'cursor-color) . "#c00000")
      ((buffer-local-value 'display-line-numbers (gecko--field-buffer))
       . nil)))
    ((input-test--feed ?k ?l)
     (((input-test--page "text") . "x 中kl") ((input-test--field) . "x 中kl")))
    ;; Return goes to the page, with its modifiers.
    ((input-test--feed 'S-return 'C-return 'return)
     (((input-test--page "enters") . "S-RET S-RET C-RET RET ")
      ((input-test--field) . "x 中kl")))
    ((input-test--screenshot "in-page")
     ())
    ;; Evil's normal state in the field, and back to the page.
    ((input-test--feed 'escape ?x)
     (((input-test--page "text") . "x 中k")
      ((buffer-local-value 'evil-state (gecko--field-buffer)) . normal)))
    ;; The pointer over the field is the copy's: a click past the text puts
    ;; point at its end, and the page does not see it.
    ((progn (input-test--in-field (goto-char (point-min)))
            (setq input-test--downs (input-test--page "downs"))
            (input-test--click 200 95))
     (((with-current-buffer (gecko--field-buffer) (point)) . 4)
      ((buffer-local-value 'evil-state (gecko--field-buffer)) . normal)
      ((- (input-test--page "downs") input-test--downs) . 0)))
    ((input-test--feed ?i ?Q 'escape)
     (((input-test--page "text") . "x 中Qk")))
    ;; A selection made backwards stays so in the page, which gives the copy
    ;; nothing back to undo it with.
    ((input-test--feed ?v ?h ?h)
     (((buffer-local-value 'evil-state (gecko--field-buffer)) . visual)
      ((with-current-buffer (gecko--field-buffer)
         (cons (point) (gecko--field-selection)))
       . (2 4 . 1))))
    ((input-test--feed 'escape)
     (((buffer-local-value 'evil-state (gecko--field-buffer)) . normal)))
    ;; A click in the field from the page types there.
    ((progn (gecko--leave-field-frame)
            (input-test--click 200 95))
     (((eq (selected-frame) gecko--field-frame) . t)
      ((buffer-local-value 'evil-state (gecko--field-buffer)) . insert)
      ((- (input-test--page "downs") input-test--downs) . 0)))
    ((gecko-leave-field)
     (((input-test--page "focus") . "") ((input-test--frame) . nil)
      ((eq (window-buffer) (input-test--buffer)) . t)
      ((input-test--state) . motion)))
    ;; The rest types to the page again.
    ((progn (setopt gecko-field-in-page nil)
            (input-test--feed ?i))
     (((input-test--page "focus") . "field") ((input-test--state) . insert)))
    ((input-test--in-field (erase-buffer) (insert "x 中"))
     (((input-test--page "text") . "x 中")))
    ((input-test--feed 'escape)
     (((input-test--state) . motion)))
    ;; Back into the field, typed on the keyboard.
    ((input-test--feed ?i)
     (((input-test--state) . insert)))
    ((input-test--wlrctl 'keyboard 'type "ok")
     (((input-test--page "text") . "x 中ok")))
    ((input-test--feed 'escape)
     (((input-test--state) . motion)))
    ;; The whole keyboard: motion state's keys reach the page as they are,
    ;; releases too, and none reach Emacs.
    ((progn (gecko-direct)
            (setq input-test--ups (input-test--page "ups")))
     (((input-test--local 'gecko--direct) . t)))
    ((input-test--wlrctl 'keyboard 'type "zz")
     (((input-test--page "text") . "x 中okzz") ((input-test--field) . "x 中okzz")
      ((- (input-test--page "ups") input-test--ups) . 2)
      ((input-test--state) . motion)))
    ((input-test--wlrctl 'keyboard 'type "q" 'modifiers "CTRL,ALT")
     (((input-test--local 'gecko--direct) . nil)
      ((input-test--page "text") . "x 中okzz")))
    ;; A page that takes the pointer gets the keyboard too.
    ((input-test--click 260 40)
     (((input-test--page "locked") . t)
      ((input-test--local 'gecko--direct) . auto)))
    ((input-test--wlrctl 'keyboard 'type "q" 'modifiers "CTRL,ALT")
     (((input-test--local 'gecko--direct) . nil)))
    ;; In two windows, the page is live in the one used last, and the
    ;; other goes on showing it as it was there.
    ((progn (split-window-right) (other-window 1))
     (((eq (with-current-buffer (input-test--buffer) (gecko--window))
           (selected-window)) . t)
      ((= (car (input-test--local 'gecko--size)) (window-body-width nil t))
       . t)))
    ((input-test--screenshot "two-windows")
     ())
    ((select-window (window-in-direction 'left))
     (((eq (with-current-buffer (input-test--buffer) (gecko--window))
           (selected-window)) . t)
      ((= (car (input-test--local 'gecko--size)) (window-body-width nil t))
       . t)))
    ((input-test--screenshot "back")
     ())
    ;; In a frame of its own too, and the copy of the field takes the keys
    ;; of that frame.
    ((progn (delete-other-windows)
            (setopt gecko-field-in-page t)
            (select-frame-set-input-focus (make-frame)))
     (((eq (window-frame (with-current-buffer (input-test--buffer)
                            (gecko--window)))
           (selected-frame))
       . t)))
    ((with-current-buffer (input-test--buffer) (gecko-insert))
     (((eq (frame-parent gecko--field-frame)
           (window-frame (gecko--window)))
       . t)
      ((eq (selected-frame) gecko--field-frame) . t)))
    ((input-test--wlrctl 'keyboard 'type "w")
     (((length (input-test--page "text")) . 8)
      ((equal (input-test--field) (input-test--page "text")) . t)))
    ((input-test--screenshot "other-frame")
     ())))

(defun input-test--step (steps expects)
  "Check EXPECTS of the step before, then do the first of STEPS."
  (pcase-dolist (`(,form . ,expected) expects)
    (let ((actual (condition-case error (eval form t) (error error))))
      (push (format "%s %S => %S%s" (if (equal actual expected) "ok  " "FAIL")
                    form actual
                    (if (equal actual expected) ""
                      (format ", expected %S" expected)))
            input-test--results)))
  (write-region (concat (string-join (reverse input-test--results) "\n") "\n")
                nil input-test-out)
  (if (not steps)
      (progn
        (dolist (buffer '("*Messages*" "*gecko-output*"))
          (with-current-buffer buffer
            (write-region nil nil (concat input-test-out "-"
                                          (string-trim buffer "\\*" "\\*")))))
        ;; The page's state at the end.
        (write-region (buffer-name (input-test--buffer)) nil
                      (concat input-test-out "-title")))
    (eval (caar steps) t)
    (run-with-timer 0.5 nil #'input-test--step (cdr steps) (cadar steps))))

(input-test--step input-test-steps nil)

;;; input-test.el ends here
