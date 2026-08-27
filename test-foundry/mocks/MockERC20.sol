// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";

contract MockERC20 is ERC20, Ownable, Pausable {
    uint8 private _decimals;
    uint256 public constant VERSION = 70; // hack to force a redeploy
    // Minting limits (scaled to token decimals)
    uint256 public immutable MAX_TOTAL_SUPPLY; // 1 billion tokens max
    uint256 public immutable MAX_MINT_PER_TX; // 1 million tokens per transaction
    uint256 public immutable MAX_MINT_PER_ADDRESS; // 10 million tokens per address

    // Track minted amounts per address
    mapping(address => uint256) public mintedAmounts;

    // Events
    event MintingLimitReached(address indexed to, uint256 requested, uint256 allowed);
    event MaxSupplyReached(uint256 currentSupply, uint256 maxSupply);

    constructor(string memory name, string memory symbol, uint8 decimals_) ERC20(name, symbol) Ownable(msg.sender) {
        _decimals = decimals_;
        MAX_TOTAL_SUPPLY = 1_000_000_000 * 10 ** uint256(decimals_);
        MAX_MINT_PER_TX = 1_000_000 * 10 ** uint256(decimals_);
        MAX_MINT_PER_ADDRESS = 10_000_000 * 10 ** uint256(decimals_);
    }

    function mintOwner(address to, uint256 amount) public onlyOwner {
        // Check total supply limit
        uint256 newTotalSupply = totalSupply() + amount;
        require(newTotalSupply <= MAX_TOTAL_SUPPLY, "Would exceed max total supply");

        _mint(to, amount);
    }

    function mint(address to, uint256 amount) public whenNotPaused {
        require(amount > 0, "Amount must be greater than 0");
        require(amount <= MAX_MINT_PER_TX, "Exceeds max mint per transaction");

        // Check total supply limit
        uint256 newTotalSupply = totalSupply() + amount;
        require(newTotalSupply <= MAX_TOTAL_SUPPLY, "Would exceed max total supply");

        // Check per-address limit
        uint256 newMintedAmount = mintedAmounts[to] + amount;
        require(newMintedAmount <= MAX_MINT_PER_ADDRESS, "Would exceed max mint per address");

        // Update tracking
        mintedAmounts[to] = newMintedAmount;

        _mint(to, amount);
    }

    function decimals() public view virtual override returns (uint8) {
        return _decimals;
    }

    // Owner functions for emergency controls
    function pause() public onlyOwner {
        _pause();
    }

    function unpause() public onlyOwner {
        _unpause();
    }

    // View functions for limits
    function getRemainingMintAllowance(address account) public view returns (uint256) {
        uint256 minted = mintedAmounts[account];
        if (minted >= MAX_MINT_PER_ADDRESS) {
            return 0;
        }
        return MAX_MINT_PER_ADDRESS - minted;
    }

    function getRemainingTotalSupply() public view returns (uint256) {
        uint256 currentSupply = totalSupply();
        if (currentSupply >= MAX_TOTAL_SUPPLY) {
            return 0;
        }
        return MAX_TOTAL_SUPPLY - currentSupply;
    }

    function isMintingAllowed(address to, uint256 amount) public view returns (bool) {
        if (paused()) return false;
        if (amount == 0) return false;
        if (amount > MAX_MINT_PER_TX) return false;
        if (totalSupply() + amount > MAX_TOTAL_SUPPLY) return false;
        if (mintedAmounts[to] + amount > MAX_MINT_PER_ADDRESS) return false;
        return true;
    }
}
