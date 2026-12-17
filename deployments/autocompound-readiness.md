# Valari auto-compound router readiness

The staging application uses **Robinhood mainnet (4663)**. A live deployment
uses real funds. The [staging deployment record](robinhood-staging-autocompound.json)
identifies the separate router created at block 140647785. Its runtime hash,
roles, dependencies, commission, catalog and 17 closed pool flags were verified
on-chain. The keeper was zero at deployment. The guard was deployed at
`0xB234201E1C874AB7dEC01ff28C3560eB5059Ba46` in block 140654353.
The owner assigned it as keeper and enabled the 16 listed pools. LLY remains
closed. All 19 transaction receipts and their canonical block hashes were
checked at block 140655362. The deployment record includes the guard roles
and activation transactions. The simulations below describe local forks
of this chain.

## Two routers and explicit consent

Keep the existing V3 router in the position reader, collection, exit, recovery,
and history paths. The deployment script only reads it. Existing NFTs stay with
their original custodian. Approve the new router for all new positions after
cutover and match receipts to the specific router that accepted the deposit.
Disable new opens on the previous router **in the staging application**. Do
not pause the old contract on-chain during this cutover.

Both opening calls have the same arguments, return values and `PositionOpened`
event. Use the interface in `abi/ValariAutoCompoundRouter.json`.

| Depositor choice | Call | Result |
| --- | --- | --- |
| Manual, the default | `openPosition` (`0xab1147bc`) | Only the depositor can act. Works without a keeper. |
| Automatic | `openPositionWithAutoCompound` (`0x551dd0b8`) | Requires a keeper. Emits `PositionKeeperSet(tokenId, true)` and opens in one transaction. |
| Change preference | `setPositionKeeperEnabled(tokenId, enabled)` | Only the depositor of an open position may change consent. Disabling works during a keeper outage. |

`positionKeeperOptedIn(tokenId)` reports recorded consent independently of
keeper rotation, a global pause or closure. `getCompoundReserve(tokenId)`
reports the two outstanding credits and whether the keeper can currently act.
For a closed position this last flag is false. Query the original depositor's
reserves even after exit or after the wallet receives the NFT back.

## Target and constructor

The new router takes the PositionManager, StateView, USDG, curated v4 PoolKeys
and a keeper address. Its dependencies and ordered allowlist match V3 at
`0x4Fe8ccbc4Ac98D68b69DbF9c2fbc13F8BdCA915d`. Use
`config/robinhood-curated.json`, SHA-256
`dcc65dfdfe9d0e9a9a1141d5add6597744f4c277af2f9119590f11506e4fe2b1`.
The catalog includes 17 pools, with ANT/USDG last. The script checks the
catalog against V3 at execution time and stops if a reference pool is closed to
deposits. The constructor checks token and manager code, manager wiring, and
whether all initial pools are initialized. It closes all initial pools in the
creation transaction. The script sets the keeper to the zero address and checks
every pool flag, the dependencies, the commission rate, and the deployed roles.

| Dependency | Robinhood mainnet address |
| --- | --- |
| PositionManager | `0x58daec3116aae6d93017bAAea7749052E8a04fA7` |
| StateView | `0xF3334192D15450CdD385c8B70e03f9A6bD9E673b` |
| PoolManager | `0x8366a39cc670b4001a1121b8f6a443a643e40951` |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |
| USDG | `0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168` |

## Reproduce the local fork simulation

Run from the contract worktree. The address below is a fixture. Foundry
simulates the creation locally, using read-only RPC to fetch state at a
recent block. The public RPC prunes older state.

```sh
fork_block=$(cast block-number --rpc-url robinhood)
VALARI_DEPLOY_CHAIN_ID=4663 \
VALARI_DEPLOYER=0x000000000000000000000000000000000000a001 \
forge script script/DeployValariAutoCompoundRouter.s.sol:DeployValariAutoCompoundRouter \
  --rpc-url robinhood --fork-block-number "$fork_block" \
  --sender 0x000000000000000000000000000000000000a001 -vv
```

## Verification results

- Foundry 1.5.1 and Solc 0.8.26 (Cancun, optimizer 200, via IR) produced a
  24,468-byte runtime, 108 bytes below EIP-170. All 55 function selectors are
  distinct. All 89 non-constructor V3 interface entries are wire-compatible.
  The `addPool` return value now has the name `poolId`.
