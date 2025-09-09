;; Water Rights Registry Contract
;; Manages tokenized water rights and irrigation quotas

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-UNAUTHORIZED (err u100))
(define-constant ERR-INVALID-AMOUNT (err u101))
(define-constant ERR-INSUFFICIENT-BALANCE (err u102))
(define-constant ERR-ALREADY-EXISTS (err u103))
(define-constant ERR-NOT-FOUND (err u104))
(define-constant ERR-QUOTA-EXCEEDED (err u105))
(define-constant ERR-EXPIRED-RIGHTS (err u106))
(define-constant ERR-INVALID-AUTHORITY (err u107))
(define-constant ERR-PAUSED (err u108))
(define-constant ERR-INVALID-REGION (err u109))
(define-constant ERR-USAGE-VIOLATION (err u110))

;; Data Variables
(define-data-var contract-paused bool false)
(define-data-var total-supply uint u0)
(define-data-var next-right-id uint u1)

;; Data Maps
(define-map water-rights
  { right-id: uint }
  {
    owner: principal,
    region: (string-ascii 32),
    allocation: uint,
    used: uint,
    issued-at: uint,
    expires-at: uint,
    right-type: (string-ascii 16),
    active: bool
  })

(define-map user-balances
  { user: principal, region: (string-ascii 32) }
  { balance: uint, total-allocation: uint })

(define-map authorities
  { authority: principal }
  { authorized: bool, region: (string-ascii 32), permissions: uint })

(define-map usage-history
  { right-id: uint, period: uint }
  { amount-used: uint, timestamp: uint })

(define-map region-limits
  { region: (string-ascii 32) }
  { max-allocation: uint, current-allocation: uint })

;; Authorization Functions
(define-private (is-contract-owner)
  (is-eq tx-sender CONTRACT-OWNER))

(define-private (is-authorized-authority (region (string-ascii 32)))
  (default-to false 
    (get authorized (map-get? authorities { authority: tx-sender }))))

(define-private (is-right-owner (right-id uint))
  (match (map-get? water-rights { right-id: right-id })
    right (is-eq tx-sender (get owner right))
    false))

(define-private (contract-not-paused)
  (not (var-get contract-paused)))

;; Authority Management
(define-public (add-authority (authority principal) (region (string-ascii 32)) (permissions uint))
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (asserts! (contract-not-paused) ERR-PAUSED)
    (map-set authorities 
      { authority: authority }
      { authorized: true, region: region, permissions: permissions })
    (ok true)))

(define-public (remove-authority (authority principal))
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (map-set authorities 
      { authority: authority }
      { authorized: false, region: "", permissions: u0 })
    (ok true)))

;; Region Management
(define-public (set-region-limits (region (string-ascii 32)) (max-allocation uint))
  (begin
    (asserts! (is-authorized-authority region) ERR-UNAUTHORIZED)
    (asserts! (contract-not-paused) ERR-PAUSED)
    (let ((current (default-to u0 (get current-allocation (map-get? region-limits { region: region })))))
      (map-set region-limits 
        { region: region }
        { max-allocation: max-allocation, current-allocation: current })
      (ok true))))

