;; tempo-scheduler.clar
;; Adjusts pod replicas to match current song tempo
;;
;; This contract provides a tempo-based infrastructure scaling mechanism
;; that dynamically adjusts resource allocation based on music BPM

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-invalid-bpm (err u101))
(define-constant err-invalid-replicas (err u102))
(define-constant err-tempo-not-found (err u103))
(define-constant err-service-not-found (err u104))
(define-constant err-invalid-threshold (err u105))
(define-constant err-paused (err u106))

;; Tempo range constants
(define-constant tempo-very-slow u60)
(define-constant tempo-slow u90)
(define-constant tempo-moderate u120)
(define-constant tempo-fast u150)
(define-constant tempo-very-fast u180)

;; Scaling constants
(define-constant min-replicas u1)
(define-constant max-replicas u100)
(define-constant default-replicas u3)

;; Data Variables
(define-data-var contract-paused bool false)
(define-data-var current-global-bpm uint u0)
(define-data-var total-scaling-events uint u0)
(define-data-var global-scaling-multiplier uint u100) ;; Percentage (100 = 1.0x)

;; Data Maps

;; Service registry: tracks all registered services
(define-map services
  { service-id: (string-ascii 64) }
  {
    name: (string-ascii 128),
    current-replicas: uint,
    desired-replicas: uint,
    last-scaled-at: uint,
    enabled: bool
  }
)

;; Tempo thresholds: maps BPM ranges to replica counts
(define-map tempo-thresholds
  { threshold-id: uint }
  {
    min-bpm: uint,
    max-bpm: uint,
    replica-count: uint,
    active: bool
  }
)

;; Scaling history: tracks scaling events
(define-map scaling-history
  { event-id: uint }
  {
    service-id: (string-ascii 64),
    timestamp: uint,
    bpm: uint,
    previous-replicas: uint,
    new-replicas: uint,
    block-height: uint
  }
)

;; Service BPM tracking: current BPM per service
(define-map service-bpm-tracking
  { service-id: (string-ascii 64) }
  {
    current-bpm: uint,
    last-updated: uint,
    update-count: uint
  }
)

;; Private Functions

;; Calculate replicas based on BPM
(define-private (calculate-replicas-from-bpm (bpm uint))
  (let
    (
      (multiplier (var-get global-scaling-multiplier))
      (base-replicas
        (if (<= bpm tempo-very-slow)
          u1
          (if (<= bpm tempo-slow)
            u2
            (if (<= bpm tempo-moderate)
              u3
              (if (<= bpm tempo-fast)
                u5
                u8
              )
            )
          )
        )
      )
    )
    ;; Apply global multiplier and ensure within bounds
    (let
      (
        (scaled-replicas (/ (* base-replicas multiplier) u100))
      )
      (if (< scaled-replicas min-replicas)
        min-replicas
        (if (> scaled-replicas max-replicas)
          max-replicas
          scaled-replicas
        )
      )
    )
  )
)

;; Get replica count from custom threshold
(define-private (get-threshold-replicas (bpm uint) (threshold-id uint))
  (match (map-get? tempo-thresholds { threshold-id: threshold-id })
    threshold
      (if (and
            (>= bpm (get min-bpm threshold))
            (<= bpm (get max-bpm threshold))
            (get active threshold))
        (some (get replica-count threshold))
        none
      )
    none
  )
)

;; Record scaling event
(define-public (record-scaling-event
  (service-id (string-ascii 64))
  (bpm uint)
  (prev-replicas uint)
  (new-replicas uint))
  (let
    (
      (event-id (var-get total-scaling-events))
    )
    (map-set scaling-history
      { event-id: event-id }
      {
        service-id: service-id,
        timestamp: burn-block-height,
        bpm: bpm,
        previous-replicas: prev-replicas,
        new-replicas: new-replicas,
        block-height: burn-block-height
      }
    )
    (var-set total-scaling-events (+ event-id u1))
    (ok event-id)
  )
)

;; Read-only Functions

;; Get service information
(define-read-only (get-service (service-id (string-ascii 64)))
  (ok (map-get? services { service-id: service-id }))
)

;; Get current global BPM
(define-read-only (get-current-bpm)
  (ok (var-get current-global-bpm))
)

;; Get service BPM tracking
(define-read-only (get-service-bpm (service-id (string-ascii 64)))
  (ok (map-get? service-bpm-tracking { service-id: service-id }))
)

;; Get scaling history entry
(define-read-only (get-scaling-event (event-id uint))
  (ok (map-get? scaling-history { event-id: event-id }))
)

