// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title LotteryHookDeployer
/// @notice CREATE2 factory for deploying LotteryHook to an address whose last
///         14 bits encode the required hook permission flags.
contract LotteryHookDeployer {
    uint160 public constant FLAG_MASK = uint160((1 << 14) - 1);

    /// @notice beforeInitialize | beforeSwap | afterSwap | beforeSwapReturnDelta | afterSwapReturnDelta
    uint160 public constant LOTTERY_HOOK_FLAGS = 0x20CC;

    address public lastDeployed;

    event HookDeployed(address indexed hook, bytes32 salt);

    /// @notice Find a salt producing a LotteryHook address with the required flag bits.
    /// @param creationCode LotteryHook creation bytecode from the compiler.
    /// @param startIdx Salt to start searching from.
    /// @param iterations Number of salts to try in this call.
    function mineSalt(
        address poolManager,
        address gameToken,
        address feeRecipient,
        address owner,
        bytes memory creationCode,
        uint256 startIdx,
        uint256 iterations
    ) external view returns (bytes32 foundSalt, address predictedAddress) {
        bytes memory constructorArgs = abi.encode(poolManager, gameToken, feeRecipient, owner);
        bytes memory initCode = abi.encodePacked(creationCode, constructorArgs);
        bytes32 initCodeHash = keccak256(initCode);

        for (uint256 i = startIdx; i < startIdx + iterations; i++) {
            bytes32 salt = bytes32(i);
            address addr = _computeAddress(salt, initCodeHash);

            if ((uint160(addr) & FLAG_MASK) == LOTTERY_HOOK_FLAGS) {
                return (salt, addr);
            }
        }
        return (bytes32(0), address(0));
    }

    /// @notice Deploy LotteryHook via CREATE2 with the mined salt. Constructor
    ///         args and creationCode must match exactly what was passed to mineSalt.
    function deployHook(
        address poolManager,
        address gameToken,
        address feeRecipient,
        address owner,
        bytes memory creationCode,
        bytes32 salt
    ) external returns (address deployed) {
        bytes memory constructorArgs = abi.encode(poolManager, gameToken, feeRecipient, owner);
        bytes memory initCode = abi.encodePacked(creationCode, constructorArgs);

        assembly {
            deployed := create2(0, add(initCode, 0x20), mload(initCode), salt)
        }

        require(deployed != address(0), "CREATE2 failed");
        require(
            (uint160(deployed) & FLAG_MASK) == LOTTERY_HOOK_FLAGS,
            "Deployed to wrong address (bad salt)"
        );

        lastDeployed = deployed;
        emit HookDeployed(deployed, salt);
    }

    function _computeAddress(bytes32 salt, bytes32 initCodeHash)
        internal
        view
        returns (address)
    {
        return address(uint160(uint256(keccak256(
            abi.encodePacked(bytes1(0xff), address(this), salt, initCodeHash)
        ))));
    }
}