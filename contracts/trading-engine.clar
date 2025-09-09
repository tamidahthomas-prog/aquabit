;; Trading Engine Contract
;; Facilitates marketplace operations for water rights trading

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-UNAUTHORIZED (err u200))
(define-constant ERR-INVALID-AMOUNT (err u201))
(define-constant ERR-INSUFFICIENT-BALANCE (err u202))
(define-constant ERR-ORDER-NOT-FOUND (err u203))
(define-constant ERR-INVALID-ORDER (err u204))
(define-constant ERR-ORDER-EXPIRED (err u205))
(define-constant ERR-SELF-TRADE (err u206))
(define-constant ERR-PAUSED (err u207))
(define-constant ERR-INSUFFICIENT-ESCROW (err u208))
(define-constant ERR-INVALID-PRICE (err u209))
(define-constant ERR-ORDER-FILLED (err u210))

;; Trading Constants
(define-constant TRADING-FEE-RATE u50) ;; 0.5% in basis points
(define-constant MIN-ORDER-SIZE u1)
(define-constant MAX-ORDER-DURATION u1000)

;; Data Variables
(define-data-var contract-paused bool false)
(define-data-var next-order-id uint u1)
(define-data-var total-volume uint u0)
(define-data-var collected-fees uint u0)

;; Order Types
(define-constant ORDER-TYPE-BUY u1)
(define-constant ORDER-TYPE-SELL u2)

;; Data Maps
(define-map orders
  { order-id: uint }
  {
    trader: principal,
    order-type: uint,
    amount: uint,
    price: uint,
    region: (string-ascii 32),
    created-at: uint,
    expires-at: uint,
    filled: uint,
    active: bool,
    right-id: (optional uint)
  })

(define-map escrow-balances
  { trader: principal }
  { stx-balance: uint, locked-amount: uint })

(define-map trade-history
  { trade-id: uint }
  {
    buyer: principal,
    seller: principal,
    amount: uint,
    price: uint,
    region: (string-ascii 32),
    timestamp: uint,
    buy-order-id: uint,
    sell-order-id: uint
  })

(define-map user-stats
  { user: principal }
  {
    total-trades: uint,
    total-volume: uint,
    average-price: uint,
    reputation-score: uint
  })

(define-map market-data
  { region: (string-ascii 32) }
  {
    last-price: uint,
    total-volume: uint,
    active-orders: uint,
    price-history: (list 10 uint)
  })

;; Authorization Functions
(define-private (is-contract-owner)
  (is-eq tx-sender CONTRACT-OWNER))

(define-private (contract-not-paused)
  (not (var-get contract-paused)))

(define-private (is-order-owner (order-id uint))
  (match (map-get? orders { order-id: order-id })
    order (is-eq tx-sender (get trader order))
    false))

;; Fee Calculation
(define-private (calculate-fee (amount uint))
  (/ (* amount TRADING-FEE-RATE) u10000))

(define-private (calculate-total-cost (amount uint) (price uint))
  (let ((base-cost (* amount price))
        (fee (calculate-fee base-cost)))
    (+ base-cost fee)))

;; Escrow Management
(define-public (deposit-escrow (amount uint))
  (begin
    (asserts! (contract-not-paused) ERR-PAUSED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    
    ;; Transfer STX to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    ;; Update escrow balance
    (let ((current-escrow (default-to { stx-balance: u0, locked-amount: u0 }
                           (map-get? escrow-balances { trader: tx-sender }))))
      (map-set escrow-balances 
        { trader: tx-sender }
        { 
          stx-balance: (+ (get stx-balance current-escrow) amount),
          locked-amount: (get locked-amount current-escrow)
        }))
    
    (ok amount)))

(define-public (withdraw-escrow (amount uint))
  (let ((escrow (unwrap! (map-get? escrow-balances { trader: tx-sender }) ERR-INSUFFICIENT-ESCROW)))
    (begin
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (> amount u0) ERR-INVALID-AMOUNT)
      (asserts! (<= amount (- (get stx-balance escrow) (get locked-amount escrow))) ERR-INSUFFICIENT-ESCROW)
      
      ;; Update escrow balance
      (map-set escrow-balances 
        { trader: tx-sender }
        { 
          stx-balance: (- (get stx-balance escrow) amount),
          locked-amount: (get locked-amount escrow)
        })
      
      ;; Transfer STX back to user
      (as-contract (stx-transfer? amount tx-sender tx-sender)))))

