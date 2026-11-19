;;; host.el --- stand-in host inside Emacs  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; The counterpart of host.py for an Emacs whose Wayland backend can show
;; views: start Gecko, open one session, and show its picture over the
;; window of the buffer *gecko*.
;;
;;     emacs -Q -l host.el \
;;       --eval '(gecko-host-demo "OBJDIR/dist/bin/BINARY" "https://example.org")'
;;
;; The session follows the size of that window.  There is no input yet.

;;; Code:

(defconst gecko-host-settings
  '((sessionContextId . :null) (unsafeSessionContextId . :null)
    (userAgentOverride . :null) (userAgentMode . 0) (allowJavascript . t)
    (displayMode . 0) (viewportMode . 0) (useTrackingProtection . :false)
    (suspendMediaWhenInactive . :false))
  "Session settings; see host.py for why none may be left out.")

(defconst gecko-host-modules
  '((GeckoViewContent . t) (GeckoViewNavigation . t) (GeckoViewProgress . t)
    (GeckoViewScroll . t) (GeckoViewSettings . t) (GeckoViewTab . t)))

(defvar gecko-host--connection nil "The control channel to Gecko.")
(defvar gecko-host--buffer nil "The buffer whose window shows the session.")
(defvar gecko-host--view nil "The session's view number, once it is open.")
(defvar gecko-host--size nil "The session's size as (WIDTH . HEIGHT).")

(defun gecko-host--send (message)
  (process-send-string gecko-host--connection
                       (concat (json-serialize message) "\n")))

(defun gecko-host--rectangle ()
  "Return (FRAME LEFT TOP WIDTH HEIGHT) of the session's window, or nil."
  (when-let* ((window (get-buffer-window gecko-host--buffer t)))
    (pcase-let ((`(,left ,top ,right ,bottom) (window-body-pixel-edges window)))
      (list (window-frame window) left top (- right left) (- bottom top)))))

(defun gecko-host--place (&rest _)
  "Keep the view over the session's window and the session at its size."
  (when gecko-host--view
    (pcase (gecko-host--rectangle)
      (`(,frame ,left ,top ,width ,height)
       (wayland-view-show gecko-host--view frame left top width height)
       (unless (equal gecko-host--size (cons width height))
         (setq gecko-host--size (cons width height))
         (gecko-host--send `((t . "resize") (id . "s1")
                             (width . ,width) (height . ,height)))))
      (_ (wayland-view-hide gecko-host--view)))))

(defun gecko-host--receive (message)
  (pcase (gethash "t" message)
    ("opened"
     (setq gecko-host--view (gethash "view" message))
     (gecko-host--place))
    ("event"
     (when (equal (gethash "e" message) "GeckoView:PageTitleChanged")
       (with-current-buffer gecko-host--buffer
         (rename-buffer
          (format "*gecko: %s*" (gethash "title" (gethash "data" message)))
          t))))))

(defun gecko-host--filter (process chunk)
  (let ((lines (split-string (concat (process-get process 'pending) chunk)
                             "\n")))
    (process-put process 'pending (car (last lines)))
    (dolist (line (butlast lines))
      (gecko-host--receive (json-parse-string line)))))

(defun gecko-host--connected (url)
  (pcase-let ((`(,_frame ,_left ,_top ,width ,height) (gecko-host--rectangle)))
    (setq gecko-host--size (cons width height))
    (gecko-host--send `((t . "open") (id . "s1")
                        (width . ,width) (height . ,height)
                        (initData . ((settings . ,gecko-host-settings)
                                     (modules . ,gecko-host-modules)))))
    (gecko-host--send `((t . "event") (d . "view:s1") (e . "GeckoView:LoadUri")
                        (data . ((uri . ,url) (flags . 0)))))))

(defun gecko-host-demo (binary url)
  "Start the Gecko BINARY and show URL in the selected window."
  (let* ((directory (make-temp-file "gecko-host-" t))
         (control (expand-file-name "host.sock" directory))
         (frames (expand-file-name "frames.sock" directory))
         (profile (expand-file-name "profile" directory)))
    (make-directory profile)
    (setq gecko-host--buffer (get-buffer-create "*gecko*"))
    (pop-to-buffer-same-window gecko-host--buffer)
    (wayland-view-listen frames)
    (make-network-process
     :name "gecko-host" :family 'local :service control :server t
     :coding 'utf-8 :noquery t :filter #'gecko-host--filter
     :log (lambda (_server connection _message)
            (setq gecko-host--connection connection)
            (gecko-host--connected url)))
    (let ((process-environment
           `(,(concat "EMACS_GECKO_SOCKET=" control)
             ,(concat "EMACS_GECKO_FRAMES=" frames)
             "MOZ_HEADLESS=1" ,@process-environment)))
      (make-process :name "gecko" :buffer "*gecko-output*" :noquery t
                    :command (list (expand-file-name binary)
                                   "--profile" profile "--no-remote")))
    (add-hook 'window-state-change-functions #'gecko-host--place)))

;;; host.el ends here
