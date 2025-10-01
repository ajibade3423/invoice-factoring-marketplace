;; title: invoice-trader
;; version: 1.0.0
;; summary: P2P invoice factoring smart contract
;; description: Enable businesses to sell unpaid invoices to investors at discount rates with automated credit assessment

;; Error constants
(define-constant ERR-NOT-AUTHORIZED (err u401))
(define-constant ERR-INVOICE-NOT-FOUND (err u404))
(define-constant ERR-INVALID-AMOUNT (err u400))
(define-constant ERR-INVOICE-EXPIRED (err u410))
(define-constant ERR-INSUFFICIENT-FUNDS (err u402))
(define-constant ERR-INVALID-BID (err u403))
(define-constant ERR-INVOICE-ALREADY-SOLD (err u409))
(define-constant ERR-NOT-INVOICE-OWNER (err u403))
(define-constant ERR-PAYMENT-ALREADY-PROCESSED (err u408))

;; Contract constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant MIN-INVOICE-AMOUNT u1000000) ;; 1 STX minimum
(define-constant MAX-INVOICE-DURATION u8640000) ;; ~90 days in blocks
(define-constant PLATFORM-FEE-RATE u100) ;; 1% in basis points

;; Data variables
(define-data-var next-invoice-id uint u1)
(define-data-var next-bid-id uint u1)
(define-data-var platform-fee-collected uint u0)

;; Invoice data structure
(define-map invoices
  uint
  {
    business: principal,
    customer-name: (string-utf8 100),
    invoice-amount: uint,
    discount-rate: uint, ;; percentage in basis points (100 = 1%)
    due-date: uint, ;; block height when invoice is due
    created-at: uint,
    status: (string-ascii 20), ;; "active", "sold", "paid", "expired"
    winning-bid-id: (optional uint),
    description: (string-utf8 500)
  }
)

;; Bid data structure
(define-map bids
  uint
  {
    investor: principal,
    invoice-id: uint,
    offer-amount: uint, ;; amount investor is willing to pay
    discount-rate: uint, ;; requested discount rate
    created-at: uint,
    status: (string-ascii 20) ;; "active", "accepted", "rejected", "expired"
  }
)

;; Track invoice ownership and payments
(define-map invoice-payments
  uint
  {
    paid-amount: uint,
    paid-at: uint,
    investor: (optional principal)
  }
)

;; Business credit scores (simplified)
(define-map business-scores
  principal
  {
    total-invoices: uint,
    paid-invoices: uint,
    total-volume: uint,
    credit-score: uint ;; 0-1000 scale
  }
)

;; Investor profiles
(define-map investor-profiles
  principal
  {
    total-investments: uint,
    successful-investments: uint,
    total-returns: uint,
    risk-tolerance: uint ;; 1-10 scale
  }
)

;; Private functions

(define-private (calculate-platform-fee (amount uint))
  (/ (* amount PLATFORM-FEE-RATE) u10000)
)

(define-private (update-business-score (business principal) (paid bool))
  (let (
    (current-score (default-to 
      { total-invoices: u0, paid-invoices: u0, total-volume: u0, credit-score: u500 }
      (map-get? business-scores business)
    ))
    (new-score (if paid
      (+ (get credit-score current-score) u10)
      (if (> (get credit-score current-score) u20)
        (- (get credit-score current-score) u20)
        u100
      )
    ))
  )
    (map-set business-scores business
      {
        total-invoices: (+ (get total-invoices current-score) u1),
        paid-invoices: (if paid 
          (+ (get paid-invoices current-score) u1)
          (get paid-invoices current-score)
        ),
        total-volume: (get total-volume current-score),
        credit-score: (if (> new-score u1000) u1000 new-score)
      }
    )
  )
)

(define-private (validate-invoice-data (amount uint) (due-date uint))
  (and
    (>= amount MIN-INVOICE-AMOUNT)
    (<= due-date (+ stacks-block-height MAX-INVOICE-DURATION))
    (> due-date stacks-block-height)
  )
)

;; Public functions

;; List a new invoice for factoring
(define-public (list-invoice 
    (customer-name (string-utf8 100))
    (invoice-amount uint)
    (discount-rate uint)
    (due-date uint)
    (description (string-utf8 500))
  )
  (let (
    (invoice-id (var-get next-invoice-id))
  )
    (asserts! (validate-invoice-data invoice-amount due-date) ERR-INVALID-AMOUNT)
    (asserts! (<= discount-rate u5000) ERR-INVALID-AMOUNT) ;; max 50% discount
    
    (map-set invoices invoice-id
      {
        business: tx-sender,
        customer-name: customer-name,
        invoice-amount: invoice-amount,
        discount-rate: discount-rate,
        due-date: due-date,
        created-at: stacks-block-height,
        status: "active",
        winning-bid-id: none,
        description: description
      }
    )
    
    (var-set next-invoice-id (+ invoice-id u1))
    (ok invoice-id)
  )
)

