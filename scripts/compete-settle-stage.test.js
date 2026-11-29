// node scripts/compete-settle-stage.test.js
// Runs the pure settle-step helpers from compete/compete.js, and guards the two-step
// label: "Settled ✓ — next segment live" may only be set from settleDoneCopy, never
// unconditionally after the first (arm) transaction.
"use strict";
const fs = require("fs");
const path = require("path");

const src = fs.readFileSync(path.join(__dirname, "..", "compete", "compete.js"), "utf8");
const m = src.match(/\/\/ <settle-stage>([\s\S]*?)\/\/ <\/settle-stage>/);
if (!m) { console.error("settle-stage block not found"); process.exit(1); }
const { settleStageOf, settleButtonCopy, settleBusyCopy, settleDoneCopy } =
  new Function(m[1] + "; return { settleStageOf, settleButtonCopy, settleBusyCopy, settleDoneCopy };")();

let pass = 0, fail = 0;
const eq = (name, got, want) => {
  if (JSON.stringify(got) === JSON.stringify(want)) pass++;
  else { fail++; console.error(`FAIL ${name}: got ${JSON.stringify(got)} want ${JSON.stringify(want)}`); }
};

// stage from on-chain state
eq("not requested -> arm", settleStageOf(false, false, false), "arm");
eq("not requested ignores ready/replaceable", settleStageOf(false, true, true), "arm");
eq("requested, word in -> lock", settleStageOf(true, true, false), "lock");
eq("requested, word in beats replaceable", settleStageOf(true, true, true), "lock");
eq("requested, waiting -> waiting", settleStageOf(true, false, false), "waiting");
eq("requested, stalled -> rearm", settleStageOf(true, false, true), "rearm");

// button copy names the step and disables only while waiting
eq("arm label", settleButtonCopy("arm"), { text: "Step 1 of 2: Request the draw", disabled: false });
eq("waiting label disabled", settleButtonCopy("waiting").disabled, true);
eq("lock label", settleButtonCopy("lock").text, "Step 2 of 2: Lock this segment and start the next");
eq("rearm enabled", settleButtonCopy("rearm").disabled, false);
eq("unknown falls back", settleButtonCopy("unknown").text, "Settle & start next segment");
eq("unknown enabled", settleButtonCopy("unknown").disabled, false);

// busy copy
eq("busy arm", settleBusyCopy("arm"), "Requesting the draw…");
eq("busy lock", settleBusyCopy("lock"), "Locking…");
eq("busy default", settleBusyCopy("unknown"), "Settling…");

// done copy: only "advanced" may say settled
eq("advanced -> settled", settleDoneCopy("arm", true), "Settled ✓ — next segment live");
eq("armed only -> not settled", settleDoneCopy("waiting", false).includes("Settled"), false);
eq("armed only says press again", settleDoneCopy("waiting", false).includes("press again"), true);
eq("draw instantly ready says press again", settleDoneCopy("lock", false).includes("press again"), true);
eq("rearmed says press again", settleDoneCopy("rearm", false).includes("press again"), true);
eq("unknown not settled", settleDoneCopy("unknown", false).includes("Settled"), false);

// the misleading literal lives in exactly one place (inside settleDoneCopy)
eq("'next segment live' appears once", (src.match(/next segment live/g) || []).length, 1);
// handleSettleNow no longer sets a settled label directly
const h = src.slice(src.indexOf("async function handleSettleNow"), src.indexOf("async function handleAdvance"));
eq("handler uses settleDoneCopy", h.includes("settleDoneCopy("), true);
eq("handler has no literal Settled label before the race branch", /btn\.textContent = "Settled/.test(h), false);

console.log(fail ? `${fail} failed, ${pass} passed` : `compete settle-stage: ${pass} passed, 0 failed`);
process.exit(fail ? 1 : 0);
