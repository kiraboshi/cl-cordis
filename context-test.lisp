;;; Tests for cl-cordis/context (Context facade spike). Run via
;;; (asdf:test-system "cl-cordis/context") or scripts/check-fork.sh.

(defpackage #:cl-cordis/context/test
  (:use #:cl)
  (:export #:run-all))

(in-package #:cl-cordis/context/test)

(defvar *pass* 0)
(defvar *fail* 0)
(defvar *tests* '())

(defun ok (name pass &optional detail)
  (if pass (incf *pass*) (incf *fail*))
  (format t "~a ~a~%" (if pass "ok  " "FAIL") name)
  (when (and detail (or (not pass) (member "-v" sb-ext:*posix-argv* :test #'string=)))
    (format t "       ~a~%" detail))
  (finish-output)
  pass)

(defmacro deftest (name &body body)
  `(setf *tests* (cons (cons ,name (lambda () ,@body)) *tests*)))

(defun ctx-get2 (ctx name)
  (multiple-value-list (cctx:get ctx name)))

(deftest "X1"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (plugin (cctx:make-plugin
                    :name "llm" :provide '(:llm)
                    :apply (lambda (ctx cfg)
                             (cctx:provide ctx :llm (list :instance (getf cfg :tag))))))
           (ca (cctx:isolate root :llm))
           (cb (cctx:isolate root :llm))
           (pa (cctx:mount ca plugin :config '(:tag a)))
           (pb (cctx:mount cb plugin :config '(:tag b)))
           (pd (cctx:mount root plugin :config '(:tag root))))
      (ok "X1 two isolated realms and the default realm host the same service name simultaneously"
          (and (eq (cctx:context-state pa) :active)
               (eq (cctx:context-state pb) :active)
               (eq (cctx:context-state pd) :active)
               (not (eq (cctx:context-fiber pa) (cctx:context-fiber pb)))
               (not (eq (cctx:context-fiber pa) (cctx:context-fiber pd)))
               (equal (ctx-get2 ca :llm) '((:instance a) t))
               (equal (ctx-get2 cb :llm) '((:instance b) t))
               (equal (ctx-get2 root :llm) '((:instance root) t))
               (not (equal (cctx:service-key ca :llm) (cctx:service-key cb :llm))))
          (format nil "A=~s B=~s root=~s" (cctx:get ca :llm) (cctx:get cb :llm) (cctx:get root :llm))))))

(deftest "X2"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (gen 0) (a-runs 0) (b-runs 0) last-a last-b
           (provider (cctx:make-plugin
                      :name "p" :provide '(:llm)
                      :apply (lambda (ctx cfg)
                               (cctx:provide ctx :llm (list (getf cfg :tag) (incf gen))))))
           (cons-a (cctx:make-plugin
                    :name "ca" :inject '(:llm)
                    :apply (lambda (ctx cfg) (declare (ignore cfg))
                             (incf a-runs) (setq last-a (cctx:inject ctx :llm)))))
           (cons-b (cctx:make-plugin
                    :name "cb" :inject '(:llm)
                    :apply (lambda (ctx cfg) (declare (ignore cfg))
                             (incf b-runs) (setq last-b (cctx:inject ctx :llm)))))
           (ca (cctx:isolate root :llm))
           (cb (cctx:isolate root :llm))
           (pa (cctx:mount ca provider :config '(:tag :a)))
           (pb (cctx:mount cb provider :config '(:tag :b)))
           (mca (cctx:mount ca cons-a))
           (mcb (cctx:mount cb cons-b))
           (mcb-fiber (cctx:context-fiber mcb)))
      (let ((initial-ok (and (eq (cctx:context-state pb) :active)
                             (= a-runs 1) (= b-runs 1)
                             (equal last-a '(:a 1)) (equal last-b '(:b 2)))))
        (cordis:rebuild (cctx:context-fiber pa))
        (ok "X2 rebuilding a provider restarts only its own isolate realm's consumers"
            (and initial-ok
                 (= a-runs 2) (= b-runs 1)
                 (equal last-a '(:a 3)) (equal last-b '(:b 2))
                 (eq (cctx:context-fiber mcb) mcb-fiber)
                 (eq (cctx:context-state mca) :active)
                 (eq (cctx:context-state mcb) :active)
                 (equal (cctx:get ca :llm) '(:a 3))
                 (equal (cctx:get cb :llm) '(:b 2)))
            (format nil "a-runs ~a b-runs ~a last-a ~s last-b ~s" a-runs b-runs last-a last-b))))))

(deftest "X3"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (s1 (cctx:isolate root :llm :shared-label))
           (s2 (cctx:isolate (cctx:isolate root :other) :llm :shared-label))
           (obj (list :shared-client))
           (prov (cctx:make-plugin
                  :name "llm" :provide '(:llm)
                  :apply (lambda (ctx cfg) (declare (ignore cfg)) (cctx:provide ctx :llm obj))))
           (got nil) (runs 0)
           (cons (cctx:make-plugin
                  :name "c" :inject '(:llm)
                  :apply (lambda (ctx cfg) (declare (ignore cfg))
                           (incf runs) (setq got (cctx:inject ctx :llm)))))
           (mp (cctx:mount s1 prov))
           (mc (cctx:mount s2 cons))
           (s2b (cctx:intercept s2 :foo '(:x 1))))
      (ok "X3 EQUAL isolate labels share one service realm across different context paths"
          (and (eq (cctx:context-state mp) :active)
               (eq (cctx:context-state mc) :active)
               (= runs 1)
               (eq got obj)
               (eq (cctx:get s2 :llm) obj)
               (eq (cctx:get s2b :llm) obj)
               (not (equal (cctx:service-key root :llm) (cctx:service-key s2 :llm))))
          (format nil "got ~s obj ~s runs ~d" got obj runs)))))

(deftest "X4"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (log '()) (got-log '()) (pool-gen 0) (app-runs 0)
           (db-plugin (cctx:make-plugin
                       :name "db" :provide '(:db)
                       :apply (lambda (ctx cfg)
                                (declare (ignore cfg))
                                (cctx:revertible ctx (push :db-up log) (push :db-down log))
                                (cctx:provide ctx :db (list :pool (incf pool-gen))))))
           (app-plugin (cctx:make-plugin
                        :name "app" :inject '(:db)
                        :apply (lambda (ctx cfg)
                                 (declare (ignore cfg))
                                 (push (cctx:inject ctx :db) got-log)
                                 (incf app-runs)
                                 (cctx:effect ctx (lambda () (lambda () (push :app-down log))))))))
      (let ((mapp (cctx:mount root app-plugin)))
        (let ((blocked-state (cctx:context-state mapp))
              (app-fiber (cctx:context-fiber mapp)))
          (let ((mdb (cctx:mount root db-plugin)))
            (let ((both-active (and (eq (cctx:context-state mdb) :active)
                                    (eq (cctx:context-state mapp) :active)
                                    (eq app-fiber (cctx:context-fiber mapp))
                                    (equal (car got-log) '(:pool 1)))))
              (cctx:unmount mdb)
              (let ((after-loss (and (eq (cctx:context-state mapp) :inactive)
                                     (equal (ctx-get2 root :db) '(nil nil))
                                     (let ((ordered (reverse log)))
                                       (< (position :app-down ordered)
                                          (position :db-down ordered))))))
                (cctx:mount root db-plugin)
                (ok "X4 consumer waits before provider, stops before provider on loss, and revives when it returns"
                    (and (eq blocked-state :inactive) app-fiber
                         both-active after-loss
                         (eq (cctx:context-state mapp) :active)
                         (eq app-fiber (cctx:context-fiber mapp))
                         (= app-runs 2) (= (length got-log) 2)
                         (equal (car got-log) '(:pool 2)))
                    (format nil "blocked ~a both-active ~a after-loss ~a app-runs ~a got-log ~s"
                            blocked-state both-active after-loss app-runs got-log))))))))))

(deftest "X5"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (injected :unset)
           (prov (cctx:make-plugin
                  :name "nil-prov" :provide '(:cfg)
                  :apply (lambda (ctx cfg) (declare (ignore cfg)) (cctx:provide ctx :cfg nil))))
           (cons (cctx:make-plugin
                  :name "nil-cons" :inject '(:cfg)
                  :apply (lambda (ctx cfg) (declare (ignore cfg))
                           (setq injected (list :injected (cctx:inject ctx :cfg))))))
           (mp (cctx:mount root prov))
           (mc (cctx:mount root cons)))
      (ok "X5 get distinguishes a provided NIL from an absent service, and inject returns NIL"
          (and (eq (cctx:context-state mp) :active)
               (eq (cctx:context-state mc) :active)
               (equal injected '(:injected nil))
               (equal (ctx-get2 root :cfg) '(nil t))
               (equal (ctx-get2 root :never-provided) '(nil nil)))
          (format nil "injected ~s get-cfg ~s get-absent ~s" injected (ctx-get2 root :cfg) (ctx-get2 root :never-provided))))))

(deftest "X6"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (undeclared-caught nil)
           (prov (cctx:make-plugin
                  :name "a-prov" :provide '(:a)
                  :apply (lambda (ctx cfg) (declare (ignore cfg)) (cctx:provide ctx :a :val-a))))
           (reader (cctx:make-plugin
                    :name "a-reader" :inject '(:a)
                    :apply (lambda (ctx cfg)
                             (declare (ignore cfg))
                             (cctx:inject ctx :a)
                             (handler-case (cctx:inject ctx :b)
                               (cordis:undeclared-access () (setq undeclared-caught t))))))
           (mp (cctx:mount root prov))
           (mr (cctx:mount root reader))
           (thread-read nil))
      (declare (ignore mp))
      (let ((th (sb-thread:make-thread
                 (lambda () (setq thread-read (cctx:inject mr :a)))
                 :name "facade-test-reader")))
        (sb-thread:join-thread th))
      (let ((bad-prov (cctx:make-plugin
                       :name "rogue" :provide '()
                       :apply (lambda (ctx cfg) (declare (ignore cfg)) (cctx:provide ctx :rogue 1))))
            (bad-cond nil))
        (handler-case (cctx:mount root bad-prov :id "rogue-id")
          (cordis:component-abandoned (c) (setq bad-cond c)))
        (ok "X6 inject enforces declared keys (inside and outside apply via threads), and provide enforces declared keys"
            (and (eq (cctx:context-state mr) :active)
                 undeclared-caught
                 (eq thread-read :val-a)
                 (typep bad-cond 'cordis:component-abandoned)
                 (typep (and bad-cond (cordis:component-abandoned-cause bad-cond)) 'cordis:undeclared-access)
                 (null (cordis:find-fiber "rogue-id")))
            (format nil "thread-read ~s bad-cond ~a cause ~s"
                    thread-read bad-cond (and bad-cond (cordis:component-abandoned-cause bad-cond))))))))

(deftest "X7"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (ca (cctx:isolate root :cfg))
           (cons-runs 0) last-seen
           (prov (cctx:make-plugin
                  :name "cfg-p" :provide '(:cfg)
                  :apply (lambda (ctx cfg) (declare (ignore cfg)) (cctx:provide ctx :cfg 10))))
           (cons (cctx:make-plugin
                  :name "cfg-c" :inject '(:cfg)
                  :apply (lambda (ctx cfg) (declare (ignore cfg))
                           (incf cons-runs) (setq last-seen (cctx:inject ctx :cfg)))))
           (mp (cctx:mount ca prov))
           (mc (cctx:mount ca cons))
           (pf (cctx:context-fiber mp))
           (set-ret (cctx:set mp :cfg 99))
           (non-owner-caught nil))
      (handler-case (cctx:set mc :cfg 5)
        (cctx:context-error () (setq non-owner-caught t)))
      (ok "X7 ctx.set updates a same-fiber service in place without restarting readers, and refuses non-owners"
          (and (= cons-runs 1) (= last-seen 10)
               (= set-ret 99) non-owner-caught
               (eq (cctx:context-fiber mp) pf)
               (eq (cctx:context-state mp) :active)
               (eq (cctx:context-state mc) :active)
               (equal (cctx:get ca :cfg) 99)
               (equal (cctx:inject mc :cfg) 99))
          (format nil "cons-runs ~a set-ret ~s get ~s inject ~s non-owner-caught ~s"
                  cons-runs set-ret (cctx:get ca :cfg) (cctx:inject mc :cfg) non-owner-caught)))))

(deftest "X8"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (runs 0)
           (p (cctx:make-plugin
               :name "int-p"
               :intercept '((:tools (:timeout 30 :retry 1)))
               :apply (lambda (ctx cfg) (declare (ignore ctx cfg)) (incf runs))))
           (c1 (cctx:intercept root :tools '(:timeout 10 :mode :fast)))
           (mp (cctx:mount c1 p))
           (c2 (cctx:intercept mp :tools '(:retry 5))))
      (ok "X8 intercept-config merges [plugin defaults, root..leaf intercept] and never reloads fibers"
          (and (eq (cctx:context-state mp) :active)
               (= runs 1)
               (equal (cctx:intercept-config mp :tools) '(:timeout 10 :retry 1 :mode :fast))
               (equal (cctx:intercept-config c2 :tools) '(:timeout 10 :retry 5 :mode :fast))
               (null (cctx:intercept-config root :tools))
               (eq (cctx:context-fiber c2) (cctx:context-fiber mp))
               (= runs 1))
          (format nil "mp ~s c2 ~s runs ~d"
                  (cctx:intercept-config mp :tools) (cctx:intercept-config c2 :tools) runs)))))

(deftest "X9"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (log '()) (err nil)
           (keep-alive (cctx:mount root (cctx:make-plugin :name "keep" :apply (lambda (c cfg) (declare (ignore c cfg))))))
           (bad (cctx:make-plugin
                 :name "bad" :provide '(:svc)
                 :apply (lambda (ctx cfg)
                          (declare (ignore cfg))
                          (cctx:effect ctx (lambda () (push :up log) (lambda () (push :down log))))
                          (cctx:provide ctx :svc :bad)
                          (error "boom in bad apply")))))
      (handler-case (cctx:mount root bad :id "bad-svc")
        (cordis:component-abandoned (c) (setq err c)))
      (let ((after-fail (and (typep err 'cordis:component-abandoned)
                             (cordis:component-abandoned-cause err)
                             (equal (reverse log) '(:up :down))
                             (null (cordis:find-fiber "bad-svc"))
                             (equal (ctx-get2 root :svc) '(nil nil))
                             (eq (cctx:context-state keep-alive) :active))))
        (let ((good (cctx:mount root
                                (cctx:make-plugin
                                 :name "good" :provide '(:svc)
                                 :apply (lambda (ctx cfg) (declare (ignore cfg)) (cctx:provide ctx :svc :good)))
                                :id "bad-svc")))
          (ok "X9 failing mount rolls back partial effects, releases id and keys, never parks runner, and same id/key remounts cleanly"
              (and after-fail
                   (eq (cctx:context-state good) :active)
                   (equal (cctx:get root :svc) :good)
                   (eq (cctx:context-state keep-alive) :active))
              (format nil "err ~a cause ~a log ~s after-fail ~s good ~a"
                      err (and err (cordis:component-abandoned-cause err)) (reverse log)
                      after-fail (cctx:context-state good))))))))

(deftest "X10"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (ca (cctx:isolate root :a))
           (cb (cctx:isolate ca :b))
           (pa (cctx:make-plugin
                :name "pa" :provide '(:a)
                :apply (lambda (ctx cfg) (declare (ignore cfg)) (cctx:provide ctx :a :a-from-ca))))
           (pb (cctx:make-plugin
                :name "pb" :provide '(:b)
                :apply (lambda (ctx cfg) (declare (ignore cfg)) (cctx:provide ctx :b :b-from-cb))))
           (m-a nil) (m-b nil)
           (cons (cctx:make-plugin
                  :name "cons" :inject '(:a :b)
                  :apply (lambda (ctx cfg) (declare (ignore cfg))
                           (setq m-a (cctx:inject ctx :a)
                                 m-b (cctx:inject ctx :b))))))
      (cctx:mount ca pa)
      (cctx:mount cb pb)
      (let ((mc (cctx:mount cb cons)))
        (ok "X10 nested isolates compose: outer :a realm is preserved inside inner :b isolate"
            (and (eq (cctx:context-state mc) :active)
                 (eq m-a :a-from-ca) (eq m-b :b-from-cb))
            (format nil "m-a ~s m-b ~s" m-a m-b))))))

(deftest "X11"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (log '())
           (p (cctx:make-plugin
               :name "fx" :provide '(:x)
               :apply (lambda (ctx cfg)
                        (declare (ignore cfg))
                        (cctx:revertible ctx (push :a log) (push :ua log))
                        (cctx:revertible ctx (push :b log) (push :ub log))
                        (cctx:provide ctx :x 1))))
           (m (cctx:mount root p)))
      (cctx:effect m (lambda () (push :c log) (lambda () (push :uc log))))
      (let ((before-undo (reverse log)))
        (cctx:unmount m)
        (cctx:unmount m)
        (ok "X11 effects registered inside and outside apply unwind newest-first on idempotent unmount"
            (and (equal before-undo '(:a :b :c))
                 (equal (reverse log) '(:a :b :c :uc :ub :ua))
                 (equal (ctx-get2 root :x) '(nil nil))
                 (eq (cctx:context-state m) :inactive))
            (format nil "before ~s after ~s" before-undo (reverse log)))))))

(deftest "X12"
  (cctx:with-runtime (:root '((:config . (:port 8080))))
    (let* ((root cctx:*context*)
           (i1 (cctx:isolate root :llm))
           (i2 (cctx:isolate root :llm))
           (i4 (cctx:isolate root :llm))
           (p (cctx:make-plugin
               :name "same" :provide '(:llm)
               :apply (lambda (ctx cfg) (cctx:provide ctx :llm (getf cfg :tag)))))
           (m1 (cctx:mount i1 p :config '(:tag :one)))
           (m2 (cctx:mount i2 p :config '(:tag :two)))
           (m3 (cctx:mount root p :config '(:tag :three)))
           (fibers (list (cctx:context-fiber m1) (cctx:context-fiber m2) (cctx:context-fiber m3))))
      (ok "X12 root config services and repeated mounts of one plugin template stay in their own realms"
          (and (equal (ctx-get2 root :config) '((:port 8080) t))
               (= 3 (length (remove-duplicates fibers)))
               (eq (cctx:context-state m1) :active)
               (eq (cctx:context-state m2) :active)
               (eq (cctx:context-state m3) :active)
               (equal (ctx-get2 i1 :llm) '(:one t))
               (equal (ctx-get2 i2 :llm) '(:two t))
               (equal (ctx-get2 root :llm) '(:three t))
               (equal (ctx-get2 i4 :llm) '(nil nil)))
          (format nil "i1 ~s i2 ~s root-llm ~s fresh-i4 ~s"
                  (ctx-get2 i1 :llm) (ctx-get2 i2 :llm) (ctx-get2 root :llm) (ctx-get2 i4 :llm))))))

(deftest "X13"
  (cctx:with-runtime ()
    (let* ((root cctx:*context*)
           (app (cctx:make-plugin :name "pending-app" :inject '(:never-key)))
           (m (cctx:mount root app :id "pending-id")))
      (let ((initial (list (cctx:context-state m) (cctx:context-fiber m))))
        (cctx:unmount m)
        (ok "X13 a PENDING plugin has its real fiber handle, reports :inactive, and can be unmounted"
            (and (equal (first initial) :inactive)
                 (second initial)
                 (eq (cctx:context-state m) :inactive)
                 (null (cordis:find-fiber "pending-id")))
            (format nil "initial ~s" initial))))))

(defun run-all ()
  (let ((threads-before (length (sb-thread:list-all-threads))))
    (setf *pass* 0 *fail* 0)
    (dolist (test (reverse *tests*))
      (handler-case (funcall (cdr test))
        (error (e)
          (when (cctx:running-p) (ignore-errors (cctx:stop-runtime)))
          (ok (format nil "~a: check itself signalled an error" (car test)) nil (princ-to-string e)))))
    (when (cctx:running-p) (ignore-errors (cctx:stop-runtime)))
    (loop repeat 200 while (> (length (sb-thread:list-all-threads)) threads-before) do (sleep 0.01))
    (ok "no context check left a thread behind or a runtime running"
        (and (not (cctx:running-p))
             (<= (length (sb-thread:list-all-threads)) threads-before))
        (format nil "threads before ~d after ~d" threads-before (length (sb-thread:list-all-threads))))
    (format t "~%~d passed, ~d failed~%" *pass* *fail*)
    (finish-output)
    (zerop *fail*)))
