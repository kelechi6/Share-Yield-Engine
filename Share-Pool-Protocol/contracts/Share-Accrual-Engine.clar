;; yield-vault-protocol
;; A decentralized SIP-010 token staking protocol that lets users deposit tokens into
;; managed liquidity vaults, accumulate block-height-based yield at configurable annual
;; basis-point rates, and withdraw principal plus accrued rewards through a proportional
;; share-based accounting system, with admin controls for vault creation, rate adjustment,
;; and emergency recovery.

(define-trait sip-010-token-trait
  (
    (transfer (uint principal principal (optional (buff 34))) (response bool uint))
    (get-balance (principal) (response uint uint))
    (get-total-supply () (response uint uint))
    (get-decimals () (response uint uint))
    (get-name () (response (string-ascii 32) uint))
    (get-symbol () (response (string-ascii 32) uint))
  )
)

(define-constant protocol-deployer tx-sender)
(define-constant ERR-UNAUTHORIZED-ACCESS (err u100))
(define-constant ERR-FORBIDDEN-OPERATION (err u101))
(define-constant ERR-INVALID-PARAMETER (err u102))
(define-constant ERR-INADEQUATE-BALANCE (err u103))
(define-constant ERR-VAULT-NOT-FOUND (err u104))
(define-constant ERR-INADEQUATE-SHARES (err u105))
(define-constant ERR-PROTOCOL-SUSPENDED (err u106))
(define-constant ERR-TOKEN-TRANSFER-FAILED (err u107))
(define-constant ERR-SHARES-CALCULATION-FAILED (err u108))

;; Divisor representing annualized blocks (52560 blocks/year * 10000 basis points)
(define-constant annualized-block-basis-divisor u525600000)

(define-data-var is-protocol-halted bool false)
(define-data-var vault-id-counter uint u0)

(define-map vault-registry
  { vault-id: uint }
  {
    accepted-token-address: principal,
    total-deposited-tokens: uint,
    total-issued-shares: uint,
    yield-rate-in-basis-points: uint,
    last-rate-update-block: uint,
    is-vault-accepting-deposits: bool,
    minimum-deposit-amount: uint,
    vault-name: (string-ascii 50)
  }
)

(define-map depositor-share-ledger
  { depositor: principal, vault-id: uint }
  {
    share-balance: uint,
    deposit-entry-block: uint,
    last-yield-harvest-block: uint
  }
)

(define-map vault-admin-whitelist
  { vault-id: uint, admin-address: principal }
  { is-authorized: bool }
)

(define-read-only (get-vault-details (vault-id uint))
  (map-get? vault-registry { vault-id: vault-id })
)

(define-read-only (get-depositor-position (depositor principal) (vault-id uint))
  (map-get? depositor-share-ledger { depositor: depositor, vault-id: vault-id })
)

(define-read-only (get-total-vaults)
  (var-get vault-id-counter)
)

(define-read-only (is-protocol-paused)
  (var-get is-protocol-halted)
)

(define-read-only (calculate-share-redemption-value (vault-id uint) (shares-to-value uint))
  (let (
    (vault (unwrap! (get-vault-details vault-id) ERR-VAULT-NOT-FOUND))
    (total-shares (get total-issued-shares vault))
    (total-deposits (get total-deposited-tokens vault))
  )
    (if (is-eq total-shares u0)
      (ok u0)
      (ok (/ (* shares-to-value total-deposits) total-shares))
    )
  )
)

(define-read-only (calculate-pending-yield (depositor principal) (vault-id uint))
  (let (
    (depositor-position (unwrap! (get-depositor-position depositor vault-id) ERR-VAULT-NOT-FOUND))
    (vault (unwrap! (get-vault-details vault-id) ERR-VAULT-NOT-FOUND))
    (depositor-shares (get share-balance depositor-position))
    (last-harvest-block (get last-yield-harvest-block depositor-position))
    (vault-yield-rate (get yield-rate-in-basis-points vault))
    (blocks-since-last-harvest (- stacks-block-height last-harvest-block))
  )
    (if (is-eq depositor-shares u0)
      (ok u0)
      (let (
        (share-underlying-value (unwrap! (calculate-share-redemption-value vault-id depositor-shares) ERR-VAULT-NOT-FOUND))
        (accrued-yield (/ (* (* share-underlying-value vault-yield-rate) blocks-since-last-harvest) annualized-block-basis-divisor))
      )
        (ok accrued-yield)
      )
    )
  )
)

