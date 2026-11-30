// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";

import {TemplateMarketUsdg} from "../../src/community/TemplateMarketUsdg.sol";
import {AphrodelTreasury} from "../../src/aph/AphrodelTreasury.sol";
import {MockToken} from "./utils/CommunityMocks.sol";
import {FeeOnTransferToken, MockERC20} from "../mocks/Mocks.sol";

/// @notice `transferFrom` answers false and moves nothing.
contract FalseFromToken is MockERC20 {
    constructor() MockERC20("False", "FALSE", 6) {}

    function transferFrom(address, address, uint256) external pure override returns (bool) {
        return false;
    }
}

/// @notice `transferFrom` moves the funds and still answers false.
contract MovesButFalseToken is MockERC20 {
    constructor() MockERC20("Liar", "LIAR", 6) {}

    function transferFrom(address f, address to, uint256 a) external override returns (bool) {
        uint256 al = allowance[f][msg.sender];
        require(al >= a, "allowance");
        if (al != type(uint256).max) allowance[f][msg.sender] = al - a;
        _move(f, to, a);
        return false;
    }
}

/// @notice The template market as deployed in USDG-only mode: 20% of each sale to
/// the treasury (TU-2), prices 1 to 1,000 USDG (TU-3), free listing (TU-4), no custody (TU-6).
abstract contract TemplatesUsdgBase is Test {
    uint16 internal constant FEE_BPS = 2000;
    uint256 internal constant MIN = 1e6;
    uint256 internal constant MAX = 1000e6;
    bytes32 internal constant HASH = keccak256("caps 50 USDG/day");
    string internal constant URI = "https://example.org/policy.json";

    MockToken internal usdg;
    TemplateMarketUsdg internal market;
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    function setUp() public virtual {
        usdg = new MockToken();
        market = new TemplateMarketUsdg(address(usdg), treasury, FEE_BPS, MIN, MAX);
        address[3] memory who = [alice, bob, carol];
        for (uint256 i; i < 3; ++i) {
            usdg.mint(who[i], 5000e6);
            vm.prank(who[i]);
            usdg.approve(address(market), type(uint256).max);
        }
    }

    function _list(address creator, uint256 price) internal returns (uint256 id) {
        vm.prank(creator);
        id = market.list(price, HASH, URI);
    }
}

