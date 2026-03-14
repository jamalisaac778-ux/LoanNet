;; LoanNet: Blockchain Loan Underwriter - Automate credit checks via proofs
;; Contract: loan-underwriter
;; Notes:
;; - No cross-contract calls
;; - No trait usage
;; - Clarity v3 compatible

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Constants and configuration
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-PAUSED (err u101))
(define-constant ERR-ALREADY-INITIALIZED (err u102))
(define-constant ERR-NOT-REGISTERED (err u103))
(define-constant ERR-ALREADY-REGISTERED (err u104))
(define-constant ERR-INVALID-PARAMS (err u105))
(define-constant ERR-NOT-FOUND (err u106))
(define-constant ERR-BAD-STATUS (err u107))
(define-constant ERR-PAYMENT-TOO-LARGE (err u108))
(define-constant ERR-ZERO-AMOUNT (err u109))
(define-constant ERR-DTI-TOO-HIGH (err u110))
(define-constant ERR-SCORE-LOW (err u111))
(define-constant ERR-NO-DEBT (err u112))

(define-constant VERSION u1)
(define-constant ONE-YEAR-BLOCKS u52560) ;; assuming ~10 minutes blocks on Stacks: 6 blocks/hour * 24 * 365 = 52560
(define-constant BPS u10000) ;; basis points divider

;; Application status enum
(define-constant APP-NEW u0)
(define-constant APP-APPROVED u1)
(define-constant APP-REJECTED u2)
(define-constant APP-CANCELLED u3)

;; Loan status enum
(define-constant LOAN-ACTIVE u0)
(define-constant LOAN-CLOSED u1)
(define-constant LOAN-DEFAULTED u2)
(define-constant LOAN-LIQUIDATED u3)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Data variables
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
(define-data-var admin (optional principal) none)
(define-data-var paused bool false)
(define-data-var next-app-id uint u1)
(define-data-var next-loan-id uint u1)
(define-data-var base-rate-bps uint u500) ;; 5%
(define-data-var max-dti-bps uint u4000)   ;; 40%
(define-data-var min-score uint u600)      ;; min passing score out of 850
(define-data-var late-grace-blocks uint u144) ;; ~1 day grace period
(define-data-var liquidation-late-threshold uint u3) ;; 3 late cycles

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Data maps
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
(define-map borrowers
  { who: principal }
  { registered: bool,
    score: uint,
    income: uint,
    debts: uint,
    history: uint,      ;; abstract metric 0..1000
    created-at: uint,
    updated-at: uint
  }
)

(define-map applications
  { id: uint }
  { borrower: principal,
    amount: uint,
    term: uint,        ;; in blocks
    collateral: uint,  ;; abstract collateral value
    purpose: uint,     ;; purpose code
    status: uint,
    score: uint,
    rate-bps: uint,
    created-at: uint,
    processed-at: uint
  }
)

(define-map loans
  { id: uint }
  { borrower: principal,
    principal: uint,
    rate-bps: uint,
    term: uint,
    start-block: uint,
    balance: uint,
    paid: uint,
    status: uint,
    collateral: uint,
    app-id: uint,
    next-due: uint,
    late-count: uint
  }
)

(define-map payments
  { loan-id: uint, seq: uint }
  { amount: uint, when: uint }
)

(define-map borrower-loans
  { who: principal, loan-id: uint }
  { active: bool }
)

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Helper functions
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
(define-private (is-admin (who principal))
  (match (var-get admin)
    some-admin (is-eq who some-admin)
    false))

(define-private (assert-admin)
  (if (is-admin tx-sender)
      (ok true)
      ERR-NOT-AUTHORIZED))

(define-private (assert-not-paused)
  (if (var-get paused) ERR-PAUSED (ok true)))

(define-private (now)
  burn-block-height)

(define-private (min (a uint) (b uint)) (if (< a b) a b))
(define-private (max (a uint) (b uint)) (if (> a b) a b))

;; Compute credit score [300..850]
(define-private (compute-score (income uint) (debts uint) (history uint))
  (let
    (
      (base u300)
      (max-add u550)
      (safe-income (if (> income u0) income u1))
      (dti (* u10000 (/ (min debts income) safe-income)))
      ;; lower DTI -> higher points; history 0..1000 maps into points
      (dti-points (max u0 (- u4000 (min dti u4000))))
      (history-points (min history u1000))
      (raw (+ base (/ (* max-add (+ dti-points (/ history-points u2))) u5000)))
    ) raw))

;; Calculate interest rate (bps) based on score, term, amount, collateral
(define-read-only (calculate-interest-rate (score uint) (term uint) (amount uint) (collateral uint))
  (let
    (
      (base (var-get base-rate-bps))
      (risk-adj (if (> score u780) u0 (if (> score u700) u150 (if (> score u650) u300 u600))))
      (term-adj (if (> term ONE-YEAR-BLOCKS) u100 u0))
      (size-adj (if (> amount u100000000) u50 u0))
      (collat-adj (if (> collateral (/ amount u2)) u0 u100))
    )
    (+ base (+ risk-adj (+ term-adj (- u0 collat-adj))))))

