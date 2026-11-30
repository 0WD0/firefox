;;; picture-test.el --- the video of picture-test.html in a page of its own  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test picture'.  The controls of the
;; video's page are video.el's, which the Emacs has to find with its
;; module.

;;; Code:

(require 'gecko-test)

(defvar picture-test--last nil "The last page of a video.")

(defun picture-test--video ()
  (buffer-local-value 'gecko--video (gecko-test-buffer)))

(defun picture-test--state ()
  "Return whether the page of the video is there, and whether a window shows it."
  (let ((video (picture-test--video)))
    (and (buffer-live-p video)
         (list (string-prefix-p "*gecko video: " (buffer-name video))
               (and (get-buffer-window video) t)))))

(defun picture-test--player ()
  "Return video.el's player for the video."
  (buffer-local-value 'gecko--video-player (picture-test--video)))

(defun picture-test--toggle (buffer)
  (with-current-buffer buffer (gecko-picture-in-picture)))

(defmacro picture-test--in-video (&rest body)
  `(with-current-buffer (picture-test--video) ,@body))

(defconst picture-test-steps
  '(((picture-test--toggle (gecko-test-buffer))
     (((picture-test--state) . (t t))))
    ((gecko-test-screenshot "video")
     ())
    ;; The video's controls are video.el's commands, on its keys.
    ((picture-test--in-video (video-toggle))
     (((gecko-test-page "paused") . t)
      ((video-player-state (picture-test--player)) . paused)))
    ((picture-test--in-video (video-toggle))
     (((gecko-test-page "paused") . :false)
      ((video-player-state (picture-test--player)) . playing)
      ((picture-test--in-video (key-binding (kbd "RET"))) . video-toggle)
      ((picture-test--in-video (key-binding "p")) . video-toggle)
      ((picture-test--in-video (key-binding "q")) . video-quit)))
    ((picture-test--in-video (video-down))
     (((gecko-test-page "volume") . 95)
      ((video-player-volume (picture-test--player)) . 0.95)))
    ;; The film is muted to begin with, which Gecko told.
    ((picture-test--in-video (video-toggle-muted))
     (((gecko-test-page "muted") . :false)
      ((video-player-muted (picture-test--player)) . nil)))
    ((picture-test--in-video (video-toggle-muted))
     (((gecko-test-page "muted") . t)
      ((video-player-muted (picture-test--player)) . t)))
    ;; Its key for leaving goes back to the page the video is in.
    ((progn (select-window (get-buffer-window (picture-test--video)))
            (picture-test--in-video (video-quit)))
     (((picture-test--state) . nil)
      ((eq (window-buffer) (gecko-test-buffer)) . t)))
    ((picture-test--toggle (gecko-test-buffer))
     (((picture-test--state) . (t t))))
    ;; The command ends it from the page of the video's.
    ((picture-test--toggle (gecko-test-buffer))
     (((picture-test--state) . nil)))
    ;; From the page of the video, it goes back to the page it is in.
    ((picture-test--toggle (gecko-test-buffer))
     (((picture-test--state) . (t t))))
    ((progn (select-window (get-buffer-window (picture-test--video)))
            (picture-test--toggle (picture-test--video)))
     (((picture-test--state) . nil)
      ((eq (window-buffer) (gecko-test-buffer)) . t)))
    ;; The page may ask for it itself, and end it, and is told of its end.
    ((gecko-test-click 280 175)
     (((gecko-test-page "enabled") . t)
      ((picture-test--state) . (t t))
      ((gecko-test-page "inPicture") . t)))
    ((gecko-test-click 280 175)
     (((picture-test--state) . nil)
      ((gecko-test-page "inPicture") . :false)))
    ((gecko-test-click 280 175)
     (((picture-test--state) . (t t))
      ((gecko-test-page "inPicture") . t)))
    ((picture-test--toggle (gecko-test-buffer))
     (((picture-test--state) . nil)
      ((gecko-test-page "inPicture") . :false)))
    ;; The page of a video that leaves its page goes with it.
    ((picture-test--toggle (gecko-test-buffer))
     (((picture-test--state) . (t t))))
    ((gecko-test-click 100 175)
     (((picture-test--state) . nil)))
    ;; So does the page of a video whose page is closed.
    ((with-current-buffer (gecko-test-buffer) (gecko-reload))
     ())
    ((picture-test--toggle (gecko-test-buffer))
     (((picture-test--state) . (t t))))
    ((progn (setq picture-test--last (picture-test--video))
            (kill-buffer (gecko-test-buffer)))
     (((buffer-live-p picture-test--last) . nil)))))

(gecko-test-run picture-test-steps)

;;; picture-test.el ends here
