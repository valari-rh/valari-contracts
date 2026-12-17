// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {ValariAutoCompoundRouter} from "./ValariAutoCompoundRouter.sol";

/// @notice The only keeper for the paired router. A separate price signer authorizes
/// a short-lived pool reference. The gas wallet cannot harvest, transfer or set price bounds.
contract ValariKeeperGuard {
    ValariAutoCompoundRouter public immutable router;
    address public immutable operator;
    address public immutable attestor;
    mapping(uint256 => uint256) public lastRun;

    error InvalidConfiguration();
    error Unauthorized();
    error StaleQuote();
    error Cooldown();

    constructor(ValariAutoCompoundRouter target, address gasWallet, address priceSigner) {
        if (
            address(target).code.length == 0 || gasWallet == address(0) || priceSigner == address(0)
                || gasWallet == priceSigner || gasWallet == target.owner()
                || priceSigner == target.owner()
        ) {
            revert InvalidConfiguration();
        }
        router = target;
        operator = gasWallet;
        attestor = priceSigner;
    }

    function compound(
        uint256 tokenId,
        uint160 referenceX96,
        uint64 observedAt,
        bytes calldata signature,
        uint128 cap0,
        uint128 cap1,
        uint128 minimumLiquidity
    ) external returns (uint128) {
        if (msg.sender != operator) revert Unauthorized();
        if (observedAt > block.timestamp || block.timestamp - observedAt > 300) {
            revert StaleQuote();
        }
        if (lastRun[tokenId] != 0 && block.timestamp < lastRun[tokenId] + 1 hours) {
            revert Cooldown();
        }
        bytes32 poolId = router.getPosition(tokenId).poolId;
        bytes32 message = keccak256(
            abi.encode(
                block.chainid, address(this), address(router), poolId, referenceX96, observedAt
            )
        );
        if (ECDSA.recover(MessageHashUtils.toEthSignedMessageHash(message), signature) != attestor)
        {
            revert Unauthorized();
        }
        // 49 bps either side of sqrt(price) stays within 1% in either token orientation.
        uint160 delta = uint160(uint256(referenceX96) * 49 / 10_000);
        lastRun[tokenId] = block.timestamp;
        return router.compoundFees(
            tokenId,
            ValariAutoCompoundRouter.CompoundParams(
                cap0,
                cap1,
                minimumLiquidity,
                referenceX96 - delta,
                referenceX96 + delta,
                uint256(observedAt) + 300
            )
        );
    }
}
