;; Payment API Gateway Smart Contract
;; Abstracts blockchain complexity for traditional businesses

;; Error codes
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-PAYMENT-NOT-FOUND (err u101))
(define-constant ERR-INVALID-AMOUNT (err u102))
(define-constant ERR-PAYMENT-ALREADY-PROCESSED (err u103))
(define-constant ERR-INSUFFICIENT-BALANCE (err u104))
(define-constant ERR-PAYMENT-EXPIRED (err u105))
(define-constant ERR-INVALID-STATUS (err u106))
(define-constant ERR-MERCHANT-NOT-REGISTERED (err u107))
(define-constant ERR-REFUND-NOT-ALLOWED (err u108))

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant PAYMENT-TIMEOUT-BLOCKS u144) ;; ~24 hours in blocks (10min blocks)
(define-constant FEE-PERCENTAGE u250) ;; 2.5% fee (basis points)
(define-constant MIN-PAYMENT-AMOUNT u1000000) ;; 1 STX minimum

;; Payment status enumeration
(define-constant PAYMENT-PENDING u0)
(define-constant PAYMENT-CONFIRMED u1)
(define-constant PAYMENT-FAILED u2)
(define-constant PAYMENT-REFUNDED u3)
(define-constant PAYMENT-EXPIRED u4)

;; Data Variables
(define-data-var payment-counter uint u0)
(define-data-var total-volume uint u0)
(define-data-var contract-balance uint u0)

;; Data Maps
;; Merchant registration
(define-map merchants 
  { merchant-id: (string-ascii 50) }
  {
    owner: principal,
    api-key-hash: (buff 32),
    active: bool,
    fee-rate: uint,
    total-processed: uint,
    registered-at: uint
  }
)

;; Payment records
(define-map payments
  { payment-id: (string-ascii 100) }
  {
    merchant-id: (string-ascii 50),
    customer: (optional principal),
    amount: uint,
    fee: uint,
    status: uint,
    created-at: uint,
    processed-at: (optional uint),
    metadata: (string-ascii 500),
    refund-reason: (optional (string-ascii 200))
  }
)

;; Customer payment addresses (for anonymous payments)
(define-map payment-addresses
  { payment-id: (string-ascii 100) }
  { address: principal }
)

;; Merchant balances
(define-map merchant-balances
  { merchant-id: (string-ascii 50) }
  { available: uint, pending: uint }
)

;; API rate limiting (simple counter-based)
(define-map api-usage
  { merchant-id: (string-ascii 50), period: uint }
  { requests: uint }
)

;; Settlement batches
(define-map settlement-batches
  { batch-id: uint }
  {
    merchant-id: (string-ascii 50),
    amount: uint,
    fee: uint,
    payment-count: uint,
    created-at: uint,
    settled: bool
  }
)

;; Helper Functions
(define-private (is-contract-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (calculate-fee (amount uint) (fee-rate uint))
  (/ (* amount fee-rate) u10000)
)

(define-private (get-current-period)
  ;; Use transaction count as time approximation
  (var-get payment-counter)
)

;; Merchant Management Functions
(define-public (register-merchant 
  (merchant-id (string-ascii 50))
  (owner principal)
  (api-key-hash (buff 32))
  (fee-rate uint))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (is-none (map-get? merchants { merchant-id: merchant-id })) ERR-PAYMENT-ALREADY-PROCESSED)
    
    (map-set merchants
      { merchant-id: merchant-id }
      {
        owner: owner,
        api-key-hash: api-key-hash,
        active: true,
        fee-rate: fee-rate,
        total-processed: u0,
        registered-at: (get-current-period)
      }
    )
    
    (map-set merchant-balances
      { merchant-id: merchant-id }
      { available: u0, pending: u0 }
    )
    
    (ok true)
  )
)