(define-public (create-vault
  (token-contract <sip-010-token-trait>)
  (annual-yield-basis-points uint)
  (min-deposit-threshold uint)
  (display-name (string-ascii 50))
)
  (let (
    (new-vault-id (+ (var-get vault-id-counter) u1))
    (token-address (contract-of token-contract))
  )
    (asserts! (is-eq tx-sender protocol-deployer) ERR-UNAUTHORIZED-ACCESS)
    (asserts! (not (var-get is-protocol-halted)) ERR-PROTOCOL-SUSPENDED)
    (asserts! (> annual-yield-basis-points u0) ERR-INVALID-PARAMETER)
    (asserts! (is-standard token-address) ERR-INVALID-PARAMETER)
    (asserts! (<= min-deposit-threshold u1000000000000000) ERR-INVALID-PARAMETER)
    (asserts! (> (len display-name) u0) ERR-INVALID-PARAMETER)
    (map-set vault-registry
      { vault-id: new-vault-id }
      {
        accepted-token-address: token-address,
        total-deposited-tokens: u0,
        total-issued-shares: u0,
        yield-rate-in-basis-points: annual-yield-basis-points,
        last-rate-update-block: stacks-block-height,
        is-vault-accepting-deposits: true,
        minimum-deposit-amount: min-deposit-threshold,
        vault-name: display-name
      }
    )
    (map-set vault-admin-whitelist
      { vault-id: new-vault-id, admin-address: protocol-deployer }
      { is-authorized: true }
    )
    (var-set vault-id-counter new-vault-id)
    (print {
      event: "vault-created",
      vault-id: new-vault-id,
      token-address: token-address,
      yield-rate: annual-yield-basis-points,
      created-by: tx-sender
    })
    (ok new-vault-id)
  )
)

(define-public (deposit-to-vault (vault-id uint) (deposit-amount uint) (token-contract <sip-010-token-trait>))
  (let (
    (vault (unwrap! (get-vault-details vault-id) ERR-VAULT-NOT-FOUND))
    (vault-token-address (get accepted-token-address vault))
    (current-total-deposits (get total-deposited-tokens vault))
    (current-total-shares (get total-issued-shares vault))
    (required-minimum-deposit (get minimum-deposit-amount vault))
    (existing-position (default-to
      { share-balance: u0, deposit-entry-block: stacks-block-height, last-yield-harvest-block: stacks-block-height }
      (get-depositor-position tx-sender vault-id)
    ))
    (shares-to-mint (if (is-eq current-total-deposits u0)
      deposit-amount
      (/ (* deposit-amount current-total-shares) current-total-deposits)
    ))
  )
    (asserts! (not (var-get is-protocol-halted)) ERR-PROTOCOL-SUSPENDED)
    (asserts! (get is-vault-accepting-deposits vault) ERR-VAULT-NOT-FOUND)
    (asserts! (> deposit-amount u0) ERR-INVALID-PARAMETER)
    (asserts! (>= deposit-amount required-minimum-deposit) ERR-INVALID-PARAMETER)
    (asserts! (> shares-to-mint u0) ERR-SHARES-CALCULATION-FAILED)
    (asserts! (is-eq (contract-of token-contract) vault-token-address) ERR-FORBIDDEN-OPERATION)
    (unwrap! (contract-call? token-contract transfer
      deposit-amount tx-sender (as-contract tx-sender) none) ERR-TOKEN-TRANSFER-FAILED)
    (map-set vault-registry
      { vault-id: vault-id }
      (merge vault {
        total-deposited-tokens: (+ current-total-deposits deposit-amount),
        total-issued-shares: (+ current-total-shares shares-to-mint)
      })
    )
    (map-set depositor-share-ledger
      { depositor: tx-sender, vault-id: vault-id }
      {
        share-balance: (+ (get share-balance existing-position) shares-to-mint),
        deposit-entry-block: (if (is-eq (get share-balance existing-position) u0)
          stacks-block-height
          (get deposit-entry-block existing-position)),
        last-yield-harvest-block: stacks-block-height
      }
    )
    (print {
      event: "tokens-deposited",
      depositor: tx-sender,
      vault-id: vault-id,
      deposit-amount: deposit-amount,
      shares-minted: shares-to-mint
    })
    (ok shares-to-mint)
  )
)

