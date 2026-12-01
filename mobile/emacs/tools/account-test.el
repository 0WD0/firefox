;;; account-test.el --- send and receive tabs in gecko.el  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Code:

(require 'gecko-test)
(require 'gecko-app)

(defvar account-test--devices [])
(defvar account-test--hold-devices nil)
(defvar account-test--device-callback nil)
(defvar account-test--send-callbacks nil)
(defvar account-test--sent nil)
(defvar account-test--loads nil)
(defvar account-test--closed-app nil)
(defvar account-test--late-prompt nil)
(defvar account-test--other-input nil)

(defun account-test--deliver-devices (callback)
  "Deliver the current device list to CALLBACK."
  (let ((answer (make-hash-table :test #'equal)))
    (puthash "devices" account-test--devices answer)
    (funcall callback answer t)))

(defun account-test--catch-late-prompt ()
  "Record and answer a stale picker so the rest of the test can run."
  (setq account-test--late-prompt (minibuffer-prompt))
  (gecko-test-feed-string (kbd "Phone SPC (first) RET")))

(defun account-test--other-prompt ()
  "Read unrelated input while the device picker is open."
  (let ((enable-recursive-minibuffers t))
    (setq account-test--other-input (read-string "Other input: "))))

(defun account-test--request (request event data callback)
  "Answer device requests locally and pass other events to REQUEST."
  (pcase event
    ("Emacs:Account:Devices"
     (if account-test--hold-devices
         (setq account-test--device-callback callback)
       (account-test--deliver-devices callback)))
    ("Emacs:Account:SendTab"
     (push data account-test--sent)
     (push callback account-test--send-callbacks))
    (_ (funcall request event data callback))))

(defun account-test--received ()
  "Deliver a batch as it would arrive from Gecko's runtime."
  (let* ((url (gecko-test-local 'gecko--url))
         (tabs (vector `((uri . ,(concat url "?normal")) (sender . "Phone"))
                       `((uri . ,(concat url "?private")) (private . t))
                       '((uri . "about:config"))))
         (message `((t . "event") (d . "") (e . "Emacs:Account:Tabs")
                    (data . ((tabs . ,tabs))))))
    (gecko--receive (json-parse-string (json-serialize message)))))

(defun account-test--notice-p (text)
  "Return whether TEXT has been reported by Emacs."
  (with-current-buffer (messages-buffer)
    (save-excursion
      (goto-char (point-max))
      (and (search-backward text nil t) t))))

(gecko-test-run
 '(;; A real device-list request in the fresh profile reaches the account
   ;; service, which tells the user to sign in.
   ((call-interactively #'gecko-send-tab-to-device)
    (((account-test--notice-p "Finding devices failed: Error: Sign in") . t)))
   ;; A configured account with no compatible recipients has no picker.
   ((progn
      (advice-add 'gecko--request :around #'account-test--request)
      (call-interactively #'gecko-send-tab-to-device))
    (((account-test--notice-p "No other device") . t)
     (account-test--sent . nil)))
   ;; Both a named and an unknown sender can send tabs in the same batch.
   ;; The private session must not see the regular session's cookie.
   ((progn
      (advice-add 'gecko--event :before
                  (lambda (event data)
                    (when (equal event "GeckoView:LoadUri")
                      (push (alist-get 'flags data) account-test--loads))))
      (account-test--received))
    (((hash-table-count gecko--pages) . 3)
     ((eq (window-buffer) (gecko-test-buffer)) . t)
     ((gecko-test-page "cookie" (gecko-test-buffer 2)) . "account_test=normal")
     ((gecko-test-page "cookie" (gecko-test-buffer 3)) . "")
     (account-test--loads . (4 4))
     ((account-test--notice-p "Opened 2 received tabs") . t))
    :within 15)
   ((gecko-sleep (gecko-test-buffer 3))
    (((gecko-test-local 'gecko--asleep (gecko-test-buffer 3)) . t)))
   ((switch-to-buffer (gecko-test-buffer 3))
    (((gecko-test-local 'gecko--asleep (gecko-test-buffer 3)) . nil)
     ((integerp (gecko-test-local 'gecko--view (gecko-test-buffer 3))) . t)))
   ;; Reload to inspect the cookie in the new session, independently of
   ;; the title supplied by restored session history.
   ((gecko-open (concat (gecko-test-local 'gecko--url) "?awake"))
    (((gecko-test-page "query" (gecko-test-buffer 3)) . "?awake")
     ((gecko-test-page "cookie" (gecko-test-buffer 3)) . "")))
   ;; Choose the second of two identically named devices by its id.
   ((progn
      (setq account-test--devices
            (json-parse-string
             "[{\"id\":\"first\",\"name\":\"Phone\",\"type\":\"mobile\"},
               {\"id\":\"second\",\"name\":\"Phone\",\"type\":\"mobile\"}]"))
      (call-interactively #'gecko-send-tab-to-device))
    (((minibufferp (window-buffer)) . t)))
   ((gecko-test-feed-string (kbd "Phone SPC (second) RET"))
    (((alist-get 'deviceId (car account-test--sent)) . "second")
     ((string-suffix-p "?awake" (alist-get 'url (car account-test--sent))) . t)
     ((equal (alist-get 'title (car account-test--sent)) gecko--title) . t)
     ((alist-get 'private (car account-test--sent)) . t)
     ((account-test--notice-p "Sent tab to") . nil)))
   ;; Submit a second tab while the first still awaits an answer. Complete
   ;; the later send first, then deliver the first send's success.
   ((progn
      (switch-to-buffer (gecko-test-buffer))
      (call-interactively #'gecko-send-tab-to-device))
    (((minibufferp (window-buffer)) . t)))
   ((gecko-test-feed-string (kbd "Phone SPC (first) RET"))
    (((alist-get 'deviceId (car account-test--sent)) . "first")
     ((alist-get 'private (car account-test--sent)) . :false)
     ((length account-test--send-callbacks) . 2)))
   ((funcall (pop account-test--send-callbacks) "Device disconnected" nil)
    (((account-test--notice-p "Device disconnected") . t)
     ((account-test--notice-p "Sent tab to") . nil)))
   ((funcall (pop account-test--send-callbacks) nil t)
    (((account-test--notice-p "Sent tab to Phone (second)") . t)))
   ;; A device lookup belongs to the App that asked for it. Its callback
   ;; arrives only after a new App is using the same running Gecko.
   ((progn
      (setq account-test--hold-devices t
            account-test--closed-app (gecko-app))
      (call-interactively #'gecko-send-tab-to-device))
    (((functionp account-test--device-callback) . t)))
   ((progn
      (appkit-app-close account-test--closed-app)
      (gecko-app)
      (add-hook 'minibuffer-setup-hook #'account-test--catch-late-prompt)
      (account-test--deliver-devices account-test--device-callback))
    (((appkit-app-live-p account-test--closed-app) . nil)
     ((appkit-app-live-p (gecko-app)) . t)
     ((eq (gecko-app) account-test--closed-app) . nil)
     (account-test--late-prompt . nil)
     ((length account-test--sent) . 2))
    :settle 0.5)
   ;; The replacement can discover devices and send a new tab.
   ((progn
      (remove-hook 'minibuffer-setup-hook #'account-test--catch-late-prompt)
      (setq account-test--hold-devices nil
            account-test--devices (json-parse-string
                                   "[{\"id\":\"new\",\"name\":\"Laptop\"}]"))
      (call-interactively #'gecko-send-tab-to-device))
    (((minibufferp (window-buffer)) . t)))
   ((gecko-test-feed-string (kbd "Laptop RET"))
    (((alist-get 'deviceId (car account-test--sent)) . "new")
     ((length account-test--sent) . 3)))
   ((funcall (pop account-test--send-callbacks) nil t)
    (((account-test--notice-p "Sent tab to Laptop") . t)))
   ;; Closing the App while the picker is reading dismisses the picker,
   ;; after the user's unrelated nested minibuffer returns normally.
   ((call-interactively #'gecko-send-tab-to-device)
    (((minibuffer-depth) . 1)))
   ((run-at-time 0 nil #'account-test--other-prompt)
    (((minibuffer-depth) . 2)
     ((minibuffer-prompt) . "Other input: ")))
   ((appkit-app-close (gecko-app))
    (((minibuffer-depth) . 2)
     ((minibuffer-prompt) . "Other input: ")))
   ((gecko-test-feed-string (kbd "still-here RET"))
    ((account-test--other-input . "still-here")
     ((minibuffer-depth) . 0)
     ((length account-test--sent) . 3)))))

;;; account-test.el ends here
