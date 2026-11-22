;;; gecko-prompts.el --- What pages ask the user  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; What Gecko's prompts ask is asked in the minibuffer, one after the
;; other: the alerts and questions of a page's scripts, the choices of its
;; menus, dates, colors and files to upload, passwords of servers, whether
;; to leave a page that may hold changes.  A window or a redirection Gecko
;; kept the page from is only told of; `gecko-open-blocked' lets it happen.

;;; Code:

(require 'url-parse)
(require 'gecko)

(defvar gecko--asking nil
  "The name of the prompt of Gecko's that is being asked about, if any.")

(defvar gecko--questions nil
  "Gecko's prompts that wait to be asked about.
A list of (PAGE ID FUNCTION CALLBACK LEFT), the earliest first; see
`gecko--later'.")

(defvar-local gecko--blocked nil
  "The window or redirection Gecko kept the page from last.
A list (ID CALLBACK ADDRESS) of the prompt, Gecko's callback for whether
to let it happen after all, and where it goes.")

(defvar gecko--prompts nil
  "What takes those of Gecko's prompts that are not questions to ask in turn.
An alist of the type of prompt and a function of its data and Gecko's
callback for the answer, called in the page's buffer.")

(defun gecko--prompt (data callback)
  "Take Gecko's prompt DATA of the page, answered through CALLBACK."
  (if-let* ((function (alist-get (gethash "type" data) gecko--prompts
                                 nil nil #'equal)))
      (funcall function data callback)
    (gecko--later (gethash "id" data) (lambda () (gecko--question data))
                  callback)))

(defun gecko--block (data callback)
  "Tell of the window or redirection in DATA that Gecko kept the page from.
As Firefox's bar about these: said, and done only when asked for, which
CALLBACK takes."
  (when gecko--blocked
    (gecko--answer (cadr gecko--blocked) '((response . :false))))
  (setq gecko--blocked
        (list (gethash "id" data) callback (gethash "targetUri" data)))
  (message (substitute-command-keys
            "The page was kept from %s %s; \\[gecko-open-blocked] lets it")
           (if (equal (gethash "type" data) "popup") "opening" "going to")
           (gethash "targetUri" data)))

(setf (alist-get "popup" gecko--prompts nil nil #'equal) #'gecko--block
      (alist-get "redirect" gecko--prompts nil nil #'equal) #'gecko--block)

(gecko--on "GeckoView:Prompt"
           (lambda (_event data message)
             (gecko--prompt (gethash "prompt" data) (gethash "cb" message))))
(gecko--on "GeckoView:Prompt:Dismiss"
           (lambda (_event data _message) (gecko--dismiss (gethash "id" data))))

(defun gecko--later (id function callback &optional left)
  "Ask the page's user with FUNCTION, in turn, and give CALLBACK its answer.
ID names the question for Gecko to take back.  LEFT is the answer of a
question the user leaves or Gecko takes back, by default none."
  (setq gecko--questions
        (nconc gecko--questions
               (list (list (current-buffer) id function callback
                           (or left :null)))))
  (run-at-time 0 nil #'gecko--ask))

(defun gecko--dismiss (id)
  "Forget Gecko's prompt called ID, which Gecko took back."
  (when (equal id (car gecko--blocked))
    (setq gecko--blocked nil))
  (setq gecko--questions
        (seq-remove (lambda (question) (equal (cadr question) id))
                    gecko--questions))
  (when (equal id gecko--asking)
    (throw 'gecko--dismissed nil)))

(defun gecko-open-blocked ()
  "Let the page open the window, or go where, Gecko kept it from last."
  (interactive)
  (gecko--answer
   (cadr (or gecko--blocked (user-error "The page was kept from nothing")))
   '((response . t)))
  (setq gecko--blocked nil))

(defun gecko--ask ()
  "Ask what Gecko's prompts in line ask, one after the other."
  (unless gecko--asking
    (while gecko--questions
      (pcase-let ((`(,page ,id ,function ,callback ,left)
                   (pop gecko--questions)))
        (setq gecko--asking id
              gecko--asking-page page)
        (gecko--answer
         callback
         (unwind-protect
             (or (and (buffer-live-p page)
                      (catch 'gecko--dismissed
                        (condition-case nil
                            (with-current-buffer page
                              ;; The answer is typed in Emacs.
                              (gecko-leave-direct)
                              (let ((use-dialog-box nil))
                                (funcall function)))
                          (quit nil))))
                 left)
           (setq gecko--asking nil
                 gecko--asking-page nil)))))))

(defun gecko--choice (prompt choices)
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

(defun gecko--select-items (items &optional group)
  "Return an alist of name and item for the choices ITEMS of a prompt.
GROUP is the label of the group they are in."
  (seq-mapcat
   (lambda (item)
     (let ((label (concat group (gethash "label" item ""))))
       (cond ((eq (gethash "disabled" item) t) nil)
             ((gethash "items" item)
              (gecko--select-items (gethash "items" item)
                                        (concat label " / ")))
             ((eq (gethash "separator" item) t) nil)
             (t (list (cons label item))))))
   items))

(defun gecko--site (&optional address)
  "Return the host of ADDRESS, by default the page's, to start a question with."
  (let ((host (url-host (url-generic-parse-url (or address gecko--url)))))
    (if (member host '(nil "")) "" (format "[%s] " host))))

(defun gecko--question (data)
  "Ask what Gecko's prompt DATA of the page asks and return the answer.
Nil, as leaving the question, is to dismiss the prompt."
  (let* ((text (concat (gecko--site)
                       (let ((text (gethash "msg" data)))
                         (and (stringp text) text))))
         (string (lambda (key table)
                   (let ((value (gethash key table)))
                     (and (stringp value) value)))))
    (pcase (gethash "type" data)
      ("alert"
       (gecko--choice
        text `(("ok" (checkValue . :false))
               ,@(and (eq (gethash "hasCheck" data) t)
                      `((,(gethash "checkMsg" data) (checkValue . t)))))))
      ("button"
       (gecko--choice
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
       (let* ((items (gecko--select-items (gethash "choices" data)))
              (names (gecko--distinct (mapcar #'car items)))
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
       '((response . 0))))))

(defun gecko--distinct (names)
  "Return NAMES with those that occur more than once numbered."
  (let ((count 0))
    (mapcar (lambda (name)
              (cl-incf count)
              (if (= (seq-count (lambda (other) (equal other name)) names) 1)
                  name
                (format "%s <%d>" name count)))
            names)))

(provide 'gecko-prompts)
;;; gecko-prompts.el ends here
