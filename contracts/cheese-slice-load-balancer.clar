;; title: cheese-slice-load-balancer
;; version: 1.0.0
;; summary: Distributes traffic proportionally to cheese consumption
;; description: Dynamic load balancer that routes requests based on consumption patterns

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-INVALID-NODE (err u101))
(define-constant ERR-NODE-NOT-FOUND (err u102))
(define-constant ERR-INVALID-CAPACITY (err u103))
(define-constant ERR-ZERO-CONSUMPTION (err u104))
(define-constant ERR-NODE-ALREADY-EXISTS (err u105))
(define-constant ERR-INSUFFICIENT-CAPACITY (err u106))
(define-constant ERR-NO-ACTIVE-NODES (err u107))
(define-constant MAX-NODES u100)
(define-constant MIN-CAPACITY u10)
(define-constant MAX-CAPACITY u10000)

;; Data Variables
(define-data-var total-nodes uint u0)
(define-data-var total-consumption uint u0)
(define-data-var total-capacity uint u0)
(define-data-var request-counter uint u0)
(define-data-var last-rebalance-block uint u0)
(define-data-var rebalance-interval uint u144) ;; ~1 day in blocks

;; Data Maps
(define-map nodes
  { node-id: principal }
  {
    capacity: uint,
    current-load: uint,
    consumption-score: uint,
    total-requests: uint,
    active: bool,
    last-update: uint
  }
)

(define-map consumption-history
  { node-id: principal, block: uint }
  { amount: uint }
)

(define-map routing-weights
  { node-id: principal }
  { weight: uint }
)

;; Private Functions

(define-private (calculate-weight (capacity uint) (consumption uint))
  (let
    (
      (base-weight (/ (* capacity u100) (+ (var-get total-capacity) u1)))
      (consumption-factor (/ (* consumption u50) (+ (var-get total-consumption) u1)))
    )
    (+ base-weight consumption-factor)
  )
)

(define-private (update-node-weight (node-id principal))
  (let
    (
      (node-data (unwrap! (map-get? nodes { node-id: node-id }) false))
      (capacity (get capacity node-data))
      (consumption (get consumption-score node-data))
      (weight (calculate-weight capacity consumption))
    )
    (map-set routing-weights
      { node-id: node-id }
      { weight: weight }
    )
    true
  )
)

(define-private (is-node-overloaded (node-id principal))
  (let
    (
      (node-data (unwrap! (map-get? nodes { node-id: node-id }) true))
      (capacity (get capacity node-data))
      (current-load (get current-load node-data))
    )
    (>= current-load (/ (* capacity u90) u100)) ;; 90% threshold
  )
)

;; Public Functions

(define-public (register-node (capacity uint))
  (let
    (
      (node-id tx-sender)
      (existing-node (map-get? nodes { node-id: node-id }))
    )
    (asserts! (is-none existing-node) ERR-NODE-ALREADY-EXISTS)
    (asserts! (>= capacity MIN-CAPACITY) ERR-INVALID-CAPACITY)
    (asserts! (<= capacity MAX-CAPACITY) ERR-INVALID-CAPACITY)
    (asserts! (< (var-get total-nodes) MAX-NODES) ERR-INVALID-NODE)
    
    (map-set nodes
      { node-id: node-id }
      {
        capacity: capacity,
        current-load: u0,
        consumption-score: u0,
        total-requests: u0,
        active: true,
        last-update: stacks-block-height
      }
    )
    
    (map-set routing-weights
      { node-id: node-id }
      { weight: u100 }
    )
    
    (var-set total-nodes (+ (var-get total-nodes) u1))
    (var-set total-capacity (+ (var-get total-capacity) capacity))
    (ok node-id)
  )
)

(define-public (record-consumption (amount uint))
  (let
    (
      (node-id tx-sender)
      (node-data (unwrap! (map-get? nodes { node-id: node-id }) ERR-NODE-NOT-FOUND))
    )
    (asserts! (> amount u0) ERR-ZERO-CONSUMPTION)
    
    (map-set nodes
      { node-id: node-id }
      (merge node-data {
        consumption-score: (+ (get consumption-score node-data) amount),
        last-update: stacks-block-height
      })
    )
    
    (map-set consumption-history
      { node-id: node-id, block: stacks-block-height }
      { amount: amount }
    )
    
    (var-set total-consumption (+ (var-get total-consumption) amount))
    (update-node-weight node-id)
    (ok true)
  )
)

(define-public (route-request)
  (let
    (
      (requester tx-sender)
      (counter (var-get request-counter))
    )
    (asserts! (> (var-get total-nodes) u0) ERR-NO-ACTIVE-NODES)
    
    (var-set request-counter (+ counter u1))
    (ok counter)
  )
)

(define-public (update-node-load (node-id principal) (load-delta int))
  (let
    (
      (node-data (unwrap! (map-get? nodes { node-id: node-id }) ERR-NODE-NOT-FOUND))
      (current-load (get current-load node-data))
      (new-load (if (< load-delta 0)
                   (if (> current-load (to-uint (- 0 load-delta)))
                     (- current-load (to-uint (- 0 load-delta)))
                     u0)
                   (+ current-load (to-uint load-delta))))
    )
    (asserts! (<= new-load (get capacity node-data)) ERR-INSUFFICIENT-CAPACITY)
    
    (map-set nodes
      { node-id: node-id }
      (merge node-data {
        current-load: new-load,
        total-requests: (+ (get total-requests node-data) u1),
        last-update: stacks-block-height
      })
    )
    (ok new-load)
  )
)

(define-public (deactivate-node)
  (let
    (
      (node-id tx-sender)
      (node-data (unwrap! (map-get? nodes { node-id: node-id }) ERR-NODE-NOT-FOUND))
    )
    (map-set nodes
      { node-id: node-id }
      (merge node-data { active: false })
    )
    (var-set total-nodes (- (var-get total-nodes) u1))
    (var-set total-capacity (- (var-get total-capacity) (get capacity node-data)))
    (ok true)
  )
)

(define-public (reactivate-node)
  (let
    (
      (node-id tx-sender)
      (node-data (unwrap! (map-get? nodes { node-id: node-id }) ERR-NODE-NOT-FOUND))
    )
    (asserts! (not (get active node-data)) ERR-INVALID-NODE)
    
    (map-set nodes
      { node-id: node-id }
      (merge node-data { active: true })
    )
    (var-set total-nodes (+ (var-get total-nodes) u1))
    (var-set total-capacity (+ (var-get total-capacity) (get capacity node-data)))
    (ok true)
  )
)

;; Read-Only Functions

(define-read-only (get-node-info (node-id principal))
  (map-get? nodes { node-id: node-id })
)

(define-read-only (get-node-weight (node-id principal))
  (map-get? routing-weights { node-id: node-id })
)

(define-read-only (get-consumption-at-block (node-id principal) (block uint))
  (map-get? consumption-history { node-id: node-id, block: block })
)

(define-read-only (get-total-nodes)
  (ok (var-get total-nodes))
)

(define-read-only (get-total-consumption)
  (ok (var-get total-consumption))
)

(define-read-only (get-total-capacity)
  (ok (var-get total-capacity))
)

(define-read-only (get-request-count)
  (ok (var-get request-counter))
)

(define-read-only (get-stats)
  (ok {
    total-nodes: (var-get total-nodes),
    total-consumption: (var-get total-consumption),
    total-capacity: (var-get total-capacity),
    request-counter: (var-get request-counter),
    last-rebalance: (var-get last-rebalance-block)
  })
)

