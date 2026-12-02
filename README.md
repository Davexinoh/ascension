# Ascension

Holders crowdfund a HyperCore spot listing for an Elysium token, including one whose creator has left.

## v1 scope
- `CampaignEscrow`: native-HYPE crowdfund with a target, a hard cap and a deadline.
  - If the target is missed, backers get pull refunds.
  - Once the target is hit, there's a public `releaseDelay`, after which the operator (a multisig) releases the raise to the executor.
  - If the operator doesn't release within `executionWindow`, backers can refund.
  - Listing fees come back through `depositFees` and are claimed pro-rata with `claimFees`.
- No token, no curation, no upgradeability.

## Graduation route (from the Kinetiq docs, verified 2026-12-03)
The token's creator is not needed for any of these steps:
1. **Mirror bridge (Elysium to HyperEVM).** `ElysiumBridgeFactory.createL2Wallet(token)` on Elysium, then `ElysiumMirrorFactory.createAndRegisterL1Mirror(...)` on HyperEVM. Both are permissionless and use the token's live metadata. The token needs `IERC20Metadata` and can't be fee-on-transfer or rebasing. Locking into the mirror has a challenge period of about 24 hours on mainnet.
2. **Ticker auction.** `registerToken2`, a Dutch auction on a roughly 31-hour cycle. The address that wins becomes the deployer.
3. **Deposit wallet.** `HyperCoreDepositFactory.createWallet(mirror, tickerIndex, finalizer)` on HyperEVM. It's permissionless and moves no funds.
4. **Genesis.** `userGenesis` puts the full supply at the system address, then `genesis(noHyperliquidity=true)`. This is one-shot.
5. **Link.** `requestEvmContract` to the deposit wallet, then `finalizeEvmContract("customStorageSlot")`, signed by the finalizer. This is permanent.
6. **List.** `registerSpot` with the USDC quote, then `registerHyperliquidity(nOrders=0)`.
7. **Fees.** `setDeployerTradingFeeShare` sets the deployer's cut of trading fees, which then flows to backers.

Docs:
- https://elysium.kinetiq.xyz/docs/bridging-elysium-tokens-to-hyperevm
- https://elysium.kinetiq.xyz/docs/hypercore-spot-deployment

## Open risks
- Rival tickers: each ticker gets its own deposit wallet, so someone else can graduate the same token.
- The deployer key signs HyperCore L1 actions. Native HyperCore multisig support is still to be confirmed.

## Test
```
forge test
```
There are 10 unit tests and 3 invariants: conservation, no overpay, and fee solvency.
