// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin-contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";

interface ISwapModule {
    function swapExactAmountIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut)
        external
        returns (uint256 amountOut);
    function swapExactAmountOut(address tokenIn, address tokenOut, uint256 maxAmountIn, uint256 amountOut)
        external
        returns (uint256 amountIn);
}

// Uniswap v3 periphery
interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96; // 0 = no limit
    }

    struct ExactOutputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountOut;
        uint256 amountInMaximum;
        uint160 sqrtPriceLimitX96; // 0 = no limit
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
    function exactOutputSingle(ExactOutputSingleParams calldata params) external payable returns (uint256 amountIn);
}

// Uniswap v3 Quoter v2 (for off-chain/on-chain quotes)
interface IQuoterV2 {
    struct QuoteExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        uint256 amountIn;
        uint160 sqrtPriceLimitX96;
    }

    struct QuoteExactOutputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        uint256 amount;
        uint160 sqrtPriceLimitX96;
    }

    function quoteExactInputSingle(QuoteExactInputSingleParams calldata params)
        external
        returns (uint256 amountOut, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);

    function quoteExactOutputSingle(QuoteExactOutputSingleParams calldata params)
        external
        returns (uint256 amountIn, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);
}

contract UniV3SimpleSwapper is ISwapModule {
    using SafeERC20 for IERC20;

    error AmountInCannotBeZero();
    error AmountOutCannotBeZero();
    error SlippageTooHigh();
    error TransferFailed();

    ISwapRouter public immutable router;
    IQuoterV2 public immutable quoter;

    // Try these fee tiers; units are hundredths of a bip (1e-6)
    uint24[] private FEES = [uint24(100), uint24(500), uint24(3000), uint24(10000)];

    constructor(address _router, address _quoter) {
        router = ISwapRouter(_router);
        quoter = IQuoterV2(_quoter);
    }

    // --- ISwapModule ---

    /// @notice Swap a fixed input amount; enforce minAmountOut as slippage guard.
    function swapExactAmountIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut)
        external
        returns (uint256 amountOut)
    {
        if (amountIn == 0) revert AmountInCannotBeZero();
        // Pull tokens from caller
        _pullTokens(tokenIn, msg.sender, amountIn);

        // Choose best fee by quoting
        (uint24 bestFee, uint256 bestOut) = _bestFeeForExactIn(tokenIn, tokenOut, amountIn);

        if (bestOut < minAmountOut) revert SlippageTooHigh();

        _approveIfNeeded(tokenIn, address(router), amountIn);

        amountOut = router.exactInputSingle(
            ISwapRouter.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: bestFee,
                recipient: msg.sender,
                deadline: block.timestamp, // adjust if you prefer longer
                amountIn: amountIn,
                amountOutMinimum: minAmountOut,
                sqrtPriceLimitX96: 0
            })
        );
    }

    /// @notice Receive an exact output; enforce maxAmountIn as slippage guard. Refunds unused input.
    function swapExactAmountOut(address tokenIn, address tokenOut, uint256 maxAmountIn, uint256 amountOut)
        external
        returns (uint256 amountIn)
    {
        if (amountOut == 0) revert AmountOutCannotBeZero();

        // Choose cheapest fee (needs amountOut to quote)
        (uint24 bestFee, uint256 neededIn) = _bestFeeForExactOut(tokenIn, tokenOut, amountOut);
        // require(neededIn <= maxAmountIn, "slippage");
        if (neededIn > maxAmountIn) revert SlippageTooHigh();

        // Pull only the max; router will take <= max. We refund leftovers after swap.
        _pullTokens(tokenIn, msg.sender, maxAmountIn);
        _approveIfNeeded(tokenIn, address(router), maxAmountIn);

        amountIn = router.exactOutputSingle(
            ISwapRouter.ExactOutputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: bestFee,
                recipient: msg.sender,
                deadline: block.timestamp,
                amountOut: amountOut,
                amountInMaximum: maxAmountIn,
                sqrtPriceLimitX96: 0
            })
        );

        // Refund any unused input back to caller
        if (amountIn < maxAmountIn) {
            IERC20(tokenIn).transfer(msg.sender, maxAmountIn - amountIn);
        }
    }

    // --- Fee selection helpers ---

    function _bestFeeForExactIn(address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (uint24 bestFee, uint256 bestOut)
    {
        uint256 best = 0;
        uint24 fee = 0;
        for (uint256 i = 0; i < FEES.length; i++) {
            (uint256 out,,,) = quoter.quoteExactInputSingle(
                IQuoterV2.QuoteExactInputSingleParams({
                    tokenIn: tokenIn, tokenOut: tokenOut, fee: FEES[i], amountIn: amountIn, sqrtPriceLimitX96: 0
                })
            );
            if (out > best) {
                best = out;
                fee = FEES[i];
            }
        }
        bestFee = fee;
        bestOut = best;
    }

    function _bestFeeForExactOut(address tokenIn, address tokenOut, uint256 amountOut)
        internal
        returns (uint24 bestFee, uint256 cheapestIn)
    {
        uint256 best = type(uint256).max;
        uint24 fee = 0;
        for (uint256 i = 0; i < FEES.length; i++) {
            (uint256 inNeeded,,,) = quoter.quoteExactOutputSingle(
                IQuoterV2.QuoteExactOutputSingleParams({
                    tokenIn: tokenIn, tokenOut: tokenOut, fee: FEES[i], amount: amountOut, sqrtPriceLimitX96: 0
                })
            );
            if (inNeeded < best) {
                best = inNeeded;
                fee = FEES[i];
            }
        }
        bestFee = fee;
        cheapestIn = best;
    }

    // --- token utils ---

    function _pullTokens(address token, address from, uint256 amount) internal {
        if (!IERC20(token).transferFrom(from, address(this), amount)) revert TransferFailed();
    }

    function _approveIfNeeded(address token, address spender, uint256 amount) internal {
        uint256 allowance = IERC20(token).allowance(address(this), spender);
        if (allowance < amount) {
            IERC20(token).forceApprove(spender, amount);
        }
    }
}
