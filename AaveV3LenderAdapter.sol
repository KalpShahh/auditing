// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.27;

import {ILenderModule} from "../interface/ILenderModule.sol";
import {WAD, RAY, BASIS_POINTS_MAX} from "../lib/Constants.sol";
import {TokenPair} from "../interface/ILoopingPrimitive.sol";

import {IPoolAddressesProvider} from "@aave/core-v3/contracts/interfaces/IPoolAddressesProvider.sol";
import {IPool} from "@aave/core-v3/contracts/interfaces/IPool.sol";
import {IPriceOracleGetter} from "@aave/core-v3/contracts/interfaces/IPriceOracleGetter.sol";
import {IPoolDataProvider} from "@aave/core-v3/contracts/interfaces/IPoolDataProvider.sol";
import {DataTypes} from "@aave/core-v3/contracts/protocol/libraries/types/DataTypes.sol";

import {IERC20} from "@openzeppelin-contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin-contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin-contracts/utils/math/SafeCast.sol";
import {Initializable} from "@openzeppelin-upgradeable/proxy/utils/Initializable.sol";
import {OwnableUpgradeable} from "@openzeppelin-upgradeable/access/OwnableUpgradeable.sol";

import {AaveV3LenderAdapterStorageLib as AV3LADSL} from "./AaveV3LenderAdapterStorageLib.sol";
import {SimpleLenderOpTraits} from "../traits/LenderTraits.sol";