;; Water Rights Issuance
(define-public (issue-water-right 
    (recipient principal)
    (region (string-ascii 32))
    (allocation uint)
    (duration uint)
    (right-type (string-ascii 16)))
  (let 
    ((right-id (var-get next-right-id))
     (expires-at (+ stacks-block-height duration))
     (region-info (map-get? region-limits { region: region })))
    (begin
      (asserts! (is-authorized-authority region) ERR-UNAUTHORIZED)
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (> allocation u0) ERR-INVALID-AMOUNT)
      
      ;; Check region capacity if region exists
      (if (is-some region-info)
        (let ((info (unwrap-panic region-info)))
          (asserts! (<= (+ (get current-allocation info) allocation) 
                        (get max-allocation info)) ERR-QUOTA-EXCEEDED))
        true)
      
      ;; Create water right
      (map-set water-rights 
        { right-id: right-id }
        {
          owner: recipient,
          region: region,
          allocation: allocation,
          used: u0,
          issued-at: stacks-block-height,
          expires-at: expires-at,
          right-type: right-type,
          active: true
        })
      
      ;; Update user balance
      (let ((current-balance (default-to { balance: u0, total-allocation: u0 } 
                               (map-get? user-balances { user: recipient, region: region }))))
        (map-set user-balances 
          { user: recipient, region: region }
          { 
            balance: (+ (get balance current-balance) allocation),
            total-allocation: (+ (get total-allocation current-balance) allocation)
          }))
      
      ;; Update region allocation if region exists
      (if (is-some region-info)
        (let ((info (unwrap-panic region-info)))
          (map-set region-limits 
            { region: region }
            { 
              max-allocation: (get max-allocation info),
              current-allocation: (+ (get current-allocation info) allocation)
            }))
        true)
      
      ;; Update contract state
      (var-set total-supply (+ (var-get total-supply) allocation))
      (var-set next-right-id (+ right-id u1))
      
      (ok right-id))))

;; Water Usage Recording
(define-public (record-usage (right-id uint) (amount uint))
  (let ((right (unwrap! (map-get? water-rights { right-id: right-id }) ERR-NOT-FOUND)))
    (begin
      (asserts! (or (is-right-owner right-id) (is-authorized-authority (get region right))) ERR-UNAUTHORIZED)
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (get active right) ERR-NOT-FOUND)
      (asserts! (< stacks-block-height (get expires-at right)) ERR-EXPIRED-RIGHTS)
      (asserts! (<= (+ (get used right) amount) (get allocation right)) ERR-QUOTA-EXCEEDED)
      
      ;; Update water right usage
      (map-set water-rights 
        { right-id: right-id }
        (merge right { used: (+ (get used right) amount) }))
      
      ;; Record usage history
      (map-set usage-history 
        { right-id: right-id, period: stacks-block-height }
        { amount-used: amount, timestamp: stacks-block-height })
      
      (ok true))))

;; Transfer Water Rights
(define-public (transfer-right (right-id uint) (recipient principal))
  (let ((right (unwrap! (map-get? water-rights { right-id: right-id }) ERR-NOT-FOUND)))
    (begin
      (asserts! (is-right-owner right-id) ERR-UNAUTHORIZED)
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (get active right) ERR-NOT-FOUND)
      (asserts! (< stacks-block-height (get expires-at right)) ERR-EXPIRED-RIGHTS)
      
      (let ((region (get region right))
            (allocation (get allocation right))
            (old-owner (get owner right)))
        
        ;; Update old owner balance
        (let ((old-balance (unwrap! (map-get? user-balances { user: old-owner, region: region }) ERR-NOT-FOUND)))
          (map-set user-balances 
            { user: old-owner, region: region }
            { 
              balance: (- (get balance old-balance) allocation),
              total-allocation: (get total-allocation old-balance)
            }))
        
        ;; Update new owner balance
        (let ((new-balance (default-to { balance: u0, total-allocation: u0 }
                             (map-get? user-balances { user: recipient, region: region }))))
          (map-set user-balances 
            { user: recipient, region: region }
            { 
              balance: (+ (get balance new-balance) allocation),
              total-allocation: (+ (get total-allocation new-balance) allocation)
            }))
        
        ;; Transfer ownership
        (map-set water-rights 
          { right-id: right-id }
          (merge right { owner: recipient }))
        
        (ok true)))))

