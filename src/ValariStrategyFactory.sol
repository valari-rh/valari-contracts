// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IStateView} from "@uniswap/v4-periphery/src/interfaces/IStateView.sol";
import {ValariRouterV3 as V3} from "./ValariRouterV3.sol";
import {ValariAutoCompoundRouter} from "./ValariAutoCompoundRouter.sol";
import {ValariKeeperGuard} from "./ValariKeeperGuard.sol";
import {ValariPositionAccount as Account} from "./ValariPositionAccount.sol";

/// @notice Fixed execution module and registry for individual user-owned smart accounts.
/// No administrator, upgrades, arbitrary call data or operator-selected destinations.
/// The shared catalog supplies listed markets, pause flags and the existing price domain.
contract ValariStrategyFactory is ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    ValariAutoCompoundRouter public immutable catalog;
    ValariKeeperGuard public immutable guard;
    Account public immutable implementation;

    struct Policy {
        bool rebalance;
        bool compound;
        uint16 widthBps;
        uint16 slippageBps;
        uint64 expiresAt;
        uint64 lastRebalance;
        uint64 lastCompound;
        uint64 configuredAt;
    }

    struct Sample {
        uint160 price;
        uint64 observed;
        bytes signature;
    }

    struct Record {
        Account account;
        int24 lower;
        int24 upper;
        uint64 openedAt;
        uint128 initialLiquidity;
        uint128 amount0;
        uint128 amount1;
        uint256 collected0;
        uint256 collected1;
        uint256 commission0;
        uint256 commission1;
    }

    Account[] private accounts;
    mapping(Account => Policy) private policies;
    mapping(uint256 => Record) private records;
    mapping(address => uint256[]) private history;

    error InvalidPolicy();
    error Unauthorized();
    error UnknownPosition(uint256 tokenId);
    error Inactive();
    error InvalidProof();
    error PriceMismatch();
    error DeadlineExpired();
    error InvalidAmount();

    event AutomationSet(
        uint256 indexed tokenId,
        bool rebalance,
        bool compound,
        uint16 widthBps,
        uint16 slippageBps,
        uint64 expiresAt
    );
    event Rebalanced(address indexed account, uint256 indexed oldId, uint256 indexed newId);
    event Compounded(
        address indexed account,
        uint256 indexed tokenId,
        uint128 liquidity,
        uint128 spent0,
        uint128 spent1
    );
    event PositionOpened(
        address indexed depositor,
        uint256 indexed tokenId,
        bytes32 indexed poolId,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint256 amount0,
        uint256 amount1
    );
    event PositionEjected(address indexed beneficiary, uint256 indexed tokenId, address indexed to);
    event FeesCollected(
        address indexed beneficiary,
        uint256 indexed tokenId,
        address indexed recipient,
        uint256 fees0,
        uint256 fees1,
        uint256 commission0,
        uint256 commission1,
        address to
    );
    event PositionExited(
        address indexed beneficiary,
        uint256 indexed tokenId,
        address indexed recipient,
        uint256 principal0,
        uint256 principal1,
        uint256 fees0,
        uint256 fees1,
        uint256 commission0,
        uint256 commission1,
        address to
    );

    constructor(ValariKeeperGuard trustedGuard) {
        guard = trustedGuard;
        catalog = trustedGuard.router();
        if (catalog.keeper() != address(trustedGuard)) revert InvalidPolicy();
        implementation = new Account(catalog);
    }

    function getPoolKey(bytes32 pool) public view returns (PoolKey memory) {
        return catalog.getPoolKey(pool);
    }

    function depositsDisabled(bytes32 pool) public view returns (bool) {
        return catalog.keeper() != address(guard) || catalog.depositsDisabled(pool);
    }

    function previewDeposit(bytes32 pool, uint128 a, uint128 b, int24 lower, int24 upper)
        external
        view
        returns (V3.DepositQuote memory)
    {
        return catalog.previewDeposit(pool, a, b, lower, upper);
    }

    function openStrategy(
        bytes32 pool,
        uint128 a,
        uint128 b,
        int24 lower,
        int24 upper,
        uint128 minimum,
        uint160 priceMin,
        uint160 priceMax,
        uint256 deadline,
        bool compound,
        uint16 widthBps,
        uint16 slippageBps,
        uint64 expiresAt
    )
        external
        nonReentrant
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        if (block.timestamp > deadline) {
            revert DeadlineExpired();
        }
        if (minimum == 0 || priceMin == 0 || priceMin > priceMax) revert InvalidAmount();
        if (depositsDisabled(pool)) revert Inactive();
        PoolKey memory key = getPoolKey(pool);
        if (address(key.hooks) != address(0) || key.fee > 10000) revert InvalidPolicy();
        (uint160 price,,,) = catalog.stateView().getSlot0(PoolId.wrap(pool));
        if (price < priceMin || price > priceMax) revert PriceMismatch();
        Account acct = Account(Clones.clone(address(implementation)));
        // No Valari omnibus address receives either asset.
        _fund(IERC20(Currency.unwrap(key.currency0)), address(acct), a);
        _fund(IERC20(Currency.unwrap(key.currency1)), address(acct), b);
        Account.Mint memory m = acct.open(msg.sender, pool, lower, upper, a, b, price, minimum);
        accounts.push(acct);
        _record(acct, m, lower, upper);
        _configure(acct, true, compound, widthBps, slippageBps, expiresAt);
        return (m.id, m.liquidity, m.spent0, m.spent1);
    }

    function _fund(IERC20 token, address acct, uint128 amount) private {
        if (amount == 0) return;
        uint256 beforeBalance = token.balanceOf(acct);
        token.safeTransferFrom(msg.sender, acct, amount);
        if (token.balanceOf(acct) != beforeBalance + amount) revert InvalidAmount();
    }

    function _record(Account acct, Account.Mint memory m, int24 lower, int24 upper) private {
        Record storage r = records[m.id];
        if (address(r.account) != address(0) || m.id == 0) revert InvalidAmount();
        r.account = acct;
        r.lower = lower;
        r.upper = upper;
        r.openedAt = uint64(block.timestamp);
        r.initialLiquidity = m.liquidity;
        r.amount0 = m.spent0;
        r.amount1 = m.spent1;
        address user = acct.owner();
        history[user].push(m.id);
        emit PositionOpened(
            user, m.id, acct.poolId(), lower, upper, m.liquidity, m.spent0, m.spent1
        );
    }

    function _account(uint256 id) private view returns (Account acct) {
        acct = records[id].account;
        if (address(acct) == address(0)) revert UnknownPosition(id);
    }

    function _owned(uint256 id) private view returns (Account acct) {
        acct = _account(id);
        if (msg.sender != acct.owner() || acct.currentId() != id) revert Unauthorized();
    }

    function setAutomation(
        uint256 tokenId,
        bool rebalance,
        bool compound,
        uint16 widthBps,
        uint16 slippageBps,
        uint64 expiresAt
    ) external nonReentrant {
        _configure(_owned(tokenId), rebalance, compound, widthBps, slippageBps, expiresAt);
    }

    function _configure(
        Account acct,
        bool rebalance,
        bool compound,
        uint16 widthBps,
        uint16 slippageBps,
        uint64 expiresAt
    ) private {
        Policy storage p = policies[acct];
        // Reducing authority must remain possible through any oracle or keeper outage.
        bool reduced = (!rebalance || p.rebalance) && (!compound || p.compound)
            && p.widthBps == widthBps && p.slippageBps == slippageBps && p.expiresAt == expiresAt;
        if ((rebalance || compound) && !reduced) {
            if (
                widthBps < 500 || widthBps > 3000 || slippageBps == 0 || slippageBps > 50
                    || expiresAt <= block.timestamp || expiresAt > block.timestamp + 365 days
            ) revert InvalidPolicy();
            if (depositsDisabled(acct.poolId())) revert Inactive();
        }
        p.rebalance = rebalance;
        p.compound = compound;
        p.widthBps = widthBps;
        p.slippageBps = slippageBps;
        p.expiresAt = expiresAt;
        p.configuredAt = uint64(block.timestamp);
        emit AutomationSet(acct.currentId(), rebalance, compound, widthBps, slippageBps, expiresAt);
    }

    function getStrategy(uint256 tokenId)
        external
        view
        returns (
            address account,
            uint256 currentId,
            bool rebalance,
            bool compound,
            uint16 widthBps,
            uint16 slippageBps,
            uint64 expiresAt,
            uint64 lastRebalance,
            uint64 lastCompound,
            uint64 configuredAt
        )
    {
        Account acct = _account(tokenId);
        Policy memory p = policies[acct];
        currentId = acct.currentId();
        return (
            address(acct),
            currentId,
            currentId != 0 && p.rebalance,
            currentId != 0 && p.compound,
            p.widthBps,
            p.slippageBps,
            p.expiresAt,
            p.lastRebalance,
            p.lastCompound,
            p.configuredAt
        );
    }

    function collectFees(uint256 id, uint256 deadline)
        external
        nonReentrant
        returns (V3.Payout memory pay)
    {
        if (block.timestamp > deadline) revert DeadlineExpired();
        Account acct = _owned(id);
        pay = acct.payout(getPosition(id), false, 0, 0);
        _book(id, pay);
        emit FeesCollected(
            msg.sender,
            id,
            catalog.feeRecipient(),
            pay.fees0,
            pay.fees1,
            pay.commission0,
            pay.commission1,
            msg.sender
        );
    }

    function exitPosition(uint256 id, uint128 min0, uint128 min1, uint256 deadline)
        external
        nonReentrant
        returns (V3.Payout memory pay)
    {
        if (block.timestamp > deadline) revert DeadlineExpired();
        Account acct = _owned(id);
        pay = acct.payout(getPosition(id), true, min0, min1);
        _book(id, pay);
        emit PositionExited(
            msg.sender,
            id,
            catalog.feeRecipient(),
            pay.principal0,
            pay.principal1,
            pay.fees0,
            pay.fees1,
            pay.commission0,
            pay.commission1,
            msg.sender
        );
    }

    function ejectPosition(uint256 id, address to) external nonReentrant {
        if (to != msg.sender) revert Unauthorized();
        _owned(id).release();
        emit PositionEjected(msg.sender, id, msg.sender);
    }

    function _book(uint256 id, V3.Payout memory pay) private {
        Record storage r = records[id];
        r.collected0 += pay.fees0;
        r.collected1 += pay.fees1;
        r.commission0 += pay.commission0;
        r.commission1 += pay.commission1;
    }

    /// @dev The operator supplies only the current NFT, action and signed market
    /// observations. No transfer recipient, token, allowance, swap path or tick input.
    function runAutomation(uint256 id, bool rebalance, Sample[] calldata samples)
        external
        nonReentrant
        returns (uint256 result)
    {
        if (msg.sender != guard.operator()) revert Unauthorized();
        Account acct = _account(id);
        Policy storage policy = policies[acct];
        if (
            acct.currentId() != id || block.timestamp >= policy.expiresAt
                || depositsDisabled(acct.poolId())
        ) revert Inactive();
        if (rebalance) {
            if (
                !policy.rebalance
                    || (policy.lastRebalance != 0
                        && block.timestamp < policy.lastRebalance + 1 days)
            ) revert Inactive();
        } else if (
            !policy.compound
                || (policy.lastCompound != 0 && block.timestamp < policy.lastCompound + 1 hours)
        ) {
            revert Inactive();
        }
        V3.PositionView memory pos = getPosition(id);
        uint160 ref = _verify(pos, policy.configuredAt, rebalance, samples);
        V3.Payout memory pay;
        Account.Mint memory m;
        uint64 now64 = uint64(block.timestamp);
        if (rebalance) {
            (int24 lower, int24 upper) = _range(pos.poolKey, ref, policy.widthBps);
            (pay, m) = acct.roll(
                pos, Account.Roll(lower, upper, ref, policy.slippageBps, policy.compound)
            );
            policy.lastRebalance = now64;
            if (policy.compound) policy.lastCompound = now64;
            _record(acct, m, lower, upper);
            emit Rebalanced(address(acct), id, m.id);
            result = m.id;
        } else {
            (pay, m) = acct.compound(pos);
            policy.lastCompound = now64;
            emit Compounded(address(acct), id, m.liquidity, m.spent0, m.spent1);
            result = m.liquidity;
        }
        _book(id, pay);
    }

    function _verify(
        V3.PositionView memory pos,
        uint64 configured,
        bool rebalance,
        Sample[] calldata samples
    ) private view returns (uint160 ref) {
        uint256 n = samples.length;
        if (n == 0 || n > 16 || (!rebalance && n != 1)) revert InvalidProof();
        Sample calldata end = samples[n - 1];
        if (
            end.observed > block.timestamp || block.timestamp - end.observed > 300
                || samples[0].observed < configured || samples[0].observed < pos.openedAt
        ) revert InvalidProof();
        ref = end.price;
        uint256 delta = uint256(ref) * 49 / 10000;
        if (pos.sqrtPriceX96 < ref - delta || pos.sqrtPriceX96 > ref + delta) {
            revert PriceMismatch();
        }
        uint256 low = uint256(TickMath.getSqrtPriceAtTick(pos.tickLower)) * 9949;
        uint256 high = uint256(TickMath.getSqrtPriceAtTick(pos.tickUpper)) * 10051;
        bool below = uint256(pos.sqrtPriceX96) * 10000 <= low;
        if (
            rebalance
                && (end.observed < samples[0].observed + 30 minutes
                    || (!below && uint256(pos.sqrtPriceX96) * 10000 < high))
        ) revert InvalidProof();
        address attestor = guard.attestor();
        for (uint256 i; i < n; ++i) {
            Sample calldata sample = samples[i];
            if (
                i > 0
                    && (sample.observed <= samples[i - 1].observed
                        || sample.observed - samples[i - 1].observed > 420)
            ) revert InvalidProof();
            if (
                rebalance
                    && (below
                            ? uint256(sample.price) * 10000 > low
                            : uint256(sample.price) * 10000 < high)
            ) revert InvalidProof();
            bytes32 hash = keccak256(
                abi.encode(
                    block.chainid,
                    address(guard),
                    address(catalog),
                    pos.poolId,
                    sample.price,
                    sample.observed
                )
            );
            if (
                ECDSA.recover(MessageHashUtils.toEthSignedMessageHash(hash), sample.signature)
                    != attestor
            ) revert InvalidProof();
        }
    }

    /// @dev Half-width is a percentage of the USDG-per-share price. Invert
    /// the factors when USDG is currency0 and round both boundaries outward.
    function _range(PoolKey memory key, uint160 price, uint256 width)
        private
        view
        returns (int24 lower, int24 upper)
    {
        bool inverted = Currency.unwrap(key.currency0) == catalog.usdg();
        uint256 lo =
            inverted ? Math.sqrt(1e40 / (10000 + width)) : Math.sqrt(1e32 * (10000 - width));
        uint256 hi =
            inverted ? Math.sqrt(1e40 / (10000 - width)) : Math.sqrt(1e32 * (10000 + width));
        int24 spacing = key.tickSpacing;
        int24 l = TickMath.getTickAtSqrtPrice((uint256(price) * lo / 1e18).toUint160());
        int24 h = TickMath.getTickAtSqrtPrice((uint256(price) * hi / 1e18).toUint160());
        lower = (l / spacing) * spacing;
        if (lower > l) lower -= spacing;
        upper = (h / spacing) * spacing;
        if (upper <= h) upper += spacing;
    }

    function accountCount() external view returns (uint256) {
        return accounts.length;
    }

    function currentIdAt(uint256 i) external view returns (uint256) {
        return accounts[i].currentId();
    }

    function depositCount(address user) external view returns (uint256) {
        return history[user].length;
    }

    function _end(address user, uint256 offset, uint256 limit) private view returns (uint256) {
        if (limit == 0 || limit > 100) revert InvalidAmount();
        uint256 count = history[user].length;
        if (offset >= count) return count;
        return offset + Math.min(count - offset, limit);
    }

    function getDepositorPositionIds(address user, uint256 offset, uint256 limit)
        external
        view
        returns (uint256[] memory ids)
    {
        uint256 end = _end(user, offset, limit);
        ids = new uint256[](end > offset ? end - offset : 0);
        for (uint256 i; i < ids.length; ++i) {
            ids[i] = history[user][offset + i];
        }
    }

    function getUserPositions(address user, uint256 offset, uint256 limit)
        external
        view
        returns (V3.PositionView[] memory positions, uint256 nextCursor)
    {
        nextCursor = _end(user, offset, limit);
        uint256[] memory ids = new uint256[](nextCursor > offset ? nextCursor - offset : 0);
        uint256 count;
        for (uint256 i = offset; i < nextCursor; ++i) {
            uint256 id = history[user][i];
            if (records[id].account.currentId() == id) ids[count++] = id;
        }
        positions = new V3.PositionView[](count);
        for (uint256 i; i < count; ++i) {
            positions[i] = getPosition(ids[i]);
        }
    }

    function getPosition(uint256 id) public view returns (V3.PositionView memory p) {
        Account acct = _account(id);
        Record storage r = records[id];
        p.tokenId = id;
        p.poolId = acct.poolId();
        p.poolKey = getPoolKey(p.poolId);
        p.depositor = acct.owner();
        p.owner = p.depositor;
        p.tickLower = r.lower;
        p.tickUpper = r.upper;
        p.openedAt = r.openedAt;
        p.amount0Deposited = r.amount0;
        p.amount1Deposited = r.amount1;
        p.initialLiquidity = r.initialLiquidity;
        p.feesCollected0 = r.collected0;
        p.feesCollected1 = r.collected1;
        p.commissionAccrued0 = r.commission0;
        p.commissionAccrued1 = r.commission1;
        p.closed = acct.currentId() != id;
        address manager = address(catalog.positionManager());
        try IERC721(manager).ownerOf(id) returns (address holder) {
            p.nftOwner = holder;
            p.exists = holder != address(0);
        } catch {}
        if (p.closed) return p;
        if (p.nftOwner != address(acct)) revert Inactive();
        IStateView state = catalog.stateView();
        PoolId pool = PoolId.wrap(p.poolId);
        uint256 last0;
        uint256 last1;
        (p.liquidity, last0, last1) =
            state.getPositionInfo(pool, manager, r.lower, r.upper, bytes32(id));
        int24 tick;
        (p.sqrtPriceX96, tick,,) = state.getSlot0(pool);
        p.inRange = tick >= r.lower && tick < r.upper;
        uint160 l = TickMath.getSqrtPriceAtTick(r.lower);
        uint160 h = TickMath.getSqrtPriceAtTick(r.upper);
        if (p.sqrtPriceX96 < h) {
            p.amount0 = SqrtPriceMath.getAmount0Delta(
                p.sqrtPriceX96 > l ? p.sqrtPriceX96 : l, h, p.liquidity, false
            );
        }
        if (p.sqrtPriceX96 > l) {
            p.amount1 = SqrtPriceMath.getAmount1Delta(
                l, p.sqrtPriceX96 < h ? p.sqrtPriceX96 : h, p.liquidity, false
            );
        }
        (uint256 growth0, uint256 growth1) = state.getFeeGrowthInside(pool, r.lower, r.upper);
        unchecked {
            p.fees0 = FullMath.mulDiv(growth0 - last0, p.liquidity, 1 << 128);
            p.fees1 = FullMath.mulDiv(growth1 - last1, p.liquidity, 1 << 128);
        }
        p.commission0 = (p.fees0 + acct.carry0()) / 10;
        p.commission1 = (p.fees1 + acct.carry1()) / 10;
        p.netFees0 = p.fees0 - p.commission0;
        p.netFees1 = p.fees1 - p.commission1;
    }
}
