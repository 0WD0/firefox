;;; devtools-test.el --- DevTools connect to Gecko  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; A test for gecko-test.el: `tools/test devtools'.  The page comes from
;; a server, as links of the web are to come from one.  The page's toolbox
;; and about:debugging are pages, which say in their titles that they
;; came.  For remote debugging the client is the test, which speaks the
;; DevTools protocol as a desktop Firefox's about:debugging does: packets
;; of JSON, each after its length and a colon.  Through it the test makes
;; a menu in the window of the page, as the DevTools make theirs, a popup
;; that shows over the page.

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

(defun devtools-test--toolboxes ()
  "Return the titles of the pages that are toolboxes."
  (cl-loop for page being the hash-values of gecko--pages
           when (string-prefix-p "about:devtools-toolbox"
                                 (buffer-local-value 'gecko--url page))
           collect (buffer-local-value 'gecko--title page)))

(defun devtools-test--console ()
  "Return the console actor of the target that came last."
  (seq-some (lambda (packet)
              (alist-get 'consoleActor (or (alist-get 'frame packet)
                                           (alist-get 'process packet))))
            devtools-test--packets))

(defun devtools-test--process ()
  "Return the descriptor of Gecko's main process, once it came."
  (seq-some (lambda (packet)
              (alist-get 'actor (alist-get 'processDescriptor packet)))
            devtools-test--packets))

(defun devtools-test--evaluate (text)
  "Have the console of the target that came last evaluate TEXT."
  (devtools-test--send `((to . ,(devtools-test--console))
                         (type . "evaluateJSAsync") (text . ,text))))

