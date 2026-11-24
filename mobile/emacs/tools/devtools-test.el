;;; devtools-test.el --- DevTools connect to Gecko  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test devtools'.  The client is the
;; test, which speaks the DevTools protocol as a desktop Firefox's
;; about:debugging does: packets of JSON, each after its length and a
;; colon.

;;; Code:

(require 'gecko-test)

(defvar devtools-test--client nil "The connection to Gecko's DevTools server.")
(defvar devtools-test--input "" "What came from it that is not a packet yet.")
(defvar devtools-test--packets nil "The packets that came, latest first.")

(defun devtools-test--filter (_process output)
  "Take the packets from OUTPUT."
  (setq devtools-test--input (concat devtools-test--input output))
  (while (and (string-match "\\`\\([0-9]+\\):" devtools-test--input)
              (<= (+ (match-end 0) (string-to-number
                                    (match-string 1 devtools-test--input)))
                  (length devtools-test--input)))
    (let ((end (+ (match-end 0)
                  (string-to-number (match-string 1 devtools-test--input)))))
      (push (json-parse-string
             (decode-coding-string
              (substring devtools-test--input (match-end 0) end) 'utf-8)
             :object-type 'alist :array-type 'list)
            devtools-test--packets)
      (setq devtools-test--input (substring devtools-test--input end)))))

(defun devtools-test--connect ()
  "Connect to Gecko's DevTools server anew; return nil if none listens."
  (when devtools-test--client
    (delete-process devtools-test--client))
  (setq devtools-test--input "" devtools-test--packets nil)
  (setq devtools-test--client
        (ignore-errors
          (make-network-process
           :name "devtools-test" :host "127.0.0.1"
           :service gecko-remote-debugging-port :coding 'binary
           :noquery t :filter #'devtools-test--filter))))

(defun devtools-test--asked ()
  "Return the question Emacs asks, connecting first if not connected."
  (unless (process-live-p devtools-test--client)
    (devtools-test--connect))
  (and (minibufferp (window-buffer))
       (string-match-p "debug Gecko" (minibuffer-prompt))
       t))

(defun devtools-test--send (packet)
  "Send PACKET, an alist, to Gecko's DevTools server."
  (let ((json (encode-coding-string (json-serialize packet) 'utf-8)))
    (process-send-string devtools-test--client
                         (format "%d:%s" (length json) json))))

(defun devtools-test--answer (type)
  "Return the latest packet of TYPE, or the latest with no type for nil."
  (seq-find (lambda (packet) (equal (alist-get 'type packet) type))
            devtools-test--packets))

(defun devtools-test--abstract-p ()
  "Return whether Gecko listens on the abstract socket of Android's GeckoView.
Any process can connect to one."
  (let ((gecko (seq-find (lambda (process) (equal (process-name process) "gecko"))
                         gecko--processes)))
    (string-match-p (format "@firefox-debugger-socket .*pid=%d,"
                            (process-id gecko))
                    (shell-command-to-string "ss -xlp"))))

(defun devtools-test--console ()
  "Return the console actor of the page's target, once it came."
  (seq-some (lambda (packet)
              (alist-get 'consoleActor (alist-get 'frame packet)))
            devtools-test--packets))

(gecko-test-run
 '(;; Nothing listens until the mode is on.  The questions are answered
   ;; from the keyboard, in the minibuffer.
   ((setq gecko-remote-debugging-port (+ 20000 (random 20000))
          use-dialog-box nil)
    (((devtools-test--connect) . nil)
     ((devtools-test--abstract-p) . nil)))
   ;; Then a connection is asked about.
   ((gecko-remote-debugging-mode 1)
    (((devtools-test--asked) . t)
     ((devtools-test--abstract-p) . nil)))
   ;; Allowed, it is greeted, and finds the page.
   ((gecko-test-feed-string (kbd "yes RET"))
    (((alist-get 'applicationType (devtools-test--answer nil)) . "browser")))
   ((devtools-test--send '((to . "root") (type . "listTabs")))
    (((equal (mapcar (lambda (tab) (alist-get 'url tab))
                     (alist-get 'tabs (devtools-test--answer nil)))
             (list (gecko-test-local 'gecko--url)))
      . t))
    :within 10)
   ;; Its target runs what the console is given in it, as a toolbox does.
   ((devtools-test--send
     `((to . ,(alist-get 'actor (car (alist-get 'tabs (devtools-test--answer nil)))))
       (type . "getTarget")))
    (((stringp (devtools-test--console)) . t)))
   ((devtools-test--send `((to . ,(devtools-test--console))
                           (type . "evaluateJSAsync") (text . "document.title")))
    (((alist-get 'result (devtools-test--answer "evaluationResult"))
      . "Wombat field notes")))
   ;; Denied, it is closed.
   ((devtools-test--connect)
    (((devtools-test--asked) . t)))
   ((gecko-test-feed-string (kbd "no RET"))
    (((process-status devtools-test--client) . closed)
     ((devtools-test--answer nil) . nil)))
   ;; With the mode off nothing listens again.
   ((gecko-remote-debugging-mode -1)
    (((devtools-test--connect) . nil)))))

;;; devtools-test.el ends here
