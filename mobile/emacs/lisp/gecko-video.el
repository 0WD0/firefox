;;; gecko-video.el --- A page's video in a page of its own  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; The video a page plays can show in a page of its own besides, as
;; Firefox's picture-in-picture window has it: Gecko draws the same video
;; there, as large as the window.  `gecko-picture-in-picture' makes that
;; page, a buffer like the others, shown by `display-buffer' with the
;; category `gecko-video'; killing it ends it.

;;; Code:

(require 'gecko)

(defvar-local gecko--video nil "The page that shows this page's video.")
(defvar-local gecko--video-of nil "The page whose video this page shows.")

(defun gecko-picture-in-picture ()
  "Show the video the page plays in a page of its own, or end that.
From the page of the video, go back to the page it is in."
  (interactive)
  (cond
   ((buffer-live-p gecko--video-of)
    (let ((video (current-buffer)))
      (pop-to-buffer-same-window gecko--video-of)
      (kill-buffer video)))
   ((buffer-live-p gecko--video) (kill-buffer gecko--video))
   (t
    (puthash (cl-incf gecko--last-callback)
             (lambda (answer ok)
               (unless ok (message "No picture in picture: %s" answer)))
             gecko--callbacks)
    (gecko--send `((t . "event") (d . ,(concat "view:" gecko--id))
                   (e . "GeckoView:PictureInPicture:Request")
                   (data . ,(make-hash-table))
                   (cb . ,gecko--last-callback))))))

(defun gecko--end-video ()
  "End the video of the current page that a page of its own shows."
  (when (buffer-live-p gecko--video)
    (kill-buffer gecko--video)))

(defun gecko--show-video (token)
  "Make the page that shows the video of the current page; TOKEN places it."
  (gecko--end-video)
  ;; The video goes with the page it is in.
  (add-hook 'kill-buffer-hook #'gecko--end-video nil t)
  (let ((source (current-buffer))
        (video (generate-new-buffer "*gecko video*")))
    (setq gecko--video video)
    (with-current-buffer video
      (gecko-mode)
      (setq gecko--id (format "s%d" (cl-incf gecko--last-page))
            gecko--private (buffer-local-value 'gecko--private source)
            gecko--video-of source
            ;; Gecko's name for where the session goes.
            gecko--session-settings `((pictureInPictureToken . ,token))
            ;; It is named after the page the video is in.
            gecko--name-function
            (lambda ()
              (format "*gecko video: %s*"
                      (string-remove-suffix
                       "*" (string-remove-prefix "*gecko: "
                                                 (buffer-name source))))))
      (gecko--rename)
      (puthash gecko--id video gecko--pages))
    (display-buffer video '(nil (category . gecko-video)))
    (gecko--open-session video)
    (with-current-buffer video (gecko--video-controls))))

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

(defvar-local gecko--video-player nil
  "The player of video.el's that stands for the video this page shows.")

(defun gecko--video-control (name &rest data)
  "Send the player of the video this page shows Gecko's message NAME with DATA."
  (gecko--event "GeckoView:PictureInPicture:Control"
                `((name . ,name) (data . ,(or data (make-hash-table))))))

(defun gecko--video-request (page operation argument)
  "Pass video.el's OPERATION with ARGUMENT on to the video PAGE shows."
  (when (buffer-live-p page)
    (with-current-buffer page
      (pcase operation
        ('play (gecko--video-control "Play"))
        ((or 'pause 'stop) (gecko--video-control "Pause"))
        ('seek (gecko--video-control
                "SetVideoTime"
                `(scrubberPosition
                  . ,(/ argument
                        (video-player-duration gecko--video-player)))
                `(wasPlaying
                  . ,(gecko--bool
                      (eq (video-player-state gecko--video-player)
                          'playing)))))
        ('volume (gecko--video-control "SetVolume" `(volume . ,argument)))
        ('muted (gecko--video-control (if argument "Mute" "Unmute")))
        ;; Gecko only has the one message for these.
        ('subtitles (gecko--video-control "ToggleTextTracks"))))))

(defun gecko--video-changed (name data)
  "Take in Gecko's message NAME with DATA about the video this page shows."
  (when gecko--video-player
    (pcase name
      ("Playing" (video-external-player-update gecko--video-player
                                               :state 'playing))
      ("Paused" (video-external-player-update gecko--video-player
                                              :state 'paused))
      ("Muting" (video-external-player-update gecko--video-player
                                              :muted t))
      ("Unmuting" (video-external-player-update gecko--video-player
                                                :muted nil))
      ("VolumeChange" (video-external-player-update
                       gecko--video-player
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
          gecko--video-player
          :duration duration
          :position (* duration (gethash "scrubberPosition" data))))))))

(defun gecko--video-controls ()
  "Give the page of a video the transport commands of video.el, if there."
  (when (require 'video nil t)
    (let ((page (current-buffer)))
      (setq gecko--video-player
            (video-external-player-create
             (lambda (operation argument)
               (gecko--video-request page operation argument))))
      (add-hook 'kill-buffer-hook
                (lambda () (video-player-close gecko--video-player))
                nil t)
      (video-transport-attach gecko--video-player
                              :quit-function #'gecko-picture-in-picture))))

(gecko--on "GeckoView:PictureInPicture:Launch"
           (lambda (_event data _message)
             (gecko--show-video (gethash "placementToken" data))))
(gecko--on "GeckoView:PictureInPicture:State"
           (lambda (_event data _message)
             (gecko--video-changed (gethash "name" data) (gethash "data" data))))
;; The video ended or left the page.
(gecko--on "GeckoView:PictureInPicture:Close"
           (lambda (&rest _) (gecko--end-video)))
(gecko--on '("GeckoView:PageTitleChanged" "GeckoView:LocationChange")
           (lambda (&rest _)
             (when (buffer-live-p gecko--video)
               (with-current-buffer gecko--video (gecko--rename)))))

(provide 'gecko-video)
;;; gecko-video.el ends here
