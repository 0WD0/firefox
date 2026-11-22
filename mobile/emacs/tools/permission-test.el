;;; permission-test.el --- what permission-test.html asks to be let do  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test permission'.  Each click makes the
;; page ask to be let do something, and the test types the answer when
;; Emacs asks.  The page comes from a server, as pages from files may not
;; ask for everything.  The step for the microphone expects there to be
;; none.

;;; Code:

(require 'gecko-test)

(defvar permission-test--keys nil "What to type when Emacs asks next.")
(defvar permission-test--asked nil "What Gecko asked since the last click.")
(defvar permission-test--questions 0
  "How many questions Emacs put since the last click.")
(defvar permission-test--shell nil "The last process of a shell.")

(advice-add 'gecko--permission :before
            (lambda (data _callback)
              (push (gethash "perm" data) permission-test--asked)))
(advice-add 'gecko--ask :before
            (lambda ()
              (when gecko--questions
                (cl-incf permission-test--questions)
                (gecko-test-feed-string permission-test--keys))))

(defun permission-test--click (y keys)
  "Click the page at Y, and answer with KEYS."
  (setq permission-test--keys keys
        permission-test--asked nil
        permission-test--questions 0)
  (gecko-test-click 100 y))

(defun permission-test--run (command)
  "Run the shell COMMAND, where each %s is a file name without its suffix."
  (setq permission-test--shell
        (start-process-shell-command
         "shell" nil (string-replace "%s" (gecko-test-file "clip") command))))

(defun permission-test--ran ()
  "Return whether the shell's command is over."
  (not (process-live-p permission-test--shell)))

(defun permission-test--magic ()
  "Return what the image the shell wrote begins with."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally (gecko-test-file "clip.png"))
    (buffer-substring 2 5)))

(gecko-test-run
 '(;; An answer for now leaves the question to be put again; one for good
   ;; does not.
   ((permission-test--click 25 "n")
    (((gecko-test-page "notify") . "default")
     (permission-test--asked . ("desktop-notification"))
     (permission-test--questions . 1)))
   ((permission-test--click 25 "a")
    (((gecko-test-page "notify") . "granted")
     (permission-test--questions . 1)))
   ((permission-test--click 25 nil)
    (((gecko-test-page "notify") . "granted")
     (permission-test--asked . ("desktop-notification"))
     (permission-test--questions . 0)))
   ((permission-test--click 65 "b")
    (((gecko-test-page "where") . 1)
     (permission-test--asked . ("geolocation"))
     (permission-test--questions . 1)))
   ((permission-test--click 105 "a")
    (((gecko-test-page "media") . "NotFoundError")))
   ;; The page reads what Emacs would yank, and what it copies Emacs has.
   ((progn (kill-new "from Emacs")
           (permission-test--click 145 "y"))
    (((gecko-test-page "clipboard") . "from Emacs")))
   ((permission-test--click 185 nil)
    (((gecko-test-page "copied") . t)
     ((car kill-ring) . "from the page")))
   ;; An image the page copies is in the clipboard for other programs, and
   ;; the page reads and pastes the image another program copied.
   ((permission-test--click 225 nil)
    (((gecko-test-page "copiedImage") . t)))
   ((permission-test--run "wl-paste -t image/png > %s.png")
    (((permission-test--ran) . t)
     ((permission-test--magic) . "PNG")))
   ((permission-test--run "wl-copy -t image/png < %s.png")
    (((permission-test--ran) . t)))
   ((permission-test--click 265 "y")
    (((gecko-test-page "image") . "image/png 88")))
   ((with-current-buffer (gecko-test-buffer) (gecko-attach-clipboard))
    (((gecko-test-page "pastes") . 1)
     ((gecko-test-page "pasted") . "file image/png image.png")))
   ;; From the copy of a field too, and images of other kinds and files.
   ((permission-test--run
     "magick %s.png %s.jpg; wl-copy -t image/jpeg < %s.jpg")
    (((permission-test--ran) . t)))
   ((permission-test--click 300 nil)
    (((with-current-buffer (gecko--field-buffer) gecko--generation) . 1)))
   ((with-current-buffer (gecko--field-buffer) (gecko-attach-clipboard))
    (((gecko-test-page "pastes") . 2)
     ((gecko-test-page "pasted") . "file image/png image.png")))
   ((permission-test--run "echo file://%s.jpg | wl-copy -t text/uri-list")
    (((permission-test--ran) . t)))
   ((with-current-buffer (gecko-test-buffer) (gecko-attach-clipboard))
    (((gecko-test-page "pastes") . 3)
     ((gecko-test-page "pasted") . "file image/jpeg clip.jpg")))
   ;; What was answered for good is asked again once forgotten.
   ((progn (with-current-buffer (gecko-test-buffer)
             (gecko-forget-permissions))
           (permission-test--click 65 "b"))
    ((permission-test--asked . ("geolocation"))
     (permission-test--questions . 1)))))

;;; permission-test.el ends here
