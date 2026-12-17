// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IStateView} from "@uniswap/v4-periphery/src/interfaces/IStateView.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {ValariRouterV3} from "./ValariRouterV3.sol";

/// @notice Manual positions and opt-in reinvestment of net fees in the same v4 NFT.
contract ValariAutoCompoundRouter is ValariRouterV3 {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    struct CompoundParams {
        uint128 amount0Max;
        uint128 amount1Max;
        uint128 minLiquidity;
        uint160 sqrtPriceMinX96;
        uint160 sqrtPriceMaxX96;
        uint256 deadline;
    }

    address public keeper;
    /// @notice Recorded consent, independent of global keeper availability and pool pauses.
    mapping(uint256 tokenId => bool) public positionKeeperOptedIn;
    mapping(uint256 tokenId => mapping(address token => uint256)) private _reserve;
    mapping(address token => uint256) public totalCompoundReserve;

    error InvalidKeeper();
    error InvalidReserveWithdrawal();

    event KeeperSet(address indexed previousKeeper, address indexed newKeeper);
    event PositionKeeperSet(uint256 indexed tokenId, bool enabled);
    event CompoundFeesCollected(
        uint256 indexed tokenId, address indexed caller, uint256 amount0, uint256 amount1
    );
    event CompoundLiquidityAdded(
        uint256 indexed tokenId,
        address indexed caller,
        uint128 liquidity,
        uint256 spent0,
        uint256 spent1
    );
    event CompoundReserveWithdrawn(
        uint256 indexed tokenId, address indexed token, address indexed to, uint256 spent
    );

    constructor(
        IPositionManager positionManager_,
        IStateView stateView_,
        address usdg_,
        PoolKey[] memory pools_,
        address keeper_
    ) ValariRouterV3(positionManager_, stateView_, usdg_, pools_) {
        for (uint256 i; i < pools_.length; ++i) {
            _startClosed(PoolId.unwrap(pools_[i].toId()));
        }
        _setKeeper(keeper_);
    }

    /// @notice Listing a pool never opens it. The owner must explicitly enable deposits.
    function addPool(PoolKey calldata key) public override returns (bytes32 poolId) {
        poolId = super.addPool(key);
        _startClosed(poolId);
    }

    function _startClosed(bytes32 poolId) private {
        depositsDisabled[poolId] = true;
        emit DepositsDisabledSet(poolId, true);
    }

    /// @notice Open a position and opt the new NFT into keeper execution in the same transaction.
    /// @dev The inherited openPosition path leaves consent at its default of false. Its
    /// reentrancy guard covers minting and every external interaction in both paths.
    function openPositionWithAutoCompound(
        bytes32 poolId,
        uint128 amount0Max,
        uint128 amount1Max,
        int24 tickLower,
        int24 tickUpper,
        uint128 minLiquidity,
        uint160 sqrtPriceMinX96,
        uint160 sqrtPriceMaxX96,
        uint256 deadline
    ) external returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1) {
        return _openPosition(
            poolId,
            amount0Max,
            amount1Max,
            tickLower,
            tickUpper,
            minLiquidity,
            sqrtPriceMinX96,
            sqrtPriceMaxX96,
            deadline
        );
    }

    function _onOpen(uint256 tokenId) internal override {
        if (msg.sig == this.openPositionWithAutoCompound.selector) _setConsent(tokenId, true);
    }

    /// @notice Set the sole global keeper. A zero address disables keeper operations.
    function setKeeper(address newKeeper) external onlyOwner nonReentrant {
        _setKeeper(newKeeper);
    }

    /// @notice The depositor can revoke or restore delegation without losing manual access.
    function setPositionKeeperEnabled(uint256 tokenId, bool enabled) external nonReentrant {
        DepositRecord storage record = _depositorPosition(tokenId);
        if (record.closed) revert PositionClosed();
        _setConsent(tokenId, enabled);
    }

    function _setConsent(uint256 tokenId, bool enabled) private {
        if (enabled && keeper == address(0)) revert InvalidKeeper();
        positionKeeperOptedIn[tokenId] = enabled;
        emit PositionKeeperSet(tokenId, enabled);
    }

    /// @notice Balances remain available to the depositor after exit or eject.
    /// @dev keeperEnabled reports whether a configured keeper can currently act on the position.
    function getCompoundReserve(uint256 tokenId)
        external
        view
        returns (uint256 amount0, uint256 amount1, bool keeperEnabled)
    {
        DepositRecord storage record = _deposits[tokenId];
        if (record.depositor == address(0)) revert UnknownPosition(tokenId);
        PoolKey memory key = getPoolKey(record.poolId);
        return (
            _reserve[tokenId][Currency.unwrap(key.currency0)],
            _reserve[tokenId][Currency.unwrap(key.currency1)],
            keeper != address(0) && !record.closed && positionKeeperOptedIn[tokenId]
                && !depositsDisabled[record.poolId]
        );
    }

    /// @notice Realize fees using the V3 commission carry and reserve the net proceeds.
    function collectCompoundFees(uint256 tokenId, uint256 deadline)
        external
        nonReentrant
        returns (Payout memory)
    {
        DepositRecord storage record = _compoundPosition(tokenId, deadline);
        if (msg.sender != record.depositor && depositsDisabled[record.poolId]) {
            revert DepositsDisabled(record.poolId);
        }
        return _harvest(tokenId, getPoolKey(record.poolId));
    }

    /// @notice Reinvest previously reserved fees. Any fresh fees are checkpointed into the reserve
    /// before the increase, but cannot fund this call.
    /// @dev Derive sqrt price bounds from an independent reference and use a short deadline.
    function addLiquidity(uint256 tokenId, CompoundParams calldata params)
        external
        nonReentrant
        returns (uint128 liquidity)
    {
        return _compound(tokenId, params);
    }

    /// @notice Harvest and reinvest in one transaction, including newly realized net fees.
    /// @dev Derive sqrt price bounds from an independent reference and use a short deadline.
    function compoundFees(uint256 tokenId, CompoundParams calldata params)
        external
        nonReentrant
        returns (uint128 liquidity)
    {
        return _compound(tokenId, params);
    }

    /// @notice Withdraw one currency of this position's reserve to a depositor-chosen recipient.
    function withdrawCompoundReserve(uint256 tokenId, address token, address to, uint256 amount)
        external
        nonReentrant
        returns (uint256 spent)
    {
        _depositorPosition(tokenId);
        _checkRecipient(to);
        // Only the position's pool currencies can have a reserve credit.
        uint256 credit = _reserve[tokenId][token];
        if (amount == 0 || amount > credit) revert InvalidReserveWithdrawal();

        IERC20 currency = IERC20(token);
        uint256 beforeBalance = currency.balanceOf(address(this));
        _checkSpendable(token, credit, beforeBalance, amount);
        currency.safeTransfer(to, amount);
        spent = _debit(tokenId, token, beforeBalance, amount);
        if (spent == 0 || amount - spent > MAX_PAYOUT_DUST) revert UnsupportedToken(token);
        emit CompoundReserveWithdrawn(tokenId, token, to, spent);
    }

    function _setKeeper(address newKeeper) private {
        if (newKeeper == owner() || newKeeper == address(this)) revert InvalidKeeper();
        emit KeeperSet(keeper, newKeeper);
        keeper = newKeeper;
    }

    function _transferOwnership(address newOwner) internal override {
        if (newOwner == keeper) revert InvalidKeeper();
        super._transferOwnership(newOwner);
    }

    function _reservedBalance(address token) internal view override returns (uint256) {
        return totalCompoundReserve[token];
    }

    function _depositorPosition(uint256 tokenId)
        private
        view
        returns (DepositRecord storage record)
    {
        record = _deposits[tokenId];
        if (record.depositor == address(0)) revert UnknownPosition(tokenId);
        if (msg.sender != record.depositor) revert NotPositionOwner();
    }

    function _compoundPosition(uint256 tokenId, uint256 deadline)
        private
        view
        returns (DepositRecord storage record)
    {
        record = _deposits[tokenId];
        if (record.depositor == address(0)) revert UnknownPosition(tokenId);
        if (
            msg.sender != record.depositor
                && (msg.sender != keeper || !positionKeeperOptedIn[tokenId])
        ) {
            revert NotPositionOwner();
        }
        _checkCustody(record, tokenId);
        if (block.timestamp > deadline) revert DeadlineExpired();
    }

    function _harvest(uint256 tokenId, PoolKey memory key) private returns (Payout memory payout) {
        // Use the inherited self-only entry point to share the deployed collection code.
        payout = this.collectForEject(tokenId, address(0));
        _credit(tokenId, Currency.unwrap(key.currency0), payout.amount0);
        _credit(tokenId, Currency.unwrap(key.currency1), payout.amount1);
        emit CompoundFeesCollected(tokenId, msg.sender, payout.amount0, payout.amount1);
    }

    function _compound(uint256 tokenId, CompoundParams calldata params) private returns (uint128) {
        DepositRecord storage record = _compoundPosition(tokenId, params.deadline);
        if (depositsDisabled[record.poolId]) revert DepositsDisabled(record.poolId);
        if (params.minLiquidity == 0) revert InvalidLiquidity();
        if (params.sqrtPriceMinX96 == 0 || params.sqrtPriceMinX96 > params.sqrtPriceMaxX96) {
            revert InvalidPriceBounds();
        }

        PoolKey memory key = getPoolKey(record.poolId);
        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        uint256 reserve0 = _reserve[tokenId][token0];
        uint256 reserve1 = _reserve[tokenId][token1];

        // v4 increases also collect pending fees. Checkpoint first so settlement spends only
        // reserve and all realized fees pass through the shared commission accounting.
        _harvest(tokenId, key);
        // Both entry points share one execution path to fit the deployed size limit.
        if (msg.sig == this.compoundFees.selector) {
            reserve0 = _reserve[tokenId][token0];
            reserve1 = _reserve[tokenId][token1];
        }

        DepositQuote memory quote = previewDeposit(
            record.poolId,
            reserve0 < params.amount0Max ? uint128(reserve0) : params.amount0Max,
            reserve1 < params.amount1Max ? uint128(reserve1) : params.amount1Max,
            record.tickLower,
            record.tickUpper
        );
        _checkQuote(quote, params.sqrtPriceMinX96, params.sqrtPriceMaxX96, params.minLiquidity);
        _increaseLiquidity(tokenId, key, quote, params.deadline);
        return quote.liquidity;
    }

    function _increaseLiquidity(
        uint256 tokenId,
        PoolKey memory key,
        DepositQuote memory quote,
        uint256 deadline
    ) private {
        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        uint256 before0 = IERC20(token0).balanceOf(address(this));
        uint256 before1 = IERC20(token1).balanceOf(address(this));
        _checkSpendable(token0, _reserve[tokenId][token0], before0, quote.amount0);
        _checkSpendable(token1, _reserve[tokenId][token1], before1, quote.amount1);

        uint128 max0 = uint128(quote.amount0);
        uint128 max1 = uint128(quote.amount1);
        _approve(IERC20(token0), max0);
        _approve(IERC20(token1), max1);
        bytes[] memory actionParams = new bytes[](2);
        actionParams[0] = abi.encode(tokenId, uint256(quote.liquidity), max0, max1, bytes(""));
        actionParams[1] = abi.encode(key.currency0, key.currency1);

        // Approval callbacks can move the pool. Settle only at the price used for the exact caps.
        DepositRecord storage record = _deposits[tokenId];
        _checkCurrentPrice(record.poolId, quote.sqrtPriceX96);
        positionManager.modifyLiquidities(
            abi.encode(
                abi.encodePacked(uint8(Actions.INCREASE_LIQUIDITY), uint8(Actions.SETTLE_PAIR)),
                actionParams
            ),
            deadline
        );

        // A callback could also create fees before the increase. Using any fee credit to offset
        // debt leaves Permit2 allowance unspent and forces the entire transaction to revert.
        _clearSpentAllowance(token0);
        _clearSpentAllowance(token1);
        _checkCustody(record, tokenId);
        uint256 spent0 = _debit(tokenId, token0, before0, max0);
        uint256 spent1 = _debit(tokenId, token1, before1, max1);
        emit CompoundLiquidityAdded(tokenId, msg.sender, quote.liquidity, spent0, spent1);
    }

    function _clearSpentAllowance(address token) private {
        (uint160 remaining,,) = permit2.allowance(address(this), token, address(positionManager));
        if (remaining != 0) revert UnexpectedPosition();
        IERC20(token).forceApprove(address(permit2), 0);
    }

    function _checkSpendable(address token, uint256 credit, uint256 held, uint256 amount)
        private
        view
    {
        uint256 protected =
            totalClaimableCommission[token] + (totalCompoundReserve[token] - credit);
        if (held < amount || held - amount < protected) revert InsufficientProceeds();
    }

    function _credit(uint256 tokenId, address token, uint256 amount) private {
        if (amount == 0) return;
        _reserve[tokenId][token] += amount;
        totalCompoundReserve[token] += amount;
    }

    function _debit(uint256 tokenId, address token, uint256 beforeBalance, uint256 cap)
        private
        returns (uint256 spent)
    {
        uint256 afterBalance = IERC20(token).balanceOf(address(this));
        if (afterBalance > beforeBalance || beforeBalance - afterBalance > cap) {
            revert UnsupportedToken(token);
        }
        spent = beforeBalance - afterBalance;
        _reserve[tokenId][token] -= spent;
        totalCompoundReserve[token] -= spent;
    }
}
