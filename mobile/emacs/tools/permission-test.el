;;; permission-test.el --- answer what permission-test.html asks for  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-host-demo' on
;; permission-test.html, served over HTTP as pages from files may not ask
;; for everything.  Like prompt-test.el it clicks with wlrctl in a
;; compositor of its own; each click makes the page ask to be let do
;; something, the test types the answer when Emacs asks, and what the
;; page got goes to the file `permission-test-out'.  The step for the
;; microphone needs one, or Gecko run with media.navigator.streams.fake.
;;
;;     python3 -m http.server -d .../tools 8765 &
;;     HOST_LOAD_PATH=EVIL frames/check.py OUT emacs EMACS \
;;       http://localhost:8765/permission-test.html 60 \
;;       '(progn (setq permission-test-out "OUT/permission")
;;               (load ".../permission-test.el"))'

;;; Code:

(defvar permission-test-out nil "The file the results go to.")
(defvar permission-test--keys nil "What to type when Emacs asks next.")
(defvar permission-test--asked nil "What Gecko asked since the last step.")
(defvar permission-test--results nil)

(advice-add 'gecko-host--permission :before
            (lambda (data _callback)
              (push (gethash "perm" data) permission-test--asked)))
(advice-add 'gecko-host--media :before
            (lambda (&rest _) (push 'media permission-test--asked)))
(advice-add 'gecko-host--ask :before
            (lambda ()
              (when gecko-host--questions
                (setq unread-command-events
                      (listify-key-sequence permission-test--keys)))))

(defun permission-test--buffer () (gethash "s1" gecko-host--pages))

(defun permission-test--click (y keys)
  "Click the page at Y, and answer with KEYS."
  (setq permission-test--keys keys)
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges
                (get-buffer-window (permission-test--buffer)))))
    (dolist (arguments `((move -10000 -10000) (move ,(+ left 100) ,(+ top y))
                         (click)))
      (apply #'call-process "wlrctl" nil nil nil "pointer"
             (mapcar (lambda (argument) (format "%s" argument)) arguments)))))

(defun permission-test--shell (command)
  "Run COMMAND, where each %s is the name of the test's files without suffix."
  (start-process-shell-command
   "shell" nil (string-replace "%s" permission-test-out command)))

(defvar permission-test--steps
  `(("notify, not now" . ,(lambda () (permission-test--click 25 "n")))
    ("notify, allowed" . ,(lambda () (permission-test--click 25 "a")))
    ("notify, not asked again" . ,(lambda () (permission-test--click 25 nil)))
    ("where, blocked" . ,(lambda () (permission-test--click 65 "b")))
    ("media" . ,(lambda () (permission-test--click 105 "a")))
    ;; The page reads what Emacs would yank, and what it copies Emacs has.
    ("clipboard" . ,(lambda ()
                      (kill-new "from Emacs")
                      (permission-test--click 145 "y")))
    ("copy" . ,(lambda () (permission-test--click 185 nil)))
    ;; An image the page copies is in the clipboard for other programs,
    ;; and the page reads and pastes the image another program copied.
    ("copy image" . ,(lambda () (permission-test--click 225 nil)))
    ("image for others"
     . ,(lambda ()
          (make-process
           :name "wl-paste"
           :command `("sh" "-c" ,(format "wl-paste -t image/png > %s.png"
                                         permission-test-out))
           :sentinel
           (lambda (&rest _)
             (push (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally
                      (concat permission-test-out ".png"))
                     (buffer-substring 2 5))
                   permission-test--asked)))))
    ("image of others"
     . ,(lambda ()
          (permission-test--shell "wl-copy -t image/png < %s.png")))
    ("read image" . ,(lambda () (permission-test--click 265 "y")))
    ("paste image" . ,(lambda ()
                        (with-current-buffer (permission-test--buffer)
                          (gecko-host-attach-clipboard))))
    ;; From the copy of a field too, and images of other kinds and files.
    ("field" . ,(lambda ()
                  (permission-test--shell
                   "magick %s.png %s.jpg; wl-copy -t image/jpeg < %s.jpg")
                  (permission-test--click 300 nil)))
    ("paste jpeg in field"
     . ,(lambda ()
          (with-current-buffer gecko-host--field-buffer
            (push gecko-host--generation permission-test--asked)
            (gecko-host-attach-clipboard))))
    ("file" . ,(lambda ()
                 (permission-test--shell
                  "echo file://%s.jpg | wl-copy -t text/uri-list")))
    ("paste file" . ,(lambda ()
                       (with-current-buffer (permission-test--buffer)
                         (gecko-host-attach-clipboard))))
    ("forget" . ,(lambda ()
                   (with-current-buffer (permission-test--buffer)
                     (gecko-host-forget-permissions))))
    ("where, asked again" . ,(lambda () (permission-test--click 65 "b")))))

(defun permission-test--step ()
  (pcase-let ((`(,name . ,function) (pop permission-test--steps)))
    (condition-case error
        (funcall function)
      (error (push (list 'error error) permission-test--asked)))
    (run-with-timer
     1.5 nil
     (lambda ()
       (push (list name (reverse permission-test--asked)
                   (buffer-name (permission-test--buffer)) (car kill-ring))
             permission-test--results)
       (setq permission-test--asked nil)
       (with-temp-file permission-test-out
         (dolist (result (reverse permission-test--results))
           (prin1 result (current-buffer))
           (insert "\n")))
       (when permission-test--steps (permission-test--step))))))

(run-with-timer 1 nil #'permission-test--step)

;;; permission-test.el ends here
