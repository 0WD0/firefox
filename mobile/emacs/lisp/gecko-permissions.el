;;; gecko-permissions.el --- What pages may do  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; What a page asks to be allowed is asked in the minibuffer, and Gecko
;; remembers the answer for the site: where the user is, notifications, a
;; camera or a microphone, the clipboard.  `gecko-forget-permissions'
;; forgets the answers of the page's site.

;;; Code:

(require 'gecko)
(require 'gecko-prompts)

(defvar-local gecko--recording nil
  "The devices the page records from: \"camera\", \"microphone\".")

(defconst gecko--permissions
  '(("geolocation" . "know where you are")
    ("desktop-notification" . "show notifications")
    ("persistent-storage" . "keep its data when space runs short")
    ("xr" . "use virtual reality devices")
    ("midi" . "use MIDI devices")
    ("midi-sysex" . "use MIDI devices, and reprogram them")
    ("media-key-system-access" . "play protected media")
    ("screen-wake-lock" . "keep the screen on"))
  "What a page asks for with each of Gecko's permissions, to finish
\"Let the page ...\".")

(defun gecko--permission (data callback)
  "Answer the request DATA of the page for a permission through CALLBACK.
The answer is 1 to allow and 2 to block, which Gecko remembers for the
site, or 0 for neither."
  (pcase (gethash "perm" data)
    ;; As Firefox starts out: no sound that was not asked for.
    ("autoplay-media-audible" (gecko--answer callback 2))
    ("autoplay-media-inaudible" (gecko--answer callback 1))
    (permission
     ;; Gecko asks every time, and leaves it to who answers to know the
     ;; answer it was told to remember.
     (let ((page (current-buffer)))
       (gecko--request
        "GeckoView:GetPermissionsByURI"
        `((uri . ,(gethash "uri" data))
          (privateBrowsingId . ,(if (eq (gethash "privateMode" data) t) 1 0)))
        (lambda (answer _ok)
          (if-let* ((known (seq-find
                            (lambda (known)
                              (and (equal (gethash "perm" known) permission)
                                   (memq (gethash "value" known) '(1 2))))
                            (gethash "permissions" answer))))
              (gecko--answer callback (gethash "value" known))
            (when (buffer-live-p page)
              (with-current-buffer page
                (gecko--later
                 (gethash "requestId" data)
                 (lambda ()
                   (gecko--choice
                    (if (equal permission "storage-access")
                        (format "%sLet %s use its cookies on this site?"
                                (gecko--site (gethash "uri" data))
                                (gethash "thirdPartyOrigin" data))
                      (format "%sLet the page %s?"
                              (gecko--site (gethash "uri" data))
                              (alist-get permission gecko--permissions
                                         (format "have \"%s\"" permission)
                                         nil #'equal)))
                    '(("allow" . 1) ("block" . 2) ("not now" . 0))))
                 callback 0))))))))))

(defun gecko--media (data callback)
  "Answer the request DATA of the page for a camera or microphone.
CALLBACK takes the devices it may use, or nothing."
  (gecko--later
   'media
   (lambda ()
     (let* ((pick
             (lambda (key what)
               (let ((sources (gethash key data)))
                 (and (vectorp sources)
                      (let* ((names (gecko--distinct
                                     (seq-map (lambda (source)
                                                (gethash "name" source))
                                              sources)))
                             (name (if (cdr names)
                                       (completing-read
                                        (format "%sWhich %s: "
                                                (gecko--site) what)
                                        names nil t)
                                     (car names))))
                        (list key what name
                              (gethash "id" (aref sources
                                                  (seq-position names name)))))))))
            (devices (delq nil (list (funcall pick "video" "camera")
                                     (funcall pick "audio" "microphone")))))
       (and (gecko--choice
             (format "%sLet the page use %s?" (gecko--site)
                     (mapconcat (pcase-lambda (`(,_ ,what ,name ,_))
                                  (format "the %s %s" what name))
                                devices " and "))
             '(("allow" . t) ("block")))
            (mapcar (pcase-lambda (`(,key ,_ ,_ ,id)) (cons (intern key) id))
                    devices))))
   callback))

(defun gecko-forget-permissions ()
  "Forget what the page's site was allowed and blocked, to be asked again."
  (interactive)
  (let ((site (gecko--site)))
    (gecko--request
     "GeckoView:GetPermissionsByURI"
     `((uri . ,gecko--url) (privateBrowsingId . ,(if gecko--private 1 0)))
     (lambda (answer _ok)
       (let ((permissions (gethash "permissions" answer)))
         (seq-doseq (permission permissions)
           (gecko--send
            `((t . "event") (d . "") (e . "GeckoView:SetPermission")
              (data . ((principal . ,(gethash "principal" permission))
                       (perm . ,(gethash "perm" permission))
                       (newValue . 0)
                       (privateMode . ,(gethash "privateMode" permission)))))))
         (message "%sForgot %d answer%s" site (length permissions)
                  (if (= (length permissions) 1) "" "s")))))))

(gecko--on "GeckoView:ContentPermission"
           (lambda (_event data message)
             (gecko--permission data (gethash "cb" message))))
(gecko--on "GeckoView:MediaPermission"
           (lambda (_event data message)
             (gecko--media data (gethash "cb" message))))
;; Android's own permission for what the page was just allowed.
(gecko--on "GeckoView:AndroidPermission"
           (lambda (_event _data message) (gecko--reply message t)))
(gecko--on "GeckoView:MediaRecordingStatusChanged"
           (lambda (_event data _message)
             (let ((devices (mapcar (lambda (device) (gethash "type" device))
                                    (seq-filter
                                     (lambda (device)
                                       (equal (gethash "status" device)
                                              "recording"))
                                     (gethash "devices" data)))))
               (unless (equal devices gecko--recording)
                 (setq gecko--recording devices)
                 (message "%sThe page %s" (gecko--site)
                          (if devices
                              (concat "is recording from the "
                                      (string-join devices " and "))
                            "stopped recording"))))))
(gecko--on "GeckoView:ClipboardPermissionRequest"
           (lambda (_event _data message)
             (gecko--later
              'clipboard
              (lambda ()
                (and (y-or-n-p (format "%sLet the page read the clipboard? "
                                       (gecko--site)))
                     ;; Gecko's clipboard is its own; it reads what Emacs
                     ;; would yank.
                     (progn (gecko--send-clipboard) t)))
              (gethash "cb" message) :false)))
(gecko--on "GeckoView:DismissClipboardPermissionRequest"
           (lambda (&rest _) (gecko--dismiss 'clipboard)))

(provide 'gecko-permissions)
;;; gecko-permissions.el ends here
