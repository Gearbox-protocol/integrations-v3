// SPDX-License-Identifier: UNLICENSED
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundation, 2026.
pragma solidity ^0.8.23;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20Mock} from "@gearbox-protocol/core-v3/contracts/test/mocks/token/ERC20Mock.sol";

import {MidasDepositGateway} from "../../../../integrations/midas/MidasDepositGateway.sol";
import {MidasLiquidator} from "../../../../integrations/midas/MidasLiquidator.sol";
import {MidasDepositor} from "../../../../integrations/midas/MidasDepositor.sol";
import {MidasDepositVaultPhantomToken} from "../../../../integrations/midas/MidasDepositVaultPhantomToken.sol";
import {IMidasDepositGateway} from "../../../../integrations/midas/interfaces/IMidasDepositGateway.sol";
import {DepositStatus} from "../../../../integrations/midas/interfaces/external/IMidasDepositVault.sol";
import {MidasMode, MidasPricingMode} from "../../../../integrations/midas/interfaces/IMidasRedemptionGateway.sol";
import {RedemptionLogger} from "../../../../integrations/common/RedemptionLogger.sol";
import {
    IRedemptionLogger,
    AP_REDEMPTION_LOGGER
} from "../../../../integrations/common/interfaces/IRedemptionLogger.sol";
import {IVersion} from "@gearbox-protocol/core-v3/contracts/interfaces/base/IVersion.sol";
import {IAddressProvider} from "@gearbox-protocol/core-v3/contracts/interfaces/base/IAddressProvider.sol";

contract MidasDataFeedMock {
    uint256 internal _rate = 1e18;

    function setRate(uint256 newRate) external {
        _rate = newRate;
    }

    function getDataInBase18() external view returns (uint256) {
        return _rate;
    }
}

contract MidasDepositVaultMockForGateway {
    struct Request {
        address recipient;
        address tokenIn;
        uint8 status;
        uint256 depositedUsdAmount;
        uint256 usdAmountWithoutFees;
        uint256 tokenOutRate;
        uint256 depositedInstantUsdAmount;
        uint256 approvedTokenOutRate;
        uint256 amountMToken;
    }

    address public immutable mToken;
    address public immutable mTokenDataFeed;
    address public accessControl;

    uint256 public currentRequestId;
    mapping(uint256 => Request) internal _requests;

    constructor(address _mToken, address _mTokenDataFeed) {
        mToken = _mToken;
        mTokenDataFeed = _mTokenDataFeed;
    }

    function depositRequest(address tokenIn, uint256 amountToken, bytes32) external returns (uint256) {
        currentRequestId++;
        _requests[currentRequestId] = Request({
            recipient: msg.sender,
            tokenIn: tokenIn,
            status: 0,
            depositedUsdAmount: amountToken,
            usdAmountWithoutFees: amountToken,
            tokenOutRate: 1e18,
            depositedInstantUsdAmount: 0,
            approvedTokenOutRate: 0,
            amountMToken: 0
        });
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountToken);
        return currentRequestId;
    }

    function depositRequest(
        address tokenIn,
        uint256 amountToken,
        bytes32,
        address recipientRequest,
        uint256 instantShare,
        uint256,
        address recipientInstant
    ) external returns (uint256, uint256) {
        uint256 instantAmount = (amountToken * instantShare) / 10_000;
        uint256 requestAmount = amountToken - instantAmount;

        if (instantAmount > 0) {
            IERC20(mToken).transfer(recipientInstant, instantAmount);
        }

        currentRequestId++;
        _requests[currentRequestId] = Request({
            recipient: recipientRequest,
            tokenIn: tokenIn,
            status: 0,
            depositedUsdAmount: requestAmount,
            usdAmountWithoutFees: requestAmount,
            tokenOutRate: 1e18,
            depositedInstantUsdAmount: instantAmount,
            approvedTokenOutRate: 0,
            amountMToken: 0
        });
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountToken);
        return (currentRequestId, instantAmount);
    }

    function setStatus(uint256 requestId, uint8 status) external {
        _requests[requestId].status = status;
    }

    function mintRequests(uint256 requestId)
        external
        view
        returns (address, address, uint8, uint256, uint256, uint256, uint256, uint256, uint256)
    {
        Request memory r = _requests[requestId];
        return (
            r.recipient,
            r.tokenIn,
            r.status,
            r.depositedUsdAmount,
            r.usdAmountWithoutFees,
            r.tokenOutRate,
            r.depositedInstantUsdAmount,
            r.approvedTokenOutRate,
            r.amountMToken
        );
    }
}

