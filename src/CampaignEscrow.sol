// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title Ascension CampaignEscrow (v1)
/// @notice Holders crowdfund a HyperCore listing for an Elysium token, paid in native HYPE.
///         Target missed -> everyone refunds. Target hit -> after a public delay the operator
///         (a multisig) releases the raise to the executor that runs the HyperCore ceremony.
///         If the operator never executes, backers can refund. Listing fees later flow back
///         pro-rata to backers through depositFees / claimFees.
/// @dev v1 holds native HYPE only. No upgradeability. Pull payments everywhere.
contract CampaignEscrow {
    // ---------------------------------------------------------------- types
    enum Status {
        Open, // accepting contributions
        Funded, // target reached, waiting for release delay
        Released, // raise sent to executor; fees may flow back
        Failed // deadline passed under target, or cancelled, or execution window missed
    }

    struct Campaign {
        address token; // Elysium token being graduated
        address executor; // receives the raise to run the HyperCore ceremony
        uint128 target; // HYPE (wei) needed
        uint128 cap; // hard cap on the raise
        uint128 raised; // total contributed
        uint64 deadline; // contributions close
        uint64 fundedAt; // timestamp target was hit (0 if not)
        bool released;
        bool cancelled;
        // fee accounting (native HYPE), per-share accumulator scaled by 1e18
        uint256 accFeePerShare;
        uint256 feesDeposited;
        uint256 feesClaimed;
    }

    // ---------------------------------------------------------------- constants
    uint256 public constant MAX_FEE_BPS = 1_000; // 10% ceiling on the platform fee
    uint256 private constant ACC = 1e18;

    // ---------------------------------------------------------------- config
    address public operator; // multisig
    address public pendingOperator;
    address public treasury;
    uint16 public feeBps; // platform fee on release
    uint64 public immutable releaseDelay; // public window between funded and release
    uint64 public immutable executionWindow; // after this, a funded campaign can be failed

    // ---------------------------------------------------------------- state
    Campaign[] internal _campaigns;
    mapping(uint256 => mapping(address => uint256)) public contributionOf;
    mapping(uint256 => mapping(address => uint256)) public feeDebtOf; // accumulator debt
    mapping(uint256 => mapping(address => bool)) public refunded;

    uint256 private _lock = 1;

    // ---------------------------------------------------------------- events
    event CampaignCreated(uint256 indexed id, address indexed token, address executor, uint256 target, uint256 cap, uint64 deadline);
    event Contributed(uint256 indexed id, address indexed backer, uint256 amount);
    event Funded(uint256 indexed id, uint256 raised, uint64 at);
    event Released(uint256 indexed id, address executor, uint256 toExecutor, uint256 fee);
    event Cancelled(uint256 indexed id);
    event Refunded(uint256 indexed id, address indexed backer, uint256 amount);
    event FeesDeposited(uint256 indexed id, uint256 amount);
    event FeesClaimed(uint256 indexed id, address indexed backer, uint256 amount);
    event OperatorProposed(address indexed next);
    event OperatorAccepted(address indexed next);
    event FeeBpsSet(uint16 bps);
    event TreasurySet(address treasury);

    // ---------------------------------------------------------------- errors
    error NotOperator();
    error BadParams();
    error WrongStatus(Status s);
    error OverCap();
    error TooEarly();
    error NothingToClaim();
    error TransferFailed();
    error Reentrancy();

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator();
        _;
    }

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(address operator_, address treasury_, uint16 feeBps_, uint64 releaseDelay_, uint64 executionWindow_) {
        if (operator_ == address(0) || treasury_ == address(0) || feeBps_ > MAX_FEE_BPS) revert BadParams();
        if (executionWindow_ <= releaseDelay_) revert BadParams();
        operator = operator_;
        treasury = treasury_;
        feeBps = feeBps_;
        releaseDelay = releaseDelay_;
        executionWindow = executionWindow_;
    }

    // ================================================================ views
    function campaignCount() external view returns (uint256) {
        return _campaigns.length;
    }

    function campaign(uint256 id) external view returns (Campaign memory) {
        return _campaigns[id];
    }

    function status(uint256 id) public view returns (Status) {
        Campaign storage c = _campaigns[id];
        if (c.released) return Status.Released;
        if (c.cancelled) return Status.Failed;
        if (c.fundedAt != 0) {
            // funded but never executed inside the window -> backers can leave
            if (block.timestamp > uint256(c.fundedAt) + executionWindow) return Status.Failed;
            return Status.Funded;
        }
        if (block.timestamp > c.deadline) return Status.Failed;
        return Status.Open;
    }

    function pendingFees(uint256 id, address backer) public view returns (uint256) {
        Campaign storage c = _campaigns[id];
        uint256 accrued = (contributionOf[id][backer] * c.accFeePerShare) / ACC;
        return accrued - feeDebtOf[id][backer];
    }

    // ================================================================ operator
    function createCampaign(address token, address executor, uint128 target, uint128 cap, uint64 deadline)
        external
        onlyOperator
        returns (uint256 id)
    {
        if (token == address(0) || executor == address(0) || target == 0 || cap < target || deadline <= block.timestamp) {
            revert BadParams();
        }
        id = _campaigns.length;
        Campaign storage c = _campaigns.push();
        c.token = token;
        c.executor = executor;
        c.target = target;
        c.cap = cap;
        c.deadline = deadline;
        emit CampaignCreated(id, token, executor, target, cap, deadline);
    }

    function cancel(uint256 id) external onlyOperator {
        Status s = status(id);
        if (s != Status.Open && s != Status.Funded) revert WrongStatus(s);
        _campaigns[id].cancelled = true;
        emit Cancelled(id);
    }

    /// @notice Send the raise (minus platform fee) to the executor after the public delay.
    function release(uint256 id) external onlyOperator nonReentrant {
        Status s = status(id);
        if (s != Status.Funded) revert WrongStatus(s);
        Campaign storage c = _campaigns[id];
        if (block.timestamp < uint256(c.fundedAt) + releaseDelay) revert TooEarly();

        c.released = true; // effects before interactions
        uint256 fee = (uint256(c.raised) * feeBps) / 10_000;
        uint256 toExecutor = uint256(c.raised) - fee;
        emit Released(id, c.executor, toExecutor, fee);

        _send(c.executor, toExecutor);
        if (fee > 0) _send(treasury, fee);
    }

    function setFeeBps(uint16 bps) external onlyOperator {
        if (bps > MAX_FEE_BPS) revert BadParams();
        feeBps = bps;
        emit FeeBpsSet(bps);
    }

    function setTreasury(address t) external onlyOperator {
        if (t == address(0)) revert BadParams();
        treasury = t;
        emit TreasurySet(t);
    }

    function proposeOperator(address next) external onlyOperator {
        pendingOperator = next;
        emit OperatorProposed(next);
    }

    function acceptOperator() external {
        if (msg.sender != pendingOperator || msg.sender == address(0)) revert NotOperator();
        operator = msg.sender;
        pendingOperator = address(0);
        emit OperatorAccepted(msg.sender);
    }

    // ================================================================ backers
    function contribute(uint256 id) external payable nonReentrant {
        Status s = status(id);
        if (s != Status.Open) revert WrongStatus(s);
        if (msg.value == 0) revert BadParams();
        Campaign storage c = _campaigns[id];
        uint256 newRaised = uint256(c.raised) + msg.value;
        if (newRaised > c.cap) revert OverCap();

        c.raised = uint128(newRaised);
        contributionOf[id][msg.sender] += msg.value;
        emit Contributed(id, msg.sender, msg.value);

        if (c.fundedAt == 0 && newRaised >= c.target) {
            c.fundedAt = uint64(block.timestamp);
            emit Funded(id, newRaised, c.fundedAt);
        }
    }

    function refund(uint256 id) external nonReentrant {
        Status s = status(id);
        if (s != Status.Failed) revert WrongStatus(s);
        uint256 amount = contributionOf[id][msg.sender];
        if (amount == 0 || refunded[id][msg.sender]) revert NothingToClaim();
        refunded[id][msg.sender] = true;
        emit Refunded(id, msg.sender, amount);
        _send(msg.sender, amount);
    }

    // ================================================================ fees
    /// @notice Anyone (normally the operator) can push listing fees, in HYPE, to a released campaign.
    function depositFees(uint256 id) external payable {
        Status s = status(id);
        if (s != Status.Released) revert WrongStatus(s);
        if (msg.value == 0) revert BadParams();
        Campaign storage c = _campaigns[id];
        c.accFeePerShare += (msg.value * ACC) / c.raised;
        c.feesDeposited += msg.value;
        emit FeesDeposited(id, msg.value);
    }

    function claimFees(uint256 id) external nonReentrant {
        uint256 owed = pendingFees(id, msg.sender);
        if (owed == 0) revert NothingToClaim();
        Campaign storage c = _campaigns[id];
        feeDebtOf[id][msg.sender] += owed;
        c.feesClaimed += owed;
        emit FeesClaimed(id, msg.sender, owed);
        _send(msg.sender, owed);
    }

    // ================================================================ internal
    function _send(address to, uint256 amount) private {
        (bool ok,) = payable(to).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    receive() external payable {
        revert BadParams();
    }
}