;; Submit a bid on an invoice
(define-public (submit-bid 
    (invoice-id uint)
    (offer-amount uint)
    (discount-rate uint)
  )
  (let (
    (invoice (unwrap! (map-get? invoices invoice-id) ERR-INVOICE-NOT-FOUND))
    (bid-id (var-get next-bid-id))
  )
    (asserts! (is-eq (get status invoice) "active") ERR-INVOICE-ALREADY-SOLD)
    (asserts! (< stacks-block-height (get due-date invoice)) ERR-INVOICE-EXPIRED)
    (asserts! (> offer-amount u0) ERR-INVALID-BID)
    (asserts! (<= offer-amount (get invoice-amount invoice)) ERR-INVALID-BID)
    
    (map-set bids bid-id
      {
        investor: tx-sender,
        invoice-id: invoice-id,
        offer-amount: offer-amount,
        discount-rate: discount-rate,
        created-at: stacks-block-height,
        status: "active"
      }
    )
    
    (var-set next-bid-id (+ bid-id u1))
    (ok bid-id)
  )
)

;; Accept a bid (by business owner)
(define-public (accept-bid (bid-id uint))
  (let (
    (bid (unwrap! (map-get? bids bid-id) ERR-INVOICE-NOT-FOUND))
    (invoice-id (get invoice-id bid))
    (invoice (unwrap! (map-get? invoices invoice-id) ERR-INVOICE-NOT-FOUND))
    (offer-amount (get offer-amount bid))
    (platform-fee (calculate-platform-fee offer-amount))
    (net-amount (- offer-amount platform-fee))
  )
    (asserts! (is-eq tx-sender (get business invoice)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status invoice) "active") ERR-INVOICE-ALREADY-SOLD)
    (asserts! (is-eq (get status bid) "active") ERR-INVALID-BID)
    
    ;; Transfer funds from investor to business
    (try! (stx-transfer? net-amount (get investor bid) tx-sender))
    
    ;; Transfer platform fee
    (try! (stx-transfer? platform-fee (get investor bid) CONTRACT-OWNER))
    
    ;; Update platform fee collected
    (var-set platform-fee-collected (+ (var-get platform-fee-collected) platform-fee))
    
    ;; Update invoice status
    (map-set invoices invoice-id
      (merge invoice {
        status: "sold",
        winning-bid-id: (some bid-id)
      })
    )
    
    ;; Update bid status
    (map-set bids bid-id
      (merge bid { status: "accepted" })
    )
    
    ;; Initialize invoice payment tracking
    (map-set invoice-payments invoice-id
      {
        paid-amount: u0,
        paid-at: u0,
        investor: (some (get investor bid))
      }
    )
    
    (ok true)
  )
)

;; Process invoice payment (when customer pays)
(define-public (process-payment (invoice-id uint) (payment-amount uint))
  (let (
    (invoice (unwrap! (map-get? invoices invoice-id) ERR-INVOICE-NOT-FOUND))
    (payment-record (unwrap! (map-get? invoice-payments invoice-id) ERR-INVOICE-NOT-FOUND))
    (investor (unwrap! (get investor payment-record) ERR-INVOICE-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get business invoice)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status invoice) "sold") ERR-INVALID-AMOUNT)
    (asserts! (is-eq (get paid-amount payment-record) u0) ERR-PAYMENT-ALREADY-PROCESSED)
    (asserts! (> payment-amount u0) ERR-INVALID-AMOUNT)
    
    ;; Transfer payment to investor
    (try! (stx-transfer? payment-amount tx-sender investor))
    
    ;; Update payment record
    (map-set invoice-payments invoice-id
      {
        paid-amount: payment-amount,
        paid-at: stacks-block-height,
        investor: (some investor)
      }
    )
    
    ;; Update invoice status
    (map-set invoices invoice-id
      (merge invoice { status: "paid" })
    )
    
    ;; Update business credit score
    (update-business-score (get business invoice) true)
    
    ;; Update investor profile
    (let (
      (investor-profile (default-to
        { total-investments: u0, successful-investments: u0, total-returns: u0, risk-tolerance: u5 }
        (map-get? investor-profiles investor)
      ))
    )
      (map-set investor-profiles investor
        {
          total-investments: (get total-investments investor-profile),
          successful-investments: (+ (get successful-investments investor-profile) u1),
          total-returns: (+ (get total-returns investor-profile) payment-amount),
          risk-tolerance: (get risk-tolerance investor-profile)
        }
      )
    )
    
    (ok true)
  )
)

;; Read-only functions

(define-read-only (get-invoice (invoice-id uint))
  (map-get? invoices invoice-id)
)

(define-read-only (get-bid (bid-id uint))
  (map-get? bids bid-id)
)

(define-read-only (get-business-score (business principal))
  (map-get? business-scores business)
)

(define-read-only (get-investor-profile (investor principal))
  (map-get? investor-profiles investor)
)

(define-read-only (get-invoice-payment (invoice-id uint))
  (map-get? invoice-payments invoice-id)
)

(define-read-only (get-platform-stats)
  {
    total-fees-collected: (var-get platform-fee-collected),
    next-invoice-id: (var-get next-invoice-id),
    next-bid-id: (var-get next-bid-id)
  }
)

