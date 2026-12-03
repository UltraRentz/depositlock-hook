// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @title DepositLock by UltraRentz
/// @notice A curated vault for tenancy deposits that lends them to a Uniswap v4
///         stablecoin pool just in time for each swap.
///
/// The vault
///   Tenants deposit token0 (e.g. USDC) and receive vault shares for their
///   tenancy. Deposits never sit in the pool between swaps; they stay in this
///   contract, so they are not exposed when nobody is trading.
///
/// Active management (one cycle per swap)
///   beforeSwap: if the pool price is within `maxPegDeviation` ticks of the
///               peg, the hook adds the vault's funds as one-sided concentrated
///               liquidity in a narrow range just ahead of the price, on the
///               side the trader is buying. Tenants deposit only token0, so
///               quoting one-sided lets the vault lend from day one; each fill
///               rebalances the vault into the other stablecoin, which it can
///               then lend to traders going the other way.
///   afterSwap:  the hook removes that liquidity, collects the swap fees it
///               earned, and settles the net with the PoolManager.
///   The vault only quotes where every fill is at par (1.0) or better, so a
///   deposit is never sold below its value. Beyond `maxPegDeviation` the cycle
///   is skipped entirely as a depeg circuit breaker. Skipped swaps use the
///   pool's other liquidity.
///
/// Release (the landlord carries the burden of proof)
///   1. Mutual sign-off by tenant and landlord.
///   2. No claim within CLAIM_WINDOW after the tenancy ends: tenant releases alone.
///   3. Landlord raises a claim: only the arbiter can release, and awards the
///      landlord a share of the principal.
///
/// Payout
///   Principal: returned to the tenant in full, minus any amount the arbiter
///   awards the landlord. Fees never touch principal.
///   Yield (value above principal): 60% tenant, 20% landlord, 15% UltraRentz,
///   5% letting agent. With no agent on the tenancy, the agent's 5% stays with the tenant.
///   Everything is paid pro rata in both pool tokens, since swaps rebalance the vault.
///
/// Assumptions (documented limitations)
///   - Both tokens are stablecoins pegged to the same unit with equal decimals,
///     so the vault values them 1:1.
///   - One pool per hook instance.
contract DepositLockHook is BaseHook, EIP712 {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using SafeTransferLib for ERC20;

    enum Status {
        None,
        Active,
        Disputed,
        Released
    }

    struct Tenancy {
        address tenant;
        address landlord;
        uint64 tenancyEnd;
        Status status;
        bool tenantApproved;
        bool landlordApproved;
        uint256 shares;
        uint256 principal;
    }

    uint64 public constant CLAIM_WINDOW = 10 days;
    uint256 public constant BPS = 10_000;
    /// @notice Shares of the yield (never the principal), the same split UltraRentz uses on Solana:
    ///         60% tenant, 20% landlord, 15% UltraRentz, 5% letting agent. Fixed in code.
    uint256 public constant LANDLORD_YIELD_BPS = 2_000;
    uint256 public constant PROTOCOL_YIELD_BPS = 1_500;
    uint256 public constant AGENT_YIELD_BPS = 500;
    /// @dev Virtual shares and assets blunt the first-depositor inflation attack.
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;
    /// @dev Width of the JIT range, in tick spacings.
    int24 internal constant JIT_WIDTH = 2;
    bytes32 internal constant JIT_SALT = keccak256("DepositLock.JIT");

    address public immutable arbiter;
    /// @notice UltraRentz treasury, which receives the protocol share of yield.
    address public immutable treasury;
    /// @notice Largest distance from tick 0 (price 1.0) at which the vault will lend.
    int24 public immutable maxPegDeviation;

    /// @notice Letting agent attached to a tenancy, if any. Earns 5% of yield, never principal.
    mapping(uint256 => address) public agentOf;

    /// @notice Can pause new deposits and JIT liquidity in an incident. Can never block a release
    ///         or touch funds. Intended to be the UltraRentz multisig.
    address public guardian;
    address public pendingGuardian;
    bool public paused;

    /// @notice Per-signer nonces for signed release approvals.
    mapping(address => uint256) public nonces;
    bytes32 public constant RELEASE_TYPEHASH =
        keccak256("ReleaseApproval(uint256 tenancyId,address signer,uint256 nonce,uint256 deadline)");

    PoolKey public poolKey;
    bool public poolSet;

    uint256 public totalShares;
    uint256 public nextTenancyId = 1;
    mapping(uint256 id => Tenancy) public tenancies;

    // In-flight JIT position (set in beforeSwap, cleared in afterSwap).
    bool internal jitActive;
    int24 internal jitLower;
    int24 internal jitUpper;
    uint128 internal jitLiquidity;

    event PoolRegistered(PoolId indexed poolId);
    event Deposited(
        uint256 indexed id, address indexed tenant, address indexed landlord, uint256 amount, uint256 shares
    );
    event JitCycle(int24 tickLower, int24 tickUpper, uint128 liquidity);
    event ReleaseApproved(uint256 indexed id, address indexed by);
    event ClaimRaised(uint256 indexed id, address indexed landlord);
    event Paid(uint256 indexed id, address indexed to, uint256 amount0, uint256 amount1);
    event AgentAttached(uint256 indexed id, address indexed agent);
    event PausedSet(bool paused);
    event GuardianTransferStarted(address indexed current, address indexed pending);
    event GuardianTransferred(address indexed previous, address indexed current);
    event Settled(uint256 indexed id, uint256 principal, uint256 yield, uint256 landlordAward);

    error ZeroAddress();
    error ZeroAmount();
    error PoolAlreadySet();
    error PoolNotSet();
    error NativeNotSupported();
    error DecimalsMismatch();
    error TenancyEndInPast();
    error NotActive(uint256 id);
    error NotDisputed(uint256 id);
    error NotParty();
    error NotLandlord();
    error NotTenant();
    error NotArbiter();
    error ClaimWindowClosed();
    error ClaimWindowOpen();
    error InvalidSplit();
    error SwapInProgress();
    error Paused();
    error NotGuardian();
    error SignatureExpired();
    error InvalidSigner();

    constructor(
        IPoolManager _manager,
        address _arbiter,
        address _treasury,
        address _guardian,
        int24 _maxPegDeviation
    ) BaseHook(_manager) EIP712("DepositLock", "1") {
        if (_arbiter == address(0) || _treasury == address(0) || _guardian == address(0)) revert ZeroAddress();
        arbiter = _arbiter;
        treasury = _treasury;
        guardian = _guardian;
        maxPegDeviation = _maxPegDeviation;
    }

    // ------------------------------------------------------------------
    // Guardian: incident response that can never trap funds
    // ------------------------------------------------------------------

    modifier onlyGuardian() {
        if (msg.sender != guardian) revert NotGuardian();
        _;
    }

    /// @notice Pausing stops new deposits and JIT liquidity. Swaps still run on ordinary pool
    ///         liquidity, and every release path keeps working.
    function setPaused(bool _paused) external onlyGuardian {
        paused = _paused;
        emit PausedSet(_paused);
    }

    /// @notice Two-step handover, so a typo can't hand control to a dead address.
    function transferGuardian(address next) external onlyGuardian {
        pendingGuardian = next;
        emit GuardianTransferStarted(guardian, next);
    }

    function acceptGuardian() external {
        if (msg.sender != pendingGuardian) revert NotGuardian();
        emit GuardianTransferred(guardian, msg.sender);
        guardian = msg.sender;
        pendingGuardian = address(0);
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ------------------------------------------------------------------
    // Vault accounting
    // ------------------------------------------------------------------

    /// @notice Vault value in token units, valuing both stablecoins 1:1.
    function totalAssets() public view returns (uint256) {
        if (!poolSet) return 0;
        return _balance(poolKey.currency0) + _balance(poolKey.currency1);
    }

    function previewDeposit(uint256 amount) public view returns (uint256) {
        return amount * (totalShares + VIRTUAL_SHARES) / (totalAssets() + VIRTUAL_ASSETS);
    }

    /// @notice Current value of a tenancy's shares, in token units.
    function valueOf(uint256 id) external view returns (uint256) {
        return tenancies[id].shares * (totalAssets() + VIRTUAL_ASSETS) / (totalShares + VIRTUAL_SHARES);
    }

    function isLocked(uint256 id) external view returns (bool) {
        Status s = tenancies[id].status;
        return s == Status.Active || s == Status.Disputed;
    }

    // ------------------------------------------------------------------
    // Deposits
    // ------------------------------------------------------------------

    /// @notice Tenant deposits `amount` of token0 for a tenancy with `landlord`.
    function deposit(uint256 amount, address landlord, uint64 tenancyEnd) external returns (uint256) {
        return _deposit(msg.sender, amount, landlord, address(0), tenancyEnd);
    }

    /// @notice Deposit on a tenant's behalf. The caller pays; `tenant` owns the tenancy.
    /// @dev Covers landlords holding the deposit (England's insured schemes, Ireland),
    ///      letting agents, and parents or guarantors paying for a tenant.
    function depositFor(address tenant, uint256 amount, address landlord, uint64 tenancyEnd)
        external
        returns (uint256)
    {
        return _deposit(tenant, amount, landlord, address(0), tenancyEnd);
    }

    /// @notice Deposit for a tenancy managed by a letting agent. The caller pays.
    /// @dev The agent earns 5% of the yield at release and has no power over the funds.
    function depositWithAgent(address tenant, uint256 amount, address landlord, address agent, uint64 tenancyEnd)
        external
        returns (uint256)
    {
        if (agent == address(0)) revert ZeroAddress();
        return _deposit(tenant, amount, landlord, agent, tenancyEnd);
    }

    function _deposit(address tenant, uint256 amount, address landlord, address agent, uint64 tenancyEnd)
        private
        returns (uint256 id)
    {
        if (jitActive) revert SwapInProgress();
        if (paused) revert Paused();
        if (!poolSet) revert PoolNotSet();
        if (amount == 0) revert ZeroAmount();
        if (tenant == address(0) || landlord == address(0)) revert ZeroAddress();
        if (tenant == landlord) revert NotParty();
        // An agent cannot also be a party, or it could collect two shares.
        if (agent != address(0) && (agent == tenant || agent == landlord)) revert NotParty();
        if (tenancyEnd <= block.timestamp) revert TenancyEndInPast();

        uint256 shares = previewDeposit(amount);
        if (shares == 0) revert ZeroAmount();

        ERC20(Currency.unwrap(poolKey.currency0)).safeTransferFrom(msg.sender, address(this), amount);

        id = nextTenancyId++;
        totalShares += shares;
        tenancies[id] = Tenancy({
            tenant: tenant,
            landlord: landlord,
            tenancyEnd: tenancyEnd,
            status: Status.Active,
            tenantApproved: false,
            landlordApproved: false,
            shares: shares,
            principal: amount
        });
        if (agent != address(0)) {
            agentOf[id] = agent;
            emit AgentAttached(id, agent);
        }
        emit Deposited(id, tenant, landlord, amount, shares);
    }

    // ------------------------------------------------------------------
    // Hook callbacks
    // ------------------------------------------------------------------

    function _beforeInitialize(address, PoolKey calldata key, uint160) internal override returns (bytes4) {
        if (poolSet) revert PoolAlreadySet();
        if (key.currency0.isAddressZero()) revert NativeNotSupported();
        if (ERC20(Currency.unwrap(key.currency0)).decimals() != ERC20(Currency.unwrap(key.currency1)).decimals()) {
            revert DecimalsMismatch();
        }
        poolKey = key;
        poolSet = true;
        emit PoolRegistered(key.toId());
        return BaseHook.beforeInitialize.selector;
    }

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        (uint160 sqrtPriceX96, int24 tick,,) = poolManager.getSlot0(key.toId());

        if (!paused && totalShares > 0 && tick >= -maxPegDeviation && tick <= maxPegDeviation) {
            int24 spacing = key.tickSpacing;
            int24 base = _floorTick(tick, spacing);
            int24 lower;
            int24 upper;
            if (params.zeroForOne) {
                // Price falls: trader buys token1, so quote token1 just below the price.
                // Selling token1 for token0 is at par or better only at prices <= 1.0 (tick <= 0),
                // so the range is capped at par: above par the vault waits until the swap
                // brings the price down to 1.0, and only fills from there.
                upper = base < 0 ? base : int24(0);
                lower = upper - spacing * JIT_WIDTH;
            } else {
                // Price rises: trader buys token0, so quote token0 just above the price.
                // Selling token0 for token1 is at par or better only at prices >= 1.0 (tick >= 0),
                // so the range never starts below par.
                lower = base + spacing > 0 ? base + spacing : int24(0);
                upper = lower + spacing * JIT_WIDTH;
            }
            // The range is now always at par or better and always one-sided: entirely below the
            // price for zeroForOne (upper <= base <= tick), entirely above it otherwise
            // (lower > tick), so it holds only the token the trader is buying.

            // Leave 2 wei of headroom: adding liquidity rounds the owed amounts up.
            uint256 bal0 = _balance(key.currency0);
            uint256 bal1 = _balance(key.currency1);
            uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
                sqrtPriceX96,
                TickMath.getSqrtPriceAtTick(lower),
                TickMath.getSqrtPriceAtTick(upper),
                bal0 > 2 ? bal0 - 2 : 0,
                bal1 > 2 ? bal1 - 2 : 0
            );

            if (liquidity > 0) {
                poolManager.modifyLiquidity(
                    key,
                    ModifyLiquidityParams({
                        tickLower: lower,
                        tickUpper: upper,
                        liquidityDelta: int256(uint256(liquidity)),
                        salt: JIT_SALT
                    }),
                    ""
                );
                jitActive = true;
                jitLower = lower;
                jitUpper = upper;
                jitLiquidity = liquidity;
                emit JitCycle(lower, upper, liquidity);
            }
        }

        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        if (jitActive) {
            poolManager.modifyLiquidity(
                key,
                ModifyLiquidityParams({
                    tickLower: jitLower,
                    tickUpper: jitUpper,
                    liquidityDelta: -int256(uint256(jitLiquidity)),
                    salt: JIT_SALT
                }),
                ""
            );
            jitActive = false;

            // Adding and removing in the same unlock nets out: what is left is the
            // swap's rebalancing of vault tokens plus the fees earned.
            _settleNet(key.currency0);
            _settleNet(key.currency1);
        }
        return (BaseHook.afterSwap.selector, 0);
    }

    // ------------------------------------------------------------------
    // Release routes
    // ------------------------------------------------------------------

    /// @notice Route 1. Tenant and landlord each sign off; the second approval pays the tenant.
    function approveRelease(uint256 id) external {
        _approve(id, msg.sender);
    }

    /// @notice Route 1 without a transaction from the party: tenant or landlord signs an
    ///         EIP-712 ReleaseApproval off-chain and anyone (e.g. a letting agent) submits it.
    /// @dev OpenZeppelin's ECDSA rejects high-s (malleable) signatures. Nonces stop replay,
    ///      and the domain separator binds the signature to this chain and this contract.
    function approveReleaseWithSig(uint256 id, address signer, uint256 deadline, bytes calldata signature) external {
        if (block.timestamp > deadline) revert SignatureExpired();
        bytes32 digest =
            _hashTypedDataV4(keccak256(abi.encode(RELEASE_TYPEHASH, id, signer, nonces[signer]++, deadline)));
        if (ECDSA.recover(digest, signature) != signer) revert InvalidSigner();
        _approve(id, signer);
    }

    /// @notice EIP-712 domain separator, for off-chain signers.
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    function _approve(uint256 id, address who) private {
        Tenancy storage t = tenancies[id];
        if (t.status != Status.Active) revert NotActive(id);

        if (who == t.tenant) t.tenantApproved = true;
        else if (who == t.landlord) t.landlordApproved = true;
        else revert NotParty();
        emit ReleaseApproved(id, who);

        if (t.tenantApproved && t.landlordApproved) _payOut(id, t, 0);
    }

    /// @notice Route 2. No claim was raised inside the window, so the tenant releases alone.
    function releaseUnclaimed(uint256 id) external {
        Tenancy storage t = tenancies[id];
        if (t.status != Status.Active) revert NotActive(id);
        if (msg.sender != t.tenant) revert NotTenant();
        if (block.timestamp <= uint256(t.tenancyEnd) + CLAIM_WINDOW) revert ClaimWindowOpen();
        _payOut(id, t, 0);
    }

    /// @notice The landlord flags a claim. From here only the arbiter can release.
    function raiseClaim(uint256 id) external {
        Tenancy storage t = tenancies[id];
        if (t.status != Status.Active) revert NotActive(id);
        if (msg.sender != t.landlord) revert NotLandlord();
        if (block.timestamp > uint256(t.tenancyEnd) + CLAIM_WINDOW) revert ClaimWindowClosed();
        t.status = Status.Disputed;
        emit ClaimRaised(id, msg.sender);
    }

    /// @notice Route 3. The arbiter rules, awarding the landlord `landlordBps` of the principal.
    function resolveDispute(uint256 id, uint256 landlordBps) external {
        if (msg.sender != arbiter) revert NotArbiter();
        if (landlordBps > BPS) revert InvalidSplit();
        Tenancy storage t = tenancies[id];
        if (t.status != Status.Disputed) revert NotDisputed(id);
        _payOut(id, t, landlordBps);
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    function _payOut(uint256 id, Tenancy storage t, uint256 landlordBps) private {
        if (jitActive) revert SwapInProgress();
        t.status = Status.Released;

        // This tenancy's slice of the vault, in each token.
        uint256 shares = t.shares;
        uint256 denominator = totalShares + VIRTUAL_SHARES;
        uint256 amount0 = _balance(poolKey.currency0) * shares / denominator;
        uint256 amount1 = _balance(poolKey.currency1) * shares / denominator;
        totalShares -= shares;

        // Split by value (both tokens count 1:1). Rounding can leave the value
        // a few wei under principal; then there is no yield and the tenant
        // takes everything that is left after any award.
        uint256 value = amount0 + amount1;
        uint256 principal = t.principal < value ? t.principal : value;
        uint256 yield_ = value - principal;

        uint256 landlordAward = principal * landlordBps / BPS;
        uint256 toProtocol = yield_ * PROTOCOL_YIELD_BPS / BPS;
        uint256 toLandlord = landlordAward + yield_ * LANDLORD_YIELD_BPS / BPS;
        address agent = agentOf[id];
        uint256 toAgent = agent == address(0) ? 0 : yield_ * AGENT_YIELD_BPS / BPS;
        emit Settled(id, principal, yield_, landlordAward);

        if (value == 0) return;
        (uint256 p0, uint256 p1) = _sendValue(id, treasury, toProtocol, amount0, amount1, value);
        (uint256 l0, uint256 l1) = _sendValue(id, t.landlord, toLandlord, amount0, amount1, value);
        (uint256 a0, uint256 a1) = _sendValue(id, agent, toAgent, amount0, amount1, value);
        // The tenant receives the remainder, so rounding dust never stays behind.
        _send(id, t.tenant, amount0 - p0 - l0 - a0, amount1 - p1 - l1 - a1);
    }

    /// @dev Pays `valueOut` as the same token mix as the tenancy's slice.
    function _sendValue(
        uint256 id,
        address to,
        uint256 valueOut,
        uint256 amount0,
        uint256 amount1,
        uint256 value
    ) private returns (uint256 out0, uint256 out1) {
        if (valueOut == 0) return (0, 0);
        out0 = amount0 * valueOut / value;
        out1 = amount1 * valueOut / value;
        _send(id, to, out0, out1);
    }

    function _send(uint256 id, address to, uint256 amount0, uint256 amount1) private {
        if (amount0 > 0) ERC20(Currency.unwrap(poolKey.currency0)).safeTransfer(to, amount0);
        if (amount1 > 0) ERC20(Currency.unwrap(poolKey.currency1)).safeTransfer(to, amount1);
        emit Paid(id, to, amount0, amount1);
    }

    function _settleNet(Currency currency) private {
        int256 delta = poolManager.currencyDelta(address(this), currency);
        if (delta < 0) {
            poolManager.sync(currency);
            ERC20(Currency.unwrap(currency)).safeTransfer(address(poolManager), uint256(-delta));
            poolManager.settle();
        } else if (delta > 0) {
            poolManager.take(currency, address(this), uint256(delta));
        }
    }

    function _balance(Currency currency) private view returns (uint256) {
        return ERC20(Currency.unwrap(currency)).balanceOf(address(this));
    }

    function _floorTick(int24 tick, int24 spacing) private pure returns (int24) {
        int24 compressed = tick / spacing;
        if (tick < 0 && tick % spacing != 0) compressed--;
        return compressed * spacing;
    }
}