contract CreditAccountMock {
    bytes32 public constant contractType = "CREDIT_ACCOUNT";
    uint256 public constant version = 3_10;

    address public immutable creditManager;

    constructor(address _creditManager) {
        creditManager = _creditManager;
    }

    function approveToken(address token, address spender, uint256 amount) external {
        IERC20(token).approve(spender, amount);
    }
}

contract CreditManagerMock {
    mapping(address => address) internal _borrowers;

    function setBorrower(address creditAccount, address borrower) external {
        _borrowers[creditAccount] = borrower;
    }

    function creditAccountInfo(address creditAccount)
        external
        view
        returns (uint256, uint256, uint128, uint128, uint256, uint16, uint64, address borrower)
    {
        borrower = _borrowers[creditAccount];
        return (0, 0, 0, 0, 0, 0, 0, borrower);
    }
}

contract ContractsRegisterMock {
    mapping(address => bool) internal _isCreditManager;

    function setCreditManager(address creditManager, bool isCreditManager_) external {
        _isCreditManager[creditManager] = isCreditManager_;
    }

    function isCreditManager(address creditManager) external view returns (bool) {
        return _isCreditManager[creditManager];
    }
}

contract MarketConfiguratorMock {
    address public immutable contractsRegister;

    constructor(address contractsRegister_) {
        contractsRegister = contractsRegister_;
    }
}

contract RedemptionLoggerAddressProviderMock is IAddressProvider {
    address internal _redemptionLogger;

    constructor(address redemptionLogger_) {
        _redemptionLogger = redemptionLogger_;
    }

    function getAddressOrRevert(bytes32 key, uint256 version) external view returns (address) {
        if (key == AP_REDEMPTION_LOGGER && version == 3_10) return _redemptionLogger;
        revert("Address not found");
    }
}

