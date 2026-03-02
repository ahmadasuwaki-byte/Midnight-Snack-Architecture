;; title: leftover-cache-invalidation
;; version: 1.0.0
;; summary: Expires cached data when food reaches questionable freshness
;; description: Cache management system with time-based and freshness-based invalidation

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u200))
(define-constant ERR-CACHE-NOT-FOUND (err u201))
(define-constant ERR-INVALID-TTL (err u202))
(define-constant ERR-CACHE-EXPIRED (err u203))
(define-constant ERR-INVALID-FRESHNESS (err u204))
(define-constant ERR-KEY-TOO-LONG (err u205))
(define-constant ERR-VALUE-TOO-LONG (err u206))
(define-constant ERR-CACHE-EXISTS (err u207))
(define-constant ERR-INVALID-SCORE (err u208))
(define-constant MIN-TTL u10) ;; ~10 blocks minimum
(define-constant MAX-TTL u52560) ;; ~1 year in blocks
(define-constant MAX-KEY-LENGTH u128)
(define-constant MAX-VALUE-LENGTH u1024)
(define-constant FRESHNESS-THRESHOLD u50) ;; Below this is questionable
(define-constant STALE-MULTIPLIER u2)

;; Data Variables
(define-data-var total-cache-entries uint u0)
(define-data-var total-hits uint u0)
(define-data-var total-misses uint u0)
(define-data-var total-invalidations uint u0)
(define-data-var last-cleanup-block uint u0)
(define-data-var cleanup-interval uint u144) ;; ~1 day

;; Data Maps
(define-map cache-entries
  { key: (string-ascii 128) }
  {
    value: (string-ascii 1024),
    created-at: uint,
    expires-at: uint,
    freshness-score: uint,
    access-count: uint,
    last-accessed: uint,
    owner: principal
  }
)

(define-map freshness-history
  { key: (string-ascii 128), block: uint }
  { score: uint }
)

(define-map cache-metadata
  { owner: principal }
  {
    total-entries: uint,
    total-size: uint
  }
)

;; Private Functions

(define-private (calculate-freshness-score (created-at uint) (expires-at uint) (current-block uint))
  (let
    (
      (total-lifetime (- expires-at created-at))
      (elapsed (- current-block created-at))
      (remaining (if (> expires-at current-block) (- expires-at current-block) u0))
    )
    (if (is-eq total-lifetime u0)
      u0
      (/ (* remaining u100) total-lifetime)
    )
  )
)

(define-private (is-cache-fresh (key (string-ascii 128)))
  (match (map-get? cache-entries { key: key })
    entry
    (let
      (
        (freshness (calculate-freshness-score 
          (get created-at entry)
          (get expires-at entry)
          stacks-block-height))
      )
      (>= freshness FRESHNESS-THRESHOLD)
    )
    false
  )
)

(define-private (is-cache-expired (key (string-ascii 128)))
  (match (map-get? cache-entries { key: key })
    entry
    (>= stacks-block-height (get expires-at entry))
    true
  )
)

(define-private (update-freshness-history (key (string-ascii 128)) (score uint))
  (begin
    (map-set freshness-history
      { key: key, block: stacks-block-height }
      { score: score }
    )
    true
  )
)

(define-private (calculate-adjusted-ttl (base-ttl uint) (freshness uint))
  (if (< freshness FRESHNESS-THRESHOLD)
    (/ base-ttl STALE-MULTIPLIER) ;; Reduce TTL for stale items
    base-ttl
  )
)

(define-private (increment-owner-stats (owner principal) (size-delta uint))
  (let
    (
      (metadata (default-to 
        { total-entries: u0, total-size: u0 }
        (map-get? cache-metadata { owner: owner })))
    )
    (map-set cache-metadata
      { owner: owner }
      {
        total-entries: (+ (get total-entries metadata) u1),
        total-size: (+ (get total-size metadata) size-delta)
      }
    )
    true
  )
)

(define-private (decrement-owner-stats (owner principal) (size-delta uint))
  (let
    (
      (metadata (default-to 
        { total-entries: u0, total-size: u0 }
        (map-get? cache-metadata { owner: owner })))
      (new-entries (if (> (get total-entries metadata) u0) (- (get total-entries metadata) u1) u0))
      (new-size (if (> (get total-size metadata) size-delta) (- (get total-size metadata) size-delta) u0))
    )
    (map-set cache-metadata
      { owner: owner }
      {
        total-entries: new-entries,
        total-size: new-size
      }
    )
    true
  )
)

;; Public Functions

(define-public (set-cache (key (string-ascii 128)) (value (string-ascii 1024)) (ttl uint))
  (let
    (
      (owner tx-sender)
      (existing (map-get? cache-entries { key: key }))
      (expires-at (+ stacks-block-height ttl))
    )
    (asserts! (>= ttl MIN-TTL) ERR-INVALID-TTL)
    (asserts! (<= ttl MAX-TTL) ERR-INVALID-TTL)
    (asserts! (<= (len key) MAX-KEY-LENGTH) ERR-KEY-TOO-LONG)
    (asserts! (<= (len value) MAX-VALUE-LENGTH) ERR-VALUE-TOO-LONG)
    
    (map-set cache-entries
      { key: key }
      {
        value: value,
        created-at: stacks-block-height,
        expires-at: expires-at,
        freshness-score: u100,
        access-count: u0,
        last-accessed: stacks-block-height,
        owner: owner
      }
    )
    
    (increment-owner-stats owner (len value))
    (var-set total-cache-entries (+ (var-get total-cache-entries) u1))
    (update-freshness-history key u100)
    (ok true)
  )
)