;; Order Management
(define-public (create-buy-order 
    (amount uint) 
    (price uint) 
    (region (string-ascii 32))
    (duration uint))
  (let 
    ((order-id (var-get next-order-id))
     (expires-at (+ stacks-block-height duration))
     (total-cost (calculate-total-cost amount price))
     (escrow (default-to { stx-balance: u0, locked-amount: u0 }
              (map-get? escrow-balances { trader: tx-sender }))))
    (begin
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (>= amount MIN-ORDER-SIZE) ERR-INVALID-AMOUNT)
      (asserts! (> price u0) ERR-INVALID-PRICE)
      (asserts! (<= duration MAX-ORDER-DURATION) ERR-INVALID-ORDER)
      (asserts! (<= total-cost (- (get stx-balance escrow) (get locked-amount escrow))) ERR-INSUFFICIENT-ESCROW)
      
      ;; Lock funds in escrow
      (map-set escrow-balances 
        { trader: tx-sender }
        { 
          stx-balance: (get stx-balance escrow),
          locked-amount: (+ (get locked-amount escrow) total-cost)
        })
      
      ;; Create order
      (map-set orders 
        { order-id: order-id }
        {
          trader: tx-sender,
          order-type: ORDER-TYPE-BUY,
          amount: amount,
          price: price,
          region: region,
          created-at: stacks-block-height,
          expires-at: expires-at,
          filled: u0,
          active: true,
          right-id: none
        })
      
      ;; Update market data
      (update-market-data region price amount)
      
      (var-set next-order-id (+ order-id u1))
      (ok order-id))))

(define-public (create-sell-order 
    (amount uint) 
    (price uint) 
    (region (string-ascii 32))
    (duration uint)
    (right-id uint))
  (let 
    ((order-id (var-get next-order-id))
     (expires-at (+ stacks-block-height duration)))
    (begin
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (>= amount MIN-ORDER-SIZE) ERR-INVALID-AMOUNT)
      (asserts! (> price u0) ERR-INVALID-PRICE)
      (asserts! (<= duration MAX-ORDER-DURATION) ERR-INVALID-ORDER)
      
      ;; TODO: Verify user owns the water right (requires water-rights contract integration)
      ;; For now, we'll assume verification is done off-chain
      
      ;; Create order
      (map-set orders 
        { order-id: order-id }
        {
          trader: tx-sender,
          order-type: ORDER-TYPE-SELL,
          amount: amount,
          price: price,
          region: region,
          created-at: stacks-block-height,
          expires-at: expires-at,
          filled: u0,
          active: true,
          right-id: (some right-id)
        })
      
      ;; Update market data
      (update-market-data region price amount)
      
      (var-set next-order-id (+ order-id u1))
      (ok order-id))))

;; Order Execution
(define-public (execute-trade (buy-order-id uint) (sell-order-id uint) (trade-amount uint))
  (let 
    ((buy-order (unwrap! (map-get? orders { order-id: buy-order-id }) ERR-ORDER-NOT-FOUND))
     (sell-order (unwrap! (map-get? orders { order-id: sell-order-id }) ERR-ORDER-NOT-FOUND))
     (trade-price (get price sell-order))
     (total-cost (* trade-amount trade-price))
     (fee (calculate-fee total-cost))
     (net-amount (- total-cost fee)))
    (begin
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (get active buy-order) ERR-INVALID-ORDER)
      (asserts! (get active sell-order) ERR-INVALID-ORDER)
      (asserts! (< stacks-block-height (get expires-at buy-order)) ERR-ORDER-EXPIRED)
      (asserts! (< stacks-block-height (get expires-at sell-order)) ERR-ORDER-EXPIRED)
      (asserts! (is-eq (get region buy-order) (get region sell-order)) ERR-INVALID-ORDER)
      (asserts! (>= (get price buy-order) (get price sell-order)) ERR-INVALID-ORDER)
      (asserts! (<= trade-amount (- (get amount buy-order) (get filled buy-order))) ERR-INVALID-AMOUNT)
      (asserts! (<= trade-amount (- (get amount sell-order) (get filled sell-order))) ERR-INVALID-AMOUNT)
      (asserts! (not (is-eq (get trader buy-order) (get trader sell-order))) ERR-SELF-TRADE)
      
      ;; Update order fill amounts
      (map-set orders 
        { order-id: buy-order-id }
        (merge buy-order { filled: (+ (get filled buy-order) trade-amount) }))
      
      (map-set orders 
        { order-id: sell-order-id }
        (merge sell-order { filled: (+ (get filled sell-order) trade-amount) }))
      
      ;; Handle escrow transfers
      (handle-trade-settlement 
        (get trader buy-order) 
        (get trader sell-order) 
        total-cost 
        net-amount 
        fee)
      
      ;; Record trade
      (record-trade buy-order-id sell-order-id trade-amount trade-price (get region buy-order))
      
      ;; Update statistics
      (update-user-stats (get trader buy-order) trade-amount trade-price)
      (update-user-stats (get trader sell-order) trade-amount trade-price)
      
      ;; Check if orders are complete
      (if (is-eq (get filled buy-order) (get amount buy-order))
          (map-set orders { order-id: buy-order-id } (merge buy-order { active: false }))
          true)
      
      (if (is-eq (get filled sell-order) (get amount sell-order))
          (map-set orders { order-id: sell-order-id } (merge sell-order { active: false }))
          true)
      
      (ok trade-amount))))

