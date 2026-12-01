;;; gecko-egfx.el --- Gecko views on PGTK  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'gecko)
(require 'egfx)

(declare-function gecko-egfx-native-register "gecko-egfx" (abi))
(declare-function gecko-egfx-native-start "gecko-egfx" (path pipe))
(declare-function gecko-egfx-native-stop "gecko-egfx" ())
(declare-function gecko-egfx-native-forget "gecko-egfx" (view))
(declare-function gecko-egfx-native-next-event "gecko-egfx" ())
(declare-function gecko-egfx-native-key "gecko-egfx" (view char name modifiers))
(declare-function gecko-egfx-native-text "gecko-egfx" (view text))
(declare-function gecko-egfx-native-pointer "gecko-egfx" (type view x y mods a b))

(defconst gecko-egfx--package-directory
  (file-name-directory (or load-file-name buffer-file-name)))

(defcustom gecko-egfx-module-file
  (expand-file-name "../native/gecko-egfx.so" gecko-egfx--package-directory)
  "Location of the Gecko egfx provider module."
  :type 'file :group 'gecko)

(defvar gecko-egfx--registered nil)
(defvar gecko-egfx--pipe nil)
(defvar gecko-egfx--canvases (make-hash-table))
(defvar gecko-egfx--pointer-view nil)
(defvar-local gecko-egfx--enabled nil)
(defvar-local gecko-egfx--geometry nil)
(defvar-local gecko-egfx--import-error nil)

(defun gecko-egfx--listen (path)
  (unless (egfx-available-p 'native-gpu)
    (user-error "Gecko on PGTK requires a working egfx native GPU backend"))
  (unless (featurep 'gecko-egfx-native)
    (unless (file-readable-p gecko-egfx-module-file)
      (user-error "Build the Gecko egfx module and set gecko-egfx-module-file"))
    (module-load gecko-egfx-module-file))
  (unless gecko-egfx--registered
    (unless (egfx-register-native-module #'gecko-egfx-native-register)
      (user-error "egfx rejected the Gecko provider"))
    (setq gecko-egfx--registered t))
  (let ((pipe (make-pipe-process :name "gecko-egfx" :noquery t
                                 :coding 'binary :filter #'gecko-egfx--receive)))
    (unwind-protect
        (progn
          (unless (gecko-egfx-native-start path pipe)
            (user-error "Could not start the Gecko egfx frame listener"))
          (setq gecko-egfx--pipe pipe))
      (unless (eq pipe gecko-egfx--pipe)
        (delete-process pipe)))))

(defun gecko-egfx--stop ()
  (maphash (lambda (_view canvas) (egfx-close canvas)) gecko-egfx--canvases)
  (clrhash gecko-egfx--canvases)
  (gecko-egfx-native-stop)
  (when (process-live-p gecko-egfx--pipe)
    (delete-process gecko-egfx--pipe))
  (setq gecko-egfx--pipe nil gecko-egfx--pointer-view nil))

(defun gecko-egfx--receive (_process _bytes)
  (while-let ((event (gecko-egfx-native-next-event)))
    (pcase event
      (`(0 ,view . ,_)
       (when-let* ((page (gecko--view-page view)))
         (with-current-buffer page
           (unless gecko-egfx--import-error
             (setq gecko-egfx--import-error t)
             (message "egfx could not import a DMA-BUF for Gecko view %s" view)))))
      (`(11 ,view ,editable ,change ,user)
       (gecko-view-event
        (list 'xwidget-event 'focus view (nth editable '(nil text password))
              (nth change '(nil got lost)) (/= user 0))))
      (`(12 ,view ,fullscreen ,locked)
       (gecko-view-event
        (list 'xwidget-event 'screen view (/= fullscreen 0) (/= locked 0)))))))

(defun gecko-egfx--rect (page)
  (when (buffer-live-p page)
    (with-current-buffer page
      (when-let* ((window (gecko--window))
                  (geometry gecko-egfx--geometry))
        (pcase-let* ((`(,_ (,width . ,height) ,left) geometry)
                     (`(,x ,y ,right ,bottom) (window-inside-pixel-edges window))
                     (frame (window-frame window)))
          (list :frame frame :window window :buffer page
                :x (+ x left) :y y :w width :h height
                :clip (list x y (- right x) (- bottom y))
                :visible (and (eq (window-system frame) 'pgtk)
                              (eq (frame-visible-p frame) t))))))))

(defun gecko-egfx--show (view size shown left)
  (setq gecko-egfx--geometry (list size shown left))
  (let* ((page (current-buffer))
         (existing (gethash view gecko-egfx--canvases))
         (canvas
          (if (and existing (egfx-live-p existing))
              existing
            (let ((new (egfx-canvas
                        :in (list :buffer page :rect-fn (lambda () (gecko-egfx--rect page)))
                        :backend 'native-gpu :native-renderer 'gecko
                        :native-args (number-to-string view)
                        :multi-window 'active-only :occlusion 'hide)))
              (unless (eq (plist-get (egfx-canvas-info new) :backend) 'native-gpu)
                (egfx-close new)
                (error "Could not create an egfx surface for Gecko"))
              (puthash view new gecko-egfx--canvases)
              new))))
    (egfx-refresh canvas)))

(defun gecko-egfx--forget (view)
  (when-let* ((canvas (gethash view gecko-egfx--canvases)))
    (remhash view gecko-egfx--canvases)
    (egfx-close canvas))
  (gecko-egfx-native-forget view)
  (when (eql view gecko-egfx--pointer-view)
    (setq gecko-egfx--pointer-view nil)))

(defun gecko-egfx--modifiers (event)
  (let ((modifiers (event-modifiers event)))
    (logior (if (memq 'shift modifiers) 1 0)
            (if (memq 'control modifiers) 2 0)
            (if (memq 'meta modifiers) 4 0)
            (if (or (memq 'alt modifiers) (memq 'super modifiers)) 8 0))))

(defun gecko-egfx--key (view event)
  (let* ((key (event-basic-type event))
         (modifiers (gecko-egfx--modifiers event))
         (char (if (characterp key) key 0))
         (name (pcase key ('prior "Page_Up") ('next "Page_Down")
                      ('iso-lefttab "ISO_Left_Tab")
                      ((pred symbolp) (symbol-name key))
                      (_ ""))))
    (when (and (characterp event) (not (memq 'control (event-modifiers event))))
      (setq char event))
    (when (> char #x10ffff) (setq char key))
    (when (and (/= 0 (logand modifiers 1)) (<= ?a char ?z))
      (setq char (upcase char)))
    (gecko-egfx-native-key view char name modifiers)))

(defun gecko-egfx--text (view text)
  ;; Keep UTF-8 sequences within a packet. Four bytes per character is enough.
  (cl-loop for start from 0 below (length text) by 1022
           do (gecko-egfx-native-text view (substring text start
                                                     (min (+ start 1022) (length text))))))

(defun gecko-egfx--leave-pointer ()
  (when gecko-egfx--pointer-view
    (gecko-egfx-native-pointer 7 gecko-egfx--pointer-view 0.0 0.0 0 0 0)
    (setq gecko-egfx--pointer-view nil)))

(defun gecko-egfx--pointer (event)
  (interactive "e")
  (let* ((start (event-start event))
         (window (posn-window start))
         (action (event-basic-type event))
         (modifiers (event-modifiers event)))
    (if (not (window-live-p window))
        (gecko-egfx--leave-pointer)
      (with-current-buffer (window-buffer window)
        (pcase-let ((`(,size ,shown ,left) gecko-egfx--geometry)
                    (`(,x . ,y) (posn-x-y start)))
          (if (not (and gecko--view shown (eq window (gecko--window))
                        (null (posn-area start))
                        (<= left x) (< x (+ left (car shown)))
                        (<= 0 y) (< y (cdr shown))))
              (gecko-egfx--leave-pointer)
            (unless (eql gecko-egfx--pointer-view gecko--view)
              (gecko-egfx--leave-pointer)
              (setq gecko-egfx--pointer-view gecko--view))
            (let* ((px (/ (* (float (- x left)) (car size)) (car shown)))
                   (py (/ (* (float y) (cdr size)) (cdr shown)))
                   (mods (gecko-egfx--modifiers event))
                   (button (cl-position action '(mouse-1 mouse-2 mouse-3 mouse-8 mouse-9))))
              (gecko-egfx-native-pointer 4 gecko--view px py mods 0 0)
              (cond
               (button
                (let ((down (memq 'down modifiers)))
                  (when down
                    (gecko--leave-field-frame)
                    (select-window window))
                  (gecko-egfx-native-pointer 5 gecko--view px py mods button
                                             (if down 1 0))))
               ((memq action '(wheel-up wheel-down wheel-left wheel-right))
                (gecko-egfx-native-pointer
                 6 gecko--view px py mods
                 (pcase action ('wheel-left -120) ('wheel-right 120) (_ 0))
                 (pcase action ('wheel-up -120) ('wheel-down 120) (_ 0))))))))))))

(defvar gecko-egfx--pointer-map
  (let ((map (make-sparse-keymap)))
    (dolist (mods '(nil (shift) (control) (meta) (control shift) (control meta)
                    (meta shift) (control meta shift)))
      (dolist (button '(mouse-1 mouse-2 mouse-3 mouse-8 mouse-9))
        (dolist (kind '(nil down drag double triple))
          (define-key map (vector (event-convert-list
                                   (append mods (and kind (list kind)) (list button))))
                      #'gecko-egfx--pointer)))
      (dolist (wheel '(wheel-up wheel-down wheel-left wheel-right))
        (define-key map (vector (event-convert-list (append mods (list wheel))))
                    #'gecko-egfx--pointer)))
    (define-key map [mouse-movement] #'gecko-egfx--pointer)
    map))

(defvar gecko-egfx--input-maps
  (list (cons 'gecko-egfx--enabled gecko-egfx--pointer-map)))

(defun gecko-egfx--install ()
  (setq-local gecko-egfx--enabled t)
  (setq-local track-mouse t)
  (setq-local emulation-mode-map-alists
              (cons 'gecko-egfx--input-maps emulation-mode-map-alists))
  (setq-local gecko--direct-maps
              (append gecko--direct-maps (list (cons 'gecko--direct gecko-forward-map)))))

(provide 'gecko-egfx)
;;; gecko-egfx.el ends here
