;;; gecko-history.el --- Gecko's history, a list to browse  -*- lexical-binding: t -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; `gecko-history' lists the pages Gecko has been to as Firefox's history
;; sidebar does: the days under their headings, the latest first, and of a
;; page the last visit of each day.  The days come as they are scrolled to,
;; `gecko-history-earlier' asks for more of them, and the list follows the
;; history while it shows.  `gecko-history-search' lists instead the pages
;; whose address or title has what is typed in it, anywhere, and with
;; nothing typed the days again.
;;
;; A line opens its page.  The commands that read an address take that of
;; the line there, so `gecko-browse-other-window', `gecko-bookmark',
;; `gecko-forget-site' and the others act on it; the buffer is a directory
;; of Appkit's, whose lines fold, under the headings, and can be marked.
;; `gecko-history-forget' removes from the history the pages marked, of
;; the region or of the line, and on a day's heading the visits of that
;; day; `gecko-history-browse' opens them all, in the background.
;;
;; The list is a Surface of Gecko's App; see gecko-app.el.

;;; Code:

(require 'gecko-app)
(require 'appkit-surface)
(require 'appkit-transaction)
(require 'appkit-topic)
(require 'appkit-projection)
(require 'appkit-resource)
(require 'appkit-scroll)
(require 'appkit-geometry)
(require 'appkit-directory)
(require 'appkit-presentation)
(require 'appkit-bindings)

(defcustom gecko-history-batch 200
  "How many visits the list of the history asks for at a time, about.
It takes the days whole."
  :type 'natnum
  :group 'gecko)

(defcustom gecko-history-search-limit 300
  "How many pages a search of the history lists."
  :type 'natnum
  :group 'gecko)

;;;; What the list knows

;; The model is a plist: :text is what is searched for, :visits the visits
;; listed, each (:url :title :time :count), :after where they begin, 0 at
;; the beginning of the history, :status `loading', `ready' or `failed'
;; with :error, :token that of the answer awaited, :shown whether a window
;; shows the list, and :stale whether the history changed since.

(defun gecko-history--with (model &rest changes)
  "Return a copy of MODEL with CHANGES, a plist."
  (let ((model (copy-sequence model)))
    (while changes
      (setq model (plist-put model (pop changes) (pop changes))))
    model))

(defun gecko-history--visits (answer)
  "Return the visits of ANSWER, what Gecko answers Emacs:Places:History."
  (mapcar (lambda (visit)
            (let ((title (gethash "title" visit)))
              (list :url (gethash "url" visit)
                    :title (and (stringp title) title)
                    :time (gethash "time" visit)
                    :count (gethash "count" visit))))
          (gethash "visits" answer)))

(defun gecko-history--ask (model phase)
  "Return the transition in which MODEL asks Gecko for visits.
PHASE is `first' for the latest, `older' for those before the ones
listed, and `again' for the ones listed as they are now."
  (let* ((token (make-symbol "visits"))
         (after (plist-get model :after))
         (data (cond ((plist-get model :text)
                      `((text . ,(plist-get model :text))
                        (limit . ,gecko-history-search-limit)))
                     ((eq phase 'older)
                      `((before . ,after) (limit . ,gecko-history-batch)))
                     ((and (eq phase 'again) after) `((after . ,after)))
                     (t `((limit . ,gecko-history-batch))))))
    (appkit-next
     :model (gecko-history--with model :status 'loading :token token
                                 :stale nil)
     :render (appkit-projection-change-create :full-p t)
     :commands
     (list (appkit-command-start-effect
            (gecko-app-ask
             'visits "Emacs:Places:History" data
             (lambda (answer)
               (list 'loaded token phase (gecko-history--visits answer)
                     (gethash "after" answer)))
             (lambda (reason) (list 'failed token reason))))))))

(defun gecko-history--init (_context text)
  (gecko-history--ask (list :text text :shown t) 'first))

(defun gecko-history--update (_context model message)
  (let ((loading (eq (plist-get model :status) 'loading))
        (quiet (appkit-next
                :model model
                :render appkit-render-none)))
    (pcase message
      (`(ask ,phase)
       (if (and (eq phase 'older)
                (or loading (plist-get model :text)
                    (not (> (or (plist-get model :after) 0) 0))))
           (appkit-next-reject "No earlier history to ask for")
         (gecko-history--ask model phase)))
      (`(loaded ,token ,phase ,visits ,after)
       (if (not (eq token (plist-get model :token)))
           quiet
         (let ((next (gecko-history--with
                      model :status 'ready :token nil :error nil :after after
                      :visits (if (eq phase 'older)
                                  (append (plist-get model :visits) visits)
                                visits))))
           (if (and (plist-get model :stale) (plist-get model :shown))
               (gecko-history--ask next 'again)
             (appkit-next
              :model next
              :render (appkit-projection-change-create :full-p t))))))
      (`(failed ,token ,reason)
       (if (not (eq token (plist-get model :token)))
           quiet
         (appkit-next
          :model (gecko-history--with
                  model :status 'failed :token nil
                  :error (format "%s" reason))
          :render (appkit-projection-change-create :full-p t))))
      (`(search ,text)
       (gecko-history--ask
        (gecko-history--with model :text text :visits nil :after nil)
        'first))
      ;; The list follows the history only while it shows.
      ('places-changed
       (if (and (plist-get model :shown) (not loading))
           (gecko-history--ask model 'again)
         (appkit-next
          :model (gecko-history--with model :stale t)
          :render appkit-render-none)))
      (`(shown ,shown)
       (let ((next (gecko-history--with model :shown shown)))
         (if (and shown (plist-get model :stale) (not loading))
             (gecko-history--ask next 'again)
           (appkit-next
            :model next
            :render appkit-render-none))))
      ;; The lines of these pages show icons they no longer have.
      (`(icons-changed ,urls)
       (appkit-next
        :model model
        :render (appkit-projection-change-create :keys (mapcar (lambda (url) (list 'icon url))
                                                               urls))))
      ;; What Gecko forgets it tells of as a change of the history.
      (`(forget ,event ,data)
       (appkit-next
        :model model
        :render appkit-render-none
        :commands
        (list (appkit-command-start-effect
               (gecko-app-ask (list 'forget (make-symbol "forget")) event data
                              (lambda (_answer) 'forgot)
                              (lambda (reason) (list 'not-forgotten reason)))))))
      ('forgot quiet)
      (`(not-forgotten ,reason)
       (message "Gecko forgot nothing: %s" reason)
       quiet)
      ((or 'redraw (pred appkit-projection-change-p))
       (appkit-next
        :model model
        :render (appkit-projection-change-create :full-p t)))
      (_ (appkit-next-reject (format "Not a message for the history: %S"
                                     message))))))

;;;; How it shows

;; Drawing the list anew takes time with its length, and it is drawn again
;; whenever other lines come to show, for their icons.  So the lines stay
;; as they were made while what they are made of does, and only those that
;; show are looked at, for whether their icons came.

(defvar-local gecko-history--drawn nil
  "What the list shows: (FROM ENTRIES CELLS).
FROM is what ENTRIES, the directory's, were made of, and CELLS a hash
table from their keys to their conses in ENTRIES.")

(defvar-local gecko-history--icons nil
  "The icons that came, a hash table from address to image, or `none'.")

(defvar-local gecko-history--folds 0 "How often a day was folded or unfolded.")

(defvar-local gecko-history--icon-changes 0
  "How often Gecko told of other icons, which makes those asked for others.")

(defun gecko-history--icon-demand (url size)
  "Return the demand for the icon of the page at URL, SIZE pixels high."
  (let ((key (list 'gecko-icon url size gecko-history--icon-changes)))
    (appkit-resource-demand-create
     :key key
     :input (cons url size)
     :loader #'gecko-history--load-icon
     :acquisition-identity key
     :sharing-policy 'app-private
     :cache-policy 'while-interested)))

(defvar gecko-history--icons-asked nil
  "The icons to ask Gecko for next, each (URL SIZE SUCCESS FAILURE).")

(defun gecko-history--load-icon (_context input success failure)
  "Ask for the icon INPUT is of, with those asked for at the same time."
  (unless gecko-history--icons-asked
    (run-at-time 0 nil #'gecko-history--load-icons))
  (push (list (car input) (cdr input) success failure)
        gecko-history--icons-asked)
  (appkit-cancellation-create
   :kind 'logical
   :cancel #'ignore))

(defun gecko-history--load-icons ()
  "Ask Gecko for the icons asked for, those of a size at once.
A page without an icon has that of another page at its host, as
Chromium's history has it: most pages listed were gone to before Gecko
kept their icons."
  (pcase-dolist (`(,size . ,asked)
                 (seq-group-by #'cadr (cl-shiftf gecko-history--icons-asked nil)))
    (gecko--request
     "Emacs:Places:Icons"
     `((urls . ,(vconcat (mapcar #'car asked))) (size . ,size) (host . t))
     (lambda (answer ok)
       (if ok
           (cl-mapc (lambda (one icon)
                      (funcall (nth 2 one) (gecko--icon-image icon size)))
                    asked answer)
         (dolist (one asked)
           (funcall (nth 3 one) answer)))))))

(defun gecko-history--day-name (day)
  "Return the heading of DAY, a date as %F has it."
  (pcase-let ((`(,_ ,_ ,_ ,date ,month ,year) (decode-time)))
    (cl-flet ((ago (days)
                (format-time-string
                 "%F" (encode-time (list 0 0 12 (- date days) month year
                                         nil -1 nil)))))
      (cond ((equal day (ago 0)) "Today")
            ((equal day (ago 1)) "Yesterday")
            (t (format-time-string "%A %F" (date-to-time (concat day " 12:00"))))))))

(defun gecko-history--entries (directory model width)
  "Return the entries of DIRECTORY that show MODEL, in lines of WIDTH columns."
  (let* ((text (plist-get model :text))
         (groups (seq-group-by
                  (lambda (visit)
                    (if text
                        'found
                      (format-time-string "%F" (plist-get visit :time))))
                  (plist-get model :visits)))
         entries last)
    (pcase-dolist (`(,day . ,visits) groups)
      (let* ((key (list 'day day))
             (expanded (or text
                           (appkit-directory-fold-expanded-p directory key t))))
        (setq last key)
        (push (appkit-directory-entry-create
               :key key
               :role 'section
               :face 'bold
               :label (if text
                          (format "Pages with “%s”" text)
                        (gecko-history--day-name day))
               :trailing (propertize (format "  %d" (length visits))
                                     'face 'shadow)
               :foldable-p (not text)
               :fold-key key
               :fold-default-expanded-p t
               :expanded-p (and expanded t)
               :primary-action (and (not text) 'fold))
              entries)
        (when expanded
          (dolist (visit visits)
            (let ((url (plist-get visit :url)))
              (push (appkit-directory-entry-create
                     :key (list 'visit day url)
                     :role 'item
                     :section-key key
                     :indent 2
                     :item-p t
                     :markable-p t
                     :primary-action 'item
                     :payload
                     `(,@visit
                       :when ,(format-time-string (if text "%F" "%R")
                                                  (plist-get visit :time))
                       :icon ,(gethash url gecko-history--icons)
                       :width ,width))
                    entries))))))
    (pcase (plist-get model :status)
      ('loading
       (push (appkit-directory-entry-create
              :key '(status)
              :role 'note
              :face 'shadow
              :label "Loading…")
             entries))
      ('failed
       (push (appkit-directory-entry-create
              :key '(status)
              :role 'note
              :face 'error
              :label (plist-get model :error))
             entries))
      ((guard (not last))
       (push (appkit-directory-entry-create
              :key '(status)
              :role 'note
              :face 'shadow
              :label (if text "No page has that" "The history is empty"))
             entries))
      ((guard (and (not text) (> (plist-get model :after) 0)))
       (push (appkit-directory-entry-create
              :key '(earlier)
              :role 'item
              :section-key last
              :item-p t
              :face 'shadow
              :label "Earlier…"
              :primary-action '(gecko-history-earlier))
             entries)))
    (nreverse entries)))

(defun gecko-history--insert (_directory entry)
  "Insert the line of ENTRY if it is of a visit, and say whether it was."
  (when-let* ((visit (appkit-directory-entry-payload entry))
              (url (plist-get visit :url)))
    (let ((icon (plist-get visit :icon))
          (when (plist-get visit :when)))
      (appkit-presentation-insert-one-line-row
       (appkit-presentation-one-line-row-create
        :icon-inserter (lambda ()
                         (when (imagep icon)
                           (insert (propertize " " 'display icon))))
        :context (or (plist-get visit :title) url)
        :context-open ""
        :context-close ""
        :preview (appkit-ui-one-line-preview-create :text url)
        :time when)
       :width (plist-get visit :width)
       :icon-slot-width 3
       :context-width-spec '(0.4 20 70)
       :time-slot-width (string-width when)))
    t))

(defun gecko-history--set-icon (cell icon)
  "Have the line that is the car of CELL, a visit's, show ICON."
  (let* ((entry (copy-appkit-directory-entry (car cell)))
         (visit (copy-sequence (appkit-directory-entry-payload entry))))
    (setf (appkit-directory-entry-payload entry) (plist-put visit :icon icon))
    (setcar cell entry)))

(defun gecko-history--render (surface _app model request)
  (let* ((directory (appkit-directory-surface))
         (size (appkit-geometry-default-line-pixel-height))
         (from (list (plist-get model :visits) (plist-get model :text)
                     (plist-get model :status) (plist-get model :error)
                     (plist-get model :after)
                     (or (appkit-surface-responsive-width surface 1) 80)
                     size gecko-history--folds (format-time-string "%F")))
         (fresh (not (and (eq (car from) (car (car gecko-history--drawn)))
                          (equal (cdr from) (cdr (car gecko-history--drawn))))))
         (urls (cl-loop for key in (appkit-projection-change-keys request)
                        when (eq (car-safe key) 'icon) collect (cadr key)))
         changed demands)
    (when urls
      (cl-incf gecko-history--icon-changes)
      (dolist (url urls) (remhash url gecko-history--icons)))
    (when fresh
      ;; Icons of another size are other icons.
      (unless (eql size (nth 6 (car gecko-history--drawn)))
        (clrhash gecko-history--icons))
      (let ((entries (gecko-history--entries directory model (nth 5 from)))
            (cells (make-hash-table :test #'equal)))
        (cl-loop for cell on entries
                 do (puthash (appkit-directory-entry-key (car cell)) cell cells))
        (setq gecko-history--drawn (list from entries cells))
        ;; The lines are drawn before what shows is looked at: one that
        ;; comes at the top scrolls nothing, so it is not seen to show.
        (appkit-with-content-update surface
          (appkit-directory-reconcile directory entries))))
    (pcase-let ((`(,_ ,entries ,cells) gecko-history--drawn))
      ;; The lines of the pages with other icons ask for them again.
      (when (and urls (not fresh))
        (cl-loop for cell on entries
                 for visit = (appkit-directory-entry-payload (car cell))
                 when (and (plist-get visit :icon)
                           (member (plist-get visit :url) urls))
                 do (gecko-history--set-icon cell nil) (setq changed t)))
      ;; The lines that show without their icons get those that came and
      ;; want the others; the App keeps an icon only while a line wants it.
      (dolist (key (appkit-scroll-visible-property-values
                    appkit-directory-key-property))
        (when-let* ((cell (gethash key cells))
                    (visit (appkit-directory-entry-payload (car cell)))
                    (url (plist-get visit :url))
                    ((not (plist-get visit :icon))))
          (let* ((demand (gecko-history--icon-demand url size))
                 (state (appkit-resource-state
                         surface (appkit-resource-demand-key demand)))
                 (icon (or (gethash url gecko-history--icons)
                           (and state
                                (eq (appkit-resource-state-status state) 'ready)
                                (puthash url (appkit-resource-state-value state)
                                         gecko-history--icons)))))
            (if (not icon)
                (push (list key demand) demands)
              (gecko-history--set-icon cell icon)
              (setq changed t)))))
      (when changed
        (appkit-with-content-update surface
          (appkit-directory-reconcile directory entries))))
    (appkit-resource-rows-result (nreverse demands) t :budget 128)))

(defconst gecko-history--type
  (appkit-surface-type-create
   :name 'gecko-history
   :mode #'gecko-history-mode
   :init #'gecko-history--init
   :update #'gecko-history--update
   :subscriptions
   (lambda (_model)
     (list (appkit-subscription-create
            :topic 'places
            :notify (lambda (_count) 'places-changed))
           (appkit-subscription-create
            :topic 'icons
            :notify (lambda (urls) (list 'icons-changed urls)))))
   :renderer-factory
   (lambda (_surface)
     (appkit-generated-renderer-create
      :mount #'ignore
      :unmount #'ignore
      :merge #'appkit-projection-change-merge
      :resource-request
      (lambda (keys) (appkit-projection-change-create :resources keys))
      :render #'gecko-history--render))))

;;;; The commands

(defun gecko-history--surface ()
  (or (and (derived-mode-p 'gecko-history-mode) (appkit-current-surface))
      (user-error "Not in the list of Gecko's history")))

(defun gecko-history--url ()
  "Return the address of the line's visit, noted as the place last offered."
  (when-let* ((entry (appkit-directory-entry-at-point))
              (visit (appkit-directory-entry-payload entry))
              (url (plist-get visit :url)))
    (setq gecko--places (make-hash-table :test #'equal))
    (puthash url (list 'history (plist-get visit :title) (plist-get visit :time))
             gecko--places)
    url))

(defun gecko-history--open (_directory entry)
  (gecko--show (plist-get (appkit-directory-entry-payload entry) :url)
               'foreground))

(defun gecko-history--targets ()
  "Return the addresses of the visits marked, of the region or of the line."
  (mapcar (lambda (key) (nth 2 key)) (appkit-directory-target-keys)))

(defun gecko-history-refresh ()
  "List the history as it is now."
  (interactive)
  (appkit-surface-send (gecko-history--surface) '(ask again)))

(defun gecko-history-earlier ()
  "List the visits of the days before those listed, too."
  (interactive)
  (let* ((surface (gecko-history--surface))
         (model (appkit-surface-model surface)))
    (cond ((plist-get model :text) (user-error "A search lists no days"))
          ((eql (plist-get model :after) 0)
           (user-error "The history begins here"))
          ((eq (plist-get model :status) 'ready)
           (appkit-surface-send surface '(ask older))))))

(defun gecko-history-search (text)
  "List the pages of the history with TEXT in their address or title.
With nothing for TEXT, list the days again."
  (interactive
   (list (read-string "Search the history: "
                      (plist-get (appkit-surface-model (gecko-history--surface))
                                 :text))))
  (appkit-surface-send (gecko-history--surface)
                       `(search ,(and (not (string-blank-p text)) text))))

(defun gecko-history-forget ()
  "Remove from the history the pages marked, of the region or of the line.
A page goes with all its visits.  On the heading of a day, the visits of
that day go."
  (interactive)
  (let* ((surface (gecko-history--surface))
         (keys (appkit-directory-target-keys))
         (entry (appkit-directory-entry-at-point)))
    (cond
     (keys
      (when (or (null (cdr keys))
                (yes-or-no-p (format "Forget these %d pages? " (length keys))))
        (appkit-surface-send
         surface `(forget "Emacs:Places:Forget"
                          ((urls . ,(vconcat (gecko-history--targets))))))
        (appkit-directory-selection-forget keys)))
     ((and entry (eq (appkit-directory-entry-role entry) 'section)
           (appkit-directory-entry-foldable-p entry))
      (pcase-let* ((day (cadr (appkit-directory-entry-key entry)))
                   (`(,year ,month ,date)
                    (mapcar #'string-to-number (split-string day "-"))))
        (when (yes-or-no-p (format "Forget the visits of %s? " day))
          (cl-flet ((start (date)
                      (time-convert
                       (encode-time (list 0 0 0 date month year nil -1 nil))
                       'integer)))
            (appkit-surface-send
             surface `(forget "Emacs:Places:ForgetVisits"
                              ((begin . ,(start date))
                               (end . ,(start (1+ date))))))))))
     (t (user-error "No visit here")))))

(defun gecko-history-browse ()
  "Open the pages marked, of the region or of the line in the background."
  (interactive)
  (gecko-history--surface)
  (mapc #'gecko-browse-background
        (or (gecko-history--targets) (user-error "No visit here"))))

(defun gecko-history-copy-url ()
  "Copy the address of the line's visit."
  (interactive)
  (kill-new (or (gecko-history--url) (user-error "No visit here")))
  (message "%s" (current-kill 0)))

(defvar-keymap gecko-history-mode-map
  :doc "Keymap of the list of Gecko's history."
  :parent appkit-directory-mode-map)

(appkit-bindings-define 'gecko-history-mode-map 'read-only
  'refresh #'gecko-history-refresh
  'search #'gecko-history-search
  'delete #'gecko-history-forget
  'copy-link #'gecko-history-copy-url
  'history-older #'gecko-history-earlier)
(appkit-bindings-enable-evil 'gecko-history-mode-map)

(define-derived-mode gecko-history-mode appkit-directory-mode "History"
  "Major mode of the list of Gecko's history."
  (appkit-directory-configure
   (appkit-directory-surface)
   :entry-inserter #'gecko-history--insert
   :activate-function #'gecko-history--open
   :fold-function (lambda (&rest _)
                    (cl-incf gecko-history--folds)
                    (appkit-surface-send (appkit-current-surface) 'redraw)))
  (appkit-directory-mark-mode 1)
  (setq-local gecko-history--icons (make-hash-table :test #'equal)
              gecko--url-function #'gecko-history--url
              revert-buffer-function (lambda (&rest _) (gecko-history-refresh)))
  ;; Once the buffer is gone.
  (add-hook 'kill-buffer-hook (lambda () (run-at-time 0 nil #'gecko--rest))
            nil t))

(defun gecko-history--watch (surface)
  "Have SURFACE follow its windows: their width, what shows and how far."
  (appkit-surface-enable-responsive-geometry
   surface (lambda (surface _width) (appkit-surface-post surface 'redraw)))
  ;; The icons are asked for of the lines that show.
  (appkit-scroll-observe-property
   surface appkit-directory-key-property
   (lambda (surface) (appkit-surface-post surface 'redraw)))
  (appkit-scroll-observer-install
   surface
   :end-function
   (lambda (_window position end)
     (let ((model (appkit-surface-model surface)))
       (when (and (appkit-scroll-near-end-p position end 2000)
                  (eq (plist-get model :status) 'ready)
                  (not (plist-get model :text))
                  (> (plist-get model :after) 0))
         (appkit-surface-send surface '(ask older)))))
   :visibility-function
   (lambda (shown) (appkit-surface-post surface `(shown ,(and shown t)))))
  (appkit-surface-refresh-responsive-geometry surface))

;;;###autoload
(defun gecko-history ()
  "Show the list of Gecko's history, starting Gecko for it if need be."
  (interactive)
  (let* ((app (gecko-app))
         (surface (appkit-app-surface app 'history)))
    (if (appkit-surface-live-p surface)
        (pop-to-buffer (appkit-surface-buffer surface))
      ;; One a Gecko that stopped left.
      (when-let* ((buffer (get-buffer "*gecko history*")))
        (kill-buffer buffer))
      (gecko-history--watch
       (appkit-open-generated-surface
        gecko-history--type
        :app app
        :identity 'history
        :buffer-name "*gecko history*"
        :select t)))))

(provide 'gecko-history)

;;; gecko-history.el ends here
