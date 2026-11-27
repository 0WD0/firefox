;;; gecko-extensions.el --- Gecko's extensions  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; `gecko-extensions' lists Gecko's extensions (WebExtensions), and
;; `gecko-install-extension' installs one from a file, a URL or its page on
;; addons.mozilla.org, after asking whether to grant what it asks for, as
;; updates and extensions asking for more do too, and those a page of
;; addons.mozilla.org installs.  On the list's line or one read,
;; `gecko-toggle-extension' turns an extension on or off,
;; `gecko-toggle-extension-private' lets it into private sessions or not,
;; and `gecko-update-extension' and `gecko-uninstall-extension' update and
;; remove it.

;;; Code:

(require 'gecko)

(declare-function ffap-read-file-or-url "ffap" (prompt guess))
(defvar url-http-end-of-headers)

(defvar gecko--extensions nil
  "Gecko's extensions as it listed them last.
Each is a hash table; see exportExtension in GeckoViewWebExtension.sys.mjs.")

(defconst gecko--install-errors
  '((-1 . "network failure") (-2 . "the file is not the one expected")
    (-3 . "corrupt file") (-4 . "cannot write the file")
    (-5 . "not signed") (-8 . "not allowed from that site")
    (-10 . "blocked") (-11 . "incompatible") (-12 . "not an extension")
    (-13 . "only an administrator can install it") (-14 . "blocked"))
  "Why AddonManager could not install an extension, by its error code.")

(defun gecko--extension-request (event data what &optional done)
  "Ask Gecko's extension manager for EVENT with DATA, doing WHAT.
DONE gets the answer if it succeeds; otherwise say why WHAT failed."
  (gecko--request
   event data
   (lambda (answer ok)
     (cond
      (ok (when done (funcall done answer)))
      ((not (hash-table-p answer)) (message "%s failed: %s" what answer))
      ((eq (gethash "cancelledByUser" answer) t) (message "%s cancelled" what))
      (t (message "%s failed: %s" what
                  (alist-get (gethash "installError" answer)
                             gecko--install-errors
                             (format "error %s" (gethash "installError" answer)))))))))

(defun gecko--extension (field extension)
  "Return FIELD of the metadata of EXTENSION."
  (gethash field (gethash "metaData" extension)))

(defun gecko--extension-name (extension)
  (concat (gecko--extension "name" extension) " "
          (gecko--extension "version" extension)))

(defun gecko--list-extensions (&optional function)
  "Ask Gecko for its extensions, then update their list and call FUNCTION."
  (gecko--extension-request
   "GeckoView:WebExtension:List" :null "Listing extensions"
   (lambda (answer)
     (setq gecko--extensions (append (gethash "extensions" answer) nil))
     (when-let* ((buffer (get-buffer "*gecko extensions*")))
       (with-current-buffer buffer
         (setq tabulated-list-entries
               (mapcar #'gecko--extension-entry gecko--extensions))
         (tabulated-list-print t)))
     (when function
       (funcall function)))))

(defun gecko--extension-entry (extension)
  (let ((flags (append (gecko--extension "disabledFlags" extension) nil)))
    (list (gethash "webExtensionId" extension)
          (vector (gecko--extension "name" extension)
                  (gecko--extension "version" extension)
                  (cond ((eq (gecko--extension "enabled" extension) t) "on")
                        ((equal flags '("userDisabled")) "off")
                        (t (string-join (delete "userDisabled" flags) " ")))
                  (if (eq (gecko--extension "privateBrowsingAllowed"
                                            extension)
                          t)
                      "yes" "")
                  (gethash "webExtensionId" extension)))))

(define-derived-mode gecko-extensions-mode tabulated-list-mode "Extensions"
  "Major mode of the list of Gecko's extensions.
Reverting the buffer asks Gecko again."
  (setq tabulated-list-format [("Name" 30 t) ("Version" 12 nil) ("State" 12 t)
                               ("Private" 8 t) ("Id" 0 t)]
        tabulated-list-sort-key '("Name"))
  (add-hook 'tabulated-list-revert-hook #'gecko--list-extensions nil t)
  (tabulated-list-init-header))

(defun gecko-extensions ()
  "Show the list of Gecko's extensions."
  (interactive)
  (gecko--list-extensions)
  (with-current-buffer (get-buffer-create "*gecko extensions*")
    (unless (derived-mode-p 'gecko-extensions-mode)
      (gecko-extensions-mode))
    (pop-to-buffer (current-buffer))))

(defun gecko--read-extension (prompt)
  "Return the extension of the list's line, or one read with PROMPT."
  (if-let* ((id (and (derived-mode-p 'gecko-extensions-mode)
                     (tabulated-list-get-id))))
      (seq-find (lambda (extension)
                  (equal (gethash "webExtensionId" extension) id))
                gecko--extensions)
    (let (listed)
      (gecko--list-extensions (lambda () (setq listed t)))
      (with-timeout (5 (error "Gecko did not list its extensions"))
        (while (not listed)
          (accept-process-output gecko--connection 0.05)))
      (let ((extensions
             (mapcar (lambda (extension)
                       (cons (format "%s (%s)"
                                     (gecko--extension-name extension)
                                     (gethash "webExtensionId" extension))
                             extension))
                     gecko--extensions)))
        (unless extensions
          (user-error "Gecko has no extensions"))
        (cdr (assoc (completing-read prompt extensions nil t) extensions))))))

(defun gecko-extension-command (extension name)
  "Run the command NAME that EXTENSION, the id of one, declares.
That is what the key the extension suggests for it does in other
browsers, on the page that has the keyboard; here the page gets that key
only where it gets keys, and this command runs it from any key."
  (interactive
   (let (commands)
     (gecko--extension-request
      "Emacs:Extensions:Commands" :null "Listing the commands of extensions"
      (lambda (answer)
        (setq commands
              (or (mapcar
                   (lambda (command)
                     (cons (format "%s: %s%s" (gethash "title" command)
                                   (let ((description
                                          (gethash "description" command)))
                                     (if (stringp description) description
                                       (gethash "name" command)))
                                   (let ((key (gethash "shortcut" command)))
                                     (if (member key '("" :null)) ""
                                       (format " (%s)" key))))
                           (list (gethash "extension" command)
                                 (gethash "name" command))))
                   (gethash "commands" answer))
                  t))))
     (with-timeout (5 (error "Gecko did not list the commands"))
       (while (not commands)
         (accept-process-output gecko--connection 0.05)))
     (when (eq commands t)
       (user-error "No extension declares a command"))
     (cdr (assoc (completing-read "Command of an extension: " commands nil t)
                 commands))))
  (gecko--extension-request
   "Emacs:Extensions:RunCommand" `((extension . ,extension) (name . ,name))
   (format "The command %s" name)))

;; The buttons extensions have in other browsers' toolbars, and beside the
;; address for some pages only.  A button either tells its extension it
;; was clicked or opens a page of the extension's, its popup.

(defvar gecko--extension-popup nil "The page of the popup of an extension.")

(defun gecko--show-extension-popup (url)
  "Show the popup of an extension, the page at URL, for the current page."
  (when (buffer-live-p gecko--extension-popup)
    (kill-buffer gecko--extension-popup))
  (setq gecko--extension-popup
        (gecko--new-page 'popup nil `((uri . ,url) (flags . 0))
                         (current-buffer) url
                         ;; Gecko's name for such a session.
                         '((isExtensionPopup . t)))))

(defun gecko-extension-action (extension kind)
  "Click the button of EXTENSION, the id of one, for the current page.
KIND is \"BrowserAction\" for its button in the toolbar and
\"PageAction\" for the one beside the address.  If the button has a
popup, show it."
  (interactive
   (let (actions)
     (gecko--extension-request
      "Emacs:Extensions:Actions" :null "Listing the buttons of extensions"
      (lambda (answer)
        (setq actions
              (or (mapcar
                   (lambda (action)
                     (cons (format "%s%s" (gethash "title" action)
                                   (let ((badge (gethash "badge" action)))
                                     (if (equal badge "") ""
                                       (format " [%s]" badge))))
                           (list (gethash "extension" action)
                                 (gethash "kind" action))))
                   (gethash "actions" answer))
                  t))))
     (with-timeout (5 (error "Gecko did not list the buttons"))
       (while (not actions)
         (accept-process-output gecko--connection 0.05)))
     (when (eq actions t)
       (user-error "No extension has a button for this page"))
     (cdr (assoc (completing-read "Button of an extension: " actions nil t)
                 actions))))
  (let ((page (current-buffer)))
    (gecko--extension-request
     (format "GeckoView:%s:Click" kind) `((extensionId . ,extension))
     "The button"
     (lambda (popup)
       (when (and (stringp popup) (buffer-live-p page))
         (with-current-buffer page
           (gecko--show-extension-popup popup)))))))

;; An extension opens its popup itself too, and so does its key for the
;; button.
(gecko--on '("GeckoView:BrowserAction:OpenPopup" "GeckoView:PageAction:OpenPopup")
           (lambda (_event data _message)
             (let ((popup (gethash "popupUri" data)))
               (when (stringp popup)
                 (gecko--show-extension-popup popup)))))

;; The pages extensions have of their own: the one where an extension is
;; set up, and those it opens as other browsers' tabs.

(defun gecko-extension-options (extension)
  "Show the page where EXTENSION is set up."
  (interactive (list (gecko--read-extension "Options of: ")))
  (let ((url (gecko--extension "optionsPageURL" extension)))
    (unless (stringp url)
      (user-error "%s has no options" (gecko--extension "name" extension)))
    (gecko--show url 'foreground)))

;; An extension asks for that page itself too.
(gecko--on "GeckoView:WebExtension:OpenOptionsPage"
           (lambda (_event data message)
             (let ((id (gethash "extensionId" data)))
               (gecko--list-extensions
                (lambda ()
                  (gecko-extension-options
                   (seq-find (lambda (extension)
                               (equal (gethash "webExtensionId" extension) id))
                             gecko--extensions))
                  (gecko--reply message :null))))))
;; Gecko loads the address once the session is open.
(gecko--on "GeckoView:WebExtension:NewTab"
           (lambda (_event data message)
             (let ((properties (gethash "createProperties" data)))
               (gecko--new-page (if (eq (gethash "active" properties) :false)
                                    'background
                                  'foreground)
                                (gethash "newSessionId" data) nil nil
                                (gethash "url" properties)))
             (gecko--reply message t)))
(gecko--on "GeckoView:WebExtension:UpdateTab"
           (lambda (_event data message)
             (when (eq (gethash "active" (gethash "updateProperties" data)) t)
               (gecko--front (current-buffer)))
             (gecko--reply message :null)))
(gecko--on "GeckoView:WebExtension:CloseTab"
           (lambda (_event _data message)
             (gecko--reply message :null)
             (kill-buffer)))

(defun gecko--amo-page (url)
  "Return the name addons.mozilla.org gives the extension of the page URL."
  (and url
       (string-match "\\`https://addons\\.mozilla\\.org/\\(?:[^/]+/\\)*addon/\\([^/?#]+\\)"
                     url)
       (match-string 1 url)))

(defun gecko-install-extension (location)
  "Install the extension in the file or at the URL LOCATION.
LOCATION may be the extension's page on addons.mozilla.org too.  Gecko
asks first whether to grant what the extension asks for."
  (interactive
   (list (progn
           (require 'ffap)
           (ffap-read-file-or-url
            "Install extension from (file, URL or addons.mozilla.org page): "
            (or (and (gecko--amo-page gecko--url) gecko--url)
                (thing-at-point 'url))))))
  (if-let* ((name (gecko--amo-page location)))
      (url-retrieve
       (format "https://addons.mozilla.org/api/v5/addons/addon/%s/"
               (url-hexify-string name))
       (lambda (status)
         (let ((failure (plist-get status :error))
               (file (progn (goto-char url-http-end-of-headers)
                            (ignore-errors
                              (gethash "url" (gethash "file" (gethash "current_version"
                                                                      (json-parse-buffer))))))))
           (kill-buffer)
           (if file
               (gecko-install-extension file)
             (message "addons.mozilla.org has no file for %s%s" name
                      (if failure (format ": %S" failure) "")))))
       nil t t)
    (gecko--extension-request
     "GeckoView:WebExtension:Install"
     `((locationUri . ,(if (string-match-p "\\`[a-z]+://" location)
                           location
                         (url-encode-url
                          (concat "file://" (expand-file-name location)))))
       (installId . ,(format "%x" (random)))
       (installMethod . "manager"))
     (format "Installing %s" location))))

(defun gecko-uninstall-extension (extension)
  "Remove EXTENSION and what it keeps."
  (interactive (list (gecko--read-extension "Uninstall extension: ")))
  (let ((name (gecko--extension-name extension)))
    (when (y-or-n-p (format "Remove %s and what it keeps? " name))
      (gecko--extension-request
       "GeckoView:WebExtension:Uninstall"
       `((webExtensionId . ,(gethash "webExtensionId" extension)))
       (format "Removing %s" name)
       (lambda (_) (message "Removed %s" name))))))

(defun gecko-toggle-extension (extension)
  "Turn EXTENSION off if it is on, or on."
  (interactive (list (gecko--read-extension "Turn on or off: ")))
  (let ((on (eq (gecko--extension "enabled" extension) t))
        (name (gecko--extension-name extension)))
    (gecko--extension-request
     (if on "GeckoView:WebExtension:Disable" "GeckoView:WebExtension:Enable")
     `((webExtensionId . ,(gethash "webExtensionId" extension))
       (source . "user"))
     (format "Turning %s %s" (if on "off" "on") name)
     (lambda (_) (message "%s is %s" name (if on "off" "on"))))))

(defun gecko-toggle-extension-private (extension)
  "Let EXTENSION run in private sessions, or stop it from."
  (interactive (list (gecko--read-extension "In private sessions: ")))
  (let ((allowed (not (eq (gecko--extension "privateBrowsingAllowed"
                                            extension)
                          t)))
        (name (gecko--extension-name extension)))
    (gecko--extension-request
     "GeckoView:WebExtension:SetPBAllowed"
     `((extensionId . ,(gethash "webExtensionId" extension))
       (allowed . ,(if allowed t :false)))
     (format "Changing %s" name)
     (lambda (_)
       (message "%s %s in private sessions" name (if allowed "runs" "stays out"))
       (gecko--list-extensions)))))

(defun gecko-update-extension (extension)
  "Update EXTENSION, if there is a newer version where it came from."
  (interactive (list (gecko--read-extension "Update extension: ")))
  (let ((name (gecko--extension-name extension)))
    (gecko--extension-request
     "GeckoView:WebExtension:Update"
     `((webExtensionId . ,(gethash "webExtensionId" extension)))
     (format "Updating %s" name)
     (lambda (answer)
       (if (hash-table-p answer)
           (message "Updated %s to %s" name
                    (gecko--extension "version" (gethash "extension" answer)))
         (message "%s is up to date" name))))))

(defun gecko--extension-ask (event data callback)
  "Ask whether to grant what an extension asks for in Gecko's EVENT.
DATA is the event's, and CALLBACK Gecko's for the answer."
  (let* ((install (equal event "GeckoView:WebExtension:InstallPrompt"))
         (update (equal event "GeckoView:WebExtension:UpdatePrompt"))
         (extension (gethash "extension" data))
         (permissions (gethash "permissions" data))
         (name (if extension
                   (gecko--extension-name extension)
                 (let ((id (gethash "extensionId" data)))
                   (or (seq-some (lambda (known)
                                   (and (equal (gethash "webExtensionId" known) id)
                                        (gecko--extension-name known)))
                                 gecko--extensions)
                       id))))
         (asked
          (cond
           (install `(("What it may do" . ,permissions)
                      ("Sites" . ,(gethash "origins" data))
                      ("Data it collects" . ,(gethash "dataCollectionPermissions" data))))
           (update `(("What it may do now too" . ,(gethash "newPermissions" data))
                     ("Sites now too" . ,(gethash "newOrigins" data))
                     ("Data it collects now too"
                      . ,(gethash "newDataCollectionPermissions" data))))
           (t `(("What it may do" . ,(gethash "permissions" permissions))
                ("Sites" . ,(gethash "origins" permissions))
                ("Data it collects" . ,(gethash "data_collection" permissions))))))
         (buffer (get-buffer-create "*gecko extension asks*"))
         window allow)
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert name "\n")
        (pcase-dolist (`(,heading . ,items) asked)
          (when (and (sequencep items) (length> items 0))
            (insert "\n" heading ":\n")
            (seq-doseq (item items)
              (insert "  " item "\n"))))
        (when (= (count-lines (point-min) (point-max)) 1)
          (insert "\nIt asks for nothing.\n")))
      (special-mode))
    (setq window (display-buffer buffer '(display-buffer-below-selected
                                          (window-height . fit-window-to-buffer))))
    (unwind-protect
        (setq allow (condition-case nil
                        (let ((use-dialog-box nil))
                          (y-or-n-p (format (cond (install "Install %s? ")
                                                  (update "Update %s? ")
                                                  (t "Let %s do this? "))
                                            name)))
                      (quit nil)))
      (when (window-live-p window)
        (quit-window t window)))
    (gecko--send
     `((t . "reply") (cb . ,callback) (ok . t)
       (data . ((allow . ,(if allow t :false))
                ;; As Firefox's checkboxes start: neither.
                ,@(and install '((privateBrowsingAllowed . :false)
                                 (isTechnicalAndInteractionDataGranted
                                  . :false)))))))))

(gecko--on '("GeckoView:WebExtension:InstallPrompt"
             "GeckoView:WebExtension:UpdatePrompt"
             "GeckoView:WebExtension:OptionalPrompt")
           (lambda (event data message)
             (run-at-time 0 nil #'gecko--extension-ask event data
                          (gethash "cb" message))))
;; Whether a command of the host's or a page asked for it.
(gecko--on "GeckoView:WebExtension:OnInstalled"
           (lambda (_event data _message)
             (message "Installed %s"
                      (gecko--extension-name (gethash "extension" data)))))
;; Of an extension a page installs.
(gecko--on "GeckoView:WebExtension:OnInstallationFailed"
           (lambda (_event data _message)
             (message "Installing %s failed: %s" (gethash "addonName" data)
                      (alist-get (gethash "error" data) gecko--install-errors
                                 (format "error %s" (gethash "error" data))))))
(gecko--on '("GeckoView:WebExtension:OnInstalled"
             "GeckoView:WebExtension:OnUninstalled"
             "GeckoView:WebExtension:OnEnabled"
             "GeckoView:WebExtension:OnDisabled"
             "GeckoView:WebExtension:OnOptionalPermissionsChanged")
           (lambda (&rest _) (gecko--list-extensions)))

(provide 'gecko-extensions)
;;; gecko-extensions.el ends here