contract TemplatesUsdgTest is TemplatesUsdgBase {
    function test_wiring() public view {
        assertEq(market.usdg(), address(usdg));
        assertEq(market.treasury(), treasury);
        assertEq(market.feeBps(), 2000);
        assertEq(market.minPriceUsd(), 1e6);
        assertEq(market.maxPriceUsd(), 1000e6);
        assertEq(market.templateCount(), 0);
        assertEq(market.MAX_URI_BYTES(), 512);
    }

    /// External so that `vm.expectRevert` meets a call, not a bare `new` (which would end the test at its revert).
    function deploy(address u, address t, uint16 bps, uint256 lo, uint256 hi) external returns (TemplateMarketUsdg) {
        return new TemplateMarketUsdg(u, t, bps, lo, hi);
    }

    function test_constructor_checks() public {
        vm.expectRevert(TemplateMarketUsdg.ZeroAddress.selector);
        this.deploy(address(0), treasury, FEE_BPS, MIN, MAX);
        vm.expectRevert(TemplateMarketUsdg.ZeroAddress.selector);
        this.deploy(address(usdg), address(0), FEE_BPS, MIN, MAX);
        vm.expectRevert("fee bps");
        this.deploy(address(usdg), treasury, 10_001, MIN, MAX);
        vm.expectRevert("bounds");
        this.deploy(address(usdg), treasury, FEE_BPS, 0, MAX);
        vm.expectRevert("bounds");
        this.deploy(address(usdg), treasury, FEE_BPS, 3, 2);
        vm.expectRevert("bounds");
        this.deploy(address(usdg), treasury, FEE_BPS, 1, uint256(type(uint128).max) + 1);
        TemplateMarketUsdg edge = this.deploy(address(usdg), treasury, 10_000, 1, type(uint128).max);
        assertEq(edge.feeBps(), 10_000);
        assertEq(edge.maxPriceUsd(), type(uint128).max);
    }

    function test_list_records_and_emits() public {
        vm.expectEmit(true, true, false, true, address(market));
        emit TemplateMarketUsdg.TemplateListed(1, alice, 10e6, HASH, URI);
        uint256 id = _list(alice, 10e6);
        assertEq(id, 1);
        assertEq(market.templateCount(), 1);
        TemplateMarketUsdg.Template memory t = market.templateOf(id);
        assertEq(t.creator, alice);
        assertTrue(t.listed);
        assertEq(t.priceUsd, 10e6);
        assertEq(t.contentHash, HASH);
        assertEq(market.quote(id), 10e6);
        assertEq(_list(bob, MIN), 2);
    }

    function test_list_input_checks() public {
        vm.startPrank(alice);
        vm.expectRevert(TemplateMarketUsdg.BadPrice.selector);
        market.list(MIN - 1, HASH, URI);
        vm.expectRevert(TemplateMarketUsdg.BadPrice.selector);
        market.list(MAX + 1, HASH, URI);
        vm.expectRevert(TemplateMarketUsdg.BadPrice.selector);
        market.list(0, HASH, URI);
        vm.expectRevert(TemplateMarketUsdg.EmptyHash.selector);
        market.list(10e6, bytes32(0), URI);
        vm.expectRevert(TemplateMarketUsdg.BadUri.selector);
        market.list(10e6, HASH, "");
        bytes memory long = new bytes(513);
        for (uint256 i; i < long.length; ++i) {
            long[i] = "a";
        }
        vm.expectRevert(TemplateMarketUsdg.BadUri.selector);
        market.list(10e6, HASH, string(long));
        assertEq(market.templateCount(), 0);
        assembly ("memory-safe") {
            mstore(long, 512)
        }
        assertEq(market.list(MAX, HASH, string(long)), 1);
        assertEq(market.list(MIN, HASH, "x"), 2);
        vm.stopPrank();
    }

    /// TU-I1, TU-I2: 10 USDG pays 2 to the treasury and 8 to the creator, straight from the buyer.
    function test_sale_splits_fee_and_creator() public {
        uint256 id = _list(alice, 10e6);
        uint256 a0 = usdg.balanceOf(alice);
        uint256 b0 = usdg.balanceOf(bob);
        vm.expectEmit(true, true, true, true, address(market));
        emit TemplateMarketUsdg.TemplateSold(id, bob, alice, 10e6, 2e6);
        vm.prank(bob);
        assertEq(market.buy(id, 10e6), 10e6);
        assertEq(usdg.balanceOf(treasury), 2e6);
        assertEq(usdg.balanceOf(alice) - a0, 8e6);
        assertEq(b0 - usdg.balanceOf(bob), 10e6);
        assertEq(usdg.balanceOf(address(market)), 0);
        assertTrue(market.licensed(id, bob));
        assertFalse(market.licensed(id, carol));
    }

    function test_buy_refusals() public {
        uint256 id = _list(alice, 10e6);
        vm.prank(bob);
        vm.expectRevert(TemplateMarketUsdg.UnknownTemplate.selector);
        market.buy(2, type(uint256).max);
        vm.expectRevert(TemplateMarketUsdg.UnknownTemplate.selector);
        market.quote(2);
        vm.prank(alice);
        vm.expectRevert(TemplateMarketUsdg.OwnTemplate.selector);
        market.buy(id, type(uint256).max);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(TemplateMarketUsdg.PriceAboveMax.selector, 10e6, 10e6 - 1));
        market.buy(id, 10e6 - 1);
        vm.prank(bob);
        market.buy(id, 10e6);
        vm.prank(bob);
        vm.expectRevert(TemplateMarketUsdg.AlreadyLicensed.selector);
        market.buy(id, type(uint256).max);
        vm.prank(alice);
        market.setListed(id, false);
        vm.prank(carol);
        vm.expectRevert(TemplateMarketUsdg.NotListed.selector);
        market.buy(id, type(uint256).max);
        // without an allowance the first leg fails and nothing moves
        address dan = makeAddr("dan");
        usdg.mint(dan, 100e6);
        vm.prank(alice);
        market.setListed(id, true);
        vm.prank(dan);
        vm.expectRevert(TemplateMarketUsdg.InexactTransfer.selector);
        market.buy(id, type(uint256).max);
        assertFalse(market.licensed(id, dan));
        assertEq(usdg.balanceOf(dan), 100e6);
    }

    /// TU-I6: only the creator reprices, delists and relists; the next sale uses the stored price; licences stay.
    function test_creator_controls() public {
        uint256 id = _list(alice, 10e6);
        vm.startPrank(bob);
        vm.expectRevert(TemplateMarketUsdg.NotCreator.selector);
        market.setPrice(id, 20e6);
        vm.expectRevert(TemplateMarketUsdg.NotCreator.selector);
        market.setListed(id, false);
        vm.expectRevert(TemplateMarketUsdg.UnknownTemplate.selector);
        market.setPrice(9, 20e6);
        vm.expectRevert(TemplateMarketUsdg.UnknownTemplate.selector);
        market.setListed(9, false);
        vm.stopPrank();
        vm.startPrank(alice);
        vm.expectRevert(TemplateMarketUsdg.BadPrice.selector);
        market.setPrice(id, MIN - 1);
        vm.expectRevert(TemplateMarketUsdg.BadPrice.selector);
        market.setPrice(id, MAX + 1);
        vm.expectEmit(true, false, false, true, address(market));
        emit TemplateMarketUsdg.TemplatePriced(id, 25e6);
        market.setPrice(id, 25e6);
        vm.stopPrank();
        assertEq(market.quote(id), 25e6);
        vm.prank(bob);
        assertEq(market.buy(id, 25e6), 25e6);
        assertEq(usdg.balanceOf(treasury), 5e6);
        vm.expectEmit(true, false, false, true, address(market));
        emit TemplateMarketUsdg.TemplateListing(id, false);
        vm.prank(alice);
        market.setListed(id, false);
        assertTrue(market.licensed(id, bob), "licence stays after delist");
        assertFalse(market.templateOf(id).listed);
        vm.prank(alice);
        market.setListed(id, true);
        vm.prank(carol);
        market.buy(id, 25e6);
        assertEq(usdg.balanceOf(treasury), 10e6);
    }

    /// TU-8: the fee rounds down and the creator keeps the dust.
    function test_rounding_dust_to_creator() public {
        uint256 id = _list(alice, 1_000_004);
        (uint256 fee, uint256 toCreator) = market.split(1_000_004);
        assertEq(fee, 200_000);
        assertEq(toCreator, 800_004);
        uint256 a0 = usdg.balanceOf(alice);
        vm.prank(bob);
        market.buy(id, type(uint256).max);
        assertEq(usdg.balanceOf(treasury), 200_000);
        assertEq(usdg.balanceOf(alice) - a0, 800_004);
    }

    function test_fee_extremes() public {
        TemplateMarketUsdg free = new TemplateMarketUsdg(address(usdg), treasury, 0, MIN, MAX);
        TemplateMarketUsdg all = new TemplateMarketUsdg(address(usdg), treasury, 10_000, MIN, MAX);
        vm.startPrank(bob);
        usdg.approve(address(free), type(uint256).max);
        usdg.approve(address(all), type(uint256).max);
        vm.stopPrank();
        vm.prank(alice);
        uint256 a = free.list(3e6, HASH, URI);
        vm.prank(alice);
        uint256 b = all.list(3e6, HASH, URI);
        uint256 a0 = usdg.balanceOf(alice);
        vm.startPrank(bob);
        free.buy(a, 3e6);
        all.buy(b, 3e6);
        vm.stopPrank();
        assertEq(usdg.balanceOf(alice) - a0, 3e6);
        assertEq(usdg.balanceOf(treasury), 3e6);
    }

    /// TU-10: a token that keeps a cut, or answers false, is refused.
    function test_inexact_tokens_refused() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        FalseFromToken f = new FalseFromToken();
        MovesButFalseToken liar = new MovesButFalseToken();
        TemplateMarketUsdg m1 = new TemplateMarketUsdg(address(fot), treasury, FEE_BPS, MIN, MAX);
        TemplateMarketUsdg m2 = new TemplateMarketUsdg(address(f), treasury, FEE_BPS, MIN, MAX);
        TemplateMarketUsdg m3 = new TemplateMarketUsdg(address(liar), treasury, FEE_BPS, MIN, MAX);
        fot.mint(bob, 100e6);
        f.mint(bob, 100e6);
        liar.mint(bob, 100e6);
        vm.startPrank(bob);
        fot.approve(address(m1), type(uint256).max);
        f.approve(address(m2), type(uint256).max);
        liar.approve(address(m3), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(alice);
        m1.list(10e6, HASH, URI);
        m2.list(10e6, HASH, URI);
        m3.list(10e6, HASH, URI);
        vm.stopPrank();
        vm.startPrank(bob);
        vm.expectRevert(TemplateMarketUsdg.InexactTransfer.selector);
        m1.buy(1, 10e6);
        vm.expectRevert(TemplateMarketUsdg.InexactTransfer.selector);
        m2.buy(1, 10e6);
        vm.expectRevert(TemplateMarketUsdg.InexactTransfer.selector);
        m3.buy(1, 10e6);
        vm.stopPrank();
        assertFalse(m1.licensed(1, bob));
        assertFalse(m2.licensed(1, bob));
        assertFalse(m3.licensed(1, bob));
        assertEq(liar.balanceOf(bob), 100e6);
    }

    /// TU-I8: a buyer short of USDG for the creator's leg reverts the whole sale, the fee leg included.
    function test_reverted_buy_changes_nothing() public {
        uint256 id = _list(alice, 10e6);
        address dan = makeAddr("dan");
        usdg.mint(dan, 9e6);
        vm.prank(dan);
        usdg.approve(address(market), type(uint256).max);
        vm.prank(dan);
        vm.expectRevert(TemplateMarketUsdg.InexactTransfer.selector);
        market.buy(id, type(uint256).max);
        assertEq(usdg.balanceOf(dan), 9e6);
        assertEq(usdg.balanceOf(treasury), 0);
        assertFalse(market.licensed(id, dan));
    }

    /// TU-13 with the real treasury contract: the fee lands as plain USDG and `sync` books 30% / 70%.
    function test_treasury_books_the_fee() public {
        address owner = makeAddr("owner");
        AphrodelTreasury t = new AphrodelTreasury(address(usdg), makeAddr("attestor"), owner, 3000, new address[](0));
        TemplateMarketUsdg m = new TemplateMarketUsdg(address(usdg), address(t), FEE_BPS, MIN, MAX);
        vm.prank(bob);
        usdg.approve(address(m), type(uint256).max);
        vm.prank(alice);
        uint256 id = m.list(10e6, HASH, URI);
        vm.prank(bob);
        m.buy(id, 10e6);
        assertEq(usdg.balanceOf(address(t)), 2e6);
        t.sync();
        assertEq(t.ownerAccrued(), 600_000);
        assertEq(t.buybackReserve(), 1_400_000);
    }

    function testFuzz_split(uint256 price, uint16 bps) public {
        price = bound(price, 1, type(uint128).max);
        bps = uint16(bound(bps, 0, 10_000));
        TemplateMarketUsdg m = new TemplateMarketUsdg(address(usdg), treasury, bps, 1, type(uint128).max);
        (uint256 fee, uint256 toCreator) = m.split(price);
        assertEq(fee + toCreator, price);
        assertEq(fee, price * bps / 10_000);
        assertLe(fee * 10_000, price * bps);
    }

    function testFuzz_sale_moves_exact_price(uint256 price, uint256 slack) public {
        price = bound(price, MIN, MAX);
        slack = bound(slack, 0, 1e9);
        uint256 id = _list(alice, price);
        uint256 a0 = usdg.balanceOf(alice);
        uint256 b0 = usdg.balanceOf(bob);
        vm.prank(bob);
        market.buy(id, price + slack);
        uint256 fee = price * FEE_BPS / 10_000;
        assertEq(b0 - usdg.balanceOf(bob), price);
        assertEq(usdg.balanceOf(treasury), fee);
        assertEq(usdg.balanceOf(alice) - a0, price - fee);
        assertEq(usdg.balanceOf(address(market)), 0);
    }
}