;; DTI in bps
(define-read-only (calc-dti-bps (income uint) (debts uint))
  (let ((safe-income (if (> income u0) income u1)))
    (* u10000 (/ (min debts income) safe-income))))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Public admin and configuration
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
(define-public (init-admin (who principal))
  (begin
    (asserts! (is-none (var-get admin)) ERR-ALREADY-INITIALIZED)
    (var-set admin (some who))
    (ok who)))

(define-public (pause)
  (begin
    (try! (assert-admin))
    (var-set paused true)
    (ok true)))

(define-public (unpause)
  (begin
    (try! (assert-admin))
    (var-set paused false)
    (ok true)))

(define-public (update-credit-parameters (base-rate uint) (max-dti uint) (minscore uint) (grace uint) (late-threshold uint))
  (begin
    (try! (assert-admin))
    (var-set base-rate-bps base-rate)
    (var-set max-dti-bps max-dti)
    (var-set min-score minscore)
    (var-set late-grace-blocks grace)
    (var-set liquidation-late-threshold late-threshold)
    (ok true)))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Borrower lifecycle
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
(define-public (register-borrower (income uint) (debts uint) (history uint))
  (begin
    (try! (assert-not-paused))
    (asserts! (is-none (map-get? borrowers { who: tx-sender })) ERR-ALREADY-REGISTERED)
    (asserts! (and (> income u0) (<= debts (* income u10))) ERR-INVALID-PARAMS)
    (let
      (
        (score (compute-score income debts history))
        (bh (now))
      )
      (map-set borrowers { who: tx-sender }
        { registered: true,
          score: score,
          income: income,
          debts: debts,
          history: history,
          created-at: bh,
          updated-at: bh })
      (ok score))))

(define-public (update-borrower-financials (income uint) (debts uint) (history uint))
  (begin
    (try! (assert-not-paused))
    (match (map-get? borrowers { who: tx-sender })
      borrower
        (let
          (
            (score (compute-score income debts history))
            (bh (now))
          )
          (map-set borrowers { who: tx-sender }
            { registered: (get registered borrower),
              score: score,
              income: income,
              debts: debts,
              history: history,
              created-at: (get created-at borrower),
              updated-at: bh })
          (ok score))
      ERR-NOT-REGISTERED)))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Applications and underwriting
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
(define-public (submit-loan-application (amount uint) (term uint) (collateral uint) (purpose uint))
  (begin
    (try! (assert-not-paused))
    (match (map-get? borrowers { who: tx-sender })
      borrower
        (let
          (
            (aid (var-get next-app-id))
            (bh (now))
          )
          (asserts! (and (> amount u0) (> term u0)) ERR-INVALID-PARAMS)
          (map-set applications { id: aid }
            { borrower: tx-sender,
              amount: amount,
              term: term,
              collateral: collateral,
              purpose: purpose,
              status: APP-NEW,
              score: (get score borrower),
              rate-bps: u0,
              created-at: bh,
              processed-at: u0 })
          (var-set next-app-id (+ aid u1))
          (ok aid))
      ERR-NOT-REGISTERED)))

(define-public (cancel-application (app-id uint))
  (begin
    (try! (assert-not-paused))
    (match (map-get? applications { id: app-id })
      app (if (and (is-eq (get borrower app) tx-sender) (is-eq (get status app) APP-NEW))
                (begin (map-set applications { id: app-id } (merge app { status: APP-CANCELLED })) (ok true))
                ERR-BAD-STATUS)
      ERR-NOT-FOUND)))