contract AaveV3LenderAdapter is ILenderModule, Initializable, SimpleLenderOpTraits, OwnableUpgradeable {
    using SafeERC20 for IERC20;
    using Math for uint256;
    using SafeCast for uint256;

    event StrategySet(address indexed strategy);
    error ZeroAddress();
    error UnsupportedInterestRateMode();
    error InvalidPool();
    error InvalidPriceOracle();
    error InvalidCollateralPrice();
    error InvalidDebtPrice();
    error Unauthorized();
    error ZeroStrategyAddress();

    uint256 internal constant STABLE_RATE_MODE = 1;
    uint256 internal constant VARIABLE_RATE_MODE = 2;

    address public immutable override collateralToken;
    address public immutable override borrowToken;
    IPoolDataProvider public immutable dataProvider;
    IPoolAddressesProvider public immutable addressesProvider;
    IPool public immutable pool;
    IPriceOracleGetter public immutable priceOracle;

    constructor(address collateralToken_, address borrowToken_, address dataProvider_) {
        _disableInitializers();

        if (collateralToken_ == address(0) || borrowToken_ == address(0) || dataProvider_ == address(0)) {
            revert ZeroAddress();
        }

        collateralToken = collateralToken_;
        borrowToken = borrowToken_;
        dataProvider = IPoolDataProvider(dataProvider_);

        addressesProvider = dataProvider.ADDRESSES_PROVIDER();
        address poolAddr = addressesProvider.getPool();
        if (poolAddr == address(0)) revert InvalidPool();
        pool = IPool(poolAddr);

        address oracleAddr = addressesProvider.getPriceOracle();
        if (oracleAddr == address(0)) revert InvalidPriceOracle();
        priceOracle = IPriceOracleGetter(oracleAddr);
    }

    function __AaveV3LenderAdapter_init(address admin_, uint256 interestRateMode_) internal virtual {
        if (interestRateMode_ != STABLE_RATE_MODE && interestRateMode_ != VARIABLE_RATE_MODE) {
            revert UnsupportedInterestRateMode();
        }
        if (admin_ == address(0)) revert ZeroAddress();
        __Ownable_init(admin_);
        AV3LADSL.fetch().interestRateMode = interestRateMode_;
    }

    function setStrategy(address strategy_) external onlyOwner {
        if (strategy_ == address(0)) revert ZeroAddress();
        AV3LADSL.fetch().strategy = strategy_;
        emit StrategySet(strategy_);
    }

    // Modifiers
    modifier onlyStrategy() {
        address strategy = AV3LADSL.fetch().strategy;
        if (strategy == address(0)) revert ZeroStrategyAddress();
        require(msg.sender == strategy, Unauthorized());
        _;
    }

    modifier onlyStrategyOrOwner() {
        address strategy = AV3LADSL.fetch().strategy;
        if (strategy == address(0)) revert ZeroStrategyAddress();
        require(msg.sender == strategy || msg.sender == owner(), Unauthorized());
        _;
    }

    // -----------------------------------------------------------------------
    // Supply
    // -----------------------------------------------------------------------

    function supply(uint256 amount) external override onlyStrategyOrOwner {
        if (amount == 0) return;
        // pull amount
        IERC20(collateralToken).safeTransferFrom(msg.sender, address(this), amount);
        // supply amount
        _supply(amount);
    }

    // This function assumes that the amount is already in the contract.
    function _supply(uint256 amount) internal override {
        IERC20(collateralToken).forceApprove(address(pool), amount);
        pool.supply(collateralToken, amount, address(this), 0);
    }

    //-----------------------------------------------------------------------
    // Withdraw
    //-----------------------------------------------------------------------

    function withdraw(uint256 amount) external override onlyStrategy {
        if (amount == 0) return;
        _withdraw(amount);
        IERC20(collateralToken).safeTransfer(msg.sender, amount);
    }

    function _withdraw(uint256 amount) internal override {
        uint256 withdrawn = pool.withdraw(collateralToken, amount, address(this));
    }

    //-----------------------------------------------------------------------
    // Borrow
    //-----------------------------------------------------------------------

    function borrow(uint256 amount) external override onlyStrategy {
        if (amount == 0) return;
        _borrow(amount);
        IERC20(borrowToken).safeTransfer(msg.sender, amount);
    }

    function _borrow(uint256 amount) internal override {
        pool.borrow(borrowToken, amount, AV3LADSL.fetch().interestRateMode, 0, address(this));
    }

    //-----------------------------------------------------------------------
    // Repay
    //-----------------------------------------------------------------------

    function repay(uint256 amount) external override onlyStrategyOrOwner {
        if (amount == 0) return;
        IERC20(borrowToken).safeTransferFrom(msg.sender, address(this), amount);
        _repay(amount);
    }

    function _repay(uint256 amount) internal override {
        IERC20(borrowToken).forceApprove(address(pool), amount);
        pool.repay(borrowToken, amount, AV3LADSL.fetch().interestRateMode, address(this));
    }

    // -----------------------------------------------------------------------
    // View helpers
    // -----------------------------------------------------------------------

    function getCollateralAmount() public view override returns (uint256) {
        DataTypes.ReserveData memory reserve = pool.getReserveData(collateralToken);
        return IERC20(reserve.aTokenAddress).balanceOf(address(this));
    }

    function getDebtAmount() public view override returns (uint256) {
        DataTypes.ReserveData memory reserve = pool.getReserveData(borrowToken);
        address debtTokenAddress = AV3LADSL.fetch().interestRateMode == STABLE_RATE_MODE
            ? reserve.stableDebtTokenAddress
            : reserve.variableDebtTokenAddress;
        return IERC20(debtTokenAddress).balanceOf(address(this));
    }

    function getCurrentBorrowRateInWad() external view override returns (uint64) {
        DataTypes.ReserveData memory reserve = pool.getReserveData(borrowToken);
        uint256 borrowRateInRay = AV3LADSL.fetch().interestRateMode == STABLE_RATE_MODE
            ? reserve.currentStableBorrowRate
            : reserve.currentVariableBorrowRate;
        return _rayToWad(borrowRateInRay);
    }

    function getCurrentLiquidityRateInWad() external view override returns (uint64) {
        DataTypes.ReserveData memory reserve = pool.getReserveData(collateralToken);
        return _rayToWad(reserve.currentLiquidityRate);
    }

    function getCurrentEstimatedRewards() external view override returns (uint64 rateInWad, uint256 amount) {
        return (0, 0);
    }

    function collateralPriceInBorrowTokensInRay() public view override returns (uint256) {
        uint256 collateralPrice = priceOracle.getAssetPrice(collateralToken);
        uint256 debtPrice = priceOracle.getAssetPrice(borrowToken);
        if (collateralPrice == 0) revert InvalidCollateralPrice();
        if (debtPrice == 0) revert InvalidDebtPrice();

        return Math.mulDiv(collateralPrice, RAY, debtPrice);
    }

    function getCurrentLtvInWad() public view override returns (uint64) {
        (uint256 totalCollateralBase, uint256 totalDebtBase,,,,) = pool.getUserAccountData(address(this));
        if (totalCollateralBase == 0) return 0;
        return Math.mulDiv(totalDebtBase, WAD, totalCollateralBase).toUint64();
    }

    function getMaxLtvInWad() public view override returns (uint64) {
        (, uint256 ltv,,,,,,,,) = dataProvider.getReserveConfigurationData(collateralToken);
        if (ltv == 0) return 0;
        return Math.mulDiv(ltv, WAD, BASIS_POINTS_MAX).toUint64();
    }

    function getAvailablePoolLiquidity() public view override returns (uint256) {
        DataTypes.ReserveData memory reserve = pool.getReserveData(collateralToken);
        if (reserve.aTokenAddress == address(0)) return 0;
        return IERC20(collateralToken).balanceOf(reserve.aTokenAddress);
    }

    // -----------------------------------------------------------------------
    // Token And Position related functions
    // -----------------------------------------------------------------------

    function getTokenPair() external view override returns (TokenPair memory) {
        return TokenPair({collateralToken: collateralToken, borrowToken: borrowToken});
    }

    function getPosition() external view override returns (uint256 collateralAmount, uint256 debtAmount) {
        return (getCollateralAmount(), getDebtAmount());
    }

    function getFullPosition()
        external
        view
        override
        returns (uint256 collateralAmount, uint256 debtAmount, uint64 currentLtvInWad, uint256 collateralPriceInRay)
    {
        return (getCollateralAmount(), getDebtAmount(), getCurrentLtvInWad(), collateralPriceInBorrowTokensInRay());
    }

    // -----------------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------------

    function _rayToWad(uint256 rateInRay) internal pure returns (uint64) {
        if (rateInRay == 0) return 0;
        return Math.mulDiv(rateInRay, WAD, RAY).toUint64();
    }
}

