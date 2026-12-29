// fast-check's settings for every property: assay check sets ASSAY_SEED, so that a run's inputs are the same on
// every run of the same tree; ASSAY_CASES, when set, tries that many inputs instead of fast-check's 100:
// ASSAY_CASES=10000 pnpm vitest run
import * as fc from "fast-check";

const { ASSAY_SEED: seed, ASSAY_CASES: cases } = process.env;

fc.configureGlobal({
  ...(seed === undefined ? {} : { seed: Number(seed) }),
  ...(cases === undefined ? {} : { numRuns: Number(cases) }),
});