(define-public (process-loan (app-id uint))
  (begin
    (try! (assert-not-paused))
    (match (map-get? applications { id: app-id })
      app
        (let
          (
            (borrower (get borrower app))
            (amount (get amount app))
            (term (get term app))
            (collateral (get collateral app))
            (bh (now))
          )
          (asserts! (is-eq (get status app) APP-NEW) ERR-BAD-STATUS)
          (match (map-get? borrowers { who: borrower })
            b
              (let
                (
                  (income (get income b))
                  (debts (get debts b))
                  (score (compute-score income debts (get history b)))
                  (rate (calculate-interest-rate score term amount collateral))
                  (dti (calc-dti-bps income (+ debts (/ amount u2))))
                )
                (asserts! (<= dti (var-get max-dti-bps)) ERR-DTI-TOO-HIGH)
                (asserts! (>= score (var-get min-score)) ERR-SCORE-LOW)
                (let
                  (
                    (lid (var-get next-loan-id))
                    (next-due (+ bh (var-get late-grace-blocks)))
                  )
                  (map-set loans { id: lid }
                    { borrower: borrower,
                      principal: amount,
                      rate-bps: rate,
                      term: term,
                      start-block: bh,
                      balance: amount,
                      paid: u0,
                      status: LOAN-ACTIVE,
                      collateral: collateral,
                      app-id: app-id,
                      next-due: next-due,
                      late-count: u0 })
                  (map-set borrower-loans { who: borrower, loan-id: lid } { active: true })
                  (map-set applications { id: app-id }
                    { borrower: borrower,
                      amount: amount,
                      term: term,
                      collateral: collateral,
                      purpose: (get purpose app),
                      status: APP-APPROVED,
                      score: score,
                      rate-bps: rate,
                      created-at: (get created-at app),
                      processed-at: bh })
                  (var-set next-loan-id (+ lid u1))
                  (ok lid)))
            ERR-NOT-REGISTERED))
      ERR-NOT-FOUND)))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Payments and status updates
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
(define-public (make-payment (loan-id uint) (amount uint))
  (begin
    (try! (assert-not-paused))
    (asserts! (> amount u0) ERR-ZERO-AMOUNT)
    (match (map-get? loans { id: loan-id })
      loan
        (if (and (is-eq (get borrower loan) tx-sender) (is-eq (get status loan) LOAN-ACTIVE))
            (let
              (
                (bal (get balance loan))
                (new-amount (if (> amount bal) bal amount))
                (seq (+ (get paid loan) u1))
                (bh (now))
                (new-balance (- bal new-amount))
              )
              ;; Payment cannot exceed balance, capped automatically
              (map-set payments { loan-id: loan-id, seq: seq } { amount: new-amount, when: bh })
              (map-set loans { id: loan-id }
                (merge loan { balance: new-balance, paid: (+ (get paid loan) new-amount), next-due: (+ bh (var-get late-grace-blocks)) }))
              (if (is-eq new-balance u0)
                  (begin (map-set loans { id: loan-id } (merge loan { balance: u0, status: LOAN-CLOSED })) (ok true))
                  (ok true)))
            ERR-NOT-AUTHORIZED)
      ERR-NOT-FOUND)))

(define-public (mark-late (loan-id uint))
  (begin
    (try! (assert-not-paused))
    (match (map-get? loans { id: loan-id })
      loan
        (let ((bh (now)))
          (if (> bh (get next-due loan))
              (begin
                (map-set loans { id: loan-id }
                  (merge loan { late-count: (+ (get late-count loan) u1), next-due: (+ (get next-due loan) (var-get late-grace-blocks)) }))
                (ok true))
              (ok false)))
      ERR-NOT-FOUND)))

(define-public (liquidate-defaulted-loan (loan-id uint))
  (begin
    (try! (assert-admin))
    (match (map-get? loans { id: loan-id })
      loan
        (if (or (>= (get late-count loan) (var-get liquidation-late-threshold)) (is-eq (get status loan) LOAN-DEFAULTED))
            (begin
              (map-set loans { id: loan-id } (merge loan { status: LOAN-LIQUIDATED, balance: u0 }))
              (ok true))
            ERR-BAD-STATUS)
      ERR-NOT-FOUND)))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Read-only functions
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
(define-read-only (get-version) VERSION)

(define-read-only (get-admin)
  (var-get admin))

(define-read-only (is-paused) (var-get paused))

(define-read-only (get-credit-score (who principal))
  (match (map-get? borrowers { who: who })
    b (ok (get score b))
    ERR-NOT-REGISTERED))

(define-read-only (get-loan-details (loan-id uint))
  (match (map-get? loans { id: loan-id })
    loan (ok loan)
    ERR-NOT-FOUND))

(define-read-only (get-application (app-id uint))
  (match (map-get? applications { id: app-id })
    app (ok app)
    ERR-NOT-FOUND))

(define-read-only (get-borrower (who principal))
  (match (map-get? borrowers { who: who })
    b (ok b)
    ERR-NOT-FOUND))

(define-read-only (list-has-loan (who principal) (loan-id uint))
  (is-some (map-get? borrower-loans { who: who, loan-id: loan-id })))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Safety utilities
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
(define-public (emergency-close-loan (loan-id uint))
  (begin
    (try! (assert-admin))
    (match (map-get? loans { id: loan-id })
      loan (begin (map-set loans { id: loan-id } (merge loan { status: LOAN-CLOSED, balance: u0 })) (ok true))
      ERR-NOT-FOUND)))

(define-public (emergency-reopen-loan (loan-id uint) (balance uint))
  (begin
    (try! (assert-admin))
    (match (map-get? loans { id: loan-id })
      loan (begin (map-set loans { id: loan-id } (merge loan { status: LOAN-ACTIVE, balance: balance })) (ok true))
      ERR-NOT-FOUND)))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; End of contract
;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