(defun devtools-test--opened (end)
  "Return whether a page whose address ends in END is open."
  (and (seq-find (lambda (page)
                   (string-suffix-p end (buffer-local-value 'gecko--url page)))
                 (hash-table-values gecko--pages))
       t))

(defun devtools-test--in-window (js)
  "Return JS run with `w', the window of the page."
  (format "{ const w = [...Services.wm.getEnumerator('navigator:geckoview')]
  .find(w => w.browser.currentURI.spec == '%s');
%s }" (gecko-test-local 'gecko--url) js))

(defun devtools-test--window (js)
  "Have Gecko run JS with `w', the window of the page."
  (devtools-test--evaluate (devtools-test--in-window js)))

(defun devtools-test--ask (js)
  "Return what JS, with `w' the window of the page, came to when last run,
and run it again."
  (let ((text (devtools-test--in-window js)))
    (prog1 (alist-get 'result
                      (seq-find (lambda (packet)
                                  (equal (alist-get 'input packet) text))
                                devtools-test--packets))
      (devtools-test--evaluate text))))

(defconst devtools-test--open-menu
  "if (!w.menu) {
  const d = w.document;
  const item = d.createXULElement('menuitem');
  item.setAttribute('label', 'Wombat');
  item.style.cssText = 'appearance: none; background: rgb(0, 255, 0);'
    + ' min-width: 160px';
  item.addEventListener('command', () => w.heard.push('command'));
  w.menu = d.createXULElement('menupopup');
  w.menu.append(item);
  for (const type of ['popupshown', 'popuphidden'])
    w.menu.addEventListener(type, () => w.heard.push(type));
  d.documentElement.append(d.createXULElement('popupset'));
  d.querySelector('popupset').append(w.menu);
}
w.heard = [];
w.menu.openPopup(w.browser, 'overlap', 40, 40);"
  "What opens the test's menu over the page, at 40, 40 of it.")

(defun devtools-test--heard ()
  "Return what the menu heard when last asked, and ask again."
  (devtools-test--ask "w.heard.join()"))

(defun devtools-test--pixel (x y)
  "Return the colour at X, Y of the page."
  (pcase-let ((`(,left ,top . ,_)
               (window-body-pixel-edges (get-buffer-window (gecko-test-buffer)))))
    (gecko-test-pixel (+ left x) (+ top y))))

(gecko-test-run
 '(;; The page's toolbox is a page beside it, which comes again.
   ((gecko-devtools)
    (((devtools-test--toolboxes) . ("Toolbox - Tab / Wombat field notes"))
     ((length (window-list)) . 2))
    :within 20)
   ((progn (select-window (get-buffer-window (gecko-test-buffer)))
           (gecko-devtools))
    (((devtools-test--toolboxes) . ("Toolbox - Tab / Wombat field notes"))
     ((string-prefix-p "about:devtools-toolbox" gecko--url) . t)))
   ;; The pages of the DevTools are pages.
   ((gecko-browse "about:debugging#/runtime/this-firefox")
    (((buffer-local-value 'gecko--title (window-buffer))
      . "Debugging - Runtime / this-firefox")))
   ;; Nothing listens until the mode is on.  The questions are answered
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
    (((and (member (gecko-test-local 'gecko--url)
                   (mapcar (lambda (tab) (alist-get 'url tab))
                           (alist-get 'tabs (devtools-test--answer nil))))
           t)
      . t))
    :within 10)
   ;; Its target runs what the console is given in it, as a toolbox does.
   ((devtools-test--send
     `((to . ,(alist-get 'actor
                         (seq-find (lambda (tab)
                                     (equal (alist-get 'url tab)
                                            (gecko-test-local 'gecko--url)))
                                   (alist-get 'tabs (devtools-test--answer nil)))))
       (type . "getTarget")))
    (((stringp (devtools-test--console)) . t)))
   ((devtools-test--evaluate "document.title")
    (((alist-get 'result (devtools-test--answer "evaluationResult"))
      . "Wombat field notes")))
   ;; The DevTools open links in pages, as the desktop's windows do: those
   ;; of the front end, and those of the web that a page of no site may
   ;; load, and not as the DevTools.
   ((devtools-test--send '((to . "root") (type . "getProcess") (id . 0)))
    (((stringp (devtools-test--process)) . t)))
   ((devtools-test--send `((to . ,(devtools-test--process)) (type . "getTarget")))
    (((stringp (alist-get 'consoleActor
                          (alist-get 'process (devtools-test--answer nil))))
      . t)))
   ;; The toolbox debugs a page of this process, and has what only works
   ;; there, such as the performance panel, and the host's responsive
   ;; design mode for that of the desktop's.
   ((devtools-test--evaluate
     "{ const { require } = ChromeUtils.importESModule('resource://devtools/shared/loader/Loader.sys.mjs');
const t = require('devtools/client/framework/devtools').gDevTools.getToolboxes()[0];
const d = t.commands.descriptorFront;
[d.isLocalTab, d.localTab,
 require('devtools/client/definitions').Tools.performance.isToolSupported(t),
 t.toolbarButtons.find(b => b.id == 'command-button-responsive')?.isVisible ?? false]
.join() }")
    (((alist-get 'result (devtools-test--answer "evaluationResult"))
      . "true,,true,true")))
   ;; Its links on the sizes of media queries have the page at that size,
   ;; and its button says so.
   ((devtools-test--evaluate
     "{ const { require } = ChromeUtils.importESModule('resource://devtools/shared/loader/Loader.sys.mjs');
require('devtools/client/framework/devtools').gDevTools.getToolboxes()[0]
.launchResponsiveMode({ width: 360 }); }")
    (((car (gecko-test-local 'gecko--emulated-size)) . 360)))
   ((devtools-test--evaluate
     "{ const { require } = ChromeUtils.importESModule('resource://devtools/shared/loader/Loader.sys.mjs');
String(require('devtools/client/framework/devtools').gDevTools.getToolboxes()[0]
.toolbarButtons.find(b => b.id == 'command-button-responsive').isChecked); }")
    (((alist-get 'result (devtools-test--answer "evaluationResult")) . "true")))
   ;; The button turns it off.
   ((devtools-test--evaluate
     "{ const { require } = ChromeUtils.importESModule('resource://devtools/shared/loader/Loader.sys.mjs');
const t = require('devtools/client/framework/devtools').gDevTools.getToolboxes()[0];
t.toolbarButtons.find(b => b.id == 'command-button-responsive').onClick(null, t); }")
    (((gecko-test-local 'gecko--emulated-size) . nil)))
   ;; The profiler opens its front end, which it hands the profile, as a
   ;; page, and has its browser.
   ((devtools-test--evaluate
     (format "const { require } = ChromeUtils.importESModule('resource://devtools/shared/loader/Loader.sys.mjs');
Services.prefs.setStringPref('devtools.performance.recording.ui-base-url', '%s');
Services.prefs.setStringPref('devtools.performance.recording.ui-base-url-path', '/devtools-test.html?profiler');
require('devtools/client/performance-new/shared/browser').openProfilerTab({})
.then(b => Services.prefs.setStringPref('test.profiler-page', b.localName + ' ' + b.ownerDocument.defaultView.name));"
             (replace-regexp-in-string "\\`\\([a-z]+://[^/]+\\).*" "\\1"
                                       (gecko-test-local 'gecko--url))))
    (((devtools-test--opened "?profiler") . t))
    :settle 1)
   ((devtools-test--evaluate "Services.prefs.getStringPref('test.profiler-page', '')")
    (((equal (alist-get 'result (devtools-test--answer "evaluationResult"))
             (concat "browser "
                     (buffer-local-value
                      'gecko--id
                      (seq-find (lambda (page)
                                  (string-suffix-p "?profiler"
                                                   (buffer-local-value 'gecko--url page)))
                                (hash-table-values gecko--pages)))))
      . t)))
   ((devtools-test--evaluate
     (format "const w = Services.wm.getMostRecentWindow(null);
w.openTrustedLinkIn('%s?trusted', 'tab');
w.openWebLinkIn('%s?web', 'tab');
w.openWebLinkIn('file:///?file', 'tab');
w.openWebLinkIn('data:text/html,inherits', 'tab');"
             (gecko-test-local 'gecko--url) (gecko-test-local 'gecko--url)))
    (((devtools-test--opened "?trusted") . t)
     ((devtools-test--opened "?web") . t)
     ((devtools-test--opened "?file") . nil)
     ((devtools-test--opened "inherits") . nil))
    :settle 2)
   ;; A menu shows over the page, and the pointer there is its own.
   ((progn (delete-other-windows)
           (switch-to-buffer (gecko-test-buffer))
           (devtools-test--window devtools-test--open-menu))
    (((devtools-test--heard) . "popupshown")
     ;; Its item is as high as its label.
     ((devtools-test--ask "w.menu.firstChild.getBoundingClientRect().height > 10")
      . t)
     ((devtools-test--pixel 180 55) . (0 255 0))))
   ((gecko-test-click 180 55)
    (((devtools-test--heard) . "popupshown,command,popuphidden")
     ((equal (devtools-test--pixel 180 55) '(0 255 0)) . nil)))
   ;; A click outside it closes it, and so does a window that shows
   ;; something else.
   ((devtools-test--window devtools-test--open-menu)
    (((devtools-test--heard) . "popupshown")))
   ((gecko-test-click 400 300)
    (((devtools-test--heard) . "popupshown,popuphidden")))
   ((devtools-test--window devtools-test--open-menu)
    (((devtools-test--heard) . "popupshown")))
   ((switch-to-buffer "*scratch*")
    (((devtools-test--heard) . "popupshown,popuphidden")))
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