(define-public (update-merchant-status 
  (merchant-id (string-ascii 50))
  (active bool))
  (let ((merchant (unwrap! (map-get? merchants { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED)))
    (asserts! (or (is-contract-owner) (is-eq tx-sender (get owner merchant))) ERR-NOT-AUTHORIZED)
    
    (map-set merchants
      { merchant-id: merchant-id }
      (merge merchant { active: active })
    )
    
    (ok true)
  )
)

;; Payment Creation Functions
(define-public (create-payment
  (payment-id (string-ascii 100))
  (merchant-id (string-ascii 50))
  (amount uint)
  (metadata (string-ascii 500)))
  (let (
    (merchant (unwrap! (map-get? merchants { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED))
    (fee (calculate-fee amount (get fee-rate merchant)))
    (current-period (get-current-period))
  )
    (asserts! (get active merchant) ERR-NOT-AUTHORIZED)
    (asserts! (>= amount MIN-PAYMENT-AMOUNT) ERR-INVALID-AMOUNT)
    (asserts! (is-none (map-get? payments { payment-id: payment-id })) ERR-PAYMENT-ALREADY-PROCESSED)
    
    ;; Rate limiting check
    (let ((usage (default-to { requests: u0 } 
                    (map-get? api-usage { merchant-id: merchant-id, period: current-period }))))
      (asserts! (< (get requests usage) u1000) ERR-NOT-AUTHORIZED) ;; Max 1000 requests per period
      
      (map-set api-usage
        { merchant-id: merchant-id, period: current-period }
        { requests: (+ (get requests usage) u1) }
      )
    )
    
    ;; Create payment record
    (map-set payments
      { payment-id: payment-id }
      {
        merchant-id: merchant-id,
        customer: none,
        amount: amount,
        fee: fee,
        status: PAYMENT-PENDING,
        created-at: current-period,
        processed-at: none,
        metadata: metadata,
        refund-reason: none
      }
    )
    
    ;; Update counters
    (var-set payment-counter (+ (var-get payment-counter) u1))
    
    (ok payment-id)
  )
)

;; Payment Processing Functions
(define-public (process-payment (payment-id (string-ascii 100)))
  (let (
    (payment (unwrap! (map-get? payments { payment-id: payment-id }) ERR-PAYMENT-NOT-FOUND))
    (merchant-id (get merchant-id payment))
    (amount (get amount payment))
    (fee (get fee payment))
    (net-amount (- amount fee))
    (current-period (get-current-period))
  )
    (asserts! (is-eq (get status payment) PAYMENT-PENDING) ERR-PAYMENT-ALREADY-PROCESSED)
    (asserts! (>= (stx-get-balance tx-sender) amount) ERR-INSUFFICIENT-BALANCE)
    
    ;; Check if payment has expired (simple timeout based on counter difference)
    (asserts! (< (- current-period (get created-at payment)) PAYMENT-TIMEOUT-BLOCKS) ERR-PAYMENT-EXPIRED)
    
    ;; Transfer payment amount to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    ;; Update payment record
    (map-set payments
      { payment-id: payment-id }
      (merge payment {
        customer: (some tx-sender),
        status: PAYMENT-CONFIRMED,
        processed-at: (some current-period)
      })
    )
    
    ;; Update merchant balance (pending settlement)
    (let ((balance (unwrap! (map-get? merchant-balances { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED)))
      (map-set merchant-balances
        { merchant-id: merchant-id }
        {
          available: (get available balance),
          pending: (+ (get pending balance) net-amount)
        }
      )
    )
    
    ;; Update merchant stats
    (let ((merchant (unwrap! (map-get? merchants { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED)))
      (map-set merchants
        { merchant-id: merchant-id }
        (merge merchant { total-processed: (+ (get total-processed merchant) amount) })
      )
    )
    
    ;; Update contract totals
    (var-set total-volume (+ (var-get total-volume) amount))
    (var-set contract-balance (+ (var-get contract-balance) amount))
    
    (ok true)
  )
)

;; Settlement Functions
(define-public (create-settlement-batch 
  (merchant-id (string-ascii 50))
  (batch-id uint))
  (let (
    (merchant (unwrap! (map-get? merchants { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED))
    (balance (unwrap! (map-get? merchant-balances { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED))
    (pending-amount (get pending balance))
    (settlement-fee (calculate-fee pending-amount FEE-PERCENTAGE))
  )
    (asserts! (or (is-contract-owner) (is-eq tx-sender (get owner merchant))) ERR-NOT-AUTHORIZED)
    (asserts! (> pending-amount u0) ERR-INVALID-AMOUNT)
    (asserts! (is-none (map-get? settlement-batches { batch-id: batch-id })) ERR-PAYMENT-ALREADY-PROCESSED)
    
    ;; Create settlement batch
    (map-set settlement-batches
      { batch-id: batch-id }
      {
        merchant-id: merchant-id,
        amount: pending-amount,
        fee: settlement-fee,
        payment-count: u1, ;; Simplified
        created-at: (get-current-period),
        settled: false
      }
    )
    
    (ok batch-id)
  )
)

(define-public (settle-batch (batch-id uint))
  (let (
    (batch (unwrap! (map-get? settlement-batches { batch-id: batch-id }) ERR-PAYMENT-NOT-FOUND))
    (merchant-id (get merchant-id batch))
    (merchant (unwrap! (map-get? merchants { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED))
    (amount (get amount batch))
    (fee (get fee batch))
    (net-amount (- amount fee))
  )
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (not (get settled batch)) ERR-PAYMENT-ALREADY-PROCESSED)
    
    ;; Transfer funds to merchant
    (try! (as-contract (stx-transfer? net-amount tx-sender (get owner merchant))))
    
    ;; Update batch status
    (map-set settlement-batches
      { batch-id: batch-id }
      (merge batch { settled: true })
    )
    
    ;; Update merchant balance
    (let ((balance (unwrap! (map-get? merchant-balances { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED)))
      (map-set merchant-balances
        { merchant-id: merchant-id }
        {
          available: (+ (get available balance) net-amount),
          pending: (- (get pending balance) amount)
        }
      )
    )
    
    ;; Update contract balance
    (var-set contract-balance (- (var-get contract-balance) net-amount))
    
    (ok true)
  )
)

;; Refund Functions
(define-public (process-refund 
  (payment-id (string-ascii 100))
  (reason (string-ascii 200)))
  (let (
    (payment (unwrap! (map-get? payments { payment-id: payment-id }) ERR-PAYMENT-NOT-FOUND))
    (merchant-id (get merchant-id payment))
    (merchant (unwrap! (map-get? merchants { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED))
    (customer (unwrap! (get customer payment) ERR-PAYMENT-NOT-FOUND))
    (amount (get amount payment))
    (fee (get fee payment))
    (refund-amount (- amount fee)) ;; Refund minus processing fee
  )
    (asserts! (or (is-contract-owner) (is-eq tx-sender (get owner merchant))) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status payment) PAYMENT-CONFIRMED) ERR-REFUND-NOT-ALLOWED)
    
    ;; Process refund
    (try! (as-contract (stx-transfer? refund-amount tx-sender customer)))
    
    ;; Update payment status
    (map-set payments
      { payment-id: payment-id }
      (merge payment {
        status: PAYMENT-REFUNDED,
        refund-reason: (some reason)
      })
    )
    
    ;; Update merchant balance
    (let ((balance (unwrap! (map-get? merchant-balances { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED)))
      (map-set merchant-balances
        { merchant-id: merchant-id }
        {
          available: (- (get available balance) refund-amount),
          pending: (get pending balance)
        }
      )
    )
    
    (var-set contract-balance (- (var-get contract-balance) refund-amount))
    
    (ok true)
  )
)

;; Query Functions
(define-read-only (get-payment (payment-id (string-ascii 100)))
  (map-get? payments { payment-id: payment-id })
)

(define-read-only (get-merchant (merchant-id (string-ascii 50)))
  (map-get? merchants { merchant-id: merchant-id })
)

(define-read-only (get-merchant-balance (merchant-id (string-ascii 50)))
  (map-get? merchant-balances { merchant-id: merchant-id })
)

(define-read-only (get-settlement-batch (batch-id uint))
  (map-get? settlement-batches { batch-id: batch-id })
)

(define-read-only (get-contract-stats)
  {
    total-payments: (var-get payment-counter),
    total-volume: (var-get total-volume),
    contract-balance: (var-get contract-balance)
  }
)

;; Verify payment status for external APIs
(define-read-only (verify-payment-status (payment-id (string-ascii 100)))
  (match (map-get? payments { payment-id: payment-id })
    payment (ok {
      status: (get status payment),
      amount: (get amount payment),
      confirmed: (is-eq (get status payment) PAYMENT-CONFIRMED)
    })
    ERR-PAYMENT-NOT-FOUND
  )
)

;; Administrative Functions
(define-public (withdraw-fees (amount uint))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (<= amount (var-get contract-balance)) ERR-INSUFFICIENT-BALANCE)
    
    (try! (as-contract (stx-transfer? amount tx-sender CONTRACT-OWNER)))
    (var-set contract-balance (- (var-get contract-balance) amount))
    
    (ok true)
  )
)

(define-public (emergency-pause (merchant-id (string-ascii 50)))
  (let ((merchant (unwrap! (map-get? merchants { merchant-id: merchant-id }) ERR-MERCHANT-NOT-REGISTERED)))
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    
    (map-set merchants
      { merchant-id: merchant-id }
      (merge merchant { active: false })
    )
    
    (ok true)
  )
)