/// @notice Random listings, reprices, delists, relists and buys by five wallets that both sell and buy.
contract TemplatesUsdgHandler is Test {
    TemplateMarketUsdg public market;
    MockToken public usdg;
    address public treasury;
    uint256 public constant START = 100_000e6;

    uint256 public ghostPaid;
    uint256 public ghostFees;
    uint256 public ghostToCreators;
    uint256 public nLists;
    uint256 public nSales;
    uint256 public nRefused;
    uint256 public nReprices;
    uint256 public nDelists;
    mapping(address => uint256) public spent;
    mapping(address => uint256) public earned;
    mapping(uint256 id => uint256) public salesOf;
    mapping(uint256 id => address) public creatorOf;

    constructor(TemplateMarketUsdg m, MockToken u, address t) {
        (market, usdg, treasury) = (m, u, t);
        for (uint256 i; i < 5; ++i) {
            address w = who(i);
            usdg.mint(w, START);
            vm.prank(w);
            usdg.approve(address(m), type(uint256).max);
        }
    }

    function who(uint256 s) public pure returns (address) {
        return address(uint160(0x7000 + s % 5));
    }

    function list(uint256 actor, uint256 price) external {
        price = bound(price, 1e6, 1000e6);
        address w = who(actor);
        vm.prank(w);
        uint256 id = market.list(price, keccak256(abi.encode(actor, price)), "ipfs://t");
        creatorOf[id] = w;
        ++nLists;
    }

    function setPrice(uint256 actor, uint256 idSeed, uint256 price) external {
        uint256 n = market.templateCount();
        if (n == 0) return;
        uint256 id = idSeed % n + 1;
        price = bound(price, 0, 1100e6);
        address w = actor % 3 == 0 ? who(actor) : creatorOf[id]; // mostly the creator, sometimes a stranger
        vm.prank(w);
        try market.setPrice(id, price) {
            assertEq(w, creatorOf[id], "only the creator reprices");
            ++nReprices;
        } catch {
            ++nRefused;
        }
    }

    function setListed(uint256 actor, uint256 idSeed, bool listed) external {
        uint256 n = market.templateCount();
        if (n == 0) return;
        uint256 id = idSeed % n + 1;
        address w = actor % 4 == 0 ? who(actor) : creatorOf[id];
        vm.prank(w);
        try market.setListed(id, listed) {
            assertEq(w, creatorOf[id], "only the creator lists");
            if (!listed) ++nDelists;
        } catch {
            ++nRefused;
        }
    }

    function buy(uint256 actor, uint256 idSeed, uint256 maxPay) external {
        uint256 n = market.templateCount();
        if (n == 0) return;
        uint256 id = idSeed % n + 1;
        address w = who(actor);
        TemplateMarketUsdg.Template memory t = market.templateOf(id);
        maxPay = maxPay % 5 == 0 ? bound(maxPay, 0, 1000e6) : type(uint256).max;
        bool had = market.licensed(id, w);
        uint256 t0 = usdg.balanceOf(treasury);
        uint256 c0 = usdg.balanceOf(t.creator);
        uint256 b0 = usdg.balanceOf(w);
        vm.prank(w);
        try market.buy(id, maxPay) returns (uint256 paid) {
            assertTrue(t.listed && !had && w != t.creator && paid == t.priceUsd && paid <= maxPay, "sale rules");
            uint256 fee = paid * market.feeBps() / 10_000;
            assertEq(usdg.balanceOf(treasury) - t0, fee, "fee leg");
            assertEq(usdg.balanceOf(t.creator) - c0, paid - fee, "creator leg");
            assertEq(b0 - usdg.balanceOf(w), paid, "buyer pays the price");
            ghostPaid += paid;
            ghostFees += fee;
            ghostToCreators += paid - fee;
            spent[w] += paid;
            earned[t.creator] += paid - fee;
            ++salesOf[id];
            ++nSales;
        } catch {
            // TU-I8: a refused buy moves nothing
            assertEq(usdg.balanceOf(treasury), t0, "refused: treasury");
            assertEq(usdg.balanceOf(w), b0, "refused: buyer");
            assertEq(market.licensed(id, w), had, "refused: licence");
            ++nRefused;
        }
    }
}

