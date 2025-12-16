// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin-contracts/interfaces/IERC20.sol";
import {ConcreteStandardVaultImplBaseSetup} from "../../common/ConcreteStandardVaultImplBaseSetup.t.sol";
import {IAllocateModule} from "../../../src/interface/IAllocateModule.sol";
import {MultisigStrategy} from "../../../src/periphery/strategies/MultisigStrategy.sol";
import {BaseStrategy} from "../../../src/periphery/strategies/BaseStrategy.sol";
import {BaseLoopingStrategy} from "../../../src/periphery/strategies/BaseLoopingStrategy.sol";
import {IBaseStrategy} from "../../../src/periphery/interface/IBaseStrategy.sol";
import {IConcreteStandardVaultImpl} from "../../../src/interface/IConcreteStandardVaultImpl.sol";
import {IStrategyTemplate, StrategyType} from "../../../src/interface/IStrategyTemplate.sol";
import {PeripheryRolesLib} from "../../../src/periphery/lib/PeripheryRolesLib.sol";
import {PositionAccountingLib} from "../../../src/periphery/lib/PositionAccountingLib.sol";
import {AddStrategyWithDeallocationOrder} from "../../common/AddStrategyWithDeallocationOrder.sol";
import {WAD, RAY} from "../../../src/periphery/lib/Constants.sol";
import {IBaseLoopingStrategy, ErrorInfoAndBound} from "../../../src/periphery/interface/IBaseLoopingStrategy.sol";
import {LenderPosition, LeverageData, ILoopingPrimitive} from "../../../src/periphery/interface/ILoopingPrimitive.sol";
import {LeverageOperation, LoopModality, LoopModalityLib} from "../../../src/periphery/lib/Looping/LoopModalityLib.sol";
import {LoopingPrimitiveLib} from "../../../src/periphery/lib/Looping/LoopingPrimitiveLib.sol";
import {FlashLoanParams} from "../../../src/periphery/interface/ILoopingPrimitive.sol";
import {console2 as console} from "forge-std/console2.sol";
import {ERC1967Proxy} from "@openzeppelin-contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IAccessControl} from "@openzeppelin-contracts/access/IAccessControl.sol";

import {MockLoopingStrategy} from "../mock/MockLoopingStrategy.sol";
import {MockLenderModule} from "../mock/MockLenderModule.sol";

import {MockFlashModule} from "../mock/MockFlashModule.sol";
import {MockSwapper} from "../mock/MockSwapper.sol";
import {ERC20Mock} from "../mock/ERC20Mock.sol";
import {ILenderModule} from "../../../src/periphery/interface/ILenderModule.sol";

import {Math} from "@openzeppelin-contracts/utils/math/Math.sol";