- At block 140644192 the script simulated one CREATE with zero native value,
  no broadcast receipts and an estimated gas budget of 10,445,259. The script
  checked all 17 pools started closed, the deployer was both initial owner
  and fee recipient, pending ownership was unset and the keeper was zero.
  The simulated creation transaction data has SHA-256
  `0674232e35e919a5dad5990b9cef11d8ec142438ed476919ac9f0ebe07698871`.
  A second local fork at block 140645653 replayed that exact input. The
  resulting runtime keccak256, including all five immutable dependencies, was
  `0xd2d20e1f77eb5bdf2b6c88089716b84ebc4f61967a844aab29130ec3d87bbfa3`.
  Wrong-chain and mismatched-sender simulations reverted.
  No simulated address should be used in the app.
- All 15 fork tests passed at block 140647121, including coexistence with V3
  bytecode. The same depositor opened positions on V3 and the new router.
  The keeper could reinvest only the opted-in position. The depositor collected
  fees on both manual positions, then exited all three through the respective
  custodians. GOOGL and NVDA covered both stock token orientations, shared USDG
  reserves, paused pools and treasury withdrawals.
- On the same fork, the guard rejected a signed price outside the allowed
  range and respected revoked consent. After the depositor opted back in,
  it increased liquidity and enforced its cooldown. Price signatures used
  a local fixture. This test does not check a live feed or scheduled worker.
- All 193 offline tests passed, including 21 router and 4 guard tests.
  The two-depositor fuzz test combined
  randomized fee amounts, revocation, partial withdrawal and reinvestment
  with reserve solvency and allowance checks across 1,024 runs. The V3 and
  accounting regression suites passed 82 and 84 tests respectively, including
  inherited tests. Both harness tests passed.
- Recovery tests simulated a router-sender freeze. The depositor could recover
  the NFT and withdraw the unaffected currency. Restricted reserve and
  commission credits stayed recorded and became withdrawable after thaw.
  The tests also covered taxed payouts and rollback when taxed settlement
  could not complete.
- Verify the live receipt, deployed runtime including immutable addresses,
  dependencies, commission rate, roles and all 17 closed flags before activation.

To rerun the real-token tests locally:

```sh
fork_block=$(cast block-number --rpc-url robinhood)
RUN_ROBINHOOD_FORK=true ROBINHOOD_FORK_BLOCK="$fork_block" \
  forge test --match-path 'test/Valari*Fork.t.sol' --summary
```

To rerun the offline suites:

```sh
forge test --offline --no-match-path 'test/Valari*Fork.t.sol' \
  --fuzz-runs 1024 --fuzz-seed 0x7d8e41 --summary
```

## Deployment inputs and activation

Supply the approved Robinhood mainnet RPC and a funded deployer selected
through Foundry's signer flow. Set `VALARI_DEPLOY_CHAIN_ID=4663` and
`VALARI_DEPLOYER` to the signer's public address. The script compares the
Foundry sender to the explicit deployer.

Confirm the final owner and treasury addresses before deployment. The
constructor makes the deployer both the initial owner and fee recipient.
For a separate treasury, the owner calls `setFeeRecipient`. To transfer
ownership, the deployer calls `transferOwnership` and the nominee calls
`acceptOwnership`. Verify `owner()`, `pendingOwner()`, `feeRecipient()` and
`keeper()` after any handoff.

The script starts with a zero keeper and all pools closed. Adding a pool
also leaves it closed. The owner opens selected pools separately with
`setDepositsDisabled(poolId, false)`. This permits direct deposits, including
manual positions, regardless of app configuration. A nonzero keeper enables
the explicit opt-in path and delegated actions for positions with consent.

Set the keeper to the reviewed `ValariKeeperGuard` contract. Verify its
`router()`, `operator()` and `attestor()` roles against approved addresses.
Keep the operator and price attestor keys separate. The router checks the
caller's limits, so assigning the gas wallet directly as keeper would bypass
the guard's independent price check, quote expiry and per-position cooldown.

Within a range the router needs both assets in the correct proportions. It
leaves any unspent fees in the reserve and does not swap them.

Closing a pool stops new deposits, both liquidity increase paths and delegated
fee harvesting. The depositor retains direct collection, reserve withdrawals,
exit and the separately enabled eject path. To stop delegated execution
across the entire router, set the keeper to zero. This preserves recorded
preferences for a subsequent restoration.

An issuer can block transfers from the router. The owner can enable NFT
ejection for the pool so the depositor can take back the NFT. A blocked
reserve remains recorded in the router until transfers resume. The other
currency can be recovered independently. Make this risk visible before opt-in.
