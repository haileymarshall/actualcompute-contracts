// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ActualCompute} from "../src/ActualCompute.sol";

contract USD is ERC20 {
    constructor() ERC20("Test Dollar", "USD") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

/// Refuses ETH, to check that a failed ETH payout reverts instead of losing money.
contract NoEth {
    function join(ActualCompute ac, uint256 id) external {
        ac.join(id, "");
    }

    function withdraw(ActualCompute ac, uint256 id) external {
        ac.withdraw(id);
    }
}

contract ActualComputeTest is Test {
    ActualCompute ac;
    USD usd;
    address owner = makeAddr("owner");
    address creator = makeAddr("creator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address user = makeAddr("user");
    uint256 vaultPk = 0xA11CE;
    address vault;
    bytes32 constant CODE = keccak256("vault-image-v1");
    address constant ETH = address(0);

    function setUp() public {
        vault = vm.addr(vaultPk);
        ac = new ActualCompute(owner);
        usd = new USD();
        vm.startPrank(owner);
        ac.setAllowedToken(address(usd), true);
        ac.setAllowedToken(ETH, true);
        ac.approveVault(vault, CODE);
        vm.stopPrank();
        for (uint256 i; i < 5; ++i) {
            address a = [creator, alice, bob, carol, user][i];
            usd.mint(a, 1_000_000e6);
            vm.deal(a, 100 ether);
            vm.prank(a);
            usd.approve(address(ac), type(uint256).max);
        }
    }

    // ---------------------------------------------------------------- helpers

    function _params(address token, uint256 price, ActualCompute.JoinPolicy policy)
        internal
        view
        returns (ActualCompute.CreateParams memory)
    {
        return ActualCompute.CreateParams({
            name: "Rare Disease Expert",
            domain: "clinical",
            description: "Inheritance patterns and genes",
            baseModel: "Qwen/Qwen2.5-1.5B-Instruct",
            payToken: token,
            vault: vault,
            queryPrice: price,
            joinPolicy: policy
        });
    }

    function _create() internal returns (uint256) {
        return _createWith(address(usd), 10_000, ActualCompute.JoinPolicy.Open);
    }

    function _createWith(address token, uint256 price, ActualCompute.JoinPolicy policy) internal returns (uint256 id) {
        vm.prank(creator);
        id = ac.createModel(_params(token, price, policy));
    }

    function _join(uint256 id, address a) internal {
        vm.prank(a);
        ac.join(id, "I run a clinic");
    }

    function _status(uint256 id, address a) internal view returns (ActualCompute.MemberStatus) {
        return ac.getContributor(id, a).status;
    }

    function _payload(uint256 id, uint32 round, address[] memory who, uint64[] memory imp)
        internal
        pure
        returns (ActualCompute.RoundPayload memory p)
    {
        p.modelId = id;
        p.round = round;
        p.adapterHash = keccak256(abi.encode(id, round));
        p.baseEvalMilli = 1891;
        p.evalMilli = 1647;
        p.results = new ActualCompute.Result[](who.length);
        for (uint256 i; i < who.length; ++i) p.results[i] = ActualCompute.Result(who[i], imp[i]);
    }

    function _sign(ActualCompute.RoundPayload memory p, uint256 pk) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, ac.hashRound(p));
        return abi.encodePacked(r, s, v);
    }

    function _round(uint256 id, uint32 round, address[] memory who, uint64[] memory imp) internal {
        ActualCompute.RoundPayload memory p = _payload(id, round, who, imp);
        ac.submitRound(p, _sign(p, vaultPk));
    }

    function _one(address a) internal pure returns (address[] memory w) {
        w = new address[](1);
        w[0] = a;
    }

    function _two(address a, address b) internal pure returns (address[] memory w) {
        w = new address[](2);
        w[0] = a;
        w[1] = b;
    }

    function _imp1(uint64 a) internal pure returns (uint64[] memory i) {
        i = new uint64[](1);
        i[0] = a;
    }

    function _imp(uint64 a, uint64 b) internal pure returns (uint64[] memory i) {
        i = new uint64[](2);
        i[0] = a;
        i[1] = b;
    }

    function _ask(uint256 id, uint256 amount) internal {
        bytes32 q = sha256("what gene?"); // a precompile call: compute it before the prank
        vm.prank(user);
        ac.payForQuery(id, amount, q, "site");
    }

    function _askEth(uint256 id, uint256 amount) internal {
        bytes32 q = sha256("what gene?");
        vm.prank(user);
        ac.payForQuery{value: amount}(id, amount, q, "agent");
    }

    // ---------------------------------------------------------------- create

    function test_create() public {
        uint256 id = _create();
        ActualCompute.Model memory m = ac.getModel(id);
        assertEq(m.creator, creator);
        assertEq(m.payToken, address(usd));
        assertEq(m.vault, vault);
        assertEq(m.vaultCodeHash, CODE);
        assertEq(m.queryPrice, 10_000);
        assertEq(uint8(m.joinPolicy), uint8(ActualCompute.JoinPolicy.Open));
        assertEq(ac.modelCount(), 1);
    }

    function test_create_rejects_unapproved_vault_and_token() public {
        ActualCompute.CreateParams memory p = _params(address(usd), 1, ActualCompute.JoinPolicy.Open);
        p.vault = makeAddr("rogue");
        vm.expectRevert(ActualCompute.VaultNotApproved.selector);
        ac.createModel(p);
        p = _params(makeAddr("token"), 1, ActualCompute.JoinPolicy.Open);
        vm.expectRevert(ActualCompute.TokenNotAllowed.selector);
        ac.createModel(p);
        vm.prank(owner);
        ac.setAllowedToken(ETH, false);
        p = _params(ETH, 1, ActualCompute.JoinPolicy.Open);
        vm.expectRevert(ActualCompute.TokenNotAllowed.selector);
        ac.createModel(p);
        p = _params(address(usd), 1, ActualCompute.JoinPolicy.Open);
        p.name = "";
        vm.expectRevert(ActualCompute.BadField.selector);
        ac.createModel(p);
    }

    // ---------------------------------------------------------------- joining

    function test_open_model_accepts_at_once() public {
        uint256 id = _create();
        _join(id, alice);
        assertEq(uint8(_status(id, alice)), uint8(ActualCompute.MemberStatus.Member));
        assertEq(ac.getContributors(id).length, 1);
        assertEq(ac.getModel(id).members, 1);
        vm.prank(alice);
        vm.expectRevert(ActualCompute.AlreadyApplied.selector);
        ac.join(id, "again");
    }

    function test_approval_model_vault_and_creator_decide() public {
        uint256 id = _createWith(address(usd), 10_000, ActualCompute.JoinPolicy.Approval);
        _join(id, alice);
        _join(id, bob);
        _join(id, carol);
        assertEq(uint8(_status(id, alice)), uint8(ActualCompute.MemberStatus.Applied));
        assertEq(ac.getApplicants(id).length, 3);
        assertEq(ac.getContributors(id).length, 0);

        // strangers can't decide
        vm.prank(user);
        vm.expectRevert(ActualCompute.NotAllowed.selector);
        ac.decide(id, alice, true);

        // the vault (relaying the IMD panel) accepts alice and rejects bob
        vm.prank(vault);
        ac.decide(id, alice, true);
        vm.prank(vault);
        ac.decide(id, bob, false);
        assertEq(uint8(_status(id, alice)), uint8(ActualCompute.MemberStatus.Member));
        assertEq(uint8(_status(id, bob)), uint8(ActualCompute.MemberStatus.Rejected));

        // the vault can't change its mind on a decided application; the creator can override a rejection
        vm.prank(vault);
        vm.expectRevert(ActualCompute.NotPending.selector);
        ac.decide(id, bob, true);
        vm.prank(creator);
        ac.decide(id, bob, true);
        assertEq(uint8(_status(id, bob)), uint8(ActualCompute.MemberStatus.Member));

        // the creator can't reject an accepted member
        vm.prank(creator);
        vm.expectRevert(ActualCompute.NotPending.selector);
        ac.decide(id, alice, false);

        // the creator decides pending ones too
        vm.prank(creator);
        ac.decide(id, carol, false);
        assertEq(ac.getContributors(id).length, 2);
    }

    function test_creator_joins_own_model_at_once() public {
        uint256 id = _createWith(address(usd), 10_000, ActualCompute.JoinPolicy.Approval);
        _join(id, creator);
        assertEq(uint8(_status(id, creator)), uint8(ActualCompute.MemberStatus.Member));
    }

    function test_only_members_score() public {
        uint256 id = _createWith(address(usd), 10_000, ActualCompute.JoinPolicy.Approval);
        _join(id, alice); // applied, not accepted
        ActualCompute.RoundPayload memory p = _payload(id, 1, _one(alice), _imp1(100));
        bytes memory sig = _sign(p, vaultPk);
        vm.expectRevert(ActualCompute.UnknownContributor.selector);
        ac.submitRound(p, sig);
    }

    function test_model_full() public {
        uint256 id = _create();
        for (uint256 i; i < ac.MAX_MEMBERS(); ++i) _join(id, address(uint160(0x1000 + i)));
        vm.expectRevert(ActualCompute.ModelFull.selector);
        _join(id, alice);
    }

    function test_closed_model_takes_no_members_or_rounds() public {
        uint256 id = _create();
        _join(id, alice);
        vm.prank(creator);
        ac.closeModel(id);
        vm.expectRevert(ActualCompute.ModelClosedErr.selector);
        _join(id, bob);
        ActualCompute.RoundPayload memory p = _payload(id, 1, _one(alice), _imp1(100));
        bytes memory sig = _sign(p, vaultPk);
        vm.expectRevert(ActualCompute.ModelClosedErr.selector);
        ac.submitRound(p, sig);
    }

    // ---------------------------------------------------------------- rounds

    function test_round_mints_shares() public {
        uint256 id = _create();
        _join(id, alice);
        _join(id, bob);
        _round(id, 1, _two(alice, bob), _imp(300_000, 100_000));
        assertEq(ac.getContributor(id, alice).shares, 300_000);
        assertEq(ac.getContributor(id, bob).shares, 100_000);
        ActualCompute.Model memory m = ac.getModel(id);
        assertEq(m.totalShares, 400_000);
        assertEq(m.rounds, 1);
        assertEq(m.baseEvalMilli, 1891);
        assertEq(m.evalMilli, 1647);
        assertEq(ac.getRounds(id).length, 1);
        assertEq(ac.getRoundResults(id, 1).length, 2);
    }

    function test_round_rejects_wrong_signer() public {
        uint256 id = _create();
        _join(id, alice);
        ActualCompute.RoundPayload memory p = _payload(id, 1, _one(alice), _imp1(100));
        bytes memory sig = _sign(p, 0xBAD);
        vm.expectRevert(ActualCompute.BadSignature.selector);
        ac.submitRound(p, sig);
    }

    function test_round_rejects_tampered_payload() public {
        uint256 id = _create();
        _join(id, alice);
        ActualCompute.RoundPayload memory p = _payload(id, 1, _one(alice), _imp1(100));
        bytes memory sig = _sign(p, vaultPk);
        p.results[0].improvementMicro = 9_000_000;
        vm.expectRevert(ActualCompute.BadSignature.selector);
        ac.submitRound(p, sig);
    }

    function test_round_rejects_replay_and_skips() public {
        uint256 id = _create();
        _join(id, alice);
        ActualCompute.RoundPayload memory p = _payload(id, 1, _one(alice), _imp1(100));
        bytes memory sig = _sign(p, vaultPk);
        ac.submitRound(p, sig);
        vm.expectRevert(ActualCompute.UnexpectedRound.selector);
        ac.submitRound(p, sig);
        p = _payload(id, 3, _one(alice), _imp1(100));
        sig = _sign(p, vaultPk);
        vm.expectRevert(ActualCompute.UnexpectedRound.selector);
        ac.submitRound(p, sig);
    }

    function test_round_rejects_other_models_signature() public {
        uint256 a = _create();
        uint256 b = _create();
        _join(a, alice);
        _join(b, alice);
        ActualCompute.RoundPayload memory p = _payload(a, 1, _one(alice), _imp1(100));
        bytes memory sig = _sign(p, vaultPk);
        p.modelId = b;
        vm.expectRevert(ActualCompute.BadSignature.selector);
        ac.submitRound(p, sig);
    }

    function test_round_rejects_unknown_duplicate_out_of_range() public {
        uint256 id = _create();
        _join(id, alice);
        ActualCompute.RoundPayload memory p = _payload(id, 1, _one(bob), _imp1(100));
        bytes memory sig = _sign(p, vaultPk);
        vm.expectRevert(ActualCompute.UnknownContributor.selector);
        ac.submitRound(p, sig);
        p = _payload(id, 1, _two(alice, alice), _imp(1, 1));
        sig = _sign(p, vaultPk);
        vm.expectRevert(ActualCompute.DuplicateContributor.selector);
        ac.submitRound(p, sig);
        p = _payload(id, 1, _one(alice), _imp1(10_000_001));
        sig = _sign(p, vaultPk);
        vm.expectRevert(ActualCompute.ImprovementOutOfRange.selector);
        ac.submitRound(p, sig);
    }

    function test_vault_change_only_creator_and_approved() public {
        uint256 id = _create();
        address v2 = makeAddr("v2");
        vm.prank(alice);
        vm.expectRevert(ActualCompute.OnlyCreator.selector);
        ac.setVault(id, v2);
        vm.prank(creator);
        vm.expectRevert(ActualCompute.VaultNotApproved.selector);
        ac.setVault(id, v2);
        vm.prank(owner);
        ac.approveVault(v2, keccak256("v2"));
        vm.prank(creator);
        ac.setVault(id, v2);
        assertEq(ac.getModel(id).vault, v2);
    }

    function test_creator_settings() public {
        uint256 id = _create();
        vm.startPrank(creator);
        ac.setPrice(id, 0);
        ac.setJoinPolicy(id, ActualCompute.JoinPolicy.Approval);
        vm.stopPrank();
        assertEq(ac.getModel(id).queryPrice, 0);
        assertEq(uint8(ac.getModel(id).joinPolicy), uint8(ActualCompute.JoinPolicy.Approval));
        vm.prank(alice);
        vm.expectRevert(ActualCompute.OnlyCreator.selector);
        ac.setPrice(id, 5);
    }

    // ---------------------------------------------------------------- revenue (USDG-style token)

    function test_payment_before_shares_goes_to_creator() public {
        uint256 id = _create();
        _ask(id, 10_000);
        assertEq(ac.earningsOf(id, creator), 9_500);
        assertEq(ac.platformFees(address(usd)), 500);
        vm.prank(creator);
        ac.withdraw(id);
        assertEq(usd.balanceOf(creator), 1_000_000e6 + 9_500);
    }

    function test_payment_split_by_shares() public {
        uint256 id = _create();
        _join(id, alice);
        _join(id, bob);
        _round(id, 1, _two(alice, bob), _imp(300_000, 100_000));
        _ask(id, 1_000_000);
        assertEq(ac.earningsOf(id, alice), 712_500);
        assertEq(ac.earningsOf(id, bob), 237_500);
        assertEq(ac.platformFees(address(usd)), 50_000);
        assertEq(ac.getModel(id).queries, 1);
    }

    function test_payment_rules() public {
        uint256 id = _create();
        bytes32 q = sha256("q");
        vm.prank(user);
        vm.expectRevert(ActualCompute.PaymentTooLow.selector);
        ac.payForQuery(id, 9_999, q, "site");
        vm.prank(user);
        vm.expectRevert(ActualCompute.WrongPayment.selector);
        ac.payForQuery{value: 1}(id, 10_000, q, "site"); // ETH sent to a token-priced model
    }

    function test_earnings_settle_before_new_shares() public {
        uint256 id = _create();
        _join(id, alice);
        _join(id, bob);
        _round(id, 1, _one(alice), _imp1(100_000));
        _ask(id, 1_000_000);
        _round(id, 2, _one(bob), _imp1(100_000));
        _ask(id, 1_000_000);
        assertEq(ac.earningsOf(id, alice), 950_000 + 475_000);
        assertEq(ac.earningsOf(id, bob), 475_000);
    }

    function test_zero_improvement_earns_nothing() public {
        uint256 id = _create();
        _join(id, alice);
        _join(id, bob);
        _round(id, 1, _two(alice, bob), _imp(100_000, 0));
        _ask(id, 1_000_000);
        assertEq(ac.earningsOf(id, bob), 0);
        vm.prank(bob);
        vm.expectRevert(ActualCompute.NothingToWithdraw.selector);
        ac.withdraw(id);
    }

    function test_withdraw_once() public {
        uint256 id = _create();
        _join(id, alice);
        _round(id, 1, _one(alice), _imp1(100_000));
        _ask(id, 1_000_000);
        vm.prank(alice);
        ac.withdraw(id);
        assertEq(usd.balanceOf(alice), 1_000_000e6 + 950_000);
        vm.prank(alice);
        vm.expectRevert(ActualCompute.NothingToWithdraw.selector);
        ac.withdraw(id);
    }

    function test_closed_model_still_answers_and_pays() public {
        uint256 id = _create();
        _join(id, alice);
        _round(id, 1, _one(alice), _imp1(100_000));
        vm.prank(creator);
        ac.closeModel(id);
        _ask(id, 1_000_000);
        assertEq(ac.earningsOf(id, alice), 950_000);
    }

    function test_platform_fees_only_owner() public {
        uint256 id = _create();
        _ask(id, 1_000_000);
        vm.prank(alice);
        vm.expectRevert();
        ac.withdrawPlatformFees(address(usd), alice);
        vm.prank(owner);
        ac.withdrawPlatformFees(address(usd), owner);
        assertEq(usd.balanceOf(owner), 50_000);
    }

    // ---------------------------------------------------------------- ETH models

    function test_eth_model_pays_in_eth() public {
        uint256 id = _createWith(ETH, 0.001 ether, ActualCompute.JoinPolicy.Open);
        _join(id, alice);
        _round(id, 1, _one(alice), _imp1(100_000));
        _askEth(id, 0.001 ether);
        assertEq(ac.earningsOf(id, alice), 0.00095 ether);
        assertEq(ac.platformFees(ETH), 0.00005 ether);
        uint256 before = alice.balance;
        vm.prank(alice);
        ac.withdraw(id);
        assertEq(alice.balance - before, 0.00095 ether);
        vm.prank(owner);
        ac.withdrawPlatformFees(ETH, owner);
        assertEq(owner.balance, 0.00005 ether);
        assertEq(address(ac).balance, 0);
    }

    function test_eth_model_wrong_value_reverts() public {
        uint256 id = _createWith(ETH, 0.001 ether, ActualCompute.JoinPolicy.Open);
        bytes32 q = sha256("q");
        vm.prank(user);
        vm.expectRevert(ActualCompute.WrongPayment.selector);
        ac.payForQuery{value: 0.0005 ether}(id, 0.001 ether, q, "site");
        vm.prank(user);
        vm.expectRevert(ActualCompute.WrongPayment.selector);
        ac.payForQuery(id, 0.001 ether, q, "site"); // no ETH sent
    }

    function test_eth_payout_to_refusing_contract_reverts_and_keeps_balance() public {
        uint256 id = _createWith(ETH, 0.001 ether, ActualCompute.JoinPolicy.Open);
        NoEth bad = new NoEth();
        bad.join(ac, id);
        _round(id, 1, _one(address(bad)), _imp1(100_000));
        _askEth(id, 0.001 ether);
        vm.expectRevert(ActualCompute.TransferFailed.selector);
        bad.withdraw(ac, id);
        assertEq(ac.earningsOf(id, address(bad)), 0.00095 ether);
    }

    // ---------------------------------------------------------------- free models

    function test_free_model_takes_no_fee() public {
        uint256 id = _createWith(address(usd), 0, ActualCompute.JoinPolicy.Open);
        _join(id, alice);
        _round(id, 1, _one(alice), _imp1(100_000));
        _ask(id, 1_000_000); // a voluntary payment (tip) to a free model
        assertEq(ac.earningsOf(id, alice), 1_000_000);
        assertEq(ac.platformFees(address(usd)), 0);
        bytes32 q = sha256("q");
        vm.prank(user);
        vm.expectRevert(ActualCompute.PaymentTooLow.selector);
        ac.payForQuery(id, 0, q, "site");
    }

    // ---------------------------------------------------------------- invariant

    function testFuzz_payouts_never_exceed_revenue(uint64 a, uint64 b, uint64 c, uint32 p1, uint32 p2, uint32 p3)
        public
    {
        a = uint64(bound(a, 0, 10_000_000));
        b = uint64(bound(b, 1, 10_000_000));
        c = uint64(bound(c, 0, 10_000_000));
        uint256 id = _create();
        _join(id, alice);
        _join(id, bob);
        _join(id, carol);
        _round(id, 1, _two(alice, bob), _imp(a, b));
        _ask(id, bound(p1, 10_000, 1e9));
        _round(id, 2, _one(carol), _imp1(c));
        _ask(id, bound(p2, 10_000, 1e9));
        _ask(id, bound(p3, 10_000, 1e9));
        uint256 owed = ac.earningsOf(id, alice) + ac.earningsOf(id, bob) + ac.earningsOf(id, carol)
            + ac.earningsOf(id, creator);
        assertLe(owed, ac.getModel(id).totalRevenue);
        address[4] memory all = [alice, bob, carol, creator];
        for (uint256 i; i < 4; ++i) {
            if (ac.earningsOf(id, all[i]) > 0) {
                vm.prank(all[i]);
                ac.withdraw(id);
            }
        }
        assertGe(usd.balanceOf(address(ac)), ac.platformFees(address(usd)));
    }

    function testFuzz_eth_payouts_never_exceed_balance(uint64 a, uint64 b, uint96 p1, uint96 p2) public {
        a = uint64(bound(a, 1, 10_000_000));
        b = uint64(bound(b, 0, 10_000_000));
        uint256 id = _createWith(ETH, 1 gwei, ActualCompute.JoinPolicy.Open);
        _join(id, alice);
        _join(id, bob);
        _round(id, 1, _two(alice, bob), _imp(a, b));
        _askEth(id, bound(p1, 1 gwei, 10 ether));
        _askEth(id, bound(p2, 1 gwei, 10 ether));
        address[2] memory all = [alice, bob];
        for (uint256 i; i < 2; ++i) {
            if (ac.earningsOf(id, all[i]) > 0) {
                vm.prank(all[i]);
                ac.withdraw(id);
            }
        }
        assertGe(address(ac).balance, ac.platformFees(ETH));
    }

    // ---------------------------------------------------------------- audit fixes (IMD, 2026-12-16)

    function test_revoked_vault_cannot_submit_or_decide() public {
        uint256 id = _createWith(address(usd), 10_000, ActualCompute.JoinPolicy.Approval);
        vm.prank(alice);
        ac.join(id, "note");
        vm.prank(bob);
        ac.join(id, "note");
        vm.prank(vault);
        ac.decide(id, alice, true);
        vm.prank(owner);
        ac.approveVault(vault, bytes32(0));
        ActualCompute.RoundPayload memory p = _payload(id, 1, _one(alice), _imp1(100));
        bytes memory sig = _sign(p, vaultPk);
        vm.expectRevert(ActualCompute.VaultNotApproved.selector);
        ac.submitRound(p, sig);
        vm.prank(vault);
        vm.expectRevert(ActualCompute.VaultNotApproved.selector);
        ac.decide(id, bob, true);
        vm.prank(creator); // the creator can still decide
        ac.decide(id, bob, true);
    }

    function test_owners_never_owed_more_than_paid() public {
        uint256 id = _create();
        _join(id, alice);
        _join(id, bob);
        _round(id, 1, _two(alice, bob), _imp(3, 7));
        _ask(id, 1_000_001);
        _join(id, carol);
        _round(id, 2, _two(alice, carol), _imp(11, 13));
        _ask(id, 999_999);
        uint256 owed = ac.earningsOf(id, alice) + ac.earningsOf(id, bob) + ac.earningsOf(id, carol);
        assertLe(owed, ac.getModel(id).totalRevenue);
    }

    function test_fee_rounds_up_on_priced_models() public {
        uint256 id = _createWith(address(usd), 1, ActualCompute.JoinPolicy.Open);
        _ask(id, 19);
        assertEq(ac.platformFees(address(usd)), 1);
    }

    function test_unlisted_token_stops_payments() public {
        uint256 id = _create();
        vm.prank(owner);
        ac.setAllowedToken(address(usd), false);
        vm.prank(user);
        vm.expectRevert(ActualCompute.TokenNotAllowed.selector);
        ac.payForQuery(id, 1_000_000, bytes32(0), "site");
    }

    function test_platform_fees_not_to_zero_address() public {
        uint256 id = _create();
        _ask(id, 1_000_000);
        vm.prank(owner);
        vm.expectRevert(ActualCompute.BadField.selector);
        ac.withdrawPlatformFees(address(usd), address(0));
    }
}
