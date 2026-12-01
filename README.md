# DepositLock

**A Uniswap v4 hook that turns idle tenancy deposits into a yield vault, without ever putting the tenant's principal at risk.**

Part of [UltraRentz](https://github.com/UltraRentz): decentralised rent deposits. Built for the Uniswap Hook Incubator (UHI11) Hookathon, theme *Active Management and Curated Liquidity*.

---

## The problem

A renter's deposit is their money, but for the whole tenancy someone else controls it, it earns them nothing, and getting it back depends on the landlord's goodwill.

- **About £5.5BN sits idle in England and Wales alone**: 4.7 million protected deposits at an average of £1,175 (Tenancy Deposit Scheme 2024/25 figures, reported in [LRG's Lettings Report, October 2026](https://www.lrg.co.uk/news-and-insights/deposits-only-one-in-nine-landlords-thinks-the-five-week-cap-is-enough/)).
- **Paying it is hard**: in the same survey, 21.3% of tenants had to borrow or delay other spending to pay their deposit, and 11% said it nearly stopped them moving.
- **Tenants rarely challenge unfair deductions**: 38.2% didn't know they could formally challenge deductions, and a further 25% only partly knew. Only about 1% of protected deposits went to formal adjudication in the year to March 2025.
- **The money earns nothing for the tenant**, while inflation erodes it, and it can't move with them to their next home.

Existing fixes protect the money from disappearing but leave it frozen, unproductive and slow to return. In Ireland there is no deposit scheme at all.

## What DepositLock does

DepositLock holds tenancy deposits in a vault attached to a stablecoin pool on Uniswap v4. While a tenancy runs, the vault **earns swap fees by providing liquidity just in time for each swap**, and at the end the deposit is released by agreed rules.

1. **Deposit.** A tenant (or a landlord, letting agent, parent or guarantor on their behalf) deposits a stablecoin. The vault mints shares for that tenancy.
2. **Earn.** On every swap in the pool, the hook adds one-sided liquidity on the trader's side in `beforeSwap`, lets the swap fill against it, then removes it in `afterSwap`. The vault keeps the fees.
3. **Release.** At the end of the tenancy the deposit is released in one of three ways:
   - **Mutual sign-off** by tenant and landlord.
   - **Claim window**: if the landlord raises no claim within 10 days of the tenancy ending, the tenant can release it alone.
   - **Arbiter ruling**: if the landlord claims, only the arbiter can release, awarding the landlord a share of the principal.
4. **Payout.** Principal goes back to the tenant, minus any arbiter award. **Yield only** (never principal) is split:

| Party | Share of yield |
|---|---|
| Tenant | 60% |
| Landlord | 20% |
| UltraRentz | 15% |
| Letting agent | 5% (if the tenancy has an agent; otherwise it goes to the tenant) |

This is the same split UltraRentz uses on Solana, so the product behaves the same on every chain.

```mermaid
sequenceDiagram
    participant T as Tenant
    participant V as DepositLock (hook + vault)
    participant PM as Uniswap v4 PoolManager
    participant S as Swapper
    T->>V: deposit(amount, landlord, tenancyEnd)
    S->>PM: swap
    PM->>V: beforeSwap
    V->>PM: add one-sided JIT liquidity (only at par or better)
    PM->>PM: swap fills against vault + pool liquidity
    PM->>V: afterSwap
    V->>PM: remove JIT liquidity, settle the net
    Note over V: fees stay in the vault
    T->>V: approveRelease (and landlord approves)
    V->>T: principal + 60% of yield
```

## Why it's safe

The vault is designed so that **a tenant can never get back less than they put in**, apart from an arbiter's award for proven damage.

- **Never sells below par.** The vault only provides liquidity when the fill price is at par or better for the vault (`atParOrBetter`). A fuzz test caught a case where fills slightly below par cost the tenant about 0.015%, and this rule was added to block it.
- **Depeg circuit breaker.** If the pool price moves more than 50 ticks (about 0.5%) from 1.0, the vault stops providing liquidity and swaps use ordinary pool liquidity only.
- **No position left between swaps.** JIT liquidity is added and removed inside the same swap, so the vault never holds a standing position that can be manipulated between blocks.
- **Inflation-attack resistant shares.** Share accounting uses virtual shares and assets, so a first depositor can't manipulate the share price.
- **Fees never touch principal.** Yield is everything above principal. With no yield, nobody is paid a fee.
- **Letting agents can't move the money.** An agent attached with `depositWithAgent` earns 5% of yield at release and has no other power. An agent can't also be the tenant or landlord.
- **Splits are constants.** The percentages are fixed in code and can't be raised later.

## Tests

30 Foundry tests covering the vault, the release paths and router compatibility, including:

- **Fuzz invariant**: across 1,000 randomised runs, the vault always stays solvent and no depositor is paid out short.
- **Router quoting**: Uniswap's `V4Quoter` returns a quote that exactly matches the executed swap in both directions, with the vault's JIT liquidity active. Routers and aggregators can price the pool correctly.
- **Yield split**: 60/20/15 with no agent, and 60/20/15/5 with an agent; the arbiter's award comes from principal while yield is still split.
- **Safety**: JIT is skipped off peg, never fills below par, no position remains between swaps, a late depositor can't take earlier depositors' yield.
- **Release rules**: one approval doesn't release; the claim window and arbiter guards work; a tenancy can't be paid twice.

Line coverage of the hook was 97.7% at the last measurement.

## Run it

Requirements: Node.js and [Foundry](https://book.getfoundry.sh/) (Solidity 0.8.26 is installed automatically).

```bash
npm install
forge test
```

Local end-to-end demo (deploys a PoolManager, two stablecoins and the hook, deposits, runs 10 swaps, then releases by mutual sign-off):

```bash
anvil
# in a second terminal
forge script script/DeployLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
```

## Design notes and limitations

- **One pool per hook instance**, with both tokens stablecoins pegged to the same unit and with equal decimals, so the vault values them 1:1.
- **Deposits are in token0.** Payouts come in both pool tokens, pro rata, because swaps rebalance the vault.
- **Yield depends on swap volume.** The hook earns only when the pool trades. It's a sweetener for tenants, not the core proposition; the core is that the deposit is protected and comes back by clear rules.
- **The arbiter is a single address** in this version. UltraRentz on Solana uses a three-juror panel; bringing that to EVM is on the roadmap.
- **Hook permissions**: `beforeInitialize`, `beforeSwap`, `afterSwap`. The hook address is mined so its low bits encode exactly these permissions.

## Partner integrations

None in this submission. Cross-border payouts through Circle CCTP are on the roadmap, and are only listed here once genuinely integrated.

## Roadmap

- EIP-712 signed release approvals, so tenant and landlord can sign off without sending transactions.
- Pause and role controls for incident response that can never block a release.
- A TWAP-based peg check to replace the spot-price check.
- **Deposit Passport**: move a deposit to the next tenancy without paying a second deposit up front.
- Multi-juror arbitration on EVM, matching the Solana version.
- Cross-border payouts with Circle CCTP.

## The UltraRentz family

| Module | Chain | Role |
|---|---|---|
| **DepositLock** (this repo) | Ethereum / Uniswap v4 | Earns yield on the deposit while the tenancy runs |
| [ultrarentz-solana](https://github.com/UltraRentz/ultrarentz-solana) | Solana | Escrow in program-owned accounts, automatic release, jury disputes, letting-agent tools |

## Licence

MIT