(define-public (withdraw-from-vault (vault-id uint) (shares-to-redeem uint) (token-contract <sip-010-token-trait>))
  (let (
    (vault (unwrap! (get-vault-details vault-id) ERR-VAULT-NOT-FOUND))
    (vault-token-address (get accepted-token-address vault))
    (current-total-deposits (get total-deposited-tokens vault))
    (current-total-shares (get total-issued-shares vault))
    (depositor-position (unwrap! (get-depositor-position tx-sender vault-id) ERR-VAULT-NOT-FOUND))
    (depositor-share-balance (get share-balance depositor-position))
    (principal-withdrawal-amount (unwrap! (calculate-share-redemption-value vault-id shares-to-redeem) ERR-VAULT-NOT-FOUND))
    (pending-yield-amount (unwrap! (calculate-pending-yield tx-sender vault-id) ERR-VAULT-NOT-FOUND))
    (total-withdrawal-amount (+ principal-withdrawal-amount pending-yield-amount))
  )
    (asserts! (not (var-get is-protocol-halted)) ERR-PROTOCOL-SUSPENDED)
    (asserts! (get is-vault-accepting-deposits vault) ERR-VAULT-NOT-FOUND)
    (asserts! (> shares-to-redeem u0) ERR-INVALID-PARAMETER)
    (asserts! (>= depositor-share-balance shares-to-redeem) ERR-INADEQUATE-SHARES)
    (asserts! (>= current-total-deposits total-withdrawal-amount) ERR-INADEQUATE-BALANCE)
    (asserts! (is-eq (contract-of token-contract) vault-token-address) ERR-FORBIDDEN-OPERATION)
    (try! (as-contract (contract-call? token-contract transfer
      total-withdrawal-amount
      (as-contract tx-sender)
      tx-sender
      none)))
    (map-set vault-registry
      { vault-id: vault-id }
      (merge vault {
        total-deposited-tokens: (- current-total-deposits principal-withdrawal-amount),
        total-issued-shares: (- current-total-shares shares-to-redeem)
      })
    )
    (let ((remaining-shares (- depositor-share-balance shares-to-redeem)))
      (if (is-eq remaining-shares u0)
        (map-delete depositor-share-ledger { depositor: tx-sender, vault-id: vault-id })
        (map-set depositor-share-ledger
          { depositor: tx-sender, vault-id: vault-id }
          (merge depositor-position {
            share-balance: remaining-shares,
            last-yield-harvest-block: stacks-block-height
          })
        )
      )
    )
    (print {
      event: "tokens-withdrawn",
      depositor: tx-sender,
      vault-id: vault-id,
      shares-redeemed: shares-to-redeem,
      principal-returned: principal-withdrawal-amount,
      yield-returned: pending-yield-amount,
      total-returned: total-withdrawal-amount
    })
    (ok total-withdrawal-amount)
  )
)

(define-public (claim-vault-yield (vault-id uint) (token-contract <sip-010-token-trait>))
  (let (
    (vault (unwrap! (get-vault-details vault-id) ERR-VAULT-NOT-FOUND))
    (vault-token-address (get accepted-token-address vault))
    (depositor-position (unwrap! (get-depositor-position tx-sender vault-id) ERR-VAULT-NOT-FOUND))
    (claimable-yield-amount (unwrap! (calculate-pending-yield tx-sender vault-id) ERR-VAULT-NOT-FOUND))
  )
    (asserts! (not (var-get is-protocol-halted)) ERR-PROTOCOL-SUSPENDED)
    (asserts! (get is-vault-accepting-deposits vault) ERR-VAULT-NOT-FOUND)
    (asserts! (> claimable-yield-amount u0) ERR-INVALID-PARAMETER)
    (asserts! (is-eq (contract-of token-contract) vault-token-address) ERR-FORBIDDEN-OPERATION)
    (unwrap! (as-contract (contract-call? token-contract transfer
      claimable-yield-amount tx-sender tx-sender none)) ERR-TOKEN-TRANSFER-FAILED)
    (map-set depositor-share-ledger
      { depositor: tx-sender, vault-id: vault-id }
      (merge depositor-position { last-yield-harvest-block: stacks-block-height })
    )
    (print {
      event: "yield-claimed",
      depositor: tx-sender,
      vault-id: vault-id,
      claimed-yield: claimable-yield-amount
    })
    (ok claimable-yield-amount)
  )
)

