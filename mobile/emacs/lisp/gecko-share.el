;;; gecko-share.el --- Send tabs and open the ones that arrive  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Code:

(require 'gecko)

(defun gecko-share--choices (answer)
  "Return display names and device IDs from the Devices ANSWER."
  (let* ((devices (gethash "devices" answer))
         (names (mapcar (lambda (device) (gethash "name" device)) devices))
         (duplicates (/= (length names) (length (seq-uniq names)))))
    (mapcar (lambda (device)
              (let ((name (gethash "name" device)) (id (gethash "id" device)))
                (cons (if duplicates (format "%s (%s)" name id) name) id)))
            devices)))

(defun gecko-share--choose (choices)
  "Read a recipient from CHOICES and return its (NAME . ID) pair."
  (assoc (completing-read "Send tab to device: " choices nil t nil nil
                          (and (not (cdr choices)) (caar choices)))
         choices))

(defun gecko-share--dismiss-picker (prompt)
  "Quit PROMPT once any input nested inside it has finished."
  (when (and (innermost-minibuffer-p prompt)
             (minibuffer-innermost-command-loop-p prompt))
    (abort-recursive-edit)))

(defun gecko-share--picker (token choices)
  "Make a cancellable Effect to choose from CHOICES for send TOKEN."
  (appkit-effect-create
   :key token :input choices
   :start (lambda (_context input _observe resolve reject)
            ;; The minibuffer must run outside both the socket filter and the App pass.
            (let (prompt timer)
              (setq timer
                    (run-at-time
                     0 nil
                     (lambda ()
                       (unwind-protect
                           (condition-case err
                               (minibuffer-with-setup-hook
                                   (lambda () (setq prompt (current-buffer)))
                                 (funcall resolve (gecko-share--choose input)))
                             (quit (funcall resolve nil))
                             (error (funcall reject (error-message-string err))))
                         (setq prompt nil)
                         (cancel-timer timer)))))
              (appkit-cancellation-create
               :kind 'transport
               :cancel (lambda ()
                         (cancel-timer timer)
                         (when prompt
                           ;; Leave the App pass first. An unrelated recursive
                           ;; prompt can finish before ours becomes active again.
                           (setq timer (run-at-time 0 0.1 #'gecko-share--dismiss-picker
                                                    prompt)))))))
   :success (lambda (_input device) (list 'share 'selected token device))
   :failure (lambda (_input reason) (list 'share 'finished token reason))))

(defun gecko-share--open (tabs)
  "Open TABS, each (URI PRIVATE SENDER), in the background."
  (let ((gecko--announce-background-pages nil)
        senders)
    (pcase-dolist (`(,uri ,private ,sender) tabs)
      ;; GeckoSession.LOAD_FLAGS_EXTERNAL for a remote URL.
      (gecko--new-page 'background nil `((uri . ,uri) (flags . 4))
                       nil nil nil private)
      (when (and (stringp sender) (not (string-empty-p sender)))
        (cl-pushnew sender senders :test #'equal)))
    (message "Opened %d received tab%s%s in the background" (length tabs)
             (if (length= tabs 1) "" "s")
             (if senders (concat " from " (string-join (nreverse senders) ", ")) ""))))

(defun gecko-share--notice (notice)
  "Show NOTICE if supplied and release a Gecko kept alive to send tabs."
  (when notice (message "%s" notice))
  (when (hash-table-empty-p gecko--pages)
    ;; Close the App after this presentation Effect's pass has finished.
    (let ((connection gecko--connection))
      (run-at-time 0 nil (lambda ()
                           (when (eq connection gecko--connection)
                             (gecko--rest)))))))

(defun gecko-share--payload (url title private id)
  `((deviceId . ,id) (url . ,url) (title . ,title) (private . ,(gecko--bool private))))

(defun gecko-share--standalone (url title private)
  "Send URL when Gecko is used on its own, without the Appkit runtime."
  (unwind-protect
      (let* ((gecko--busy-functions (cons #'always gecko--busy-functions))
             (choices (gecko-share--choices (gecko--fetch "Emacs:Account:Devices" nil)))
             (connection gecko--connection))
        (unless choices (user-error "No other device on this account can receive tabs"))
        (when-let* ((device (gecko-share--choose choices)))
          (unless (and (eq connection gecko--connection) (process-live-p connection))
            (user-error "The Gecko session has closed"))
          (gecko--fetch "Emacs:Account:SendTab"
                        (gecko-share--payload url title private (cdr device)))
          (message "Sent tab to %s" (car device))))
    (gecko--rest)))

(defun gecko-share--done (model token notice)
  "Finish send TOKEN in MODEL, optionally displaying NOTICE."
  (appkit-next
   :model (plist-put (copy-sequence model) :tab-sends
                     (assq-delete-all token (copy-sequence (plist-get model :tab-sends))))
   :render appkit-render-none
   :commands (list (appkit-command-start-effect
                    (gecko-app-effect token #'gecko-share--notice notice)))))

(defun gecko-share--update (model message)
  "Handle a tab sharing MESSAGE for the running Gecko App."
  (pcase message
    (`(share request ,url ,title ,private)
     (let ((token (make-symbol "send-tab")))
       (appkit-next
        :model (plist-put (copy-sequence model) :tab-sends
                          (cons (list token url title private) (plist-get model :tab-sends)))
        :render appkit-render-none
        :commands
        (list (appkit-command-start-effect
               (gecko-app-ask token "Emacs:Account:Devices" nil
                              (lambda (answer)
                                (list 'share 'devices token (gecko-share--choices answer)))
                              (lambda (reason)
                                (list 'share 'finished token
                                      (format "Finding devices failed: %s" reason)))))))))
    (`(share received ,tabs)
     ;; Each delivery is an event, including two batches in the same App pass.
     (appkit-next :model model :render appkit-render-none
                  :commands (list (appkit-command-start-effect
                                   (gecko-app-effect (make-symbol "received-tabs")
                                                     #'gecko-share--open tabs)))))
    (`(share ,phase ,token ,value)
     (if-let* ((send (assq token (plist-get model :tab-sends))))
         (pcase phase
           ('devices
            (if value
                (appkit-next :model model :render appkit-render-none
                             :commands (list (appkit-command-start-effect
                                              (gecko-share--picker token value))))
              (gecko-share--done model token "No other device on this account can receive tabs")))
           ('selected
            (if (null value)
                (gecko-share--done model token nil)
              (pcase-let ((`(,_ ,url ,title ,private) send)
                          (`(,name . ,id) value))
                (appkit-next
                 :model model :render appkit-render-none
                 :commands
                 (list (appkit-command-start-effect
                        (gecko-app-ask
                         token "Emacs:Account:SendTab"
                         (gecko-share--payload url title private id)
                         (lambda (_) (list 'share 'finished token (format "Sent tab to %s" name)))
                         (lambda (reason)
                           (list 'share 'finished token (format "Sending the tab failed: %s" reason))))))))))
           ('finished (gecko-share--done model token value))
           (_ (appkit-next-reject "Unknown send result")))
       (appkit-next-reject "This tab is no longer being sent")))
    (_ (appkit-next-reject "Unknown tab sharing request"))))

(gecko--on "Emacs:Account:Tabs"
           (lambda (_event data _message)
             (when-let* ((tabs (cl-loop for tab across (gethash "tabs" data)
                                        for uri = (gethash "uri" tab)
                                        when (gecko--tab-url-p uri)
                                        collect (list uri (eq (gethash "private" tab) t)
                                                      (gethash "sender" tab)))))
               (if (featurep 'gecko-app)
                   (when-let* ((app (gecko-app-current)))
                     (appkit-app-post app (list 'share 'received tabs)))
                 (gecko-share--open tabs)))))

(provide 'gecko-share)
;;; gecko-share.el ends here