;; Partial Transfer (Trading)
(define-public (transfer-partial (right-id uint) (recipient principal) (amount uint))
  (let ((right (unwrap! (map-get? water-rights { right-id: right-id }) ERR-NOT-FOUND)))
    (begin
      (asserts! (is-right-owner right-id) ERR-UNAUTHORIZED)
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (get active right) ERR-NOT-FOUND)
      (asserts! (< stacks-block-height (get expires-at right)) ERR-EXPIRED-RIGHTS)
      (asserts! (> amount u0) ERR-INVALID-AMOUNT)
      (asserts! (<= amount (- (get allocation right) (get used right))) ERR-INSUFFICIENT-BALANCE)
      
      (let ((region (get region right))
            (old-owner (get owner right))
            (new-right-id (var-get next-right-id)))
        
        ;; Reduce original allocation
        (map-set water-rights 
          { right-id: right-id }
          (merge right { allocation: (- (get allocation right) amount) }))
        
        ;; Create new right for recipient
        (map-set water-rights 
          { right-id: new-right-id }
          {
            owner: recipient,
            region: region,
            allocation: amount,
            used: u0,
            issued-at: stacks-block-height,
            expires-at: (get expires-at right),
            right-type: (get right-type right),
            active: true
          })
        
        ;; Update balances
        (let ((old-balance (unwrap! (map-get? user-balances { user: old-owner, region: region }) ERR-NOT-FOUND)))
          (map-set user-balances 
            { user: old-owner, region: region }
            { 
              balance: (- (get balance old-balance) amount),
              total-allocation: (get total-allocation old-balance)
            }))
        
        (let ((new-balance (default-to { balance: u0, total-allocation: u0 }
                             (map-get? user-balances { user: recipient, region: region }))))
          (map-set user-balances 
            { user: recipient, region: region }
            { 
              balance: (+ (get balance new-balance) amount),
              total-allocation: (+ (get total-allocation new-balance) amount)
            }))
        
        (var-set next-right-id (+ new-right-id u1))
        (ok new-right-id)))))

;; Administrative Functions
(define-public (pause-contract)
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (var-set contract-paused true)
    (ok true)))

(define-public (unpause-contract)
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (var-set contract-paused false)
    (ok true)))

(define-public (revoke-right (right-id uint))
  (let ((right (unwrap! (map-get? water-rights { right-id: right-id }) ERR-NOT-FOUND)))
    (begin
      (asserts! (is-authorized-authority (get region right)) ERR-UNAUTHORIZED)
      (map-set water-rights 
        { right-id: right-id }
        (merge right { active: false }))
      (ok true))))

;; Read-Only Functions
(define-read-only (get-water-right (right-id uint))
  (map-get? water-rights { right-id: right-id }))

(define-read-only (get-user-balance (user principal) (region (string-ascii 32)))
  (map-get? user-balances { user: user, region: region }))

(define-read-only (get-authority (authority principal))
  (map-get? authorities { authority: authority }))

(define-read-only (get-region-info (region (string-ascii 32)))
  (map-get? region-limits { region: region }))

(define-read-only (get-usage-history (right-id uint) (period uint))
  (map-get? usage-history { right-id: right-id, period: period }))

(define-read-only (get-total-supply)
  (var-get total-supply))

(define-read-only (get-contract-info)
  {
    paused: (var-get contract-paused),
    total-supply: (var-get total-supply),
    next-right-id: (var-get next-right-id)
  })

(define-read-only (is-right-expired (right-id uint))
  (match (map-get? water-rights { right-id: right-id })
    right (>= stacks-block-height (get expires-at right))
    false))

(define-read-only (get-available-quota (right-id uint))
  (match (map-get? water-rights { right-id: right-id })
    right (- (get allocation right) (get used right))
    u0))

(define-read-only (check-quota-compliance (right-id uint))
  (match (map-get? water-rights { right-id: right-id })
    right {
      allocated: (get allocation right),
      used: (get used right),
      remaining: (- (get allocation right) (get used right)),
      compliance: (<= (get used right) (get allocation right))
    }
    { allocated: u0, used: u0, remaining: u0, compliance: false }))
