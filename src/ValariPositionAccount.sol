// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {ValariRouterV3 as V3} from "./ValariRouterV3.sol";

/// @notice One immutable, single-owner smart account per strategy. The sole module
/// is the non-upgradeable factory that created this implementation. There is no
/// generic executor, key rotation, NFT approval, shared balance or keeper withdrawal.
contract ValariPositionAccount is IUnlockCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    address public immutable module;
    V3 public immutable catalog;
    IPositionManager private immutable manager;
    IAllowanceTransfer private immutable permit;
    IPoolManager private immutable pools;
    address public owner;
    uint256 public currentId;
    bytes32 public poolId;
    uint8 public carry0;
    uint8 public carry1;
    bytes32 private pendingSwap;

    error Unauthorized();
    error Settlement();
    error UnsafePrice();
    error InvalidPosition();

    event Released(address indexed owner, uint256 indexed tokenId);

    struct Mint {
        uint256 id;
        uint128 liquidity;
        uint128 spent0;
        uint128 spent1;
    }

    struct Roll {
        int24 lower;
        int24 upper;
        uint160 referenceX96;
        uint16 slippageBps;
        bool compound;
    }

    constructor(V3 source) {
        module = msg.sender;
        catalog = source;
        manager = source.positionManager();
        permit = source.permit2();
        pools = source.poolManager();
    }

    modifier onlyModule() {
        if (msg.sender != module) revert Unauthorized();
        _;
    }

    /// @dev The owner can always take the actual NFT, even if a token is frozen,
    /// the module is paused or the oracle and all Valari services are unavailable.
    function release() external nonReentrant {
        if (msg.sender != owner && msg.sender != module) revert Unauthorized();
        uint256 id = currentId;
        if (id == 0) revert InvalidPosition();
        currentId = 0;
        IERC721(address(manager)).transferFrom(address(this), owner, id);
        emit Released(owner, id);
    }

    function recoverToken(IERC20 token) external nonReentrant {
        if (msg.sender != owner) revert Unauthorized();
        token.safeTransfer(owner, token.balanceOf(address(this)));
    }

    function recoverNFT(IERC721 token, uint256 id) external nonReentrant {
        if (msg.sender != owner || (address(token) == address(manager) && id == currentId)) {
            revert Unauthorized();
        }
        token.transferFrom(address(this), owner, id);
    }

    function open(
        address user,
        bytes32 pool,
        int24 lower,
        int24 upper,
        uint128 cap0,
        uint128 cap1,
        uint160 expected,
        uint128 minimum
    ) external onlyModule nonReentrant returns (Mint memory minted) {
        if (owner != address(0) || user == address(0)) revert Unauthorized();
        owner = user;
        poolId = pool;
        minted = _provide(lower, upper, cap0, cap1, expected, true);
        if (minted.liquidity < minimum) revert Settlement();
    }

    /// @notice Collect net fees or exit, always to this account's owner.
    function payout(V3.PositionView calldata pos, bool burn, uint128 min0, uint128 min1)
        external
        onlyModule
        nonReentrant
        returns (V3.Payout memory pay)
    {
        (uint256 prior0, uint256 prior1) = _balances(pos.poolKey);
        pay = _realize(pos, burn, min0, min1);
        _send(pos.poolKey, pay.amount0, pay.amount1);
        _retained(pos.poolKey, prior0, prior1);
    }

    function compound(V3.PositionView calldata pos)
        external
        onlyModule
        nonReentrant
        returns (V3.Payout memory pay, Mint memory added)
    {
        (uint256 prior0, uint256 prior1) = _balances(pos.poolKey);
        pay = _realize(pos, false, 0, 0);
        added = _provide(
            pos.tickLower, pos.tickUpper, pay.amount0, pay.amount1, pos.sqrtPriceX96, false
        );
        _retained(pos.poolKey, prior0, prior1);
    }

    function roll(V3.PositionView calldata pos, Roll calldata plan)
        external
        onlyModule
        nonReentrant
        returns (V3.Payout memory pay, Mint memory minted)
    {
        (uint256 prior0, uint256 prior1) = _balances(pos.poolKey);
        pay = _realize(pos, true, 0, 0);
        uint256 a = pay.amount0;
        uint256 b = pay.amount1;
        if (!plan.compound) {
            _send(pos.poolKey, a - pay.principal0, b - pay.principal1);
            a = pay.principal0;
            b = pay.principal1;
        }
        // Only proceeds of this NFT enter the trade. A direct transfer to this
        // account cannot increase the operator's budget or influence its ratio.
        (uint256 left0, uint256 left1) = _balancePair(pos.poolKey, plan, a, b);
        uint160 price = _spot();
        _checkPrice(price, plan.referenceX96);
        minted = _provide(plan.lower, plan.upper, left0, left1, price, true);
        _retained(pos.poolKey, prior0, prior1);
        // Reject ranges that strand a material portion of the position as change.
        uint256 available = _convert(left0, plan.referenceX96, true) + left1;
        uint256 invested = _convert(minted.spent0, plan.referenceX96, true) + minted.spent1;
        if (
            invested < FullMath.mulDiv(available, 9500, 10000) || minted.spent0 == 0
                || minted.spent1 == 0
        ) revert Settlement();
    }

    function _balances(PoolKey calldata key) private view returns (uint256, uint256) {
        return (
            IERC20(Currency.unwrap(key.currency0)).balanceOf(address(this)),
            IERC20(Currency.unwrap(key.currency1)).balanceOf(address(this))
        );
    }

    // Rounding may leave up to two raw units. No operation may consume an
    // unrelated balance, even when a stock transfer settles asymmetrically.
    function _retained(PoolKey calldata key, uint256 prior0, uint256 prior1) private view {
        (uint256 a, uint256 b) = _balances(key);
        if (a < prior0 || b < prior1 || a - prior0 > 2 || b - prior1 > 2) revert Settlement();
    }

    function _spot() private view returns (uint160 price) {
        (price,,,) = catalog.stateView().getSlot0(PoolId.wrap(poolId));
    }

    function _realize(V3.PositionView calldata pos, bool burn, uint128 min0, uint128 min1)
        private
        returns (V3.Payout memory p)
    {
        if (
            currentId == 0 || currentId != pos.tokenId || pos.poolId != poolId
                || pos.nftOwner != address(this)
        ) revert InvalidPosition();
        IERC20 t0 = IERC20(Currency.unwrap(pos.poolKey.currency0));
        IERC20 t1 = IERC20(Currency.unwrap(pos.poolKey.currency1));
        uint256 start0 = t0.balanceOf(address(this));
        uint256 start1 = t1.balanceOf(address(this));
        bytes[] memory params = new bytes[](2);
        if (burn) {
            p.principal0 = pos.amount0;
            p.principal1 = pos.amount1;
            params[0] = abi.encode(currentId, min0, min1, bytes(""));
            currentId = 0;
        } else {
            params[0] = abi.encode(currentId, uint256(0), uint128(0), uint128(0), bytes(""));
        }
        params[1] = abi.encode(pos.poolKey.currency0, pos.poolKey.currency1, address(this));
        _modify(
            burn ? Actions.BURN_POSITION : Actions.DECREASE_LIQUIDITY, Actions.TAKE_PAIR, params
        );
        uint256 received0 = t0.balanceOf(address(this)) - start0;
        uint256 received1 = t1.balanceOf(address(this)) - start1;
        if (received0 < min0 || received1 < min1) revert Settlement();
        // Some stock tokens settle a couple of raw units short.
        if (received0 + 2 < p.principal0 || received1 + 2 < p.principal1) revert Settlement();
        if (received0 < p.principal0) p.principal0 = received0;
        if (received1 < p.principal1) p.principal1 = received1;
        p.fees0 = received0 - p.principal0;
        p.fees1 = received1 - p.principal1;
        p.commission0 = (p.fees0 + carry0) / 10;
        p.commission1 = (p.fees1 + carry1) / 10;
        carry0 = uint8((p.fees0 + carry0) % 10);
        carry1 = uint8((p.fees1 + carry1) % 10);
        p.amount0 = received0 - p.commission0;
        p.amount1 = received1 - p.commission1;
        address treasury = catalog.feeRecipient();
        if (p.commission0 != 0) t0.safeTransfer(treasury, p.commission0);
        if (p.commission1 != 0) t1.safeTransfer(treasury, p.commission1);
    }

    function _send(PoolKey memory key, uint256 a, uint256 b) private {
        if (a != 0) IERC20(Currency.unwrap(key.currency0)).safeTransfer(owner, a);
        if (b != 0) IERC20(Currency.unwrap(key.currency1)).safeTransfer(owner, b);
    }

    function _provide(int24 lower, int24 upper, uint256 a, uint256 b, uint160 expected, bool mint)
        private
        returns (Mint memory m)
    {
        PoolKey memory key = catalog.getPoolKey(poolId);
        V3.DepositQuote memory q =
            catalog.previewDeposit(poolId, a.toUint128(), b.toUint128(), lower, upper);
        if (q.sqrtPriceX96 != expected || catalog.depositsDisabled(poolId)) revert UnsafePrice();
        IERC20 t0 = IERC20(Currency.unwrap(key.currency0));
        IERC20 t1 = IERC20(Currency.unwrap(key.currency1));
        uint256 base0 = t0.balanceOf(address(this)) - a;
        uint256 base1 = t1.balanceOf(address(this)) - b;
        m.liquidity = q.liquidity;
        m.spent0 = q.amount0.toUint128();
        m.spent1 = q.amount1.toUint128();
        _approve(t0, m.spent0);
        _approve(t1, m.spent1);
        if (_spot() != expected) revert UnsafePrice();
        m.id = mint ? manager.nextTokenId() : currentId;
        uint128 prior = mint ? 0 : manager.getPositionLiquidity(m.id);
        bytes[] memory params = new bytes[](2);
        params[0] = mint
            ? abi.encode(
                key,
                lower,
                upper,
                uint256(q.liquidity),
                m.spent0,
                m.spent1,
                address(this),
                bytes("")
            )
            : abi.encode(m.id, uint256(q.liquidity), m.spent0, m.spent1, bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1);
        _modify(
            mint ? Actions.MINT_POSITION : Actions.INCREASE_LIQUIDITY, Actions.SETTLE_PAIR, params
        );
        _approve(t0, 0);
        _approve(t1, 0);
        if (
            manager.getPositionLiquidity(m.id) != prior + q.liquidity
                || IERC721(address(manager)).ownerOf(m.id) != address(this)
        ) revert InvalidPosition();
        currentId = m.id;
        _send(key, a - q.amount0, b - q.amount1);
        if (t0.balanceOf(address(this)) != base0 || t1.balanceOf(address(this)) != base1) {
            revert Settlement();
        }
    }

    function _modify(uint256 action, uint256 settle, bytes[] memory params) private {
        manager.modifyLiquidities(
            abi.encode(abi.encodePacked(uint8(action), uint8(settle)), params), block.timestamp
        );
    }

    function _approve(IERC20 token, uint128 amount) private {
        token.forceApprove(address(permit), amount);
        permit.approve(address(token), address(manager), amount, 0);
    }

    function _convert(uint256 amount, uint160 price, bool zeroForOne)
        private
        pure
        returns (uint256)
    {
        (uint256 num, uint256 den) = zeroForOne
            ? (uint256(price), uint256(1 << 96))
            : (uint256(1 << 96), uint256(price));
        // Preserve precision for small inputs in either orientation.
        if (price <= type(uint128).max) {
            return FullMath.mulDiv(amount, num * num, den * den);
        }
        uint256 square = FullMath.mulDiv(price, price, 1 << 64);
        return zeroForOne
            ? FullMath.mulDiv(amount, square, 1 << 128)
            : FullMath.mulDiv(amount, 1 << 128, square);
    }

    function _checkPrice(uint160 spot, uint160 ref) private pure {
        uint256 d = uint256(ref) * 49 / 10000;
        if (spot < ref - d || spot > ref + d) revert UnsafePrice();
    }

    function _balancePair(PoolKey memory key, Roll calldata plan, uint256 a, uint256 b)
        private
        returns (uint256, uint256)
    {
        uint160 price = _spot();
        _checkPrice(price, plan.referenceX96);
        uint160 lo = TickMath.getSqrtPriceAtTick(plan.lower);
        uint160 hi = TickMath.getSqrtPriceAtTick(plan.upper);
        if (price <= lo || price >= hi) revert UnsafePrice();
        uint256 unit0 = SqrtPriceMath.getAmount0Delta(price, hi, 1e18, true);
        uint256 unit1 = SqrtPriceMath.getAmount1Delta(lo, price, 1e18, true);
        bool forward = a * unit1 > b * unit0;
        // Solve for x such that the post-swap amounts match the target range.
        uint256 numerator = forward ? a * unit1 - b * unit0 : b * unit0 - a * unit1;
        uint256 rate = _convert(forward ? unit0 : unit1, price, forward);
        uint256 amount =
            numerator / ((forward ? unit1 : unit0) + rate * (1_000_000 - key.fee) / 1_000_000);
        if (amount == 0) return (a, b);
        uint256 expected = _convert(amount, plan.referenceX96, forward);
        uint256 floor = FullMath.mulDiv(
            expected, (1_000_000 - key.fee) * (10000 - uint256(plan.slippageBps)), 1e10
        );
        if (floor == 0 || amount > uint256(uint128(type(int128).max))) revert Settlement();
        uint160 delta = uint160(uint256(plan.referenceX96) * 49 / 10000);
        bytes memory data = abi.encode(
            forward, amount, forward ? plan.referenceX96 - delta : plan.referenceX96 + delta
        );
        pendingSwap = keccak256(data);
        uint256 out = abi.decode(pools.unlock(data), (uint256));
        if (pendingSwap != bytes32(0) || out < floor) revert UnsafePrice();
        return forward ? (a - amount, b + out) : (a + out, b - amount);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (
            msg.sender != address(pools) || pendingSwap == bytes32(0)
                || keccak256(data) != pendingSwap
        ) {
            revert Unauthorized();
        }
        pendingSwap = 0;
        (bool forward, uint256 input, uint160 limit) = abi.decode(data, (bool, uint256, uint160));
        PoolKey memory key = catalog.getPoolKey(poolId);
        BalanceDelta result = pools.swap(key, SwapParams(forward, -int256(input), limit), "");
        int128 paid = forward ? result.amount0() : result.amount1();
        int128 received = forward ? result.amount1() : result.amount0();
        if (int256(paid) != -int256(input) || received <= 0) revert Settlement();
        Currency debit = forward ? key.currency0 : key.currency1;
        Currency credit = forward ? key.currency1 : key.currency0;
        pools.sync(debit);
        IERC20(Currency.unwrap(debit)).safeTransfer(address(pools), input);
        if (pools.settle() != input) revert Settlement();
        IERC20 output = IERC20(Currency.unwrap(credit));
        uint256 beforeBalance = output.balanceOf(address(this));
        pools.take(credit, address(this), uint128(received));
        uint256 credited = output.balanceOf(address(this)) - beforeBalance;
        if (credited > uint128(received) || credited + 2 < uint128(received)) revert Settlement();
        return abi.encode(credited);
    }
}