(define-public (get-cache (key (string-ascii 128)))
  (let
    (
      (entry (unwrap! (map-get? cache-entries { key: key }) ERR-CACHE-NOT-FOUND))
      (freshness (calculate-freshness-score 
        (get created-at entry)
        (get expires-at entry)
        stacks-block-height))
    )
    (asserts! (not (is-cache-expired key)) ERR-CACHE-EXPIRED)
    
    ;; Update access stats
    (map-set cache-entries
      { key: key }
      (merge entry {
        access-count: (+ (get access-count entry) u1),
        last-accessed: stacks-block-height,
        freshness-score: freshness
      })
    )
    
    (var-set total-hits (+ (var-get total-hits) u1))
    (update-freshness-history key freshness)
    (ok (get value entry))
  )
)

(define-public (invalidate-cache (key (string-ascii 128)))
  (let
    (
      (entry (unwrap! (map-get? cache-entries { key: key }) ERR-CACHE-NOT-FOUND))
      (owner (get owner entry))
    )
    (asserts! (is-eq tx-sender owner) ERR-NOT-AUTHORIZED)
    
    (map-delete cache-entries { key: key })
    (decrement-owner-stats owner (len (get value entry)))
    (var-set total-cache-entries (- (var-get total-cache-entries) u1))
    (var-set total-invalidations (+ (var-get total-invalidations) u1))
    (ok true)
  )
)

(define-public (invalidate-expired)
  (begin
    (var-set last-cleanup-block stacks-block-height)
    (ok (var-get total-invalidations))
  )
)

(define-public (refresh-cache (key (string-ascii 128)) (new-ttl uint))
  (let
    (
      (entry (unwrap! (map-get? cache-entries { key: key }) ERR-CACHE-NOT-FOUND))
      (owner (get owner entry))
      (new-expires-at (+ stacks-block-height new-ttl))
    )
    (asserts! (is-eq tx-sender owner) ERR-NOT-AUTHORIZED)
    (asserts! (>= new-ttl MIN-TTL) ERR-INVALID-TTL)
    (asserts! (<= new-ttl MAX-TTL) ERR-INVALID-TTL)
    
    (map-set cache-entries
      { key: key }
      (merge entry {
        expires-at: new-expires-at,
        freshness-score: u100,
        last-accessed: stacks-block-height
      })
    )
    (update-freshness-history key u100)
    (ok true)
  )
)

(define-public (update-cache-value (key (string-ascii 128)) (new-value (string-ascii 1024)))
  (let
    (
      (entry (unwrap! (map-get? cache-entries { key: key }) ERR-CACHE-NOT-FOUND))
      (owner (get owner entry))
    )
    (asserts! (is-eq tx-sender owner) ERR-NOT-AUTHORIZED)
    (asserts! (<= (len new-value) MAX-VALUE-LENGTH) ERR-VALUE-TOO-LONG)
    
    (map-set cache-entries
      { key: key }
      (merge entry {
        value: new-value,
        last-accessed: stacks-block-height
      })
    )
    (ok true)
  )
)

(define-public (record-miss)
  (begin
    (var-set total-misses (+ (var-get total-misses) u1))
    (ok (var-get total-misses))
  )
)

;; Read-Only Functions

(define-read-only (get-cache-info (key (string-ascii 128)))
  (map-get? cache-entries { key: key })
)

(define-read-only (get-freshness-score (key (string-ascii 128)))
  (match (map-get? cache-entries { key: key })
    entry
    (ok (calculate-freshness-score 
      (get created-at entry)
      (get expires-at entry)
      stacks-block-height))
    ERR-CACHE-NOT-FOUND
  )
)

(define-read-only (check-is-expired (key (string-ascii 128)))
  (ok (is-cache-expired key))
)

(define-read-only (check-is-fresh (key (string-ascii 128)))
  (ok (is-cache-fresh key))
)

(define-read-only (get-freshness-at-block (key (string-ascii 128)) (block uint))
  (map-get? freshness-history { key: key, block: block })
)

(define-read-only (get-owner-metadata (owner principal))
  (map-get? cache-metadata { owner: owner })
)

(define-read-only (get-cache-stats)
  (ok {
    total-entries: (var-get total-cache-entries),
    total-hits: (var-get total-hits),
    total-misses: (var-get total-misses),
    total-invalidations: (var-get total-invalidations),
    hit-rate: (if (> (+ (var-get total-hits) (var-get total-misses)) u0)
                (/ (* (var-get total-hits) u100) (+ (var-get total-hits) (var-get total-misses)))
                u0),
    last-cleanup: (var-get last-cleanup-block)
  })
)

(define-read-only (get-total-entries)
  (ok (var-get total-cache-entries))
)

(define-read-only (get-hit-rate)
  (let
    (
      (total (+ (var-get total-hits) (var-get total-misses)))
    )
    (if (> total u0)
      (ok (/ (* (var-get total-hits) u100) total))
      (ok u0)
    )
  )
)