contract TemplatesUsdgInvariants is StdInvariant, Test {
    TemplateMarketUsdg internal market;
    MockToken internal usdg;
    TemplatesUsdgHandler internal h;
    address internal treasury = makeAddr("treasury");

    function setUp() public {
        usdg = new MockToken();
        market = new TemplateMarketUsdg(address(usdg), treasury, 2000, 1e6, 1000e6);
        h = new TemplatesUsdgHandler(market, usdg, treasury);
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](7);
        sel[0] = h.list.selector;
        sel[1] = h.buy.selector;
        sel[2] = h.buy.selector;
        sel[3] = h.buy.selector;
        sel[4] = h.setPrice.selector;
        sel[5] = h.setListed.selector;
        sel[6] = h.list.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: sel}));
    }

    /// TU-I2
    function invariant_market_holds_nothing() public view {
        assertEq(usdg.balanceOf(address(market)), 0);
    }

    /// TU-I7, TU-I1: every wallet's balance is its start minus what it paid plus what it earned as a creator.
    function invariant_books() public view {
        assertEq(usdg.balanceOf(treasury), h.ghostFees());
        assertEq(h.ghostFees() + h.ghostToCreators(), h.ghostPaid());
        uint256 sum;
        for (uint256 i; i < 5; ++i) {
            address w = h.who(i);
            assertEq(usdg.balanceOf(w), h.START() - h.spent(w) + h.earned(w));
            sum += usdg.balanceOf(w);
        }
        assertEq(sum + usdg.balanceOf(treasury), 5 * h.START());
    }

    /// TU-I3, TU-I4, TU-I5, TU-I6
    function invariant_licences_and_prices() public view {
        uint256 n = market.templateCount();
        for (uint256 id = 1; id <= n; ++id) {
            TemplateMarketUsdg.Template memory t = market.templateOf(id);
            assertEq(t.creator, h.creatorOf(id));
            assertGe(t.priceUsd, 1e6);
            assertLe(t.priceUsd, 1000e6);
            assertFalse(market.licensed(id, t.creator));
            uint256 holders;
            for (uint256 i; i < 5; ++i) {
                if (market.licensed(id, h.who(i))) ++holders;
            }
            assertEq(holders, h.salesOf(id));
        }
    }

    /// A deterministic long run over all actions: the sale path must be reached many times.
    function test_deep_run_reach() public {
        uint256 seed = 0x7e3;
        for (uint256 i; i < 3000; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 a = seed % 100;
            if (a < 15) h.list(seed >> 8, seed >> 40);
            else if (a < 75) h.buy(seed >> 8, seed >> 16, seed >> 24);
            else if (a < 88) h.setPrice(seed >> 8, seed >> 16, seed >> 32);
            else h.setListed(seed >> 8, seed >> 16, (seed >> 64) % 3 != 0);
        }
        invariant_market_holds_nothing();
        invariant_books();
        invariant_licences_and_prices();
        console2.log("lists", h.nLists());
        console2.log("sales", h.nSales());
        console2.log("refused", h.nRefused());
        console2.log("reprices", h.nReprices());
        console2.log("delists", h.nDelists());
        assertGt(h.nSales(), 300);
        assertGt(h.nRefused(), 100);
        assertGt(h.nReprices(), 50);
        assertGt(h.nDelists(), 20);
    }
}
