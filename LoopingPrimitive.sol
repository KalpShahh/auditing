// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.27;

import {LoopingPrimitiveLib} from "../lib/Looping/LoopingPrimitiveLib.sol";
import {LoopModalityLib, LoopModality} from "../lib/Looping/LoopModalityLib.sol";
import {ILoopingPrimitive, TokenPair, FlashLoanParams, FlashExecuteData} from "../interface/ILoopingPrimitive.sol";
import {IFlashModule} from "../interface/IFlashModule.sol";
import {LenderOpTraits} from "../traits/LenderTraits.sol";
import {LoopingPrimitiveErrors} from "../lib/Looping/LoopingPrimitiveErrors.sol";
import {LoopingPrimitiveStorageLib as LPSLib} from "../lib/Looping/LoopingPrimitiveStorageLib.sol";
import {IERC20} from "@openzeppelin-contracts/token/ERC20/IERC20.sol";
import {ISwapModule} from "../interface/ISwapModule.sol";
import {SafeERC20} from "@openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";

abstract contract LoopingPrimitive is ILoopingPrimitive, LenderOpTraits {
    using LoopingPrimitiveLib for FlashLoanParams;
    using LoopModalityLib for LoopModality;
    using SafeERC20 for IERC20;

    function _leverage(FlashLoanParams memory params, LoopModality loopModality, TokenPair memory tokenPair)
        internal
        virtual
    {
        address flashModule_ = LPSLib.fetch().flashModule;

        // check if its max withdraw, i.e. if floatingAmount is the entire position
        // get position
        (
            uint256 flashAmount,
            uint256 pairedTokenAmount,
            LoopModality newLoopModality,
            uint256 floatingAmount,
            uint256 collateralDiff,
            uint256 debtDiff
        ) = params.leverageData(flashModule_, tokenPair, loopModality);

        loopModality = newLoopModality;
        bool isSupply = loopModality.loopSupply();

        // update params after external delegate call
        params.floatingAmount = floatingAmount;
        params.updateFlashParamsWithDiffs(isSupply, collateralDiff, debtDiff);

        // now either plain supply, plain repay or flash.
        if (loopModality.plainOperation()) {
            if (isSupply) _supply(tokenPair.collateralToken, floatingAmount);
            else _withdraw(tokenPair.collateralToken, floatingAmount);
            return;
        }

        address flashToken = isSupply ? tokenPair.collateralToken : tokenPair.borrowToken;
        address pairedToken = isSupply ? tokenPair.borrowToken : tokenPair.collateralToken;
        IFlashModule(flashModule_)
            .flash(flashToken, flashAmount, loopModality, abi.encode(pairedToken, pairedTokenAmount, floatingAmount));
    }

    function executeFlash(
        address flashToken,
        uint256 flashAmount,
        uint256 flashPremiumAmount,
        address requester,
        LoopModality loopModality,
        bytes calldata data
    ) external virtual returns (bool) {
        FlashExecuteData memory f;
        // 1. get the flash module and swap module
        f.flashModule = LPSLib.fetch().flashModule;
        f.swapModule = LPSLib.fetch().swapModule;
        // 2. check if the caller is the flash module
        if (msg.sender != f.flashModule) revert LoopingPrimitiveErrors.InvalidCaller(msg.sender, f.flashModule);
        // 3. check requester is this contract
        if (requester != address(this)) revert LoopingPrimitiveErrors.InvalidRequester(requester, address(this));
        // 4. decode the data
        (f.pairedToken, f.pairedTokenAmount, f.floatingAmount) = abi.decode(data, (address, uint256, uint256));
        // There are now four cases:
        // 1. allocate and loop supply
        // 2. deallocate and loop supply
        // 3. allocate and loop repay
        // 4. deallocate and loop repay

        f.payBackAmount = flashAmount + flashPremiumAmount;
        uint256 floatingAmountUnused;
        f.isSupplyLoop = loopModality.loopSupply();
        f.isAllocation = loopModality.allocateFloating();
        if (f.isSupplyLoop && f.isAllocation) {
            _supply(flashToken, flashAmount + f.floatingAmount);
            _borrow(f.pairedToken, f.pairedTokenAmount);
            IERC20(f.pairedToken).forceApprove(f.swapModule, f.pairedTokenAmount);
            uint256 amountOut = ISwapModule(f.swapModule)
                .swapExactAmountIn(f.pairedToken, flashToken, f.pairedTokenAmount, f.payBackAmount);
            floatingAmountUnused = amountOut - f.payBackAmount;
        } else if (f.isSupplyLoop && !f.isAllocation) {
            _supply(flashToken, flashAmount - f.floatingAmount);
            _borrow(f.pairedToken, f.pairedTokenAmount);
            IERC20(f.pairedToken).forceApprove(f.swapModule, f.pairedTokenAmount);
            uint256 amountOut = ISwapModule(f.swapModule)
                .swapExactAmountIn(f.pairedToken, flashToken, f.pairedTokenAmount, f.payBackAmount);
            floatingAmountUnused = amountOut - f.payBackAmount;
        } else if (!f.isSupplyLoop && f.isAllocation) {
            _repay(flashToken, flashAmount);
            _withdraw(f.pairedToken, f.pairedTokenAmount);
            uint256 maxAmountIn = f.pairedTokenAmount + f.floatingAmount;
            IERC20(f.pairedToken).forceApprove(f.swapModule, maxAmountIn);
            uint256 amountIn =
                ISwapModule(f.swapModule).swapExactAmountOut(f.pairedToken, flashToken, maxAmountIn, f.payBackAmount);
            floatingAmountUnused = maxAmountIn - amountIn;
        } else {
            // !isSupplyLoop && !isAllocation
            _repay(flashToken, flashAmount);
            _withdraw(f.pairedToken, f.pairedTokenAmount + f.floatingAmount);
            uint256 maxAmountIn = f.pairedTokenAmount;
            // approve the swap module to pull the max amount in
            IERC20(f.pairedToken).forceApprove(f.swapModule, maxAmountIn);
            uint256 amountIn =
                ISwapModule(f.swapModule).swapExactAmountOut(f.pairedToken, flashToken, maxAmountIn, f.payBackAmount);
            floatingAmountUnused = maxAmountIn - amountIn;
        }
        // 4. repay the flash loan, i.e. approve the flash module to pull the pay back amount.
        IERC20(flashToken).forceApprove(f.flashModule, f.payBackAmount);
        // 5. emit the event
        emit ExecuteFlash(
            loopModality, flashAmount, flashPremiumAmount, f.pairedTokenAmount, f.floatingAmount, floatingAmountUnused
        );
        return true;
    }

    function flashModule() public view returns (address) {
        return LPSLib.fetch().flashModule;
    }

    function swapModule() public view returns (address) {
        return LPSLib.fetch().swapModule;
    }

    function _setFlashModule(address flashModule_, bool emitEvent) internal virtual {
        if (flashModule_ == address(0)) revert LoopingPrimitiveErrors.ZeroFlashModuleAddress();
        address previousFlashModule = LPSLib.fetch().flashModule;
        LPSLib.fetch().flashModule = flashModule_;
        if (emitEvent) emit FlashModuleSet(previousFlashModule, flashModule_);
    }

    function _setSwapModule(address swapModule_, bool emitEvent) internal virtual {
        if (swapModule_ == address(0)) revert LoopingPrimitiveErrors.ZeroSwapModuleAddress();
        address previousSwapModule = LPSLib.fetch().swapModule;
        LPSLib.fetch().swapModule = swapModule_;
        if (emitEvent) emit SwapModuleSet(previousSwapModule, swapModule_);
    }
}
