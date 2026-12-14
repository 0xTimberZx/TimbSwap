// config.mainnet.js — Arbitrum One overrides for the ETH-only capped beta.
//
// NOT loaded on the testnet site. `NET=mainnet sh scripts/build-site.sh`
// prepends this file to config.js in the deployed bundle, so every page keeps
// its single config.js script tag and config.js's network constants pick these
// values up (they read window.TIMBSWAP_NET when present, Sepolia otherwise).
// The keepers regex-read the deployed config.js and take the FIRST match per
// key, so they see these addresses too.
//
// Addresses: MAINNET_ADDRESSES.md. The six beta contracts (marked) are filled
// in from the DeployBeta output before the mainnet bundle is built.
// Design: dev-docs/BETA_ETH_ONLY.md.
window.TIMBSWAP_NET = {
  chainId:   42161,
  chainName: "Arbitrum One",
  explorer:  "https://arbiscan.io",

  // Wallet add-chain uses only PUBLIC endpoints. App reads still go through the
  // same-origin /api/rpc proxy — the Worker's ALCHEMY_RPC_URL secret must be a
  // MAINNET endpoint (https://arb-mainnet.g.alchemy.com/v2/<key>) for this build.
  publicRpcs: [
    "https://arb1.arbitrum.io/rpc",
    "https://arbitrum-one-rpc.publicnode.com",
    "https://arbitrum.drpc.org",
  ],

  // Mainnet Privy app ("Continue with email"). Leave "" to hide the option.
  privyAppId: "",

  // Chainlink ETH / USD proxy on Arbitrum One, for every "≈ $" on the site.
  // Copy it from Chainlink's feed list (docs.chain.link, Arbitrum One), never
  // from memory; the build refuses while it is empty. The site checks the
  // feed's description, freshness and range, and hides USD if they fail.
  ethUsdFeed: "",

  addresses: {
    // ── Beta deploy (scripts/DeployBeta.s.sol) — fill from its output ──
    // Every contract a player's funds pass through is deployed fresh from the
    // audited commit; the Phase-1/2 copies of these predate it.
    PrizeEscrow:          "0x0000000000000000000000000000000000000000", // beta
    TimbTreasury:         "0x0000000000000000000000000000000000000000", // beta
    TimbSwapFactory:      "0x0000000000000000000000000000000000000000", // beta — new factory; the Phase-1 factory 0x60d4…e183 is left as it is
    EligibleTokenRegistry:"0x0000000000000000000000000000000000000000", // beta
    TimbYieldVault:       "0x0000000000000000000000000000000000000000", // beta
    TimbSwapRouter:       "0x0000000000000000000000000000000000000000", // beta — new router (TS-009); the Phase-1 router 0x4f33…62b5fe is paused by DeployBeta
    GameRegistry:         "0x0000000000000000000000000000000000000000", // beta
    TimbPrize:            "0x0000000000000000000000000000000000000000", // beta
    PrizeVRFEntropy:      "0x0000000000000000000000000000000000000000", // beta
    GasFaucet:            "0x0000000000000000000000000000000000000000", // beta

    // ── Live, reused ──
    WETH:                 "0x82aF49447D8a07e3bd95BD0d56f35241523fBab1",
    TIMBSToken:           "0x44bc0ab521191e839c3cb5bb20c9d044c8471ea1",
    // On the Phase-1 factory. Hidden while TIMBS_LIVE is false; the TIMBS
    // launch creates TIMBS/WETH on the new factory and replaces this.
    TimbsEthPair:         "0x6103c1145a0090ec0e39e9e75e6efb3c0099b86f",

    // ── Deployed, not part of the beta (hidden while TIMBS_LIVE is false) ──
    TimbStaking:          "0xed8d6d5fe6eedcd173dbc09ef9b6474e4f155a83",
    TimbFarm:             "0x1cb001784bc085fea2873782c1a0e71f4208a91f",
    TimbLockVault:        "0x6bdc48bb03ecedf958a5163d34d47c23655b461c",
    TimbGovernance:       "0x26d1e27132d1d5cdb449d641938c7da26cd5be63",

    // ── Not on mainnet ──
    TimbBoostFarm:        "0x0000000000000000000000000000000000000000",
    SegmentBoard:         "0x0000000000000000000000000000000000000000",
    PoolLedger:           "0x0000000000000000000000000000000000000000",
    VRFEntropy:           "0x0000000000000000000000000000000000000000",
    CommitRevealEntropy:  "0x0000000000000000000000000000000000000000",
    UnderwriteReserve:    "0x0000000000000000000000000000000000000000",
    DDJackpot:            "0x0000000000000000000000000000000000000000",
    SeedRegistry:         "0x0000000000000000000000000000000000000000",
    SegmentCrank:         "0x0000000000000000000000000000000000000000",
    USDC:                 "0x0000000000000000000000000000000000000000",
    LINK:                 "0x0000000000000000000000000000000000000000",
    USDT:                 "0x0000000000000000000000000000000000000000",
    DAPP:                 "0x0000000000000000000000000000000000000000",
  },
};
