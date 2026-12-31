;;; Cordis-style Context facade over cl-cordis (spike, Option A).
;;;
;;; Maps Cordis concepts onto a cl-cordis runtime without touching the Bend
;;; cores or cl-cordis's global store:
;;; - isolate realms: each Context carries a realm table mapping service names
;;;   to realm tokens; internal cl-cordis keys are (list realm-token name).
;;;   Separate realms produce disjoint internal keys, so multiple providers
;;;   can serve the same service name in different isolated contexts, and
;;;   cascade/plan/check operate on those internal keys unchanged.
;;; - get/inject/set: get is a live lookup ignoring inject (like Cordis ctx.get);
;;;   inject is a declared lookup via cordis:inject bound with in-fiber to this
;;;   context's backing fiber; set swaps a same-fiber binding's value in place
;;;   without marking keys dirty, so readers are not restarted (Cordis ctx.set).
;;; - intercept: persistent derived contexts carrying plist layers; reading
;;;   intercept-config merges [plugin defaults, root..leaf context intercepts]
;;;   without touching cl-cordis fiber intercept slots or reloading fibers.

(defpackage #:cl-cordis.context
  (:nicknames #:cctx)
  (:use #:cl)
  (:shadow #:provide #:get #:set)
  (:export #:start-runtime #:stop-runtime #:running-p #:with-runtime
           #:context #:context-p #:context-parent #:context-fiber #:context-state
           #:service-key #:isolate #:intercept #:intercept-config
           #:plugin #:plugin-p #:plugin-name #:plugin-inject #:plugin-provide #:make-plugin
           #:mount #:unmount
           #:provide #:get #:inject #:set #:effect #:revertible
           #:*context*
           #:context-error #:service-unavailable))

(in-package #:cl-cordis.context)

(define-condition context-error (cordis:cordis-error) ())
(define-condition service-unavailable (context-error) ())

(defun ctx-fail (control &rest args)
  (error 'context-error :message (apply #'format nil control args)))

(defvar *context* nil
  "The Context currently executing a plugin's APPLY, or bound by WITH-RUNTIME.")

(defparameter +default-realm+ (gensym "ROOT-REALM")
  "Realm token for services in the default (non-isolated) realm.")

(defstruct (context (:constructor %make-context)
                    (:print-object print-context))
  (parent nil)
  (fiber nil)            ; cl-cordis fiber struct, or NIL for the root fiber
  realms                 ; equal hash table: service name -> realm token
  (defaults '())         ; ((service-name plist) ...) plugin default intercepts
  (layers '()))          ; ((service-name plist) ...) this node's own intercepts

(defun print-context (c stream)
  (print-unreadable-object (c stream :type t)
    (format stream "realm[~a] state ~a" (hash-table-count (context-realms c)) (context-state c))))

(defun make-realm-table (&optional from)
  (let ((h (make-hash-table :test 'equal)))
    (when from
      (maphash (lambda (k v) (setf (gethash k h) v)) from))
    h))

(defun make-root-context ()
  (%make-context :parent nil :fiber nil :realms (make-realm-table)))

(defun copy-context-realms (ctx)
  (make-realm-table (context-realms ctx)))

(defun context-state (ctx)
  "The lifecycle state of CTX's backing fiber: :active, :loading, :failed, or :inactive.
A root context is :active while the runtime is running."
  (let ((f (context-fiber ctx)))
    (if f (cordis:fiber-state f) (if (cordis:running-p) :active :inactive))))

(defun realm-token (ctx name)
  (multiple-value-bind (tok hit) (gethash name (context-realms ctx))
    (if hit tok +default-realm+)))

(defun service-key (ctx name)
  "The internal cl-cordis key CTX uses for service NAME."
  (list (realm-token ctx name) name))

(defun isolate (ctx name &optional label)
  "Derive a child Context whose service NAME lives in its own realm (same backing fiber).
With no LABEL, a fresh realm is created; contexts isolated with EQUAL LABEL values
share one realm for NAME. Other services keep their realms. Nothing reloads."
  (check-type ctx context)
  (let ((tok (if label label (gensym (format nil "ISOLATE-~a-" name))))
        (realms (copy-context-realms ctx)))
    (setf (gethash name realms) tok)
    (%make-context :parent ctx :fiber (context-fiber ctx) :realms realms)))

(defun check-plist (plist what)
  (unless (and (listp plist) (evenp (length plist)))
    (ctx-fail "~a must be a property list, got ~s" what plist))
  plist)

(defun plist-val (plist key)
  (loop for (k v) on plist by #'cddr
        when (equal k key) do (return (values v t))))

(defun merge-plists (base extra)
  "Shallow merge of two plists: EXTRA wins per key; BASE key order is kept, new keys append."
  (let ((keys '()))
    (dolist (source (list base extra))
      (loop for (k nil) on source by #'cddr
            unless (member k keys :test #'equal) do (setf keys (append keys (list k)))))
    (loop for k in keys
          append (list k (multiple-value-bind (v hit) (plist-val extra k)
                           (if hit v (plist-val base k)))))))

(defun intercept (ctx name config)
  "Derive a child Context adding intercept CONFIG (a plist) for service NAME.
Nothing in cl-cordis changes and no fiber reloads; call INTERCEPT-CONFIG to read
the merged plist at any point on the chain."
  (check-type ctx context)
  (check-plist config "intercept config")
  (%make-context :parent ctx :fiber (context-fiber ctx)
                 :realms (copy-context-realms ctx)
                 :layers (list (list name config))))

(defun intercept-config (ctx name)
  "Merged intercept plist for service NAME on CTX: plugin defaults first (outer to
inner), then context intercept layers from root/outermost down to CTX."
  (let ((nodes (reverse (loop for c = ctx then (context-parent c) while c collect c)))
        (acc '()))
    (dolist (kind '(:defaults :layers))
      (dolist (node nodes)
        (dolist (entry (if (eq kind :defaults) (context-defaults node) (context-layers node)))
          (when (equal (first entry) name)
            (setf acc (merge-plists acc (second entry)))))))
    acc))

;;; ---- plugin templates and mounting ----

(defstruct (plugin (:constructor %make-plugin) (:print-object print-plugin))
  name inject provide apply intercept (abandon-on-error t))

(defun print-plugin (p stream)
  (print-unreadable-object (p stream :type t)
    (format stream "~a inject ~s provide ~s" (plugin-name p) (plugin-inject p) (plugin-provide p))))

(defun make-plugin (&key name (inject '()) (provide '()) apply (intercept '()) (abandon-on-error t))
  "Create a plugin template. NAME is a string/symbol used for fiber ids and diagnostics.
INJECT and PROVIDE are lists of service name symbols. APPLY is called as
(APPLY CTX CONFIG) on each activation. INTERCEPT is a list of (SERVICE-NAME PLIST)
default intercept configs for this plugin. ABANDON-ON-ERROR defaults to T so a
failing APPLY rolls back and marks only that fiber failed rather than parking
cl-cordis's global operations runner."
  (unless (and (listp inject) (every #'symbolp inject))
    (ctx-fail "plugin :inject must be a list of symbols, got ~s" inject))
  (unless (and (listp provide) (every #'symbolp provide))
    (ctx-fail "plugin :provide must be a list of symbols, got ~s" provide))
  (unless (every (lambda (e) (and (consp e) (symbolp (first e)) (listp (second e)) (evenp (length (second e)))))
                 intercept)
    (ctx-fail "plugin :intercept must be a list of (name plist) entries, got ~s" intercept))
  (when apply
    (unless (functionp apply) (ctx-fail "plugin :apply must be a function, got ~s" apply)))
  (%make-plugin :name (princ-to-string (or name "plugin"))
                :inject inject :provide provide :apply apply
                :intercept intercept :abandon-on-error abandon-on-error))

(defvar *mount-counter* 0
  "Counter for automatic unique mount ids; incremented under cl-cordis's lock.")

(defun next-mount-id (name rt)
  (cl-cordis::locked (rt)
    (incf *mount-counter*)
    (format nil "~a#~d" name *mount-counter*)))

(defun mount (ctx plugin &key config id)
  "Mount PLUGIN under CTX (into CTX's fiber and realms). Returns a Context backed by
the new fiber. Activation is synchronous when called from outside cl-cordis's
runner thread; if dependencies are missing the returned context is inactive
(:loading) and activates automatically once they arrive.

Derive an intercept context with INTERCEPT before calling MOUNT to give this mount
different intercept config. By default plugin failures roll back the partial
ledger, retire the failed fiber so its provided keys and id are released again, and
signal COMPONENT-ABANDONED to the caller without parking the runner."
  (check-type ctx context)
  (check-type plugin plugin)
  (let* ((rt (cl-cordis::runtime))
         (unique-id (or id (next-mount-id (plugin-name plugin) rt)))
         (mount-ctx (%make-context :parent ctx :fiber nil
                                   :realms (copy-context-realms ctx)
                                   :defaults (plugin-intercept plugin)))
         (comp (cordis:make-component
                :name (plugin-name plugin)
                :inject (mapcar (lambda (n) (service-key ctx n)) (plugin-inject plugin))
                :provide (mapcar (lambda (n) (service-key ctx n)) (plugin-provide plugin))
                :abandon-on-error (plugin-abandon-on-error plugin)
                :apply (lambda (cfg)
                         (setf (context-fiber mount-ctx) cordis:*fiber*)
                         (let ((*context* mount-ctx))
                           (when (plugin-apply plugin)
                             (funcall (plugin-apply plugin) mount-ctx cfg)))))))
    (handler-case
        (let ((f (cordis:in-fiber ((context-fiber ctx))
                   (cordis:use comp :config config :id unique-id))))
          ;; USE returns the fiber even when it is blocked (never ran APPLY), so
          ;; set the backing fiber now for context-state, inject, and unmount.
          (setf (context-fiber mount-ctx) f)
          mount-ctx)
      (error (e)
        ;; If USE created a fiber that failed during activation, retire it so its
        ;; declared keys and id do not stay reserved by a dead loaded fiber.
        (let ((f (context-fiber mount-ctx)))
          (when f (ignore-errors (cordis:retire f))))
        (error e)))))

(defun unmount (ctx)
  "Retire the fiber backing CTX (idempotent). Effects and provided keys unwind, and
readers of those keys stop first. Refuses a root context or a fiber from inside its own APPLY."
  (check-type ctx context)
  (let ((f (context-fiber ctx)))
    (unless f (ctx-fail "cannot unmount a root context (it has no backing plugin fiber)"))
    (cordis:retire f)
    ctx))

;;; ---- services ----

(defun provide (ctx name value &key (wait t))
  "Provide service NAME = VALUE for CTX's backing fiber. The key must be declared
in the plugin's :provide list. Providing again while active cascades to readers
(unless :WAIT NIL). Removal is automatic on fiber teardown. Returns VALUE."
  (cordis:in-fiber ((context-fiber ctx))
    (cordis:provide (service-key ctx name) value :wait wait))
  value)

(defun get (ctx name)
  "Live lookup of service NAME visible in CTX's realm, ignoring declared :inject.
Returns (VALUES VALUE PRESENT-P), so a provided NIL is distinct from an absent key."
  (cordis:value (service-key ctx name)))

(defun inject (ctx name)
  "Declared dependency lookup for service NAME against CTX's backing fiber and its
ancestors (like Cordis declared ctx.foo). Signals CORDIS:UNDECLARED-ACCESS or
CORDIS:INACTIVE-ACCESS when not declared or not active. Call on a context mounted
into a realm where the plugin declared :inject NAME."
  (cordis:in-fiber ((context-fiber ctx))
    (cordis:inject (service-key ctx name))))

(defun set (ctx name value)
  "Cordis ctx.set: replace VALUE of a service this context's own fiber provides
in place, with no cascade and no reader restart. Signals CONTEXT-ERROR if the
service is not currently provided by CTX's own fiber."
  (let ((rt (cl-cordis::runtime))
        (key (service-key ctx name)))
    (cl-cordis::locked (rt)
      (let ((b (gethash key (cl-cordis::runtime-store rt)))
            (me (or (context-fiber ctx) (cl-cordis::runtime-root rt))))
        (unless (and b (eq (cl-cordis::binding-fiber b) me))
          (ctx-fail "ctx.set on ~s refused: not provided by this context's fiber" name))
        (unless (or (eq me (cl-cordis::runtime-root rt)) (cl-cordis::fiber-active me))
          (error 'service-unavailable :message (format nil "ctx.set on ~s: provider fiber is not active" name)))
        (setf (cl-cordis::binding-value b) value)
        value))))

(defun effect (ctx callback)
  "Register CALLBACK's cleanup on CTX's backing fiber lifetime (via cordis:effect).
CALLBACK returns a disposer function; the disposer is returned and also runs on unmount."
  (cordis:in-fiber ((context-fiber ctx))
    (cordis:effect callback)))

(defmacro revertible (ctx action &body undo)
  "Evaluate ACTION as an effect owned by CTX, undone by UNDO."
  `(effect ,ctx (lambda () ,action (lambda () ,@undo))))

;;; ---- runtime helpers ----

(defun start-runtime (&key root)
  "Start cl-cordis and return its root Context. ROOT is an alist of (NAME . VALUE)
root services placed in the default realm."
  (let ((ctx (make-root-context)))
    (cordis:start :root (loop for (name . value) in root
                              collect (list (service-key ctx name) value)))
    ctx))

(defun stop-runtime (&optional ctx)
  "Stop the running cl-cordis runtime (unwinding all fibers). Returns root faults."
  (declare (ignore ctx))
  (cordis:stop))

(defun running-p ()
  "True while a cl-cordis runtime is running."
  (cordis:running-p))

(defmacro with-runtime ((&key root) &body body)
  "Start a fresh runtime, bind CTX (and *CONTEXT*) to its root Context, run BODY, and stop."
  (let ((c (gensym "ROOT-CTX")))
    `(let ((,c (start-runtime :root ,root)))
       (let ((*context* ,c))
         (unwind-protect (progn ,@body)
           (stop-runtime ,c))))))