;; Private Functions
(define-private (handle-trade-settlement 
    (buyer principal) 
    (seller principal) 
    (total-cost uint) 
    (net-amount uint) 
    (fee uint))
  (let 
    ((buyer-escrow (unwrap-panic (map-get? escrow-balances { trader: buyer })))
     (seller-escrow (default-to { stx-balance: u0, locked-amount: u0 }
                     (map-get? escrow-balances { trader: seller }))))
    (begin
      ;; Update buyer's escrow (unlock and reduce balance)
      (map-set escrow-balances 
        { trader: buyer }
        { 
          stx-balance: (- (get stx-balance buyer-escrow) total-cost),
          locked-amount: (- (get locked-amount buyer-escrow) total-cost)
        })
      
      ;; Update seller's escrow (add payment)
      (map-set escrow-balances 
        { trader: seller }
        { 
          stx-balance: (+ (get stx-balance seller-escrow) net-amount),
          locked-amount: (get locked-amount seller-escrow)
        })
      
      ;; Collect platform fee
      (begin (var-set collected-fees (+ (var-get collected-fees) fee)) true)
      true)))

(define-private (update-market-data (region (string-ascii 32)) (price uint) (volume uint))
  (let ((market (default-to 
                  { last-price: u0, total-volume: u0, active-orders: u0, price-history: (list) }
                  (map-get? market-data { region: region }))))
    (map-set market-data 
      { region: region }
      { 
        last-price: price,
        total-volume: (+ (get total-volume market) volume),
        active-orders: (+ (get active-orders market) u1),
        price-history: (unwrap-panic (as-max-len? (append (get price-history market) price) u10))
      })))

(define-private (record-trade 
    (buy-order-id uint) 
    (sell-order-id uint) 
    (amount uint) 
    (price uint) 
    (region (string-ascii 32)))
  (let ((trade-id (var-get total-volume)))
    (begin
      (map-set trade-history 
        { trade-id: trade-id }
        {
          buyer: (get trader (unwrap-panic (map-get? orders { order-id: buy-order-id }))),
          seller: (get trader (unwrap-panic (map-get? orders { order-id: sell-order-id }))),
          amount: amount,
          price: price,
          region: region,
          timestamp: stacks-block-height,
          buy-order-id: buy-order-id,
          sell-order-id: sell-order-id
        })
      (var-set total-volume (+ (var-get total-volume) u1)))))

(define-private (update-user-stats (user principal) (amount uint) (price uint))
  (let ((stats (default-to 
                 { total-trades: u0, total-volume: u0, average-price: u0, reputation-score: u0 }
                 (map-get? user-stats { user: user }))))
    (map-set user-stats 
      { user: user }
      { 
        total-trades: (+ (get total-trades stats) u1),
        total-volume: (+ (get total-volume stats) amount),
        average-price: (/ (+ (* (get average-price stats) (get total-trades stats)) price) 
                         (+ (get total-trades stats) u1)),
        reputation-score: (if (< (get reputation-score stats) u100) (+ (get reputation-score stats) u1) u100)
      })))

;; Order Management Functions
(define-public (cancel-order (order-id uint))
  (let ((order (unwrap! (map-get? orders { order-id: order-id }) ERR-ORDER-NOT-FOUND)))
    (begin
      (asserts! (is-order-owner order-id) ERR-UNAUTHORIZED)
      (asserts! (get active order) ERR-INVALID-ORDER)
      
      ;; If buy order, unlock escrow
      (if (is-eq (get order-type order) ORDER-TYPE-BUY)
          (let ((escrow (unwrap! (map-get? escrow-balances { trader: tx-sender }) ERR-INSUFFICIENT-ESCROW))
                (locked-amount (calculate-total-cost (- (get amount order) (get filled order)) (get price order))))
            (map-set escrow-balances 
              { trader: tx-sender }
              { 
                stx-balance: (get stx-balance escrow),
                locked-amount: (- (get locked-amount escrow) locked-amount)
              }))
          true)
      
      ;; Deactivate order
      (map-set orders 
        { order-id: order-id }
        (merge order { active: false }))
      
      (ok true))))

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

(define-public (collect-fees (recipient principal))
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (let ((fees (var-get collected-fees)))
      (var-set collected-fees u0)
      (as-contract (stx-transfer? fees tx-sender recipient)))))

;; Read-Only Functions
(define-read-only (get-order (order-id uint))
  (map-get? orders { order-id: order-id }))

(define-read-only (get-escrow-balance (trader principal))
  (map-get? escrow-balances { trader: trader }))

(define-read-only (get-trade (trade-id uint))
  (map-get? trade-history { trade-id: trade-id }))

(define-read-only (get-user-stats (user principal))
  (map-get? user-stats { user: user }))

(define-read-only (get-market-data (region (string-ascii 32)))
  (map-get? market-data { region: region }))

(define-read-only (get-contract-stats)
  {
    paused: (var-get contract-paused),
    total-volume: (var-get total-volume),
    collected-fees: (var-get collected-fees),
    next-order-id: (var-get next-order-id)
  })

(define-read-only (calculate-order-cost (amount uint) (price uint))
  (calculate-total-cost amount price))

(define-read-only (get-available-escrow (trader principal))
  (match (map-get? escrow-balances { trader: trader })
    escrow (- (get stx-balance escrow) (get locked-amount escrow))
    u0))

(define-read-only (is-order-active (order-id uint))
  (match (map-get? orders { order-id: order-id })
    order (and (get active order) (< stacks-block-height (get expires-at order)))
    false))