/// @title MidasDepositGateway unit test
/// @notice U:[MID-DG]: Unit tests for MidasDepositGateway
contract MidasDepositGatewayUnitTest is Test {
    MidasDepositGateway gateway;
    MidasDepositVaultMockForGateway depositVault;
    address transferMaster;
    RedemptionLogger redemptionLogger;
    RedemptionLoggerAddressProviderMock addressProvider;
    MidasDataFeedMock dataFeed;

    address mToken;
    address tokenIn;
    address marketConfigurator;
    address creditManager;
    address creditAccount;
    address borrower;

    bytes32 constant REFERRER_ID = keccak256("GEARBOX");
    uint256 constant DEPOSIT_DURATION = 1 days;

    function setUp() public {
        mToken = address(new ERC20Mock("mTBILL", "mTBILL", 18));
        tokenIn = address(new ERC20Mock("USDC", "USDC", 18));
        borrower = makeAddr("BORROWER");

        creditManager = address(new CreditManagerMock());
        ContractsRegisterMock contractsRegister = new ContractsRegisterMock();
        marketConfigurator = address(new MarketConfiguratorMock(address(contractsRegister)));
        creditAccount = address(new CreditAccountMock(creditManager));
        CreditManagerMock(creditManager).setBorrower(creditAccount, borrower);
        contractsRegister.setCreditManager(creditManager, true);

        dataFeed = new MidasDataFeedMock();
        depositVault = new MidasDepositVaultMockForGateway(mToken, address(dataFeed));
        redemptionLogger = new RedemptionLogger(address(this));
        addressProvider = new RedemptionLoggerAddressProviderMock(address(redemptionLogger));

        gateway = new MidasDepositGateway(
            address(depositVault),
            tokenIn,
            REFERRER_ID,
            MidasMode.Permissionless,
            marketConfigurator,
            DEPOSIT_DURATION,
            true,
            MidasPricingMode.Live,
            address(0),
            address(addressProvider)
        );
        transferMaster = gateway.transferMaster();
        redemptionLogger.setGatewayAllowed(address(gateway), true);
    }

    /// @notice U:[MID-DG-1]: Constructor works as expected
    function test_U_MID_DG_01_constructor_works() public view {
        assertEq(gateway.contractType(), "GATEWAY::MIDAS_DEPOSIT", "Incorrect contract type");
        assertEq(gateway.version(), 3_10, "Incorrect version");
        assertEq(gateway.midasDepositVault(), address(depositVault), "Incorrect deposit vault");
        assertEq(gateway.mToken(), mToken, "Incorrect mToken");
        assertEq(gateway.tokenIn(), tokenIn, "Incorrect tokenIn");
        assertEq(gateway.referrerId(), REFERRER_ID, "Incorrect referrerId");
        assertTrue(transferMaster != address(0), "Transfer master not deployed");
        assertEq(IVersion(transferMaster).contractType(), "RWA_LIQUIDATOR::MIDAS", "Incorrect transfer master type");
        assertEq(IVersion(transferMaster).version(), 3_12, "Incorrect liquidator version");
        assertTrue(gateway.phantomToken() != address(0), "Phantom token not deployed");
        assertEq(
            MidasDepositVaultPhantomToken(gateway.phantomToken()).underlying(), mToken, "Phantom underlying not mToken"
        );
        assertEq(gateway.expectedDepositDuration(), DEPOSIT_DURATION, "Incorrect duration");
        assertEq(gateway.redemptionLogger(), address(redemptionLogger), "Incorrect redemption logger");
    }

    function _deployGatewayWithPricingMode(MidasPricingMode pricingMode_) internal returns (MidasDepositGateway g) {
        g = new MidasDepositGateway(
            address(depositVault),
            tokenIn,
            REFERRER_ID,
            MidasMode.Permissionless,
            marketConfigurator,
            DEPOSIT_DURATION,
            true,
            pricingMode_,
            address(0),
            address(addressProvider)
        );
        redemptionLogger.setGatewayAllowed(address(g), true);
    }

    /// @notice U:[MID-DG-1A]: Pricing mode is stored on the gateway and passed to the master depositor
    function test_U_MID_DG_01A_pricing_mode_is_propagated() public {
        MidasPricingMode[3] memory modes = [MidasPricingMode.Initial, MidasPricingMode.Live, MidasPricingMode.Average];

        for (uint256 i; i < modes.length; ++i) {
            MidasDepositGateway g = _deployGatewayWithPricingMode(modes[i]);
            MidasDepositor master = MidasDepositor(g.masterDepositor());

            assertEq(uint8(g.pricingMode()), uint8(modes[i]), "Incorrect gateway pricing mode");
            assertEq(uint8(master.pricingMode()), uint8(modes[i]), "Incorrect depositor pricing mode");
            assertEq(
                master.mTokenDataFeed(),
                modes[i] == MidasPricingMode.Initial ? address(0) : depositVault.mTokenDataFeed(),
                "Data feed should be set only for live-rate modes"
            );
        }
    }

    /// @notice U:[MID-DG-1B]: Gateway deploys its own transfer master for zero address and uses the provided one otherwise
    function test_U_MID_DG_01B_transfer_master_is_deployed_or_provided() public {
        address deployedMaster = gateway.transferMaster();
        assertTrue(deployedMaster != address(0), "Transfer master should be deployed for zero address");
        assertEq(IVersion(deployedMaster).contractType(), "RWA_LIQUIDATOR::MIDAS", "Incorrect deployed master type");

        address providedMaster = address(new MidasLiquidator());
        MidasDepositGateway g = new MidasDepositGateway(
            address(depositVault),
            tokenIn,
            REFERRER_ID,
            MidasMode.Permissionless,
            marketConfigurator,
            DEPOSIT_DURATION,
            true,
            MidasPricingMode.Live,
            providedMaster,
            address(addressProvider)
        );

        assertEq(g.transferMaster(), providedMaster, "Should use the provided transfer master");
    }

    /// @notice U:[MID-DG-2]: `requestDeposit` creates a depositor and submits the request
    function test_U_MID_DG_02_requestDeposit_works() public {
        deal(tokenIn, creditAccount, 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(gateway), type(uint256).max);

        vm.prank(creditAccount);
        gateway.requestDeposit(100e18, "");

        address[] memory pending = gateway.pendingDepositors(creditAccount);
        assertEq(pending.length, 1, "Should create one pending depositor");
        assertEq(MidasDepositor(pending[0]).requestId(), 1, "Incorrect request id");
        assertEq(MidasDepositor(pending[0]).account(), creditAccount, "Incorrect depositor account");
        assertEq(IERC20(tokenIn).balanceOf(address(depositVault)), 100e18, "Vault did not receive tokenIn");
    }

    /// @notice U:[MID-DG-3]: Hybrid deposit mints instant share to the credit account
    function test_U_MID_DG_03_requestDepositHybrid_works() public {
        deal(tokenIn, creditAccount, 100e18);
        deal(mToken, address(depositVault), 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(gateway), type(uint256).max);

        vm.prank(creditAccount);
        gateway.requestDepositHybrid(100e18, 2_500, 20e18, "");

        assertEq(IERC20(mToken).balanceOf(creditAccount), 25e18, "CA should receive instant mToken");
        assertEq(gateway.pendingDepositors(creditAccount).length, 1, "Should keep delayed depositor");
    }

    /// @notice U:[MID-DG-3A]: Hybrid deposits work in all pricing modes and mark the depositor as hybrid
    function test_U_MID_DG_03A_requestDepositHybrid_works_in_all_modes() public {
        MidasPricingMode[3] memory modes = [MidasPricingMode.Initial, MidasPricingMode.Live, MidasPricingMode.Average];

        for (uint256 i; i < modes.length; ++i) {
            MidasDepositGateway g = _deployGatewayWithPricingMode(modes[i]);
            address caller = address(new CreditAccountMock(creditManager));
            CreditManagerMock(creditManager).setBorrower(caller, borrower);

            deal(tokenIn, caller, 100e18);
            deal(mToken, address(depositVault), 100e18);
            CreditAccountMock(caller).approveToken(tokenIn, address(g), type(uint256).max);

            vm.prank(caller);
            g.requestDepositHybrid(100e18, 2_500, 20e18, "");

            assertEq(IERC20(mToken).balanceOf(caller), 25e18, "CA should receive instant mToken");
            address[] memory depositors = g.pendingDepositors(caller);
            assertEq(depositors.length, 1, "Should keep delayed depositor");
            assertTrue(MidasDepositor(depositors[0]).isHybrid(), "Depositor should be marked as hybrid");
        }
    }

    /// @notice U:[MID-DG-3B]: Plain requests do not mark the depositor as hybrid
    function test_U_MID_DG_03B_requestDeposit_does_not_mark_depositor_as_hybrid() public {
        deal(tokenIn, creditAccount, 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(gateway), type(uint256).max);

        vm.prank(creditAccount);
        gateway.requestDeposit(100e18, "");

        assertFalse(MidasDepositor(gateway.pendingDepositors(creditAccount)[0]).isHybrid(), "Should not be hybrid");
    }

    /// @notice U:[MID-DG-3C]: Hybrid pending amounts are excluded from phantom collateral in `Average` mode
    function test_U_MID_DG_03C_pendingAndClaimable_excludes_hybrid_pending_in_average_mode() public {
        MidasDepositGateway g = _deployGatewayWithPricingMode(MidasPricingMode.Average);
        address caller = address(new CreditAccountMock(creditManager));
        CreditManagerMock(creditManager).setBorrower(caller, borrower);

        deal(tokenIn, caller, 100e18);
        deal(mToken, address(depositVault), 100e18);
        CreditAccountMock(caller).approveToken(tokenIn, address(g), type(uint256).max);

        vm.prank(caller);
        g.requestDepositHybrid(100e18, 2_500, 20e18, "");

        address depositor = g.pendingDepositors(caller)[0];
        uint256 depositorPending = MidasDepositor(depositor).pendingTokenOutAmount();
        assertTrue(depositorPending > 0, "Depositor should still report its Average pending amount");

        (uint256 pending, uint256 claimable) = g.pendingAndClaimableTokenOutAmounts(caller);
        assertEq(pending, 0, "Hybrid pending should be excluded from gateway sum");
        assertEq(claimable, 0, "No claimable yet");
        assertEq(
            MidasDepositVaultPhantomToken(g.phantomToken()).balanceOf(caller),
            0,
            "Phantom balance should exclude hybrid pending"
        );

        deal(mToken, depositor, 40e18);
        (pending, claimable) = g.pendingAndClaimableTokenOutAmounts(caller);
        assertEq(pending, 0, "Hybrid pending should stay excluded");
        assertEq(claimable, 40e18, "Claimable should still be counted");
        assertEq(
            MidasDepositVaultPhantomToken(g.phantomToken()).balanceOf(caller),
            40e18,
            "Phantom balance should include claimable only"
        );
    }

    /// @notice U:[MID-DG-3D]: Non-hybrid and non-Average hybrid pending amounts are included as usual
    function test_U_MID_DG_03D_pendingAndClaimable_includes_pending_outside_average_hybrid() public {
        // Plain request in Average mode
        MidasDepositGateway averageGateway = _deployGatewayWithPricingMode(MidasPricingMode.Average);
        deal(tokenIn, creditAccount, 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(averageGateway), type(uint256).max);

        vm.prank(creditAccount);
        averageGateway.requestDeposit(100e18, "");

        address plainDepositor = averageGateway.pendingDepositors(creditAccount)[0];
        (uint256 pending,) = averageGateway.pendingAndClaimableTokenOutAmounts(creditAccount);
        assertEq(pending, MidasDepositor(plainDepositor).pendingTokenOutAmount(), "Plain Average pending should count");

        // Hybrid request in Live mode
        MidasDepositGateway liveGateway = _deployGatewayWithPricingMode(MidasPricingMode.Live);
        address caller = address(new CreditAccountMock(creditManager));
        CreditManagerMock(creditManager).setBorrower(caller, borrower);

        deal(tokenIn, caller, 100e18);
        deal(mToken, address(depositVault), 100e18);
        CreditAccountMock(caller).approveToken(tokenIn, address(liveGateway), type(uint256).max);

        vm.prank(caller);
        liveGateway.requestDepositHybrid(100e18, 2_500, 20e18, "");

        address hybridDepositor = liveGateway.pendingDepositors(caller)[0];
        (pending,) = liveGateway.pendingAndClaimableTokenOutAmounts(caller);
        assertEq(pending, MidasDepositor(hybridDepositor).pendingTokenOutAmount(), "Live hybrid pending should count");
    }

    /// @notice U:[MID-DG-4]: `withdraw` drains claimable mToken from depositors
    /// @dev Partial drain of an approved depositor keeps it pending while claimable remains
    function test_U_MID_DG_04_withdraw_works() public {
        deal(tokenIn, creditAccount, 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(gateway), type(uint256).max);

        vm.prank(creditAccount);
        gateway.requestDeposit(100e18, "");

        address depositor = gateway.pendingDepositors(creditAccount)[0];
        deal(mToken, depositor, 80e18);
        depositVault.setStatus(MidasDepositor(depositor).requestId(), uint8(DepositStatus.APPROVED));

        vm.prank(creditAccount);
        gateway.withdraw(50e18);

        assertEq(IERC20(mToken).balanceOf(creditAccount), 50e18, "CA did not receive mToken");
        assertEq(IERC20(mToken).balanceOf(depositor), 30e18, "Depositor leftover incorrect");
        assertEq(gateway.pendingDepositors(creditAccount).length, 1, "Partially drained approved depositor stays pending");
    }

    /// @notice U:[MID-DG-4A]: Fully drained approved depositors are removed from the pending set
    function test_U_MID_DG_04A_withdraw_removes_approved_depositor_when_fully_drained() public {
        deal(tokenIn, creditAccount, 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(gateway), type(uint256).max);

        vm.prank(creditAccount);
        gateway.requestDeposit(100e18, "");

        address depositor = gateway.pendingDepositors(creditAccount)[0];
        deal(mToken, depositor, 50e18);
        depositVault.setStatus(MidasDepositor(depositor).requestId(), uint8(DepositStatus.APPROVED));

        vm.prank(creditAccount);
        gateway.withdraw(50e18);

        assertEq(gateway.pendingDepositors(creditAccount).length, 0, "Approved depositor should be removed after drain");
    }

    /// @notice U:[MID-DG-4B]: Rejected depositors are evicted on `withdrawFromDepositor` once claimable is zero
    function test_U_MID_DG_04B_withdrawFromDepositor_removes_rejected_depositor() public {
        deal(tokenIn, creditAccount, 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(gateway), type(uint256).max);

        vm.prank(creditAccount);
        gateway.requestDeposit(100e18, "");

        address depositor = gateway.pendingDepositors(creditAccount)[0];
        depositVault.setStatus(MidasDepositor(depositor).requestId(), uint8(DepositStatus.REJECTED));

        vm.prank(creditAccount);
        gateway.withdrawFromDepositor(depositor, 0);

        assertEq(gateway.pendingDepositors(creditAccount).length, 0, "Rejected depositor should be removed");
    }

    /// @notice U:[MID-DG-4C]: Zero pending amount alone does not evict a still-PENDING depositor
    function test_U_MID_DG_04C_withdrawFromDepositor_keeps_pending_when_status_pending() public {
        MidasDepositGateway g = _deployGatewayWithPricingMode(MidasPricingMode.Average);
        deal(tokenIn, creditAccount, 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(g), type(uint256).max);

        vm.prank(creditAccount);
        g.requestDeposit(100e18, "");

        address depositor = g.pendingDepositors(creditAccount)[0];
        // Live rate of 0 makes Average pending amount 0 while Midas status stays PENDING
        dataFeed.setRate(0);
        assertEq(MidasDepositor(depositor).pendingTokenOutAmount(), 0, "Pending amount should be zero");
        assertEq(
            uint8(MidasDepositor(depositor).requestStatus()), uint8(DepositStatus.PENDING), "Status should stay PENDING"
        );

        vm.prank(creditAccount);
        g.withdrawFromDepositor(depositor, 0);

        assertEq(g.pendingDepositors(creditAccount).length, 1, "PENDING depositor must stay despite zero pending amount");
    }

    /// @notice U:[MID-DG-5]: `transferDepositor` works when unlocked by the gateway-deployed liquidator
    function test_U_MID_DG_05_transferDepositor_works_when_unlocked() public {
        deal(tokenIn, creditAccount, 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(gateway), type(uint256).max);

        vm.prank(creditAccount);
        gateway.requestDeposit(100e18, "");

        address depositor = gateway.pendingDepositors(creditAccount)[0];
        address newAccount = address(new CreditAccountMock(creditManager));
        CreditManagerMock(creditManager).setBorrower(newAccount, borrower);

        // Unlock transfers the same way the liquidator does during liquidation.
        vm.store(
            transferMaster, bytes32(uint256(0)), bytes32(uint256(uint8(1)) | (uint256(uint160(creditAccount)) << 8))
        );

        vm.prank(creditAccount);
        gateway.transferDepositor(depositor, newAccount);

        assertEq(gateway.pendingDepositors(creditAccount).length, 0, "Source should lose pending depositor");
        assertEq(MidasDepositor(depositor).account(), newAccount, "Depositor account not updated");
        assertEq(gateway.depositors(newAccount).length, 1, "Target should own depositor");
    }

    function _requestAndUnlock(MidasDepositGateway g, bool hybrid) internal returns (address depositor) {
        deal(tokenIn, creditAccount, 100e18);
        deal(mToken, address(depositVault), 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(g), type(uint256).max);

        vm.prank(creditAccount);
        if (hybrid) {
            g.requestDepositHybrid(100e18, 2_500, 20e18, "");
        } else {
            g.requestDeposit(100e18, "");
        }

        depositor = g.pendingDepositors(creditAccount)[0];

        // Slot 0 packs the reentrancy status with `MidasLiquidator.transferableRedeemerOwner`
        vm.store(
            g.transferMaster(), bytes32(uint256(0)), bytes32(uint256(uint8(1)) | (uint256(uint160(creditAccount)) << 8))
        );
    }

    function _newAccount() internal returns (address newAccount) {
        newAccount = address(new CreditAccountMock(creditManager));
        CreditManagerMock(creditManager).setBorrower(newAccount, borrower);
    }

    /// @notice U:[MID-DG-5A]: Hybrid depositors cannot be transferred in `Average` mode
    function test_U_MID_DG_05A_transferDepositor_reverts_for_hybrid_in_average_mode() public {
        MidasDepositGateway g = _deployGatewayWithPricingMode(MidasPricingMode.Average);
        address depositor = _requestAndUnlock(g, true);
        address newAccount = _newAccount();

        vm.prank(creditAccount);
        vm.expectRevert(IMidasDepositGateway.DepositorTransferNotAllowedException.selector);
        g.transferDepositor(depositor, newAccount);

        assertEq(g.pendingDepositors(creditAccount).length, 1, "Depositor should stay with the account");
    }

    /// @notice U:[MID-DG-5B]: Non-hybrid depositors can be transferred in `Average` mode
    function test_U_MID_DG_05B_transferDepositor_works_for_plain_in_average_mode() public {
        MidasDepositGateway g = _deployGatewayWithPricingMode(MidasPricingMode.Average);
        address depositor = _requestAndUnlock(g, false);
        address newAccount = _newAccount();

        vm.prank(creditAccount);
        g.transferDepositor(depositor, newAccount);

        assertEq(MidasDepositor(depositor).account(), newAccount, "Depositor account not updated");
    }

    /// @notice U:[MID-DG-5C]: Hybrid depositors can be transferred in `Initial` and `Live` modes
    function test_U_MID_DG_05C_transferDepositor_works_for_hybrid_in_non_average_modes() public {
        MidasPricingMode[2] memory modes = [MidasPricingMode.Initial, MidasPricingMode.Live];

        for (uint256 i; i < modes.length; ++i) {
            MidasDepositGateway g = _deployGatewayWithPricingMode(modes[i]);
            address depositor = _requestAndUnlock(g, true);
            address newAccount = _newAccount();

            vm.prank(creditAccount);
            g.transferDepositor(depositor, newAccount);

            assertEq(MidasDepositor(depositor).account(), newAccount, "Depositor account not updated");
        }
    }

    /// @notice U:[MID-DG-5D]: Rejected depositors cannot be transferred
    function test_U_MID_DG_05D_transferDepositor_reverts_for_rejected() public {
        deal(tokenIn, creditAccount, 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(gateway), type(uint256).max);

        vm.prank(creditAccount);
        gateway.requestDeposit(100e18, "");

        address depositor = gateway.pendingDepositors(creditAccount)[0];
        depositVault.setStatus(MidasDepositor(depositor).requestId(), uint8(DepositStatus.REJECTED));

        address newAccount = _newAccount();
        vm.store(
            transferMaster, bytes32(uint256(0)), bytes32(uint256(uint8(1)) | (uint256(uint160(creditAccount)) << 8))
        );

        vm.prank(creditAccount);
        vm.expectRevert(IMidasDepositGateway.DepositorTransferNotAllowedException.selector);
        gateway.transferDepositor(depositor, newAccount);

        assertEq(gateway.pendingDepositors(creditAccount).length, 1, "Depositor should stay with the account");
    }

    /// @notice U:[MID-DG-6]: Non-eligible callers cannot request deposits
    function test_U_MID_DG_06_requestDeposit_reverts_for_non_eligible_account() public {
        address notCA = makeAddr("NOT_CA");
        deal(tokenIn, notCA, 100e18);

        vm.prank(notCA);
        vm.expectRevert();
        gateway.requestDeposit(100e18, "");
    }

    /// @notice U:[MID-DG-7]: `requestDeposit` logs via the shared redemption logger
    function test_U_MID_DG_07_requestDeposit_logs_when_logger_configured() public {
        bytes memory extraData = abi.encode(uint256(42));
        deal(tokenIn, creditAccount, 100e18);
        CreditAccountMock(creditAccount).approveToken(tokenIn, address(gateway), type(uint256).max);

        vm.prank(creditAccount);
        gateway.requestDeposit(100e18, extraData);

        address depositor = gateway.pendingDepositors(creditAccount)[0];
        IRedemptionLogger.RedemptionLog memory log = redemptionLogger.redemptionLogs(depositor);
        assertEq(log.creditAccount, creditAccount, "Incorrect logged credit account");
        assertEq(log.redeemer, depositor, "Incorrect logged depositor");
        assertEq(log.extraData, extraData, "Incorrect logged extraData");
    }
}
