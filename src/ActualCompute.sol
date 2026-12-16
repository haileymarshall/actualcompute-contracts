// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title Actual Compute: ownership ledger for expert AI models trained together.
/// @notice Lifecycle of a model:
///   1. `createModel`  - a creator picks an open base model, a niche, a payment token (ETH or an allowed
///                       ERC-20 such as USDG), a price per question (0 = free) and who may join.
///   2. `join`         - people apply to join the group training the model. Open models accept everyone;
///                       otherwise the model's vault (relaying the IMD agent panel's check) or the creator
///                       decides, and the creator can override the vault.
///   3. `submitRound`  - members upload data to Actual Compute, which trains the model on rented GPUs. After
///                       each round the vault signs (EIP-712) the new adapter hash, the hidden-test score and
///                       each member's measured improvement. Shares are minted equal to measured improvement.
///   4. `payForQuery`  - anyone (people and AI agents) pays to ask the model a question. 5% goes to the
///                       platform and 95% to the owners by share (reward-per-share accumulator, O(1) per
///                       payment). Free models take no platform fee on anything paid to them.
///   5. `withdraw`     - owners pull their earnings.
contract ActualCompute is EIP712, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ------------------------------------------------------------------ constants

    /// Pay token value meaning the chain's native coin (ETH).
    address public constant ETH = address(0);
    uint256 private constant ACC_SCALE = 1e18;
    uint256 public constant PLATFORM_FEE_BPS = 500; // 5%
    uint256 public constant MAX_MEMBERS = 100;
    uint256 public constant MAX_APPLICANTS = 1000;
    /// Upper bound on shares one result may mint (1.0 of metric improvement = 1_000_000).
    uint64 public constant MAX_IMPROVEMENT_MICRO = 10_000_000;

    bytes32 public constant RESULT_TYPEHASH = keccak256("Result(address account,uint64 improvementMicro)");
    bytes32 public constant ROUND_TYPEHASH = keccak256(
        "Round(uint256 modelId,uint32 round,bytes32 adapterHash,uint32 baseEvalMilli,uint32 evalMilli,Result[] results)"
        "Result(address account,uint64 improvementMicro)"
    );

    // ------------------------------------------------------------------ types

    enum Status {
        Training,
        Closed
    }

    enum JoinPolicy {
        Open, // anyone who applies becomes a member at once
        Approval // the vault (IMD panel) or the creator approves each applicant
    }

    enum MemberStatus {
        None,
        Applied,
        Member,
        Rejected
    }

    struct Model {
        address creator;
        address payToken; // ETH (address(0)) or an allowed ERC-20
        address vault;
        Status status;
        JoinPolicy joinPolicy;
        uint32 rounds;
        uint32 members;
        uint64 queries;
        uint64 createdAt;
        uint32 baseEvalMilli; // hidden-test error before training (0 until the first round)
        uint32 evalMilli; // hidden-test error now
        bytes32 vaultCodeHash;
        bytes32 adapterHash;
        uint256 queryPrice; // 0 = free
        uint256 totalShares;
        uint256 accPerShare;
        uint256 totalRevenue; // what owners received (platform fee excluded)
        uint256 creatorPending; // revenue received before any shares existed
        string name;
        string domain;
        string description;
        string baseModel; // e.g. "Qwen/Qwen3-1.7B" (Hugging Face id)
    }

    struct Contributor {
        MemberStatus status;
        uint32 rounds;
        uint64 lastImprovementMicro;
        uint64 appliedAt;
        uint64 joinedAt;
        uint256 shares;
        uint256 pending; // settled, not yet withdrawn
        uint256 rewardDebt; // shares * accPerShare at last settlement, unscaled (rounded only when paid out)
    }

    struct Result {
        address account;
        uint64 improvementMicro;
    }

    /// What the vault signs after each round.
    struct RoundPayload {
        uint256 modelId;
        uint32 round;
        bytes32 adapterHash;
        uint32 baseEvalMilli;
        uint32 evalMilli;
        Result[] results;
    }

    struct RoundRecord {
        uint32 round;
        uint32 evalMilli;
        uint64 timestamp;
        bytes32 adapterHash;
        uint256 sharesMinted;
    }

    struct CreateParams {
        string name;
        string domain;
        string description;
        string baseModel;
        address payToken;
        address vault;
        uint256 queryPrice;
        JoinPolicy joinPolicy;
    }

    // ------------------------------------------------------------------ state

    Model[] private _models;
    mapping(uint256 => mapping(address => Contributor)) private _contributors;
    mapping(uint256 => address[]) private _memberList;
    mapping(uint256 => address[]) private _applicantList;
    mapping(uint256 => RoundRecord[]) private _rounds;
    mapping(uint256 => mapping(uint32 => Result[])) private _roundResults;

    /// Tokens models may be priced in: ETH (address(0)) and plain ERC-20s (no fee-on-transfer or rebasing tokens).
    mapping(address => bool) public allowedToken;
    /// Vaults the platform has checked (known code, attested where sealed hardware is used) => code hash.
    mapping(address => bytes32) public approvedVault;
    /// Unclaimed platform fees per token.
    mapping(address => uint256) public platformFees;

    // ------------------------------------------------------------------ events

    event TokenAllowed(address indexed token, bool allowed);
    event VaultApproved(address indexed vault, bytes32 codeHash);
    event ModelCreated(uint256 indexed modelId, address indexed creator, string name, string baseModel, address payToken);
    event Applied(uint256 indexed modelId, address indexed account, string note);
    event MemberDecided(uint256 indexed modelId, address indexed account, bool accepted, address indexed by);
    event VaultChanged(uint256 indexed modelId, address vault, bytes32 codeHash);
    event PriceChanged(uint256 indexed modelId, uint256 queryPrice);
    event JoinPolicyChanged(uint256 indexed modelId, JoinPolicy joinPolicy);
    event ModelClosed(uint256 indexed modelId);
    event RoundSubmitted(uint256 indexed modelId, uint32 round, uint32 evalMilli, uint256 sharesMinted);
    event ContributorScored(uint256 indexed modelId, uint32 indexed round, address indexed account, uint64 improvementMicro);
    event QueryPaid(
        uint256 indexed modelId,
        address indexed payer,
        bytes32 indexed queryHash,
        uint256 amount,
        uint256 toOwners,
        uint256 platformFee,
        string source
    );
    event Withdrawn(uint256 indexed modelId, address indexed account, uint256 amount);
    event PlatformFeesWithdrawn(address indexed token, address indexed to, uint256 amount);

    // ------------------------------------------------------------------ errors

    error NoSuchModel();
    error BadField();
    error TokenNotAllowed();
    error VaultNotApproved();
    error OnlyCreator();
    error NotAllowed();
    error ModelClosedErr();
    error ModelFull();
    error TooManyApplicants();
    error AlreadyApplied();
    error NotPending();
    error BadSignature();
    error UnexpectedRound();
    error ImprovementOutOfRange();
    error UnknownContributor();
    error DuplicateContributor();
    error PaymentTooLow();
    error WrongPayment();
    error NothingToWithdraw();
    error TransferFailed();

    constructor(address owner_) EIP712("Actual Compute", "2") Ownable(owner_) {}

    // ------------------------------------------------------------------ platform admin

    function setAllowedToken(address token, bool allowed) external onlyOwner {
        allowedToken[token] = allowed;
        emit TokenAllowed(token, allowed);
    }

    /// Approve a vault key running known code (codeHash). 0 revokes.
    function approveVault(address vault, bytes32 codeHash) external onlyOwner {
        approvedVault[vault] = codeHash;
        emit VaultApproved(vault, codeHash);
    }

    function withdrawPlatformFees(address token, address to) external onlyOwner nonReentrant {
        if (to == address(0)) revert BadField();
        uint256 amount = platformFees[token];
        if (amount == 0) revert NothingToWithdraw();
        platformFees[token] = 0;
        emit PlatformFeesWithdrawn(token, to, amount);
        _send(token, to, amount);
    }

    // ------------------------------------------------------------------ models

    function createModel(CreateParams calldata p) external returns (uint256 id) {
        uint256 nl = bytes(p.name).length;
        if (nl == 0 || nl > 64 || bytes(p.domain).length > 64 || bytes(p.description).length > 500) revert BadField();
        uint256 bl = bytes(p.baseModel).length;
        if (bl == 0 || bl > 128) revert BadField();
        if (!allowedToken[p.payToken]) revert TokenNotAllowed();
        bytes32 codeHash = approvedVault[p.vault];
        if (p.vault == address(0) || codeHash == bytes32(0)) revert VaultNotApproved();

        id = _models.length;
        Model storage m = _models.push();
        m.creator = msg.sender;
        m.payToken = p.payToken;
        m.vault = p.vault;
        m.vaultCodeHash = codeHash;
        m.status = Status.Training;
        m.joinPolicy = p.joinPolicy;
        m.createdAt = uint64(block.timestamp);
        m.queryPrice = p.queryPrice;
        m.name = p.name;
        m.domain = p.domain;
        m.description = p.description;
        m.baseModel = p.baseModel;
        emit ModelCreated(id, msg.sender, p.name, p.baseModel, p.payToken);
    }

    /// Apply to join the group training a model. `note` says who you are and what data you bring (public).
    /// Open models (and the creator, always) are accepted at once.
    function join(uint256 modelId, string calldata note) external {
        Model storage m = _model(modelId);
        if (m.status != Status.Training) revert ModelClosedErr();
        if (bytes(note).length > 500) revert BadField();
        Contributor storage c = _contributors[modelId][msg.sender];
        if (c.status != MemberStatus.None) revert AlreadyApplied();
        if (_applicantList[modelId].length >= MAX_APPLICANTS) revert TooManyApplicants();
        c.status = MemberStatus.Applied;
        c.appliedAt = uint64(block.timestamp);
        _applicantList[modelId].push(msg.sender);
        emit Applied(modelId, msg.sender, note);
        if (m.joinPolicy == JoinPolicy.Open || msg.sender == m.creator) {
            _accept(modelId, m, c, msg.sender);
            emit MemberDecided(modelId, msg.sender, true, address(this)); // accepted automatically
        }
    }

    /// Accept or reject an applicant. The model's vault decides pending applications (after the IMD agent panel's
    /// check); the creator can decide pending ones too and can override a rejection by accepting.
    function decide(uint256 modelId, address account, bool accept) external {
        Model storage m = _model(modelId);
        if (m.status != Status.Training) revert ModelClosedErr();
        Contributor storage c = _contributors[modelId][account];
        bool isCreator = msg.sender == m.creator;
        if (!isCreator && msg.sender != m.vault) revert NotAllowed();
        // a vault whose approval was revoked (or whose code changed) can no longer decide for this model
        if (!isCreator && approvedVault[m.vault] != m.vaultCodeHash) revert VaultNotApproved();
        bool pending = c.status == MemberStatus.Applied;
        bool overridable = isCreator && accept && c.status == MemberStatus.Rejected;
        if (!pending && !overridable) revert NotPending();
        if (accept) {
            _accept(modelId, m, c, account);
        } else {
            c.status = MemberStatus.Rejected;
        }
        emit MemberDecided(modelId, account, accept, msg.sender);
    }

    /// Creator moves the model to another approved vault (e.g. after the vault code is upgraded).
    function setVault(uint256 modelId, address vault) external {
        Model storage m = _onlyCreator(modelId);
        bytes32 codeHash = approvedVault[vault];
        if (vault == address(0) || codeHash == bytes32(0)) revert VaultNotApproved();
        m.vault = vault;
        m.vaultCodeHash = codeHash;
        emit VaultChanged(modelId, vault, codeHash);
    }

    /// Creator changes the price per question (0 = free).
    function setPrice(uint256 modelId, uint256 queryPrice) external {
        _onlyCreator(modelId).queryPrice = queryPrice;
        emit PriceChanged(modelId, queryPrice);
    }

    function setJoinPolicy(uint256 modelId, JoinPolicy joinPolicy) external {
        _onlyCreator(modelId).joinPolicy = joinPolicy;
        emit JoinPolicyChanged(modelId, joinPolicy);
    }

    /// Stop training (no new members or rounds). The model keeps answering and paying its owners.
    function closeModel(uint256 modelId) external {
        _onlyCreator(modelId).status = Status.Closed;
        emit ModelClosed(modelId);
    }

    // ------------------------------------------------------------------ rounds

    /// Publish a training round signed by the model's vault. Anyone may relay it.
    function submitRound(RoundPayload calldata p, bytes calldata signature) external nonReentrant {
        Model storage m = _model(p.modelId);
        if (m.status != Status.Training) revert ModelClosedErr();
        if (approvedVault[m.vault] != m.vaultCodeHash) revert VaultNotApproved();
        if (ECDSA.recover(hashRound(p), signature) != m.vault) revert BadSignature();
        if (p.round != m.rounds + 1) revert UnexpectedRound();

        uint256 acc = m.accPerShare;
        uint256 minted;
        uint256 n = p.results.length;
        Result[] storage stored = _roundResults[p.modelId][p.round];
        for (uint256 i; i < n; ++i) {
            Result calldata r = p.results[i];
            if (r.improvementMicro > MAX_IMPROVEMENT_MICRO) revert ImprovementOutOfRange();
            for (uint256 j; j < i; ++j) {
                if (p.results[j].account == r.account) revert DuplicateContributor();
            }
            Contributor storage c = _contributors[p.modelId][r.account];
            if (c.status != MemberStatus.Member) revert UnknownContributor();
            // settle earnings at the old share balance, then grow shares
            c.pending += _accrued(c, acc);
            c.shares += r.improvementMicro;
            c.rewardDebt = c.shares * acc;
            c.rounds += 1;
            c.lastImprovementMicro = r.improvementMicro;
            minted += r.improvementMicro;
            stored.push(r);
            emit ContributorScored(p.modelId, p.round, r.account, r.improvementMicro);
        }
        m.totalShares += minted;
        m.rounds = p.round;
        m.adapterHash = p.adapterHash;
        m.evalMilli = p.evalMilli;
        if (m.baseEvalMilli == 0) m.baseEvalMilli = p.baseEvalMilli;
        _rounds[p.modelId].push(
            RoundRecord({
                round: p.round,
                evalMilli: p.evalMilli,
                timestamp: uint64(block.timestamp),
                adapterHash: p.adapterHash,
                sharesMinted: minted
            })
        );
        emit RoundSubmitted(p.modelId, p.round, p.evalMilli, minted);
    }

    /// EIP-712 digest of a round payload (what the vault signs).
    function hashRound(RoundPayload calldata p) public view returns (bytes32) {
        uint256 n = p.results.length;
        bytes32[] memory hs = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            hs[i] = keccak256(abi.encode(RESULT_TYPEHASH, p.results[i].account, p.results[i].improvementMicro));
        }
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    ROUND_TYPEHASH, p.modelId, p.round, p.adapterHash, p.baseEvalMilli, p.evalMilli, keccak256(abi.encodePacked(hs))
                )
            )
        );
    }

    // ------------------------------------------------------------------ revenue

    /// Pay for one question. `queryHash` = sha256(question): it binds the payment to that one question, so a
    /// payment seen on-chain cannot be reused to ask something else. `source` records where it came from
    /// ("site", "agent", ...). For ETH models send `amount` as value; for token models approve it first.
    function payForQuery(uint256 modelId, uint256 amount, bytes32 queryHash, string calldata source)
        external
        payable
        nonReentrant
    {
        Model storage m = _model(modelId);
        if (amount == 0 || amount < m.queryPrice) revert PaymentTooLow();
        if (bytes(source).length > 64) revert BadField();
        if (m.payToken == ETH ? msg.value != amount : msg.value != 0) revert WrongPayment();
        if (!allowedToken[m.payToken]) revert TokenNotAllowed();
        // Free models take no platform fee: anything paid to them goes to their owners. Rounded up on priced models.
        uint256 fee = m.queryPrice == 0 ? 0 : Math.mulDiv(amount, PLATFORM_FEE_BPS, 10_000, Math.Rounding.Ceil);
        uint256 toOwners = amount - fee;
        if (m.totalShares == 0) {
            m.creatorPending += toOwners;
        } else {
            m.accPerShare += (toOwners * ACC_SCALE) / m.totalShares;
        }
        m.totalRevenue += toOwners;
        m.queries += 1;
        platformFees[m.payToken] += fee;
        emit QueryPaid(modelId, msg.sender, queryHash, amount, toOwners, fee, source);
        if (m.payToken != ETH) IERC20(m.payToken).safeTransferFrom(msg.sender, address(this), amount);
    }

    /// Withdraw all of the caller's earnings from a model.
    function withdraw(uint256 modelId) external nonReentrant {
        Model storage m = _model(modelId);
        uint256 amount;
        if (msg.sender == m.creator && m.creatorPending > 0) {
            amount = m.creatorPending;
            m.creatorPending = 0;
        }
        Contributor storage c = _contributors[modelId][msg.sender];
        if (c.shares > 0 || c.pending > 0) {
            uint256 acc = m.accPerShare;
            amount += c.pending + _accrued(c, acc);
            c.pending = 0;
            c.rewardDebt = c.shares * acc;
        }
        if (amount == 0) revert NothingToWithdraw();
        emit Withdrawn(modelId, msg.sender, amount);
        _send(m.payToken, msg.sender, amount);
    }

    // ------------------------------------------------------------------ views

    function modelCount() external view returns (uint256) {
        return _models.length;
    }

    function getModel(uint256 modelId) external view returns (Model memory) {
        return _model(modelId);
    }

    function getModels(uint256 from, uint256 limit) external view returns (Model[] memory out) {
        uint256 len = _models.length;
        if (from >= len) return out;
        if (limit > 50) limit = 50;
        uint256 end = from + limit > len ? len : from + limit;
        out = new Model[](end - from);
        for (uint256 i = from; i < end; ++i) out[i - from] = _models[i];
    }

    /// Accepted members (who can upload data and earn shares).
    function getContributors(uint256 modelId) external view returns (address[] memory) {
        _model(modelId);
        return _memberList[modelId];
    }

    /// Everyone who ever applied, in order (see getContributor for each one's status).
    function getApplicants(uint256 modelId) external view returns (address[] memory) {
        _model(modelId);
        return _applicantList[modelId];
    }

    function getContributor(uint256 modelId, address account) external view returns (Contributor memory) {
        return _contributors[modelId][account];
    }

    function getRounds(uint256 modelId) external view returns (RoundRecord[] memory) {
        _model(modelId);
        return _rounds[modelId];
    }

    function getRoundResults(uint256 modelId, uint32 round) external view returns (Result[] memory) {
        return _roundResults[modelId][round];
    }

    /// Withdrawable balance of `account` in `modelId`.
    function earningsOf(uint256 modelId, address account) external view returns (uint256 total) {
        Model storage m = _model(modelId);
        if (account == m.creator) total = m.creatorPending;
        Contributor storage c = _contributors[modelId][account];
        total += c.pending + _accrued(c, m.accPerShare);
    }

    // ------------------------------------------------------------------ internal

    function _model(uint256 id) internal view returns (Model storage) {
        if (id >= _models.length) revert NoSuchModel();
        return _models[id];
    }

    function _onlyCreator(uint256 id) internal view returns (Model storage m) {
        m = _model(id);
        if (msg.sender != m.creator) revert OnlyCreator();
    }

    function _accept(uint256 modelId, Model storage m, Contributor storage c, address account) internal {
        if (m.members >= MAX_MEMBERS) revert ModelFull();
        c.status = MemberStatus.Member;
        c.joinedAt = uint64(block.timestamp);
        m.members += 1;
        _memberList[modelId].push(account);
    }

    function _accrued(Contributor storage c, uint256 acc) internal view returns (uint256) {
        return (c.shares * acc - c.rewardDebt) / ACC_SCALE;
    }

    function _send(address token, address to, uint256 amount) internal {
        if (token == ETH) {
            (bool ok,) = payable(to).call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }
}
