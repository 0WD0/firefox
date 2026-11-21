;;; picture-test.el --- the video of picture-test.html in a page of its own  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Load this in an Emacs that runs `gecko-demo' on picture-test.html,
;; in a compositor of its own, as check.py does, with video.el and its
;; module in HOST_LOAD_PATH: the video's controls are that package's.  It writes what Emacs
;; made of each step to the file `picture-test-out', and pictures of the
;; frame beside it.
;;
;;     HOST_LOAD_PATH=EVIL frames/check.py OUT emacs EMACS \
;;       file://.../picture-test.html 90 \
;;       '(progn (setq picture-test-out "OUT/picture") (load ".../picture-test.el"))'

;;; Code:

(defvar picture-test-out nil "The file the results go to.")
(defvar picture-test--results nil)
(defvar picture-test--last nil "The last page of a video.")

(defun picture-test--buffer () (gethash "s1" gecko--pages))

(defun picture-test--video ()
  (buffer-local-value 'gecko--video (picture-test--buffer)))

(defun picture-test--state ()
  "Return whether the page of the video is there, and whether a window shows it."
  (let ((video (picture-test--video)))
    (and (buffer-live-p video)
         (list (string-prefix-p "*gecko video: " (buffer-name video))
               (and (get-buffer-window video) t)))))

(defun picture-test--page (name)
  "Return the page's state NAME, which it shows in its title."
  (gethash name (json-parse-string
                 (substring (buffer-name (picture-test--buffer))
                            (length "*gecko: ") -1))))

(defun picture-test--player ()
  "Return video.el's player for the video."
  (buffer-local-value 'gecko--video-player (picture-test--video)))

(defun picture-test--toggle (buffer)
  (with-current-buffer buffer (gecko-picture-in-picture)))

(defmacro picture-test--in-video (&rest body)
  `(with-current-buffer (picture-test--video) ,@body))

(defun picture-test--click (x y)
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges
                (get-buffer-window (picture-test--buffer)))))
    (dolist (arguments `((move -10000 -10000) (move ,(+ left x) ,(+ top y))
                         (click)))
      (apply #'call-process "wlrctl" nil nil nil "pointer"
             (mapcar (lambda (argument) (format "%s" argument)) arguments)))))

(defconst picture-test-steps
  ;; (DOES EXPECTS), as in input-test.el.
  '(((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . (t t))))
    ((call-process "niri" nil nil nil "msg" "action" "screenshot-window"
                   "--path" (concat picture-test-out ".png"))
     ())
    ;; The video's controls are video.el's commands, on its keys.
    ((picture-test--in-video (video-toggle))
     (((picture-test--page "paused") . t)
      ((video-player-state (picture-test--player)) . paused)))
    ((picture-test--in-video (video-toggle))
     (((picture-test--page "paused") . :false)
      ((video-player-state (picture-test--player)) . playing)
      ((picture-test--in-video (key-binding (kbd "RET"))) . video-toggle)
      ((picture-test--in-video (key-binding "p")) . video-toggle)
      ((picture-test--in-video (key-binding "q")) . video-quit)))
    ((picture-test--in-video (video-down))
     (((picture-test--page "volume") . 95)
      ((video-player-volume (picture-test--player)) . 0.95)))
    ;; The film is muted to begin with, which Gecko told.
    ((picture-test--in-video (video-toggle-muted))
     (((picture-test--page "muted") . :false)
      ((video-player-muted (picture-test--player)) . nil)))
    ((picture-test--in-video (video-toggle-muted))
     (((picture-test--page "muted") . t)
      ((video-player-muted (picture-test--player)) . t)))
    ;; Its key for leaving goes back to the page the video is in.
    ((progn (select-window (get-buffer-window (picture-test--video)))
            (picture-test--in-video (video-quit)))
     (((picture-test--state) . nil)
      ((window-buffer) . (picture-test--buffer))))
    ((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . (t t))))
    ;; The command ends it from the page of the video's.
    ((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . nil)))
    ;; From the page of the video, it goes back to the page it is in.
    ((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . (t t))))
    ((progn (select-window (get-buffer-window (picture-test--video)))
            (picture-test--toggle (picture-test--video)))
     (((picture-test--state) . nil)
      ((window-buffer) . (picture-test--buffer))))
    ;; The page may ask for it itself, and end it, and is told of its end.
    ((picture-test--click 280 175)
     (((picture-test--page "enabled") . t)
      ((picture-test--state) . (t t))
      ((picture-test--page "inPicture") . t)))
    ((picture-test--click 280 175)
     (((picture-test--state) . nil)
      ((picture-test--page "inPicture") . :false)))
    ((picture-test--click 280 175)
     (((picture-test--state) . (t t))
      ((picture-test--page "inPicture") . t)))
    ((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . nil)
      ((picture-test--page "inPicture") . :false)))
    ;; The page of a video that leaves its page goes with it.
    ((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . (t t))))
    ((picture-test--click 100 175)
     (((picture-test--state) . nil)))
    ;; So does the page of a video whose page is closed.
    ((with-current-buffer (picture-test--buffer) (gecko-reload))
     ())
    ((picture-test--toggle (picture-test--buffer))
     (((picture-test--state) . (t t))))
    ((progn (setq picture-test--last (picture-test--video))
            (kill-buffer (picture-test--buffer)))
     (((buffer-live-p picture-test--last) . nil)))))

(defun picture-test--step (steps expects)
  "Check EXPECTS of the step before, then do the first of STEPS."
  (pcase-dolist (`(,form . ,expected) expects)
    (let ((actual (condition-case error (eval form t) (error error)))
          (expected (if (eq (car-safe expected) 'picture-test--buffer)
                        (picture-test--buffer)
                      expected)))
      (push (format "%s %S => %S%s" (if (equal actual expected) "ok  " "FAIL")
                    form actual
                    (if (equal actual expected) ""
                      (format ", expected %S" expected)))
            picture-test--results)))
  (write-region (concat (string-join (reverse picture-test--results) "\n") "\n")
                nil picture-test-out)
  (when steps
    (eval (caar steps) t)
    (run-with-timer 2 nil #'picture-test--step (cdr steps) (cadar steps))))

(picture-test--step picture-test-steps nil)

;;; picture-test.el ends here