;; Get threshold configuration
(define-read-only (get-threshold (threshold-id uint))
  (ok (map-get? tempo-thresholds { threshold-id: threshold-id }))
)

;; Calculate what replicas would be for a given BPM
(define-read-only (preview-scaling (bpm uint))
  (ok (calculate-replicas-from-bpm bpm))
)

;; Check if contract is paused
(define-read-only (is-paused)
  (ok (var-get contract-paused))
)

;; Get total scaling events
(define-read-only (get-total-events)
  (ok (var-get total-scaling-events))
)

;; Public Functions

;; Register a new service
(define-public (register-service (service-id (string-ascii 64)) (name (string-ascii 128)))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (not (var-get contract-paused)) err-paused)
    (ok (map-set services
      { service-id: service-id }
      {
        name: name,
        current-replicas: default-replicas,
        desired-replicas: default-replicas,
        last-scaled-at: burn-block-height,
        enabled: true
      }
    ))
  )
)

;; Update BPM for a service and trigger scaling
(define-public (update-service-bpm (service-id (string-ascii 64)) (new-bpm uint))
  (let
    (
      (service (unwrap! (map-get? services { service-id: service-id }) err-service-not-found))
    )
    (asserts! (not (var-get contract-paused)) err-paused)
    (asserts! (> new-bpm u0) err-invalid-bpm)
    (asserts! (<= new-bpm u300) err-invalid-bpm)
    (asserts! (get enabled service) err-service-not-found)
    
    ;; Update BPM tracking
    (match (map-get? service-bpm-tracking { service-id: service-id })
      existing
        (map-set service-bpm-tracking
          { service-id: service-id }
          {
            current-bpm: new-bpm,
            last-updated: burn-block-height,
            update-count: (+ (get update-count existing) u1)
          }
        )
      (map-set service-bpm-tracking
        { service-id: service-id }
        {
          current-bpm: new-bpm,
          last-updated: burn-block-height,
          update-count: u1
        }
      )
    )
    
    ;; Calculate and apply new replica count
    (let
      (
        (new-replicas (calculate-replicas-from-bpm new-bpm))
        (current-replicas (get current-replicas service))
      )
      (map-set services
        { service-id: service-id }
        (merge service {
          desired-replicas: new-replicas,
          last-scaled-at: burn-block-height
        })
      )
      
      ;; Record the scaling event
      (unwrap-panic (record-scaling-event service-id new-bpm current-replicas new-replicas))
      
      (ok new-replicas)
    )
  )
)

;; Apply desired replicas to current (simulates actual scaling)
(define-public (apply-scaling (service-id (string-ascii 64)))
  (let
    (
      (service (unwrap! (map-get? services { service-id: service-id }) err-service-not-found))
    )
    (asserts! (not (var-get contract-paused)) err-paused)
    (ok (map-set services
      { service-id: service-id }
      (merge service { current-replicas: (get desired-replicas service) })
    ))
  )
)

;; Set custom tempo threshold
(define-public (set-tempo-threshold
  (threshold-id uint)
  (min-bpm uint)
  (max-bpm uint)
  (replica-count uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (< min-bpm max-bpm) err-invalid-threshold)
    (asserts! (>= replica-count min-replicas) err-invalid-replicas)
    (asserts! (<= replica-count max-replicas) err-invalid-replicas)
    (ok (map-set tempo-thresholds
      { threshold-id: threshold-id }
      {
        min-bpm: min-bpm,
        max-bpm: max-bpm,
        replica-count: replica-count,
        active: true
      }
    ))
  )
)

;; Update global BPM
(define-public (set-global-bpm (bpm uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (> bpm u0) err-invalid-bpm)
    (asserts! (<= bpm u300) err-invalid-bpm)
    (var-set current-global-bpm bpm)
    (ok true)
  )
)

;; Set global scaling multiplier
(define-public (set-scaling-multiplier (multiplier uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (>= multiplier u10) err-invalid-threshold) ;; Min 0.1x
    (asserts! (<= multiplier u1000) err-invalid-threshold) ;; Max 10x
    (var-set global-scaling-multiplier multiplier)
    (ok true)
  )
)

;; Pause/unpause contract
(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set contract-paused paused)
    (ok true)
  )
)

;; Enable/disable a service
(define-public (set-service-enabled (service-id (string-ascii 64)) (enabled bool))
  (let
    (
      (service (unwrap! (map-get? services { service-id: service-id }) err-service-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set services
      { service-id: service-id }
      (merge service { enabled: enabled })
    ))
  )
)

;; title: tempo-scheduler
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