(define-public (pause-protocol)
  (begin
    (asserts! (is-eq tx-sender protocol-deployer) ERR-UNAUTHORIZED-ACCESS)
    (var-set is-protocol-halted true)
    (print { event: "protocol-paused", triggered-by: tx-sender })
    (ok true)
  )
)

(define-public (unpause-protocol)
  (begin
    (asserts! (is-eq tx-sender protocol-deployer) ERR-UNAUTHORIZED-ACCESS)
    (var-set is-protocol-halted false)
    (print { event: "protocol-unpaused", triggered-by: tx-sender })
    (ok true)
  )
)

;; - FIXED: validate vault-id and new-yield-basis-points BEFORE using vault-id
;; in any map-set operation to satisfy the unchecked-data checker.
(define-public (update-vault-yield-rate (vault-id uint) (new-yield-basis-points uint))
  (begin
    ;; 1. Validate inputs before any map access
    (asserts! (> new-yield-basis-points u0) ERR-INVALID-PARAMETER)
    (asserts! (<= vault-id (var-get vault-id-counter)) ERR-VAULT-NOT-FOUND)
    (let (
      (vault (unwrap! (get-vault-details vault-id) ERR-VAULT-NOT-FOUND))
      (caller-is-admin (default-to false (get is-authorized (map-get? vault-admin-whitelist { vault-id: vault-id, admin-address: tx-sender }))))
    )
      ;; 2. Authorization check after vault is confirmed to exist
      (asserts! (or (is-eq tx-sender protocol-deployer) caller-is-admin) ERR-FORBIDDEN-OPERATION)
      ;; 3. Now safe to write - vault-id is validated, vault is confirmed present
      (map-set vault-registry
        { vault-id: vault-id }
        (merge vault {
          yield-rate-in-basis-points: new-yield-basis-points,
          last-rate-update-block: stacks-block-height
        })
      )
      (print {
        event: "yield-rate-updated",
        vault-id: vault-id,
        updated-rate: new-yield-basis-points,
        updated-by: tx-sender
      })
      (ok true)
    )
  )
)

(define-public (add-vault-admin (vault-id uint) (new-admin principal))
  (begin
    (asserts! (is-eq tx-sender protocol-deployer) ERR-UNAUTHORIZED-ACCESS)
    (asserts! (is-standard new-admin) ERR-INVALID-PARAMETER)
    (asserts! (is-some (get-vault-details vault-id)) ERR-VAULT-NOT-FOUND)
    (map-set vault-admin-whitelist
      { vault-id: vault-id, admin-address: new-admin }
      { is-authorized: true }
    )
    (print { event: "admin-added", vault-id: vault-id, new-admin: new-admin })
    (ok true)
  )
)

(define-public (remove-vault-admin (vault-id uint) (admin-to-remove principal))
  (begin
    (asserts! (is-eq tx-sender protocol-deployer) ERR-UNAUTHORIZED-ACCESS)
    (asserts! (is-standard admin-to-remove) ERR-INVALID-PARAMETER)
    (asserts! (is-some (get-vault-details vault-id)) ERR-VAULT-NOT-FOUND)
    (map-delete vault-admin-whitelist { vault-id: vault-id, admin-address: admin-to-remove })
    (print { event: "admin-removed", vault-id: vault-id, removed-admin: admin-to-remove })
    (ok true)
  )
)

(define-public (emergency-recover-tokens (token-contract <sip-010-token-trait>) (amount-to-recover uint))
  (let (
    (token-address (contract-of token-contract))
  )
    (asserts! (is-eq tx-sender protocol-deployer) ERR-UNAUTHORIZED-ACCESS)
    (asserts! (is-standard token-address) ERR-INVALID-PARAMETER)
    (asserts! (> amount-to-recover u0) ERR-INVALID-PARAMETER)
    (unwrap! (as-contract (contract-call? token-contract transfer
      amount-to-recover tx-sender protocol-deployer none)) ERR-TOKEN-TRANSFER-FAILED)
    (print { event: "emergency-recovery", recovered-amount: amount-to-recover, recovered-by: tx-sender })
    (ok true)
  )
)