contract BaseLoopingStrategyTest is ConcreteStandardVaultImplBaseSetup, AddStrategyWithDeallocationOrder {
    using LoopModalityLib for LoopModality;
    using Math for uint256;

    address public user1;
    address public admin;
    address public operator;

    uint256 public priceOfCollateralInBorrowInRay;
    uint64 public maxLtvInWad;
    uint64 public flashPremiumInWad;

    ERC20Mock public borrowToken;
    MockSwapper public swapModule;
    MockFlashModule public flashModule;
    MockLenderModule public lenderModule;
    IBaseLoopingStrategy public loopingStrategy;

    uint256 public constant INITIAL_DEPOSIT = 1000e18;
    uint256 public constant STRATEGY_ALLOCATION = 500e18;

    uint64 defaultTargetLtvInWad = uint64(7 * WAD / 10);
    uint64 defaultLtvAdditiveDeviationInWad = uint64(WAD / 50);
    uint64 defaultMaxSlippageInWad = uint64(WAD / 100);
    uint64 defaultSwapperSlippageInWad = uint64(WAD / 200);
    uint256 defaultFlashCollateralEpsilon = 1e13; // it's like a small fraction of a token unit.

    address defaultSlippageSurplusReceiver;

    function setUp() public override {
        ConcreteStandardVaultImplBaseSetup.setUp();

        user1 = makeAddr("user1");
        admin = makeAddr("admin");
        operator = makeAddr("operator");
        defaultSlippageSurplusReceiver = makeAddr("slippageSurplusReceiver");

        // deploy lender
        priceOfCollateralInBorrowInRay = RAY;
        maxLtvInWad = uint64(WAD * 8 / 10);
        borrowToken = new ERC20Mock("BorrowAsset", "BA");
        flashPremiumInWad = uint64(WAD / 200);
        lenderModule =
            new MockLenderModule(address(asset), address(borrowToken), priceOfCollateralInBorrowInRay, maxLtvInWad);
        flashModule = new MockFlashModule(admin, flashPremiumInWad);
        swapModule = new MockSwapper(admin);
        // Deploy MultisigStrategy
        loopingStrategy = deployAndInitializeLoopingStrategy();

        vm.label(address(loopingStrategy), "LoopingStrategy");
        vm.label(user1, "user1");
        vm.label(admin, "admin");
        vm.label(operator, "operator");
        vm.label(address(flashModule), "FlashModule");
        vm.label(address(swapModule), "SwapModule");
        vm.label(address(lenderModule), "LenderModule");

        // Add strategy to vault
        addStrategyWithDeallocationOrder(
            address(loopingStrategy), address(concreteStandardVault), allocator, strategyOperator
        );

        // Give users some tokens
        asset.mint(user1, INITIAL_DEPOSIT * 2);

        // Grant operator role to operator for accounting tests
        vm.prank(admin);
        IAccessControl(address(loopingStrategy)).grantRole(PeripheryRolesLib.OPERATOR_ROLE, operator);
    }

    function testAllocateFundsToNonLoopingEnabledStrategy() public {
        // Setup: User deposits to vault
        _depositAsUser(user1, INITIAL_DEPOSIT);

        // Allocate funds to strategy through vault
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
    }

    function testAdjustLeverageWithDefaultValues() public {
        // liquidityCap set to type(uint256).max
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        // Setup: User deposits to vault
        _depositAsUser(user1, INITIAL_DEPOSIT);

        // Allocate funds to strategy through vault
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);

        // Enable looping (this doesn't trigger a flash loan yet)
        vm.prank(admin);
        loopingStrategy.enableLooping(
            address(flashModule),
            address(swapModule),
            defaultTargetLtvInWad,
            defaultFlashCollateralEpsilon,
            defaultLtvAdditiveDeviationInWad,
            defaultMaxSlippageInWad,
            false
        );

        // Construct expected loopModality for adjustLeverage
        // For adjustLeverage with isAllocation=true and allocOrDeallocAmount=0:
        // - allocateFloating = true
        // - adjustFlashToAvailableLiquidity = false (from enableLooping call)
        // - After _updateLoopModality: loopSupply = true, plainOperation = false (since targetLtv >= currentLtv)
        LoopModality expectedLoopModality = LoopModalityLib.init(true).setLoopSupply(true).setPlainOperation(false);
        (
            LeverageData memory leverageData,
            uint256 cost,
            LeverageOperation operation,
            ErrorInfoAndBound memory ltvUpperBoundReached,
            ErrorInfoAndBound memory deallocationHigherThanEquity,
            ErrorInfoAndBound memory insufficientFlashLiquidity
        ) = loopingStrategy.previewOperation(0, true, defaultTargetLtvInWad, defaultMaxSlippageInWad);

        // expect operation == LeverageOperation.LoopSupplyAndAllocate
        assertEq(
            uint8(operation), uint8(LeverageOperation.LoopSupplyAndAllocate), "Operation is not LoopSupplyAndAllocate"
        );

        vm.startPrank(operator);
        // vm.expectEmit(true, true, true, true, address(loopingStrategy));
        uint256 floatingAmountUnused;
        {
            MockSwapper.Rate memory rate = swapModule.getRate(address(borrowToken), address(asset));
            uint256 collateralAmountOut = leverageData.pairedTokenAmount.mulDiv(rate.numerator, rate.denominator);
            uint256 paybackAmount = leverageData.flashAmount.mulDiv(WAD + leverageData.flashPremiumQuoteInWad, WAD);
            floatingAmountUnused = collateralAmountOut.mulDiv(WAD - rate.slippageInWad, WAD) - paybackAmount;
        }
        emit ILoopingPrimitive.ExecuteFlash(
            expectedLoopModality,
            leverageData.flashAmount,
            leverageData.flashAmount.mulDiv(leverageData.flashPremiumQuoteInWad, WAD),
            leverageData.pairedTokenAmount,
            leverageData.floatingAmount,
            floatingAmountUnused
        );
        // Wind up position (this triggers the flash loan)
        loopingStrategy.adjustLeverage(defaultMaxSlippageInWad, defaultTargetLtvInWad, false);
        vm.stopPrank();

        // should be very close approximate target ltv
        assertApproxEqAbs(
            uint256(loopingStrategy.getCurrentLtvInWad()),
            uint256(defaultTargetLtvInWad),
            1e6,
            "Lender reported LTV is not close to target LTV"
        );
    }

    function testAdjustLeverageWithSlightlyDifferentTargetLtv() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );
        // get current ltv
        uint64 currentLtv = loopingStrategy.getCurrentLtvInWad();
        // get current target ltv
        uint64 currentTargetLtv = loopingStrategy.getTargetLtvInWad();
        // get current deviation ltv
        uint64 currentDeviationLtv = loopingStrategy.getLtvAdditiveDeviationInWad();
        // adjust to target ltv - deviation
        uint64 newTargetLtv = currentTargetLtv - currentDeviationLtv + 1;
        // adjust leverage
        vm.prank(operator);
        loopingStrategy.adjustLeverage(defaultMaxSlippageInWad, newTargetLtv, false);
        // get new ltv
        uint64 newLtv = loopingStrategy.getCurrentLtvInWad();
        // assert that they are very close to each other
        assertApproxEqAbs(newLtv, newTargetLtv, 1e6, "New LTV is not the correct one");

        // now set target ltv to current target ltv + deviation - 1
        uint64 newTargetLtv2 = currentTargetLtv + currentDeviationLtv;
        // adjust leverage
        vm.prank(operator);
        loopingStrategy.adjustLeverage(defaultMaxSlippageInWad, newTargetLtv2, false);
        // get new ltv
        uint64 newLtv2 = loopingStrategy.getCurrentLtvInWad();
        // assert that they are very close to each other
        assertApproxEqAbs(newLtv2, newTargetLtv2, 1e6, "New LTV is not the correct one");
    }

    function testAdjustLeverageAboveMaxLtvExpectRevert() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );
        // get max ltv
        uint64 maxLtvInWad = ILenderModule(loopingStrategy.lenderModule()).getMaxLtvInWad();
        // set target ltv to max ltv + deviation
        uint64 newTargetLtv = maxLtvInWad + 1;
        // adjust leverage
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(
                IBaseLoopingStrategy.TargetLtvPlusDeviationAboveMaxLtv.selector,
                newTargetLtv,
                defaultLtvAdditiveDeviationInWad,
                maxLtvInWad
            )
        );
        loopingStrategy.adjustLeverage(defaultMaxSlippageInWad, newTargetLtv, false);
    }

    function testAdjustLeverageToZero() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );

        uint64 currentTargetLtv = loopingStrategy.getTargetLtvInWad();
        uint64 currentDeviationLtv = loopingStrategy.getLtvAdditiveDeviationInWad();
        uint64 newTargetLtv = 0;
        // adjust leverage
        // total allocated before adjustment
        uint256 totalAllocatedBefore = IStrategyTemplate(address(loopingStrategy)).totalAllocatedValue();
        console.log("Total allocated before adjustment", totalAllocatedBefore);
        vm.prank(operator);
        loopingStrategy.adjustLeverage(defaultMaxSlippageInWad, newTargetLtv, true);
        // get new ltv
        uint64 newLtv = loopingStrategy.getCurrentLtvInWad();

        // asssert that new ltv is zero
        assertEq(newLtv, 0, "New LTV is not zero");

        // new totalAllocated at the strategy
        uint256 newTotalAllocated = IStrategyTemplate(address(loopingStrategy)).totalAllocatedValue();
        console.log("New total allocated after adjustment", newTotalAllocated);
        console.log("Total allocated difference", int256(newTotalAllocated) - int256(totalAllocatedBefore));
        // console log out the default premium and the max slippage
        console.log("Default premium", flashModule.flashPremiumInWad());
        console.log("Max slippage", defaultMaxSlippageInWad);
        // assert that they are very close to each other
    }

    function testAdjustPermissionlessly() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );
        // first let the price drop by 20%
        uint256 newCollateralPrice = RAY * (100 - 20) / 100;
        _setCollateralPriceOnLenderAndSwapper(newCollateralPrice, defaultSwapperSlippageInWad);

        // get current ltv
        uint64 currentLtv = loopingStrategy.getCurrentLtvInWad();
        // check that the ltv is out of bounds
        // assert(currentLtv < defaultTargetLtvInWad - defaultLtvAdditiveDeviationInWad);
        assert(currentLtv > defaultTargetLtvInWad + defaultLtvAdditiveDeviationInWad);
        // adjust leverage back up
        vm.prank(user1);
        loopingStrategy.adjustLeverage();
        // assert that the ltv is the correct one
        assertApproxEqAbs(
            loopingStrategy.getCurrentLtvInWad(), defaultTargetLtvInWad, 1e6, "New LTV is not the correct one"
        );

        // whooops, price goes up by 20%
        newCollateralPrice = RAY * (100 + 20) / 100;
        _setCollateralPriceOnLenderAndSwapper(newCollateralPrice, defaultSwapperSlippageInWad);

        currentLtv = loopingStrategy.getCurrentLtvInWad();
        assert(currentLtv < defaultTargetLtvInWad - defaultLtvAdditiveDeviationInWad);
        // get current ltv
        currentLtv = loopingStrategy.getCurrentLtvInWad();
        console.log("Max allowed ltv", defaultTargetLtvInWad + defaultLtvAdditiveDeviationInWad);
        // check that the ltv is out of bounds
        // assert(currentLtv < defaultTargetLtvInWad - defaultLtvAdditiveDeviationInWad);
    }

    function testMaxWithdrawalWithDonation() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), INITIAL_DEPOSIT);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );

        // get total assets reported (before donation)
        uint256 totalAssetsReportedBefore = IStrategyTemplate(address(loopingStrategy)).totalAllocatedValue();
        console.log("Total assets reported before donation", totalAssetsReportedBefore);
        vm.prank(user1);
        IERC20(address(asset)).transfer(address(loopingStrategy), INITIAL_DEPOSIT);
        assertEq(IERC20(address(asset)).balanceOf(address(loopingStrategy)), INITIAL_DEPOSIT);

        // get total assets reported ()
        uint256 totalAssetsReportedAfter = IStrategyTemplate(address(loopingStrategy)).totalAllocatedValue();
        console.log(
            "Total assets reported difference", int256(totalAssetsReportedAfter) - int256(totalAssetsReportedBefore)
        );
        // get vault balance of user
        // get max withdrawal amount
        uint256 maxWithdrawalAmount = IStrategyTemplate(address(loopingStrategy)).maxWithdraw();
        // user withdraws all the funds
        // get vault balance of user
        _redeemAsUser(user1, INITIAL_DEPOSIT);
        assertApproxEqAbs(loopingStrategy.getCurrentLtvInWad(), 0, 1e6, "New LTV is not the correct one");
    }

    function testDellocateAndRepayLoop() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );
        // check that deallocation amount and LTV are correct.
        // either decrease ltv or increase and request a lot.
        // get current balance
        uint256 currentBalance = asset.balanceOf(address(loopingStrategy));
        uint64 newTargetLtv = defaultTargetLtvInWad * 3 / 4;
        uint256 deallocationAmount = STRATEGY_ALLOCATION / 2;
        (
            LeverageData memory leverageData,
            uint256 cost,
            LeverageOperation operation,
            ErrorInfoAndBound memory ltvUpperBoundReached,
            ErrorInfoAndBound memory deallocationHigherThanEquity,
            ErrorInfoAndBound memory insufficientFlashLiquidity
        ) = loopingStrategy.previewOperation(deallocationAmount, false, newTargetLtv, defaultMaxSlippageInWad);
        // check the view function for lender data and error info
        _deallocateFromStrategy(address(loopingStrategy), deallocationAmount);
        // vm.prank(operator);

        // loopingStrategy.adjustLeverage(defaultMaxSlippageInWad, newTargetLtv, true);
    }

    function testDeallocateAndRepayWithLoopSupply() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );
        // check that the ltv is the correct one
        uint64 currentLtv = loopingStrategy.getCurrentLtvInWad();
        // print current ltv
        console.log("Current LTV before collateral price goes up", currentLtv);
        // change collateralPrice by some amount so that the ltv goes down by some amount, so i guess collateral
        // price goes up by 20%
        uint256 newCollateralPrice = RAY * (100 + 20) / 100;
        _setCollateralPriceOnLenderAndSwapper(newCollateralPrice, defaultSwapperSlippageInWad);

        FlashLoanParams memory params = FlashLoanParams({
            collateralAmount: lenderModule.getCollateralAmount(address(loopingStrategy)),
            debtAmount: lenderModule.getDebtAmount(address(loopingStrategy)),
            floatingAmount: 0,
            collateralPriceInRay: newCollateralPrice,
            targetLtvInWad: defaultTargetLtvInWad,
            maxSlippageInWad: defaultMaxSlippageInWad
        });
        uint256 deallocationAmount = LoopingPrimitiveLib.deallocationBound(params);
        console.log("Deallocation amount", deallocationAmount);

        // get current ltv
        currentLtv = loopingStrategy.getCurrentLtvInWad();
        console.log("Current LTV after collateral price goes up", currentLtv);

        // deallocate half of the deallocation amount
        _deallocateFromStrategy(address(loopingStrategy), deallocationAmount / 2);

        // // deallocate and repay
        // _deallocateFromStrategy(address(loopingStrategy), deallocationAmount);
        // // check that the ltv is the correct one
        currentLtv = loopingStrategy.getCurrentLtvInWad();
        console.log("Current LTV after deallocating the entire deallocation amount", currentLtv);
        assertApproxEqAbs(
            uint256(currentLtv), uint256(defaultTargetLtvInWad), 1e6, "Current LTV is not the correct one"
        );
    }

    function testDeallocateOnlyFloatingAmount() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );
        // check that the ltv is the correct one
        uint256 collateralFloatingAmount = IERC20(address(asset)).balanceOf(address(loopingStrategy));
        _deallocateFromStrategy(address(loopingStrategy), collateralFloatingAmount);
        // check that the ltv is the correct one
        uint64 currentLtv = loopingStrategy.getCurrentLtvInWad();
        assertApproxEqAbs(
            uint256(currentLtv), uint256(defaultTargetLtvInWad), 1e6, "Current LTV is not the correct one"
        );
    }

    function testDeallocationAndRepayByWithdrawFromLender() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );
        // check that the ltv is the correct one

        uint256 newCollateralPrice = RAY * (100 + 20) / 100;
        // get collateral floating amount of strategy
        uint256 currentFloatingAmount = IERC20(address(asset)).balanceOf(address(loopingStrategy));
        //  _deallocateFromStrategy(address(loopingStrategy), collateralFloatingAmount);
        currentFloatingAmount = IERC20(address(asset)).balanceOf(address(loopingStrategy));
        _setCollateralPriceOnLenderAndSwapper(newCollateralPrice, defaultSwapperSlippageInWad);
        FlashLoanParams memory params = FlashLoanParams({
            collateralAmount: lenderModule.getCollateralAmount(address(loopingStrategy)),
            debtAmount: lenderModule.getDebtAmount(address(loopingStrategy)),
            floatingAmount: 0, // this number is not important for the computation of the deallocation bound.
            collateralPriceInRay: newCollateralPrice,
            targetLtvInWad: defaultTargetLtvInWad,
            maxSlippageInWad: defaultMaxSlippageInWad
        });

        uint256 deallocationAmount = LoopingPrimitiveLib.deallocationBound(params);

        _deallocateFromStrategy(address(loopingStrategy), deallocationAmount + currentFloatingAmount);
    }

    function testAllocationAndLoopRepayBelowAllocationLowerBound() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );

        // increase the ltv by lowering the price of the collateral
        uint256 newCollateralPrice = RAY * (100 - 20) / 100;
        _setCollateralPriceOnLenderAndSwapper(newCollateralPrice, defaultSwapperSlippageInWad);
        uint256 currentFloatingAmount = IERC20(address(asset)).balanceOf(address(loopingStrategy));

        FlashLoanParams memory params = FlashLoanParams({
            collateralAmount: lenderModule.getCollateralAmount(address(loopingStrategy)),
            debtAmount: lenderModule.getDebtAmount(address(loopingStrategy)),
            floatingAmount: 0,
            collateralPriceInRay: newCollateralPrice,
            targetLtvInWad: defaultTargetLtvInWad,
            maxSlippageInWad: defaultMaxSlippageInWad
        });
        (uint64 premiumInWad, bool dependsOnLiquidity) = flashModule.flashPremiumMaxInWad(address(asset));
        uint256 allocationBound = LoopingPrimitiveLib.allocationLowerBound(params, premiumInWad);
        uint256 allocationAmount = allocationBound / 2;
        _allocateToStrategy(address(loopingStrategy), allocationAmount - currentFloatingAmount);
        //
        uint64 currentLtv = loopingStrategy.getCurrentLtvInWad();
        assertApproxEqAbs(
            uint256(currentLtv), uint256(defaultTargetLtvInWad), 1e6, "Current LTV is not the correct one"
        );
    }

    function testAllocationAndLoopRepayAboveAllocationLowerBound() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );

        // increase the ltv by lowering the price of the collateral
        uint256 newCollateralPrice = RAY * (100 - 20) / 100;
        _setCollateralPriceOnLenderAndSwapper(newCollateralPrice, defaultSwapperSlippageInWad);
        uint256 currentFloatingAmount = IERC20(address(asset)).balanceOf(address(loopingStrategy));

        FlashLoanParams memory params = FlashLoanParams({
            collateralAmount: lenderModule.getCollateralAmount(address(loopingStrategy)),
            debtAmount: lenderModule.getDebtAmount(address(loopingStrategy)),
            floatingAmount: 0,
            collateralPriceInRay: newCollateralPrice,
            targetLtvInWad: defaultTargetLtvInWad,
            maxSlippageInWad: defaultMaxSlippageInWad
        });
        (uint64 premiumInWad,) = flashModule.flashPremiumMaxInWad(address(asset));
        uint256 allocationLowerBound = LoopingPrimitiveLib.allocationLowerBound(params, premiumInWad);
        uint256 allocationUpperBound = LoopingPrimitiveLib.allocationUpperBound(params);
        uint256 allocationAmount = (allocationUpperBound + allocationLowerBound) / 2;

        _allocateToStrategy(address(loopingStrategy), allocationAmount - currentFloatingAmount);

        uint64 currentLtv = loopingStrategy.getCurrentLtvInWad();
        assertApproxEqAbs(
            uint256(currentLtv), uint256(defaultTargetLtvInWad), 1e6, "Current LTV is not the correct one"
        );
    }

    function testAllocateAndSupplyDirectlyToTheLender() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );

        // increase the ltv by lowering the price of the collateral
        uint256 newCollateralPrice = RAY * (100 - 20) / 100;
        _setCollateralPriceOnLenderAndSwapper(newCollateralPrice, defaultSwapperSlippageInWad);
        uint256 currentFloatingAmount = IERC20(address(asset)).balanceOf(address(loopingStrategy));

        FlashLoanParams memory params = FlashLoanParams({
            collateralAmount: lenderModule.getCollateralAmount(address(loopingStrategy)),
            debtAmount: lenderModule.getDebtAmount(address(loopingStrategy)),
            floatingAmount: 0,
            collateralPriceInRay: newCollateralPrice,
            targetLtvInWad: defaultTargetLtvInWad,
            maxSlippageInWad: defaultMaxSlippageInWad
        });
        uint256 allocationUpperBound = LoopingPrimitiveLib.allocationUpperBound(params);
        _allocateToStrategy(address(loopingStrategy), allocationUpperBound - currentFloatingAmount);
    }

    function testDeallocationOfEntirePosition() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );
        // set targetLTv to zero
        vm.prank(admin);
        IBaseLoopingStrategy(address(loopingStrategy)).setTargetLtvAndDeviation(0, 1);
        // view value of the position (totalAllocatedValue)
        uint256 totalAllocatedValue = IStrategyTemplate(address(loopingStrategy)).totalAllocatedValue();
        console.log("Total allocated value", totalAllocatedValue);
        // deallocate the entire position
        // encode deallocation call

        _deallocateFromStrategy(address(loopingStrategy), totalAllocatedValue);
        // view value of the position (totalAllocatedValue)
        totalAllocatedValue = IStrategyTemplate(address(loopingStrategy)).totalAllocatedValue();
        console.log("Total allocated value after deallocation", totalAllocatedValue);
        assertEq(totalAllocatedValue, 0, "Total allocated value should be 0");
    }

    function _checkAssetBalanceAtStrategyIsZero(address strategy) internal {
        assertEq(IERC20(address(asset)).balanceOf(address(strategy)), 0, "Asset balance at the strategy should be 0");
    }

    function testDeallocationOfEntirePositionViaEncodedMaxWithdraw() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );
        // assert that asset balance at the strategy is zero
        _checkAssetBalanceAtStrategyIsZero(address(loopingStrategy));
        // encode deallocation call
        _deallocateFromStrategy(address(loopingStrategy), type(uint256).max);
        // assert that asset balance at the strategy is zero
        _checkAssetBalanceAtStrategyIsZero(address(loopingStrategy));

        uint256 totalAllocatedValue = IStrategyTemplate(address(loopingStrategy)).totalAllocatedValue();
        console.log("Total allocated value after deallocation", totalAllocatedValue);
        assertEq(totalAllocatedValue, 0, "Total allocated value should be 0");
    }

    function testWithdrawEntirePosition() public {
        _setLiquidityCapsToMax();
        _setCollateralPriceOnLenderAndSwapper(RAY, defaultSwapperSlippageInWad);
        _depositAsUser(user1, INITIAL_DEPOSIT);
        _allocateToStrategy(address(loopingStrategy), STRATEGY_ALLOCATION);
        _enableLoopingAndWindUpPosition(
            defaultTargetLtvInWad, defaultLtvAdditiveDeviationInWad, defaultMaxSlippageInWad
        );
        // user withdraws the entire position
        // get user shares
        uint256 userShares = concreteStandardVault.balanceOf(user1);
        _redeemAsUser(user1, userShares);
        // assert that positin
        uint256 totalAllocatedValue = IStrategyTemplate(address(loopingStrategy)).totalAllocatedValue();
        console.log("Total allocated value after deallocation", totalAllocatedValue);
        assertEq(totalAllocatedValue, 0, "Total allocated value should be 0");
        // and also check at the lender the current ltv and the collateral and the debt
        uint256 currentLtv = lenderModule.getCurrentLtvInWad();
        console.log("Current LTV at the lender", currentLtv);
        assertEq(currentLtv, 0, "Current LTV at the lender should be 0");
        uint256 collateral = lenderModule.getCollateralAmount(address(loopingStrategy));
        console.log("Collateral at the lender", collateral);
        assertEq(collateral, 0, "Collateral at the lender should be 0");
        uint256 debt = lenderModule.getDebtAmount(address(loopingStrategy));
        console.log("Debt at the lender", debt);
        assertEq(debt, 0, "Debt at the lender should be 0");
    }

    // Auxiliary functions

    function _redeemAsUser(address user, uint256 amount) internal {
        // withdraw from the vault
        vm.startPrank(user1);
        concreteStandardVault.redeem(amount, user1, user1);
        vm.stopPrank();
    }

    function deployAndInitializeLoopingStrategy() internal returns (MockLoopingStrategy) {
        MockLoopingStrategy impl = new MockLoopingStrategy();

        bytes memory initData = abi.encodeWithSelector(
            MockLoopingStrategy.initialize.selector,
            admin,
            address(concreteStandardVault),
            address(lenderModule),
            address(flashModule),
            address(swapModule)
        );

        ERC1967Proxy proxy = new ERC1967Proxy(address(impl), initData);
        return MockLoopingStrategy(address(proxy));
    }

    // Helper functions

    function _setLiquidityCapsToMax() internal {
        vm.startPrank(admin);
        flashModule.setLiquidityCap(address(borrowToken), type(uint256).max);
        flashModule.setLiquidityCap(address(asset), type(uint256).max);
        vm.stopPrank();
    }

    function _enableLoopingAndWindUpPosition(
        uint64 targetLtvInWad,
        uint64 ltvAdditiveDeviationInWad,
        uint64 maxSlippageInWad
    ) internal {
        vm.prank(admin);
        loopingStrategy.enableLooping(
            address(flashModule),
            address(swapModule),
            targetLtvInWad,
            defaultFlashCollateralEpsilon,
            ltvAdditiveDeviationInWad,
            maxSlippageInWad,
            false
        );
        vm.prank(operator);
        loopingStrategy.adjustLeverage(defaultMaxSlippageInWad, defaultTargetLtvInWad, false);
    }

    function _depositAsUser(address user, uint256 amount) internal {
        vm.startPrank(user);
        asset.approve(address(concreteStandardVault), amount);
        concreteStandardVault.deposit(amount, user);
        vm.stopPrank();
    }

    function _setCollateralPriceOnLenderAndSwapper(uint256 collateralPriceInBorrowInRay, uint256 slippageInWad)
        internal
    {
        priceOfCollateralInBorrowInRay = collateralPriceInBorrowInRay;

        vm.startPrank(admin);
        lenderModule.setPriceOfCollateralInBorrowInRay(collateralPriceInBorrowInRay);
        swapModule.setRate(address(asset), address(borrowToken), collateralPriceInBorrowInRay, RAY);
        swapModule.setRate(address(borrowToken), address(asset), RAY, collateralPriceInBorrowInRay);
        swapModule.setSlippage(address(asset), address(borrowToken), slippageInWad);
        swapModule.setSlippage(address(borrowToken), address(asset), slippageInWad);
        vm.stopPrank();
    }

    function _allocateToStrategy(address strategyAddress, uint256 amount) internal {
        IAllocateModule.AllocateParams[] memory params = new IAllocateModule.AllocateParams[](1);
        params[0] =
            IAllocateModule.AllocateParams({strategy: strategyAddress, isDeposit: true, extraData: abi.encode(amount)});

        bytes memory allocateData = abi.encode(params);

        vm.prank(allocator);
        concreteStandardVault.allocate(allocateData);
    }

    function _deallocateFromStrategy(address strategyAddress, uint256 amount) internal {
        IAllocateModule.AllocateParams[] memory params = new IAllocateModule.AllocateParams[](1);
        params[0] = IAllocateModule.AllocateParams({
            strategy: strategyAddress, isDeposit: false, extraData: abi.encode(amount)
        });

        bytes memory allocateData = abi.encode(params);

        vm.prank(allocator);
        concreteStandardVault.allocate(allocateData);
    }
}
