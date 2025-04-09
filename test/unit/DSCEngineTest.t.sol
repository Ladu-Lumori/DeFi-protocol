// SPDX-License-Identifier: MIT
pragma solidity ^0.8.18;

import {Test, console} from "forge-std/Test.sol";
import {DSCEngine} from "src/DSCEngine.sol";
import {DeployDSC} from "script/DeployDSC.s.sol";
import {DecentralizedStableCoin} from "src/DecentralizedStableCoin.sol";
import {HelperConfig} from "script/HelperConfig.s.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";
import {MockV3Aggregator} from "test/mocks/MockV3Aggregator.sol";

contract DSCEngineTest is Test {
    DecentralizedStableCoin dsc;
    DeployDSC deployer;
    DSCEngine dsce;
    HelperConfig config;
    address ethUsdPriceFeed;
    address btcUsdPriceFeed;
    address weth;

    address public USER = makeAddr("user");
    uint256 public constant AMOUNT_COLLATERAL = 10 ether;
    uint256 public constant STARTING_ERC20_BALANCE = 10 ether;
    uint256 public constant DSC_TO_MINT = 5000e18; // 5000 dsc assuming (1dsc = 1$)
    uint256 public constant MIN_HEALTH_FACTOR = 1e18;
    uint256 public constant LIQUIDATION_THRESHOLD = 50;

    // Liquidation
    address public liquidator = makeAddr("liquidator");
    uint256 public collateralToCover = 20 ether;

    function setUp() public {
        deployer = new DeployDSC();
        (dsc, dsce, config) = deployer.run();
        (ethUsdPriceFeed, btcUsdPriceFeed, weth,,) = config.activeNetworkConfig();
        ERC20Mock(weth).mint(USER, STARTING_ERC20_BALANCE);
    }

    // Constructor tests
    address[] public tokenAddresses;
    address[] public priceFeedAddresses;

    function testRevertsIfTokenLengthDoesntMatchPriceFeeds() public {
        tokenAddresses.push(weth);
        priceFeedAddresses.push(ethUsdPriceFeed);
        priceFeedAddresses.push(btcUsdPriceFeed);

        vm.expectRevert(DSCEngine.DSCEngine__TokenAddressesAndPriceFeedAddressesMustBeTheSameLength.selector);
        new DSCEngine(tokenAddresses, priceFeedAddresses, address(dsc));
    }

    // Price tests
    function testGetUsdValue() public view {
        uint256 ethAmount = 15e18;
        uint256 expectedEthAmount = 30000e18;
        uint256 actualUsdValue = dsce.getUsdValue(weth, ethAmount);

        assertEq(expectedEthAmount, actualUsdValue);
    }

    function testGetTokenAmountFromUsd() public view {
        uint256 usdAmount = 100 ether;
        uint256 expectedWeth = 0.05 ether;
        uint256 actualWeth = dsce.getTokenAmountFromUsd(weth, usdAmount);

        assertEq(expectedWeth, actualWeth);
    }

    // depositCollateral tests

    modifier depositCollateral() {
        vm.startPrank(USER);
        ERC20Mock(weth).approve(address(dsce), AMOUNT_COLLATERAL);
        dsce.depositCollateral(weth, AMOUNT_COLLATERAL);
        vm.stopPrank();
        _;
    }

    function testRevertsIfCollateralZero() public {
        vm.startPrank(USER);
        ERC20Mock(weth).approve(address(dsce), AMOUNT_COLLATERAL);

        vm.expectRevert(DSCEngine.DSCEngine__MoreThanZeroRequired.selector);
        dsce.depositCollateral(weth, 0);
        vm.stopPrank();
    }

    function testRevertsWithUnapprovedCollateral() public {
        ERC20Mock ranTok = new ERC20Mock();
        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__NotAllowed.selector);
        dsce.depositCollateral(address(ranTok), AMOUNT_COLLATERAL);
        vm.stopPrank();
    }

    function testCanDepositCollateralAndGetAccountInformation() public depositCollateral {
        (uint256 totalDscMinted, uint256 collateralValueInUsd) = dsce.getAccountInformation(USER);
        uint256 expectedTotalDscMinted = 0;
        uint256 expectedDepositAmount = dsce.getTokenAmountFromUsd(weth, collateralValueInUsd);
        assertEq(totalDscMinted, expectedTotalDscMinted);
        assertEq(AMOUNT_COLLATERAL, expectedDepositAmount);
    }

    function testDepositCollateralAndMintDsc() public {
        uint256 dscToMint = 5000e18; // 5000 DSC
        vm.startPrank(USER);
        ERC20Mock(weth).approve(address(dsce), AMOUNT_COLLATERAL);
        dsce.depositCollateralAndMintDsc(weth, AMOUNT_COLLATERAL, dscToMint);
        vm.stopPrank();

        (uint256 totalDscMinted, uint256 collateralValueInUsd) = dsce.getAccountInformation(USER);
        assertEq(totalDscMinted, dscToMint);
        assertEq(collateralValueInUsd, dsce.getUsdValue(weth, AMOUNT_COLLATERAL));
    }

    // Health Factor tests

    modifier mintDsc() {
        vm.startPrank(USER);
        dsce.mintDsc(DSC_TO_MINT);
        vm.stopPrank();
        _;
    }

    function testHealthFactorNoMintedDsc() public view {
        uint256 healthFactor = dsce.getHealthFactor(USER);
        assertEq(healthFactor, type(uint256).max);
    }

    function testHealthFactorWithSufficientCollateral() public depositCollateral mintDsc {
        uint256 healthFactor = dsce.getHealthFactor(USER);
        // Expected health factor calculation:
        // collateralValueInUsd = 10 ETH * $2000/ETH = $20,000
        // collateralAdjustedForThreshold = $20,000 * 50 / 100 = $10,000
        // healthFactor = ($10,000 * 1e18) / 5000e18 = 2e18
        uint256 expectedHealthFactor = 2e18;

        assertEq(healthFactor, expectedHealthFactor);
    }

    function testHealthFactorWithInsufficientCollateral() public depositCollateral {
        uint256 dscToMint = 50000e18;
        uint256 healthFactor = 200000000000000000;
        bytes memory expectedError =
            abi.encodeWithSelector(DSCEngine.DSCEngine__BreaksHealthFactor.selector, healthFactor);

        vm.startPrank(USER);
        vm.expectRevert(expectedError);
        dsce.mintDsc(dscToMint);
        vm.stopPrank();
    }

    // Redemption tests
    function testRedeemCollateralForDsc() public depositCollateral mintDsc {
        uint256 collateralToRedeem = 5e18; // 5 ETH
        uint256 dscToBurn = 2500e18; // 2500 DSC

        vm.startPrank(USER);
        DecentralizedStableCoin(address(dsce.getI_dsc())).approve(address(dsce), dscToBurn);
        dsce.redeemCollateralForDsc(weth, collateralToRedeem, dscToBurn);
        vm.stopPrank();

        (uint256 totalDscMinted, uint256 collateralValueInUsd) = dsce.getAccountInformation(USER);
        assertEq(totalDscMinted, (DSC_TO_MINT - dscToBurn));
        assertEq(collateralValueInUsd, dsce.getUsdValue(weth, (AMOUNT_COLLATERAL - collateralToRedeem)));
    }

    function testRevertsIfRedeemCollateralForDscWithZeroAmount() public depositCollateral mintDsc {
        vm.startPrank(USER);
        vm.expectRevert(DSCEngine.DSCEngine__MoreThanZeroRequired.selector);
        dsce.redeemCollateralForDsc(weth, 0, 0);
        vm.stopPrank();
    }

    function testRevertsIfRedeemCollateralForDscBreaksHealthFactor() public depositCollateral {
        uint256 dscToMint = 5000e18; // 50000 DSC
        uint256 collateralToRedeem = 9e18; // 5 ETH
        uint256 dscToBurn = 1000e18;

        vm.startPrank(USER);
        dsce.mintDsc(dscToMint);
        DecentralizedStableCoin(address(dsce.getI_dsc())).approve(address(dsce), dscToBurn);
        vm.expectRevert(abi.encodeWithSelector(DSCEngine.DSCEngine__BreaksHealthFactor.selector, 0.25e18));
        dsce.redeemCollateralForDsc(weth, collateralToRedeem, dscToBurn);
        vm.stopPrank();
    }

    // Liquidation Tests
    // function testLiquidate() public depositCollateral {
    //     uint256 dscToMint = 5000e18; // 5000 DSC
    //     uint256 debtToCover = 2500e18; // 2500 DSC

    //     vm.startPrank(USER);
    //     dsce.mintDsc(dscToMint);
    //     vm.stopPrank();

    //     // Simulate a price drop to break the health factor
    //     // Update the price feed to reduce the value of ETH
    //     MockV3Aggregator ethUsdPriceFeedMock = MockV3Aggregator(ethUsdPriceFeed);
    //     ethUsdPriceFeedMock.updateAnswer(500e8); // Update ETH price to $1000

    //     // Verify that the health factor is broken
    //     uint256 healthFactor = dsce.getHealthFactor(USER);
    //     assertLt(healthFactor, 1e18); // Ensure health factor is below the threshold

    //     address liquidator = makeAddr("liquidator");
    //     ERC20Mock(weth).mint(liquidator, (STARTING_ERC20_BALANCE ^ 4));

    //     // vm.prank(address(dsce));
    //     // DecentralizedStableCoin(address(dsce.getI_dsc())).mint(liquidator, debtToCover);

    //     vm.startPrank(liquidator);
    //     dsce.mintDsc(debtToCover);
    //     DecentralizedStableCoin(address(dsce.getI_dsc())).approve(address(dsce), debtToCover);
    //     ERC20Mock(weth).approve(address(dsce), (STARTING_ERC20_BALANCE * 1000e8));
    //     dsce.liquidate(weth, USER, debtToCover);
    //     vm.stopPrank();

    //     (uint256 totalDscMinted,) = dsce.getAccountInformation(USER);
    //     assertEq(totalDscMinted, (dscToMint - debtToCover));
    // }

    function testRevertsIfLiquidateWithHealthyUser() public depositCollateral mintDsc {
        // address liquidator = makeAddr("liquidator");
        // uint256 debtToCover = 2500e18; // 2500 DSC

        vm.startPrank(liquidator);
        vm.expectRevert(DSCEngine.DSCEngine__HealthFactorOk.selector);
        dsce.liquidate(weth, USER, collateralToCover);
        vm.stopPrank();
    }

    // function testRevertsIfLiquidateDoesNotImproveHealthFactor() public depositCollateral {
    //     uint256 dscToMint = 50000e18; // 50000 DSC
    //     uint256 debtToCover = 1000e18; // 1000 DSC

    //     vm.startPrank(USER);
    //     dsce.mintDsc(dscToMint);
    //     vm.stopPrank();

    //     address liquidator = makeAddr("liquidator");
    //     ERC20Mock(weth).mint(liquidator, STARTING_ERC20_BALANCE);

    //     vm.startPrank(liquidator);
    //     ERC20Mock(weth).approve(address(dsce), STARTING_ERC20_BALANCE);
    //     vm.expectRevert(DSCEngine.DSCEngine__HealthFactorNotImproved.selector);
    //     dsce.liquidate(weth, USER, debtToCover);
    //     vm.stopPrank();
    // }

    // Account Info tests
    function testGetAccountInformation() public depositCollateral mintDsc {
        (uint256 totalDscMinted, uint256 collateralValueInUsd) = dsce.getAccountInformation(USER);
        assertEq(totalDscMinted, DSC_TO_MINT);
        assertEq(collateralValueInUsd, dsce.getUsdValue(weth, AMOUNT_COLLATERAL));
    }

    function testGetAccountCollateralValue() public {
        uint256 collateralAmount = 1e18;
        uint256 expectedCollateralValue = 6e21; // 6000$

        vm.startPrank(USER);
        ERC20Mock(weth).approve(address(dsce), collateralAmount);
        dsce.depositCollateral(weth, collateralAmount);
        ERC20Mock(weth).approve(address(dsce), collateralAmount);
        dsce.depositCollateral(weth, collateralAmount);
        ERC20Mock(weth).approve(address(dsce), collateralAmount);
        dsce.depositCollateral(weth, collateralAmount);
        vm.stopPrank();

        uint256 userCollateralValue = dsce.getAccountCollateralValue(USER);
        assertEq(userCollateralValue, expectedCollateralValue);
    }
}
